#!/usr/bin/env bash
# Benchmarking & network diagnostics module for VPSToolBox.

if [[ -n "${_VTB_BENCH_LOADED:-}" ]]; then
    return 0
fi
readonly _VTB_BENCH_LOADED=1

_bench_pad_col() {
    local width="$1" text="$2"
    local vis pad
    vis=$(_ui_vis_width "$text")
    pad=$((width - vis))
    (( pad < 1 )) && pad=1
    printf '%b%*s' "$text" "$pad" ""
}

# 2.1 IP Quality
bench_ip_quality() {
    bash "${VTB_ROOT}/vendor/ip_audit.sh"
}

# 2.2 Network Quality (BGP/RPKI/IX/Latency/3-ISP Route/Cross-border Speed)
bench_net_quality() {
    bash "${VTB_ROOT}/vendor/net_quality.sh"
}

# 2.3 Three-ISP Return Route
bench_route() {
    bash "${VTB_ROOT}/vendor/route_check.sh"
}

# 2.4 Multi-region Bandwidth Test (HTTPS single-thread & iperf3 single/multi-thread)
_run_https_speed_node() {
    local name="$1" url="$2" range_max="${3:-52428799}" max_t="${4:-8}"
    local metrics ttfb spd sz ttfb_ms mbps mbs spd_str spd_col
    metrics=$(curl --proto '=https' --tlsv1.2 -4 -s -o /dev/null --connect-timeout 4 --max-time "$max_t" \
        --range "0-${range_max}" -w '%{time_starttransfer}|%{speed_download}|%{size_download}' "$url" 2>/dev/null || true)
    IFS='|' read -r ttfb spd sz <<< "$metrics"
    if [[ "${sz:-0}" =~ ^[0-9]+$ ]] && (( sz > 0 )); then
        ttfb_ms=$(awk -v t="${ttfb:-0}" 'BEGIN{printf "%.0fms", t*1000}')
        mbps=$(awk -v s="${spd:-0}" 'BEGIN{printf "%.2f Mbps", (s*8)/1000000}')
        mbs=$(awk -v s="${spd:-0}" 'BEGIN{printf "%.2f MB/s", s/1000000}')
        spd_col=$(awk -v s="${spd:-0}" -v str="$mbps" 'BEGIN{
            m = (s*8)/1000000;
            if (m >= 100) printf "\033[1;32m%s\033[0m", str;
            else if (m >= 20) printf "\033[1;33m%s\033[0m", str;
            else printf "\033[1;31m%s\033[0m", str;
        }')
        printf "  %-22s " "$name"
        _bench_pad_col 10 "$(ui_ms_color "$ttfb_ms")"
        _bench_pad_col 16 "$spd_col"
        printf "%s\n" "$mbs"
    else
        spd_str=$(ui_badge red "连接失败")
        printf "  %-22s %-10s %s\n" "$name" "-" "$spd_str"
    fi
}

_iperf3_single_node() {
    local host="$1" port_range="$2" provider="$3" loc="$4" threads="$5" sec="$6"
    local p_low="${port_range%-*}" p_high="${port_range#*-}"
    local send_res="" recv_res="" port out

    for _ in 1 2; do
        if [[ "$p_low" == "$p_high" ]]; then
            port="$p_low"
        else
            port=$(shuf -i "${p_low}-${p_high}" -n 1 2>/dev/null || echo "$p_low")
        fi
        out=$(timeout "$((sec + 10))" iperf3 -4 -c "$host" -p "$port" -t "$sec" -P "$threads" 2>/dev/null || true)
        if grep -q 'receiver' <<< "$out" && ! grep -qi 'error' <<< "$out"; then
            send_res=$(grep 'receiver' <<< "$out" | tail -n 1 | awk '{for(i=1;i<=NF;i++){if($i~/bits\/sec$/){print $(i-1)" "$i; exit}}}')
            [[ -n "$send_res" ]] && break
        fi
        sleep 1
    done

    for _ in 1 2; do
        if [[ "$p_low" == "$p_high" ]]; then
            port="$p_low"
        else
            port=$(shuf -i "${p_low}-${p_high}" -n 1 2>/dev/null || echo "$p_low")
        fi
        out=$(timeout "$((sec + 10))" iperf3 -4 -c "$host" -p "$port" -t "$sec" -P "$threads" -R 2>/dev/null || true)
        if grep -q 'receiver' <<< "$out" && ! grep -qi 'error' <<< "$out"; then
            recv_res=$(grep 'receiver' <<< "$out" | tail -n 1 | awk '{for(i=1;i<=NF;i++){if($i~/bits\/sec$/){print $(i-1)" "$i; exit}}}')
            [[ -n "$recv_res" ]] && break
        fi
        sleep 1
    done

    printf "  %-14s %-22s %-18s %s\n" "$provider" "$loc" "${send_res:-busy/fail}" "${recv_res:-busy/fail}"
}

