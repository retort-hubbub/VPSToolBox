#!/usr/bin/env bash
# China three-ISP return route tracing & automatic line classification.
# Uses official APT mtr-tiny by default, or SHA256-verified GitHub NextTrace.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
VTB_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=../lib/common.sh
source "${VTB_ROOT}/lib/common.sh"
# shellcheck source=../lib/ui.sh
source "${VTB_ROOT}/lib/ui.sh"

MODE=""
EMBEDDED=0
NO_SAVE=0
CUSTOM_TARGET=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --auto|--mtr) MODE="mtr"; shift ;;
        --nexttrace)  MODE="nexttrace"; shift ;;
        --embedded)   EMBEDDED=1; shift ;;
        --no-save)    NO_SAVE=1; shift ;;
        --custom)     MODE="custom"; CUSTOM_TARGET="${2:-}"; shift 2 ;;
        *)
            log_err "未知参数: $1"
            exit 1
            ;;
    esac
done

_ensure_mtr() {
    if command -v mtr >/dev/null 2>&1; then
        return 0
    fi
    if [[ "${EUID}" -eq 0 ]]; then
        if [[ -n "$MODE" ]]; then
            apt_install_safe mtr-tiny >/dev/null 2>&1 || return 1
        elif confirm_action "未安装 mtr-tiny，是否从官方源安装？" "Y"; then
            apt_install_safe mtr-tiny || return 1
        else
            return 1
        fi
    else
        log_err "缺少 mtr 命令，请以 root 运行或手动安装 mtr-tiny。"
        return 1
    fi
}

install_nexttrace_verified() {
    if command -v nexttrace >/dev/null 2>&1; then
        return 0
    fi
    require_root || return 1
    # shellcheck source=./checksums.sha256
    safe_source "${VTB_ROOT}/vendor/checksums.sha256" || return 1

    local arch expected_sha asset url tmp_bin
    arch=$(get_system_arch)
    case "$arch" in
        amd64) asset="nexttrace_linux_amd64"; expected_sha="${NEXTTRACE_SHA256_LINUX_AMD64}" ;;
        arm64) asset="nexttrace_linux_arm64"; expected_sha="${NEXTTRACE_SHA256_LINUX_ARM64}" ;;
        *)
            log_err "暂不支持架构 ${arch} 的校验下载，请使用 MTR 模式。"
            return 1
            ;;
    esac

    url="https://github.com/nxtrace/NTrace-core/releases/download/${NEXTTRACE_VERSION}/${asset}"
    log_info "正在从 GitHub Releases 下载 NextTrace ${NEXTTRACE_VERSION}..."
    confirm_action "确认下载并校验 SHA256 后安装到 /usr/local/bin/nexttrace 吗？" "Y" || return 1

    tmp_bin=$(mktemp)
    # shellcheck disable=SC2064
    trap "rm -f '${tmp_bin}'" RETURN
    safe_curl -o "$tmp_bin" "$url" || return 1
    verify_sha256 "$tmp_bin" "$expected_sha" || return 1
    install -m 0755 "$tmp_bin" /usr/local/bin/nexttrace
    log_ok "NextTrace ${NEXTTRACE_VERSION} 已安装并通过 SHA256 校验。"
}

_classify_route() {
    local trace_text="$1"
    if grep -qE 'AS4809\b|59\.43\.' <<< "$trace_text"; then
        if grep -qE '202\.97\.' <<< "$trace_text"; then
            echo "电信 CN2 GT"
        else
            echo "电信 CN2 GIA"
        fi
    elif grep -qE 'AS23764\b' <<< "$trace_text"; then
        echo "电信 CTGNet"
    elif grep -qE 'AS9929\b|AS10099\b|218\.105\.|210\.51\.' <<< "$trace_text"; then
        echo "联通 9929/CUII"
    elif grep -qE 'AS58807\b|223\.118\.' <<< "$trace_text"; then
        echo "移动 CMIN2"
    elif grep -qE 'AS4134\b|202\.97\.' <<< "$trace_text"; then
        echo "电信 163 骨干"
    elif grep -qE 'AS4837\b|219\.158\.' <<< "$trace_text"; then
        echo "联通 4837"
    elif grep -qE 'AS58453\b|223\.120\.|221\.183\.' <<< "$trace_text"; then
        echo "移动 CMI"
    elif grep -qE 'AS9808\b' <<< "$trace_text"; then
        echo "移动 9808"
    else
        echo "普通国际路由"
    fi
}

