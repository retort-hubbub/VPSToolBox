#!/usr/bin/env bash
# Benchmarking & network diagnostics module for VPSToolBox.
# Zero external curl|bash, zero plaintext HTTP, SHA256-verified optional binaries.

if [[ -n "${_VTB_BENCH_LOADED:-}" ]]; then
    return 0
fi
readonly _VTB_BENCH_LOADED=1

# 2.1 Bandwidth test (replaces closed-source Ookla speedtest-cli)
bench_bandwidth() {
    safe_clear
    printf '%b\n' "${C_PINK}=== 带宽测速（已替换闭源 Speedtest）===${C_RESET}"
    echo "说明：已移除需要自动同意商业条款并添加第三方 APT 源的闭源 speedtest-cli。"
    echo "请选择测速方式："
    echo "1. 轻量 HTTPS 下载测速（仅 curl，零第三方软件源、零公开结果链接）"
    echo "2. 开源 iperf3 双向测速（从 Debian/Ubuntu 官方 APT 安装）"
    echo "0. 返回"
    read -r -p "请选择 [0-2]: " mode
    case "$mode" in
        1)
            local mb="50" custom_url="" url=""
            echo "选择测试文件大小：1) 25MB  2) 50MB  3) 100MB  4) 自定义 HTTPS URL"
            read -r -p "请选择 [1-4，默认 2]: " sz
            case "${sz:-2}" in
                1) mb="25" ;;
                2) mb="50" ;;
                3) mb="100" ;;
                4) read -r -p "请输入 HTTPS 下载测速地址: " custom_url ;;
                *) log_warn "无效选择"; return 1 ;;
            esac
            if [[ -n "$custom_url" ]]; then
                url="$custom_url"
            else
                local bytes=$(( mb * 1024 * 1024 ))
                url="https://speed.cloudflare.com/__down?bytes=${bytes}"
            fi
            log_info "即将向 ${url} 发起 HTTPS 下载测试（消耗约 ${mb} MB 流量）。"
            confirm_action "确认开始测速吗？" "Y" || return 0
            local result
            result=$(safe_curl -o /dev/null -w "下载速率: %{speed_download} B/s | 耗时: %{time_total}s | 已下载: %{size_download} 字节\n" "$url")
            awk '{
                for(i=1;i<=NF;i++){
                    if($i=="下载速率:"){bps=$(i+1); printf "平均下载速度: %.2f Mbps (%.2f MB/s)\n", (bps*8)/1000000, bps/1000000}
                }
            }' <<< "$result"
            echo "$result"
            ;;
        2)
            if ! command -v iperf3 >/dev/null 2>&1; then
                require_root || return 1
                confirm_action "未安装 iperf3，是否从 Debian/Ubuntu 官方 APT 安装？" "Y" || return 0
                apt_install_safe iperf3
            fi
            log_warn "流量警告：iperf3 默认并发打满带宽，请确保您的 VPS 套餐流量充足。"
            echo "选择测试节点："
            echo "1. Clouvider London (lon.speedtest.clouvider.net:5201)"
            echo "2. Leaseweb NYC     (speedtest.nyc1.us.leaseweb.net:5201)"
            echo "3. Leaseweb SG      (speedtest.sin1.sg.leaseweb.net:5201)"
            echo "4. 自定义 iperf3 服务器 (host:port)"
            read -r -p "请选择 [1-4]: " node
            local host="" port="5201"
            case "$node" in
                1) host="lon.speedtest.clouvider.net"; port="5201" ;;
                2) host="speedtest.nyc1.us.leaseweb.net"; port="5201" ;;
                3) host="speedtest.sin1.sg.leaseweb.net"; port="5201" ;;
                4)
                    read -r -p "请输入服务器地址 (host): " host
                    read -r -p "请输入端口 [默认 5201]: " port
                    port="${port:-5201}"
                    ;;
                *) log_warn "无效选择"; return 1 ;;
            esac
            local sec="5"
            read -r -p "测速时长（秒，建议 5~10）[默认 5]: " sec
            sec="${sec:-5}"
            [[ "$sec" =~ ^[0-9]+$ ]] || sec=5
            log_info ">>> 上行测试 (${host}:${port}, ${sec}s, -P 4)..."
            timeout "$((sec + 15))" iperf3 -c "$host" -p "$port" -t "$sec" -P 4 || true
            echo ""
            log_info ">>> 下行测试 (-R)..."
            timeout "$((sec + 15))" iperf3 -c "$host" -p "$port" -t "$sec" -P 4 -R || true
            ;;
        0) return 0 ;;
        *) log_warn "无效输入" ;;
    esac
}

# 2.2 Local privacy-first IP quality check
bench_ip_quality() {
    bash "${VTB_ROOT}/vendor/ip_audit.sh"
}