bench_bandwidth() {
    _VTB_BENCH_ABORTED=0
    safe_clear
    printf '%b\n' "${C_PINK}=== 跨境带宽测速 ===${C_RESET}"
    echo "1. 多区域 HTTPS 单线程测速（更贴近代理单连接真实体验）"
    echo "2. iperf3 多节点双向测速（支持单线程 -P 1 与多线程 -P 8）"
    echo "0. 返回"
    read -r -p "请选择 [0-2]: " mode
    local tmp_rep
    tmp_rep=$(mktemp) || return 1
    # shellcheck disable=SC2064
    trap "rm -f '${tmp_rep}'" RETURN

    case "$mode" in
        1)
            local -a endpoints=(
                "Cloudflare Anycast|https://speed.cloudflare.com/__down?bytes=52428800"
                "日本东京 (Vultr)|https://hnd-jp-ping.vultr.com/vultr.com.100MB.bin"
                "新加坡 (Vultr)|https://sgp-ping.vultr.com/vultr.com.100MB.bin"
                "美国洛杉矶 (Vultr)|https://lax-ca-us-ping.vultr.com/vultr.com.100MB.bin"
                "德国法兰克福(Vultr)|https://fra-de-ping.vultr.com/vultr.com.100MB.bin"
                "英国伦敦 (Vultr)|https://lon-gb-ping.vultr.com/vultr.com.100MB.bin"
            )
            echo "选择测试范围："
            echo "  1) 一键全测以上 6 个全球区域 (每节点限时 8 秒)"
            echo "  2) 单选其中一个区域"
            echo "  3) 自定义 HTTPS 测速 URL"
            read -r -p "请选择 [1-3，默认 1]: " sub
            case "${sub:-1}" in
                1)
                    safe_clear
                    {
                        ui_banner_head "跨境 HTTPS 单线程带宽测速报告"
                        ui_section "一、全球多区域 HTTPS 单线程实测"
                        printf "  %-22s %-10s %-16s %s\n" "区域节点" "TTFB" "下载速率" "吞吐(MB/s)"
                        printf "  %-22s %-10s %-16s %s\n" "--------------------" "--------" "--------------" "----------"
                        local item
                        for item in "${endpoints[@]}"; do
                            ui_progress_start "正在测试 ${item%%|*} HTTPS 吞吐..."
                            _run_https_speed_node "${item%%|*}" "${item##*|}" 52428799 8
                            ui_progress_stop
                        done
                        ui_banner_tail
                    } | tee "$tmp_rep"
                    vtb_save_report "bandwidth_https" "$(cat "$tmp_rep")"
                    ;;
                2)
                    local idx=1 item
                    for item in "${endpoints[@]}"; do
                        printf "  %d) %s\n" "$idx" "${item%%|*}"
                        idx=$((idx + 1))
                    done
                    read -r -p "请选择节点编号 [1-6]: " n_ch
                    if [[ "$n_ch" =~ ^[1-6]$ ]]; then
                        item="${endpoints[$((n_ch - 1))]}"
                        safe_clear
                        {
                            ui_banner_head "跨境 HTTPS 单线程带宽测速报告"
                            ui_section "一、指定区域 HTTPS 单线程实测"
                            printf "  %-22s %-10s %-16s %s\n" "区域节点" "TTFB" "下载速率" "吞吐(MB/s)"
                            ui_progress_start "正在测试 ${item%%|*} HTTPS 吞吐..."
                            _run_https_speed_node "${item%%|*}" "${item##*|}" 52428799 10
                            ui_progress_stop
                            ui_banner_tail
                        } | tee "$tmp_rep"
                        vtb_save_report "bandwidth_https" "$(cat "$tmp_rep")"
                    else
                        _VTB_BENCH_ABORTED=1
                        log_warn "无效编号"
                    fi
                    ;;
                3)
                    local custom_url=""
                    read -r -p "请输入完整 HTTPS 测速 URL: " custom_url
                    if [[ ! "$custom_url" =~ ^https:// ]]; then
                        _VTB_BENCH_ABORTED=1
                        log_err "仅允许 https:// 开头的测速地址。"
                        return 1
                    fi
                    safe_clear
                    {
                        ui_banner_head "跨境 HTTPS 单线程带宽测速报告"
                        ui_section "一、自定义 HTTPS 单线程实测"
                        printf "  %-22s %-10s %-16s %s\n" "自定义节点" "TTFB" "下载速率" "吞吐(MB/s)"
                        ui_progress_start "正在测试自定义节点 HTTPS 吞吐..."
                        _run_https_speed_node "Custom HTTPS" "$custom_url" 52428799 10
                        ui_progress_stop
                        ui_banner_tail
                    } | tee "$tmp_rep"
                    vtb_save_report "bandwidth_https" "$(cat "$tmp_rep")"
                    ;;
                *) _VTB_BENCH_ABORTED=1; log_warn "无效选择" ;;
            esac
            ;;
        2)
            if ! command -v iperf3 >/dev/null 2>&1; then
                require_root || { _VTB_BENCH_ABORTED=1; return 1; }
                confirm_action "未安装 iperf3，是否从官方 APT 安装？" "Y" || { _VTB_BENCH_ABORTED=1; return 0; }
                apt_install_safe iperf3
            fi
            log_warn "流量提示：iperf3 测速会消耗较多公网流量，请确认 VPS 套餐余量充足。"
            echo "选择测试节点组："
            echo "  1) 亚太 + 美西重点节点 (新加坡 / 洛杉矶 / 纽约)"
            echo "  2) 全球 6 节点 (新加坡 / 洛杉矶 / 纽约 / 伦敦 / 阿姆斯特丹 / 圣保罗)"
            echo "  3) 自定义服务器 (host:port)"
            read -r -p "请选择 [1-3，默认 1]: " grp
            local threads="4" sec="5" th_ch
            read -r -p "并发模式：1) 单线程 (-P 1)  2) 多线程 (-P 8)  [默认 1]: " th_ch
            [[ "${th_ch:-1}" == "2" ]] && threads="8" || threads="1"
            read -r -p "单向测速时长（秒）[默认 5]: " sec
            sec="${sec:-5}"
            [[ "$sec" =~ ^[0-9]+$ ]] || sec=5

            local -a iperf_nodes=()
            case "${grp:-1}" in
                1)
                    iperf_nodes=(
                        "speedtest.sin1.sg.leaseweb.net|5201-5210|Leaseweb|Singapore, SG"
                        "la.speedtest.clouvider.net|5200-5209|Clouvider|Los Angeles, US"
                        "speedtest.nyc1.us.leaseweb.net|5201-5210|Leaseweb|New York, US"
                    )
                    ;;
                2)
                    iperf_nodes=(
                        "speedtest.sin1.sg.leaseweb.net|5201-5210|Leaseweb|Singapore, SG"
                        "la.speedtest.clouvider.net|5200-5209|Clouvider|Los Angeles, US"
                        "speedtest.nyc1.us.leaseweb.net|5201-5210|Leaseweb|New York, US"
                        "lon.speedtest.clouvider.net|5200-5209|Clouvider|London, UK"
                        "iperf-ams-nl.eranium.net|5201-5210|Eranium|Amsterdam, NL"
                        "speedtest.sao1.edgoo.net|9204-9240|Edgoo|Sao Paulo, BR"
                    )
                    ;;
                3)
                    local chost="" cport=""
                    read -r -p "请输入服务器地址 (host): " chost
                    read -r -p "请输入端口 [默认 5201]: " cport
                    cport="${cport:-5201}"
                    [[ -n "$chost" ]] || { _VTB_BENCH_ABORTED=1; return 0; }
                    iperf_nodes=("${chost}|${cport}-${cport}|Custom|${chost}")
                    ;;
                *) _VTB_BENCH_ABORTED=1; log_warn "无效选择"; return 1 ;;
            esac

            safe_clear
            {
                ui_banner_head "iperf3 双向带宽测速报告 (-P ${threads}, ${sec}s)"
                ui_section "一、iperf3 节点双向吞吐实测"
                printf "  %-14s %-22s %-18s %s\n" "提供商" "位置" "上行 (Send)" "下行 (Recv)"
                printf "  %-14s %-22s %-18s %s\n" "------------" "--------------------" "----------------" "----------------"
                local row h pr pvd lc
                for row in "${iperf_nodes[@]}"; do
                    IFS='|' read -r h pr pvd lc <<< "$row"
                    ui_progress_start "正在测试 ${pvd} (${lc}) iperf3..."
                    _iperf3_single_node "$h" "$pr" "$pvd" "$lc" "$threads" "$sec"
                    ui_progress_stop
                done
                ui_banner_tail
            } | tee "$tmp_rep"
            vtb_save_report "bandwidth_iperf3" "$(cat "$tmp_rep")"
            ;;
        0) _VTB_BENCH_ABORTED=1; return 0 ;;
        *) _VTB_BENCH_ABORTED=1; log_warn "无效输入" ;;
    esac
}