_extract_as_path() {
    local trace_text="$1"
    local asns
    asns=$(grep -oE 'AS[0-9]+' <<< "$trace_text" | awk '!seen[$0]++' | head -n 4 | paste -sd '>' - | sed 's/>/ -> /g' || true)
    printf '%s\n' "${asns:-未解析ASN}"
}

_mtr_has_valid_hops() {
    local mtr_out="$1"
    awk -F, '
        NR==1 {
            for (i=1; i<=NF; i++) {
                if ($i == "Status") c_st=i;
                else if ($i == "Ip") c_ip=i;
            }
            if (!c_st) c_st=3;
            if (!c_ip) c_ip=6;
            next;
        }
        $c_st == "OK" && $c_ip != "" && $c_ip != "???" { found=1; exit }
        END { exit !found }
    ' <<< "$mtr_out"
}

_probe_single_mtr() {
    local idx="$1" label="$2" ip="$3" out_dir="$4"
    local -a extra_args=("-i" "1")
    (( EUID == 0 )) && extra_args=("-i" "0.3")
    local mtr_out=""
    mtr_out=$(timeout 18 mtr -4 --tcp --no-dns -y 0 -P 53 -c 2 "${extra_args[@]}" -C -Z 1 -G 1 -m 20 "$ip" 2>/dev/null || true)
    if ! _mtr_has_valid_hops "$mtr_out"; then
        mtr_out=$(timeout 18 mtr -4 --no-dns -y 0 -c 2 "${extra_args[@]}" -C -Z 1 -G 1 -m 20 "$ip" 2>/dev/null || true)
    fi

    local line_type="未知/超时" as_path="-" avg_rtt="-" loss_pct="-"
    if _mtr_has_valid_hops "$mtr_out"; then
        local parsed valid_cnt trace_blob=""
        parsed=$(awk -F, -v target_ip="$ip" '
            NR==1 {
                for (i=1; i<=NF; i++) {
                    if ($i == "Status") c_st=i;
                    else if ($i == "Ip") c_ip=i;
                    else if ($i == "Asn") c_asn=i;
                    else if ($i == "Loss%") c_loss=i;
                    else if ($i == "Avg") c_avg=i;
                }
                if (!c_st) c_st=3;
                if (!c_ip) c_ip=6;
                if (!c_asn) c_asn=7;
                if (!c_loss) c_loss=8;
                if (!c_avg) c_avg=12;
                next;
            }
            $c_st == "OK" {
                hip = $c_ip; has = $c_asn; hloss = $c_loss; havg = $c_avg;
                if (hip != "" && hip != "???") {
                    valid++;
                    if (has != "" && has !~ /\?/) {
                        blob = blob " " has " " hip;
                    } else {
                        blob = blob " " hip;
                    }
                    if (!exact_found) {
                        best_avg = havg;
                        best_loss = hloss;
                    }
                    if (hip == target_ip) {
                        exact_found = 1;
                        best_avg = havg;
                        best_loss = hloss;
                    }
                }
            }
            END {
                if (valid > 0) {
                    printf "%d|%.1fms|%.1f%%|%s", valid, best_avg+0, best_loss+0, blob;
                } else {
                    print "0|-|-|";
                }
            }
        ' <<< "$mtr_out")
        IFS='|' read -r valid_cnt avg_rtt loss_pct trace_blob <<< "$parsed"
        if (( ${valid_cnt:-0} > 0 )); then
            line_type=$(_classify_route "$trace_blob")
            as_path=$(_extract_as_path "$trace_blob")
        fi
    fi
    printf '%s|%s|%s|%s|%s|%s\n' "$label" "$ip" "$line_type" "$as_path" "${avg_rtt:--}" "${loss_pct:--}" > "${out_dir}/${idx}.res"
}

run_three_isp_mtr() {
    _ensure_mtr || return 1
    local tmp_dir
    tmp_dir=$(mktemp -d)
    # shellcheck disable=SC2064
    trap "rm -rf '${tmp_dir}'" RETURN

    local -a targets=(
        "北京电信|219.141.140.10"
        "上海电信|202.96.209.133"
        "广州电信|58.60.188.222"
        "北京联通|202.106.195.68"
        "上海联通|210.22.97.1"
        "广州联通|210.21.196.6"
        "北京移动|221.179.155.161"
        "上海移动|211.136.112.200"
        "广州移动|120.196.165.24"
    )

    local i=0 item label ip total_targets="${#targets[@]}"
    for item in "${targets[@]}"; do
        label="${item%%|*}"
        ip="${item##*|}"
        ui_progress_start "正在追踪 [$((i + 1))/${total_targets}] ${label} (${ip})..."
        _probe_single_mtr "$i" "$label" "$ip" "$tmp_dir"
        ui_progress_stop
        i=$((i + 1))
    done

    local table_buf=""
    table_buf=$(
        {
            printf "  %b%-10s %-16s %-18s %-26s %-8s %s%b\n" \
                "$C_CYAN" "节点" "目标IP" "识别线路" "关键 AS 路径" "延迟" "丢包" "$C_RESET"
            local f r_label r_ip r_type r_as r_rtt r_loss badge pad_len
            for ((i=0; i<${#targets[@]}; i++)); do
                f="${tmp_dir}/${i}.res"
                [[ -f "$f" ]] || continue
                IFS='|' read -r r_label r_ip r_type r_as r_rtt r_loss < "$f"
                badge=$(ui_route_badge "$r_type")
                local bw
                bw=$(_ui_vis_width "$badge")
                pad_len=$(( 18 - bw ))
                (( pad_len < 1 )) && pad_len=1
                printf "  %-10s %-16s %b%*s %-26s %b  %s\n" \
                    "$r_label" "$r_ip" "$badge" "$pad_len" "" "${r_as:0:25}" "$(ui_ms_color "$r_rtt")" "$r_loss"
            done
        }
    )

    if (( EMBEDDED == 1 )); then
        printf '%s\n' "$table_buf"
    else
        local full_buf=""
        full_buf=$(
            {
                ui_banner_head "三网回程线路测试报告"
                ui_section "一、北上广三网回程识别 (TCP MTR)"
                printf '%s\n' "$table_buf"
                ui_banner_tail
            }
        )
        printf '%s\n' "$full_buf"
        if (( NO_SAVE == 0 )); then
            vtb_save_report "route_check" "$full_buf"
        fi
    fi
}

run_nexttrace_full() {
    install_nexttrace_verified || return 1
    local out_buf=""
    ui_progress_start "正在运行 NextTrace 三网回程快速测试..."
    out_buf=$(nexttrace --fast-trace --tcp 2>&1 || true)
    ui_progress_stop
    printf '%s\n' "$out_buf"
    if (( NO_SAVE == 0 )); then
        vtb_save_report "nexttrace_route" "$out_buf"
    fi
}

run_custom_trace() {
    local target="${1:-}"
    if [[ -z "$target" ]]; then
        read -r -p "请输入目标 IP 或域名: " target
    fi
    [[ -n "$target" ]] || return 0
    echo "追踪工具：1) MTR (默认)  2) NextTrace (可视化)"
    read -r -p "请选择 [1-2，默认 1]: " tool_ch
    local out_buf=""
    if [[ "${tool_ch:-1}" == "2" ]]; then
        install_nexttrace_verified || return 1
        out_buf=$(nexttrace --tcp "$target" 2>&1 || true)
    else
        _ensure_mtr || return 1
        out_buf=$(mtr -r -c 5 -w -z -T -P 80 "$target" 2>&1 || mtr -r -c 5 -w -z "$target" 2>&1 || true)
    fi
    printf '%s\n' "$out_buf"
    if (( NO_SAVE == 0 )); then
        vtb_save_report "custom_route" "$out_buf"
    fi
}

main() {
    trap ui_progress_stop EXIT INT TERM
    case "$MODE" in
        mtr)
            run_three_isp_mtr
            ;;
        nexttrace)
            run_nexttrace_full
            ;;
        custom)
            run_custom_trace "$CUSTOM_TARGET"
            ;;
        *)
            safe_clear
            ui_banner_head "三网回程线路测试"
            echo "1. 一键三网回程线路识别（北上广电信/联通/移动 9 节点汇总表）"
            echo "2. NextTrace 详细三网回程（nexttrace --fast-trace --tcp，GitHub SHA256 校验）"
            echo "3. 自定义目标 IP / 域名路由追踪"
            echo "0. 返回"
            read -r -p "请选择 [0-3]: " ch
            case "$ch" in
                1) run_three_isp_mtr ;;
                2) run_nexttrace_full ;;
                3) run_custom_trace ;;
                0) return 0 ;;
                *) log_warn "无效选择" ;;
            esac
            ;;
    esac
}

main