# 2.3 Route trace (APT mtr-tiny default + optional SHA256-verified GitHub NextTrace)
_install_nexttrace_github() {
    require_root || return 1
    # shellcheck source=../vendor/checksums.sha256
    safe_source "${VTB_ROOT}/vendor/checksums.sha256" || return 1

    local arch expected_sha asset url tmp_bin
    arch=$(get_system_arch)
    case "$arch" in
        amd64) asset="nexttrace_linux_amd64"; expected_sha="${NEXTTRACE_SHA256_LINUX_AMD64}" ;;
        arm64) asset="nexttrace_linux_arm64"; expected_sha="${NEXTTRACE_SHA256_LINUX_ARM64}" ;;
        *)
            log_err "暂未内置架构 ${arch} 的官方校验和，请使用官方 mtr-tiny。"
            return 1
            ;;
    esac
    url="https://github.com/nxtrace/NTrace-core/releases/download/${NEXTTRACE_VERSION}/${asset}"
    log_info "即将从 GitHub 官方 Releases 下载 NextTrace ${NEXTTRACE_VERSION}: ${url}"
    confirm_action "确认下载并校验 SHA256 后安装到 /usr/local/bin/nexttrace 吗？" "Y" || return 1

    tmp_bin=$(mktemp)
    # shellcheck disable=SC2064
    trap "rm -f '${tmp_bin}'" RETURN
    safe_curl -o "$tmp_bin" "$url" || return 1
    verify_sha256 "$tmp_bin" "$expected_sha" || return 1
    install -m 0755 "$tmp_bin" /usr/local/bin/nexttrace
    log_ok "NextTrace ${NEXTTRACE_VERSION} 已通过 SHA256 校验并安全安装。"
}

bench_route() {
    safe_clear
    printf '%b\n' "${C_PINK}=== 路由与回程测试 ===${C_RESET}"
    echo "1. 开源 MTR 回程/路由跟踪（100% 官方 APT mtr-tiny，无任何第三方 API 遥测）"
    echo "2. 使用开源 NextTrace 快速回程（仅从 GitHub Releases 下载并校验 SHA256）"
    echo "0. 返回"
    read -r -p "请选择 [0-2]: " mode
    case "$mode" in
        1)
            if ! command -v mtr >/dev/null 2>&1; then
                require_root || return 1
                confirm_action "未安装 mtr-tiny，是否从官方 APT 安装？" "Y" || return 0
                apt_install_safe mtr-tiny
            fi
            echo "选择测试模式：1) 三网常用 DNS/骨干节点批量测试  2) 自定义目标 IP/域名"
            read -r -p "请选择 [1-2，默认 1]: " sub
            if [[ "${sub:-1}" == "2" ]]; then
                local target=""
                read -r -p "请输入目标 IP 或域名: " target
                [[ -z "$target" ]] && return 0
                mtr -r -c 5 -w -z "$target"
            else
                local label ip
                local -a targets=(
                    "电信DNS|114.114.114.114"
                    "联通DNS|123.125.81.6"
                    "移动DNS|211.136.112.50"
                )
                local item
                for item in "${targets[@]}"; do
                    label="${item%%|*}"
                    ip="${item##*|}"
                    echo ""
                    log_info ">>> MTR 跟踪 -> ${label} (${ip})..."
                    mtr -r -c 5 -w -z "$ip" || true
                done
            fi
            ;;
        2)
            if ! command -v nexttrace >/dev/null 2>&1; then
                _install_nexttrace_github || return 1
            fi
            log_warn "隐私提示：运行 NextTrace 默认会向其在线 API 发送跃点 IP 以查询地理位置。"
            confirm_action "确认继续运行 nexttrace --fast-trace --tcp 吗？" "Y" || return 0
            nexttrace --fast-trace --tcp
            ;;
        0) return 0 ;;
        *) log_warn "无效选择" ;;
    esac
}

# 2.4 Performance benchmark
bench_perf() {
    bash "${VTB_ROOT}/vendor/sys_bench.sh"
}