# 2.5 Performance & Crypto Benchmark
bench_perf() {
    bash "${VTB_ROOT}/vendor/sys_bench.sh"
}

# 2.6 IPv4 / IPv6 Dual-Stack Priority
bench_ip_priority() {
    safe_clear
    local out_buf
    out_buf=$({
        ui_banner_head "IPv4 / IPv6 双栈优先级检测报告"
        ui_section "一、双栈出站连通性"
        local v4_ok=0 v6_ok=0
        if safe_curl -4 --max-time 5 "https://1.1.1.1/cdn-cgi/trace" >/dev/null 2>&1; then
            v4_ok=1
            printf "  %-16s %s\n" "IPv4 HTTPS:" "$(ui_badge green "连通正常")"
        else
            printf "  %-16s %s\n" "IPv4 HTTPS:" "$(ui_badge red "不可达")"
        fi

        if safe_curl -6 --max-time 5 "https://[2606:4700:4700::1111]/cdn-cgi/trace" >/dev/null 2>&1; then
            v6_ok=1
            printf "  %-16s %s\n" "IPv6 HTTPS:" "$(ui_badge green "连通正常")"
        else
            printf "  %-16s %s\n" "IPv6 HTTPS:" "$(ui_badge red "不可达")"
        fi

        ui_section "二、系统地址选择策略 (gai.conf)"
        local prec=""
        prec=$(awk '/^[[:space:]]*precedence[[:space:]]+::ffff:0:0\/96[[:space:]]+/{print $3; exit}' /etc/gai.conf 2>/dev/null || true)
        if [[ -n "$prec" ]] && [[ "$prec" =~ ^[0-9]+$ ]] && (( prec >= 100 )); then
            printf "  %-16s %s\n" "/etc/gai.conf:" "已设置 precedence ::ffff:0:0/96 ${prec} (IPv4 优先)"
        else
            printf "  %-16s %s\n" "/etc/gai.conf:" "默认 RFC 6724 行为 (双栈均可用时 IPv6 优先)"
        fi

        if command -v getent >/dev/null 2>&1; then
            echo "  实际解析排序 (getent ahosts cloudflare.com):"
            getent ahosts cloudflare.com 2>/dev/null | awk '!seen[$1]++{print "    " $1}' | head -n 4 || true
        fi

        local verdict
        if (( v4_ok == 1 && v6_ok == 1 )); then
            if [[ -n "$prec" ]] && [[ "$prec" =~ ^[0-9]+$ ]] && (( prec >= 100 )); then
                verdict="$(ui_badge blue "双栈正常 · 当前优先 IPv4")"
            else
                verdict="$(ui_badge purple "双栈正常 · 当前优先 IPv6")"
            fi
        elif (( v4_ok == 1 )); then
            verdict="$(ui_badge green "仅 IPv4 正常 · 使用 IPv4")"
        elif (( v6_ok == 1 )); then
            verdict="$(ui_badge green "仅 IPv6 正常 · 使用 IPv6")"
        else
            verdict="$(ui_badge red "双栈均未完成 HTTPS 握手")"
        fi
        printf "  %-16s %s\n" "综合结论:" "$verdict"
        ui_banner_tail
    })
    printf '%s\n' "$out_buf"
    vtb_save_report "ip_priority" "$out_buf"
}

# 2.7 Sequential Disk I/O (dd)
bench_io() {
    _VTB_BENCH_ABORTED=0
    safe_clear
    printf '%b\n' "${C_PINK}=== 硬盘顺序 I/O 测试 (dd) ===${C_RESET}"
    local size_mb="256"
    echo "选择每次写入大小：1) 128MB  2) 256MB (默认)  3) 512MB"
    read -r -p "请选择 [1-3，默认 2]: " sz
    case "${sz:-2}" in
        1) size_mb=128 ;;
        2) size_mb=256 ;;
        3) size_mb=512 ;;
        *) _VTB_BENCH_ABORTED=1; log_warn "无效选择"; return 1 ;;
    esac

    local avail_mb
    avail_mb=$(df -m . | awk 'NR==2{print $4}')
    if (( avail_mb < size_mb + 512 )); then
        _VTB_BENCH_ABORTED=1
        log_err "当前分区剩余空间不足 (${avail_mb} MB)，已取消测试。"
        return 1
    fi

    local tmp_dir tmp_rep
    tmp_dir=$(mktemp -d "${PWD}/.vtb_dd_XXXXXX") || return 1
    tmp_rep=$(mktemp) || { rm -rf "$tmp_dir"; return 1; }
    # shellcheck disable=SC2064
    trap "rm -rf '${tmp_dir}' '${tmp_rep}'" RETURN

    safe_clear
    {
        ui_banner_head "硬盘顺序 I/O 测试报告 (dd)"
        ui_section "一、顺序写入性能测试 (块大小 1M, ${size_mb}MB x 3)"
        local i out speed sum=0 count=0
        for i in 1 2 3; do
            ui_progress_start "正在执行第 ${i}/3 次顺序写入测试..."
            out=$( (LANG=C dd if=/dev/zero of="${tmp_dir}/test_${i}.bin" bs=1M count="$size_mb" conv=fdatasync && rm -f "${tmp_dir}/test_${i}.bin") 2>&1 )
            ui_progress_stop
            speed=$(grep 'copied' <<< "$out" | awk -F, '{print $NF}' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
            printf "  %-28s %s\n" "第 ${i} 次 (${size_mb}MB):" "${speed:-未知}"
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
                count=$((count + 1))
            fi
        done
        if (( count > 0 )); then
            local avg avg_badge
            avg=$(awk -v s="$sum" -v c="$count" 'BEGIN{printf "%.2f", s/c}')
            if awk -v a="$avg" 'BEGIN{exit !(a >= 500)}'; then
                avg_badge=$(ui_badge green "${avg} MB/s")
            elif awk -v a="$avg" 'BEGIN{exit !(a >= 150)}'; then
                avg_badge=$(ui_badge yellow "${avg} MB/s")
            else
                avg_badge=$(ui_badge red "${avg} MB/s")
            fi
            printf "  %-28s %s\n" "平均顺序写入速度:" "$avg_badge"
        fi
        ui_banner_tail
    } | tee "$tmp_rep"
    vtb_save_report "disk_io" "$(cat "$tmp_rep")"
}