# 2.5 IPv4 / IPv6 priority check (HTTPS + gai.conf + getent verification)
bench_ip_priority() {
    safe_clear
    printf '%b\n' "${C_PINK}=== IPv4 / IPv6 连通性与优先级检测 ===${C_RESET}"
    echo "即将通过 HTTPS 请求 Cloudflare 1.1.1.1 / [2606:4700:4700::1111] 检测双栈连通性。"
    confirm_action "确认继续吗？" "Y" || return 0

    local v4_ok=0 v6_ok=0
    if safe_curl -4 --max-time 5 "https://1.1.1.1/cdn-cgi/trace" >/dev/null 2>&1; then
        v4_ok=1
        log_ok "IPv4 HTTPS 出站连通正常"
    else
        log_warn "IPv4 HTTPS 不可达"
    fi

    if safe_curl -6 --max-time 5 "https://[2606:4700:4700::1111]/cdn-cgi/trace" >/dev/null 2>&1; then
        v6_ok=1
        log_ok "IPv6 HTTPS 出站连通正常"
    else
        log_warn "IPv6 HTTPS 不可达"
    fi

    echo ""
    local prec=""
    prec=$(awk '/^[[:space:]]*precedence[[:space:]]+::ffff:0:0\/96[[:space:]]+/{print $3; exit}' /etc/gai.conf 2>/dev/null || true)
    if [[ -n "$prec" ]] && [[ "$prec" =~ ^[0-9]+$ ]] && (( prec >= 100 )); then
        echo "/etc/gai.conf 规则: 已设置 precedence ::ffff:0:0/96 ${prec} (IPv4 优先)"
    else
        echo "/etc/gai.conf 规则: 默认 RFC 6724 行为 (双栈均可用时 IPv6 优先)"
    fi

    if command -v getent >/dev/null 2>&1; then
        echo "实际解析排序验证 (getent ahosts cloudflare.com):"
        getent ahosts cloudflare.com 2>/dev/null | awk '!seen[$1]++{print "  " $1}' | head -n 4 || true
    fi

    if (( v4_ok == 1 && v6_ok == 1 )); then
        if [[ -n "$prec" ]] && [[ "$prec" =~ ^[0-9]+$ ]] && (( prec >= 100 )); then
            log_info "结论: 双栈正常，当前系统优先使用 IPv4。"
        else
            log_info "结论: 双栈正常，当前系统优先使用 IPv6。"
        fi
    elif (( v4_ok == 1 )); then
        log_info "结论: 仅 IPv4 正常，实际使用 IPv4。"
    elif (( v6_ok == 1 )); then
        log_info "结论: 仅 IPv6 正常，实际使用 IPv6。"
    else
        log_err "结论: IPv4 和 IPv6 均未能完成 HTTPS 握手。"
    fi
}

# 2.6 Safe sequential dd disk I/O test (isolated temp dir + trap + space check)
bench_io() {
    safe_clear
    printf '%b\n' "${C_PINK}=== 硬盘顺序 I/O 测试 (安全 dd) ===${C_RESET}"
    local size_mb="256"
    echo "选择每次写入大小：1) 128MB  2) 256MB (默认)  3) 512MB"
    read -r -p "请选择 [1-3，默认 2]: " sz
    case "${sz:-2}" in
        1) size_mb=128 ;;
        2) size_mb=256 ;;
        3) size_mb=512 ;;
        *) log_warn "无效选择"; return 1 ;;
    esac

    local avail_mb
    avail_mb=$(df -m . | awk 'NR==2{print $4}')
    if (( avail_mb < size_mb + 512 )); then
        log_err "当前分区剩余空间不足 (${avail_mb} MB)，已取消测试。"
        return 1
    fi

    local tmp_dir
    tmp_dir=$(mktemp -d "${PWD}/.vtb_dd_XXXXXX")
    # shellcheck disable=SC2064
    trap "rm -rf '${tmp_dir}'" RETURN

    local i out speed sum=0 count=0
    for i in 1 2 3; do
        out=$( (LANG=C dd if=/dev/zero of="${tmp_dir}/test_${i}.bin" bs=1M count="$size_mb" conv=fdatasync && rm -f "${tmp_dir}/test_${i}.bin") 2>&1 )
        speed=$(grep 'copied' <<< "$out" | awk -F, '{print $NF}' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        echo "硬盘顺序写入 (第 ${i} 次, ${size_mb}MB): ${speed}"
        local num unit mbs
        num=$(awk '{print $1}' <<< "$speed")
        unit=$(awk '{print $2}' <<< "$speed")
        if [[ "$num" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
            if [[ "$unit" == "GB/s" ]]; then
                mbs=$(awk -v v="$num" 'BEGIN{printf "%.2f", v*1024}')
            else
                mbs="$num"
            fi
            sum=$(awk -v s="$sum" -v m="$mbs" 'BEGIN{printf "%.2f", s+m}')
            ((count++))
        fi
    done
    if (( count > 0 )); then
        local avg
        avg=$(awk -v s="$sum" -v c="$count" 'BEGIN{printf "%.2f", s/c}')
        log_ok "平均顺序写入速度: ${avg} MB/s"
    fi
}

bench_menu() {
    while true; do
        safe_clear
        printf '%b\n' "${C_PINK}========================${C_RESET}"
        echo "1. 带宽测速 (HTTPS / 开源 iperf3)"
        echo "2. IP 质量本地体检 (隐私优先，零上传)"
        echo "3. 回程与路由测试 (APT mtr / 校验版 NextTrace)"
        echo "4. 性能基准测试 (APT sysbench + fio)"
        echo "5. IPv4 / IPv6 优先级检测"
        echo "6. 硬盘顺序 I/O 测试"
        printf '%b\n' "${C_PINK}========================${C_RESET}"
        echo "0. 返回主菜单"
        printf '%b\n' "${C_PINK}========================${C_RESET}"
        read -r -p "请输入你的选择: " sub_choice
        case "$sub_choice" in
            1) bench_bandwidth; pause_return ;;
            2) bench_ip_quality; pause_return ;;
            3) bench_route; pause_return ;;
            4) bench_perf; pause_return ;;
            5) bench_ip_priority; pause_return ;;
            6) bench_io; pause_return ;;
            0) return 0 ;;
            *) log_warn "无效的输入!"; sleep 1 ;;
        esac
    done
}