# 2.8 Standalone TCP Latency & Jitter Probe
_tcp_ping_sample() {
    local name="$1" host="$2" port="$3"
    local -a samples=()
    local ok=0 t0 t1 ms mode_tag=""
    for _ in 1 2 3 4 5; do
        t0=$(date +%s%N)
        if timeout 3 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$host" "$port" 2>/dev/null; then
            t1=$(date +%s%N)
            ms=$(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.1f", (b-a)/1000000}')
            samples+=("$ms")
            ok=$((ok + 1))
        fi
    done
    if (( ok == 0 )) && command -v ping >/dev/null 2>&1; then
        local p_out p_line t_val
        p_out=$(ping -4 -c 5 -i 0.2 -W 2 "$host" 2>/dev/null || true)
        while IFS= read -r p_line; do
            t_val=$(sed -nE 's/.*time=([0-9]+(\.[0-9]+)?).*/\1/p' <<< "$p_line")
            if [[ -n "$t_val" ]]; then
                samples+=("$t_val")
                ok=$((ok + 1))
            fi
        done <<< "$p_out"
        (( ok > 0 )) && mode_tag=" (ICMP)"
    fi
    if (( ok == 0 )); then
        printf "  %-22s %-9s %-9s %-9s %-9s %s\n" "$name" "-" "-" "-" "-" "$(ui_badge red "0/5")"
        return 0
    fi
    local stats min_v avg_v max_v jit_v
    stats=$(printf '%s\n' "${samples[@]}" | awk '
        NR==1 { min=$1; max=$1; sum=$1; prev=$1; jsum=0; next }
        {
            if ($1 < min) min=$1;
            if ($1 > max) max=$1;
            sum += $1;
            diff = $1 - prev;
            if (diff < 0) diff = -diff;
            jsum += diff;
            prev = $1;
        }
        END {
            avg = sum / NR;
            jit = (NR > 1) ? (jsum / (NR - 1)) : 0;
            printf "%.1f|%.1f|%.1f|%.1f", min, avg, max, jit;
        }')
    IFS='|' read -r min_v avg_v max_v jit_v <<< "$stats"
    printf "  %-22s " "$name"
    _bench_pad_col 10 "$(ui_ms_color "${min_v}ms")"
    _bench_pad_col 10 "$(ui_ms_color "${avg_v}ms")"
    _bench_pad_col 10 "$(ui_ms_color "${max_v}ms")"
    _bench_pad_col 10 "$(ui_ms_color "${jit_v}ms")"
    printf "%s\n" "${ok}/5${mode_tag}"
}

bench_latency() {
    safe_clear
    local tmp_rep
    tmp_rep=$(mktemp) || return 1
    # shellcheck disable=SC2064
    trap "rm -f '${tmp_rep}'" RETURN

    {
        ui_banner_head "全球与三网节点 TCP 延迟与抖动测试报告"
        ui_section "一、节点 TCP 握手延迟与抖动 (5 次采样)"
        printf "  %-22s %-9s %-9s %-9s %-9s %s\n" "节点" "最小" "平均" "最大" "抖动" "成功"
        printf "  %-22s %-9s %-9s %-9s %-9s %s\n" "--------------------" "-------" "-------" "-------" "-------" "----"
        local node_row
        local -a ping_nodes=(
            "Cloudflare (1.1.1.1)|1.1.1.1|443"
            "日本东京 (Vultr)|hnd-jp-ping.vultr.com|443"
            "新加坡 (Vultr)|sgp-ping.vultr.com|443"
            "美国洛杉矶 (Vultr)|lax-ca-us-ping.vultr.com|443"
            "德国法兰克福(Vultr)|fra-de-ping.vultr.com|443"
            "北京电信 (DNS)|219.141.140.10|53"
            "上海联通 (DNS)|210.22.97.1|53"
            "广州移动 (DNS)|120.196.165.24|53"
        )
        local n_lbl n_host n_port
        for node_row in "${ping_nodes[@]}"; do
            IFS='|' read -r n_lbl n_host n_port <<< "$node_row"
            ui_progress_start "正在探测 ${n_lbl} TCP 延迟..."
            _tcp_ping_sample "$n_lbl" "$n_host" "$n_port"
            ui_progress_stop
        done
        ui_banner_tail
    } | tee "$tmp_rep"
    vtb_save_report "tcp_latency" "$(cat "$tmp_rep")"
}

# 2.9 All-in-one Proxy VPS Suite
bench_proxy_suite() {
    _VTB_BENCH_ABORTED=0
    safe_clear
    printf '%b\n' "${C_PINK}=== 一键代理综合体检 ===${C_RESET}"
    echo "将依次执行："
    echo "  1. AES-256-GCM / ChaCha20-Poly1305 代理加密吞吐测试"
    echo "  2. IP 质量综合体检（原生/广播、风控评分、AI/流媒体解锁、DNSBL）"
    echo "  3. 网络质量综合体检（BGP/RPKI/IX、延迟抖动、北上广三网回程、跨境单线程测速）"
    confirm_action "确认开始一键代理综合体检吗？" "Y" || { _VTB_BENCH_ABORTED=1; return 0; }

    local tmp_rep
    tmp_rep=$(mktemp) || return 1
    # shellcheck disable=SC2064
    trap "rm -f '${tmp_rep}'" RETURN

    {
        ui_banner_head "一键代理综合体检完整报告"
        ui_section "第一部分：代理核心加密吞吐 (AES-256-GCM / ChaCha20-Poly1305)"
        bash "${VTB_ROOT}/vendor/sys_bench.sh" --crypto-only --auto --no-save || true
        echo ""
        ui_section "第二部分：IP 质量综合体检"
        bash "${VTB_ROOT}/vendor/ip_audit.sh" --auto --no-save || true
        echo ""
        ui_section "第三部分：网络质量综合体检"
        bash "${VTB_ROOT}/vendor/net_quality.sh" --auto --no-save || true
        ui_banner_tail
    } | tee "$tmp_rep"
    vtb_save_report "proxy_suite" "$(cat "$tmp_rep")"
}

# Safe wait prompt preventing accidental return on stray keypress or empty Enter
bench_wait_return() {
    if [[ -t 0 ]]; then
        while IFS= read -r -t 0.05 -n 1 _ 2>/dev/null; do :; done
    fi
    echo ""
    printf '%b\n' "${C_YELLOW}[防误触保护] 测试结果已自动存档。${C_RESET}"
    local ans
    while true; do
        printf '%b' "${C_CYAN}输入 q (或 0) 返回菜单 | v 查看最新保存的报告: ${C_RESET}"
        if ! IFS= read -r ans; then
            return 0
        fi
        ans=$(echo "$ans" | tr -d '[:space:]')
        case "$ans" in
            q|Q|0) return 0 ;;
            v|V)
                local rdir latest=""
                rdir=$(vtb_reports_dir 2>/dev/null || true)
                if [[ -n "$rdir" && -d "$rdir" ]]; then
                    latest=$(find "$rdir" -maxdepth 1 -type f -name '*.ans' -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -n 1 | cut -d' ' -f2-)
                fi
                if [[ -n "$latest" && -f "$latest" ]]; then
                    if [[ -t 0 && -t 1 ]] && command -v less >/dev/null 2>&1; then
                        less -R "$latest"
                    else
                        echo ""
                        cat "$latest"
                        echo ""
                    fi
                else
                    log_warn "当前尚未找到已保存的历史报告。"
                fi
                ;;
            "")
                echo "提示: 为防止误触丢失测试结果，请明确输入 q (或 0) 再回车返回。"
                ;;
            *)
                echo "无效输入 (${ans})，请输入 q (或 0) 返回菜单，或输入 v 查看报告。"
                ;;
        esac
    done
}

# 2.10 View Saved Benchmark Reports
bench_view_reports() {
    local rdir
    rdir=$(vtb_reports_dir 2>/dev/null || true)
    while true; do
        safe_clear
        printf '%b\n' "${C_PINK}=== 历史测试报告存档 ===${C_RESET}"
        echo "存储目录: ${rdir}"
        printf '%b\n' "${C_PINK}----------------------------------------${C_RESET}"

        local -a files=()
        if [[ -n "$rdir" && -d "$rdir" ]]; then
            local line
            while IFS= read -r line; do
                [[ -n "$line" ]] && files+=("$line")
            done < <(find "$rdir" -maxdepth 1 -type f -name '*.ans' -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -n 20 | cut -d' ' -f2-)
        fi

        if (( ${#files[@]} == 0 )); then
            echo "暂无已保存的历史测试报告。"
            echo ""
            read -r -p "按回车返回上级菜单: " _
            return 0
        fi

        local i=1 f base sz
        for f in "${files[@]}"; do
            base=$(basename "$f")
            sz=$(du -h "$f" 2>/dev/null | awk '{print $1}')
            printf "  %2d) %-36s (%s)\n" "$i" "$base" "${sz:-0}"
            i=$((i + 1))
        done
        echo ""
        echo "提示: 每份报告均同时保存了彩色版 (.ans) 与纯文本版 (.txt)。"
        printf '%b\n' "${C_PINK}----------------------------------------${C_RESET}"
        local ch
        if ! read -r -p "输入序号 [1-${#files[@]}] 查看 | c 清空历史 | 0 返回: " ch; then
            return 0
        fi
        case "$ch" in
            0|q|Q) return 0 ;;
            c|C)
                if confirm_action "确认清空 ${rdir} 下所有历史报告吗？" "N"; then
                    rm -f "${rdir}"/*.ans "${rdir}"/*.txt 2>/dev/null || true
                    log_ok "已清空历史测试报告。"
                    sleep 1
                fi
                ;;
            *)
                if [[ "$ch" =~ ^[0-9]+$ ]] && (( ch >= 1 && ch <= ${#files[@]} )); then
                    local sel="${files[$((ch - 1))]}"
                    if [[ -t 0 && -t 1 ]] && command -v less >/dev/null 2>&1; then
                        less -R "$sel"
                    else
                        echo ""
                        cat "$sel"
                        echo ""
                        [[ -t 0 ]] && bench_wait_return
                    fi
                else
                    log_warn "无效选择"
                    sleep 1
                fi
                ;;
        esac
    done
}

_bench_pause_if_ran() {
    if (( ${_VTB_BENCH_ABORTED:-0} == 1 )); then
        _VTB_BENCH_ABORTED=0
        return 0
    fi
    bench_wait_return
}

bench_menu() {
    while true; do
        _VTB_BENCH_ABORTED=0
        safe_clear
        printf '%b\n' "${C_PINK}========================${C_RESET}"
        echo "1. IP 质量综合体检 (原生/广播、风控、AI/流媒体解锁、DNSBL)"
        echo "2. 网络质量综合体检 (BGP/RPKI/IX、延迟抖动、三网回程、跨境测速)"
        echo "3. 三网回程线路测试 (北上广 9 节点识别 / NextTrace / MTR)"
        echo "4. 跨境带宽测速 (多区域 HTTPS 单线程 / iperf3 单多线程)"
        echo "5. 性能与加密基准测试 (CPU/内存 / 4K~1M fio / AES & ChaCha20)"
        echo "6. IPv4 / IPv6 双栈优先级检测"
        echo "7. 硬盘顺序 I/O 测试 (dd)"
        echo "8. 节点 TCP 延迟与抖动测试"
        printf '%b\n' "${C_PINK}------------------------${C_RESET}"
        echo "9. 一键代理综合体检 (加密吞吐 + IP质量 + 网络与三网回程)"
        echo "10. 查看历史测试报告 (本地 .txt / .ans 存档)"
        printf '%b\n' "${C_PINK}========================${C_RESET}"
        echo "0. 返回主菜单"
        printf '%b\n' "${C_PINK}========================${C_RESET}"
        read -r -p "请输入你的选择: " sub_choice
        case "$sub_choice" in
            1) bench_ip_quality; bench_wait_return ;;
            2) bench_net_quality; bench_wait_return ;;
            3) bench_route; bench_wait_return ;;
            4) bench_bandwidth; _bench_pause_if_ran ;;
            5) bench_perf; bench_wait_return ;;
            6) bench_ip_priority; bench_wait_return ;;
            7) bench_io; bench_wait_return ;;
            8) bench_latency; bench_wait_return ;;
            9) bench_proxy_suite; _bench_pause_if_ran ;;
            10) bench_view_reports ;;
            0) return 0 ;;
            *) log_warn "无效的输入!"; sleep 1 ;;
        esac
    done
}
