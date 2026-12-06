#!/usr/bin/env bash
# Benchmarking & network diagnostics module for VPSToolBox.

if [[ -n "${_VTB_BENCH_LOADED:-}" ]]; then
    return 0
fi
readonly _VTB_BENCH_LOADED=1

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
    local metrics ttfb spd sz ttfb_ms mbps mbs
    metrics=$(curl --proto '=https' --tlsv1.2 -4 -s -o /dev/null --connect-timeout 4 --max-time "$max_t" \
        --range "0-${range_max}" -w '%{time_starttransfer}|%{speed_download}|%{size_download}' "$url" 2>/dev/null || true)
    IFS='|' read -r ttfb spd sz <<< "$metrics"
    if [[ "${sz:-0}" =~ ^[0-9]+$ ]] && (( sz > 0 )); then
        ttfb_ms=$(awk -v t="${ttfb:-0}" 'BEGIN{printf "%.0fms", t*1000}')
        mbps=$(awk -v s="${spd:-0}" 'BEGIN{printf "%.2f Mbps", (s*8)/1000000}')
        mbs=$(awk -v s="${spd:-0}" 'BEGIN{printf "%.2f MB/s", s/1000000}')
        printf "  %-22s %-10s %-14s %s\n" "$name" "$ttfb_ms" "$mbps" "$mbs"
    else
        printf "  %-22s %-10s %-14s %s\n" "$name" "-" "连接失败" "-"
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
    safe_clear
    printf '%b\n' "${C_PINK}=== 跨境带宽测速 ===${C_RESET}"
    echo "1. 多区域 HTTPS 单线程测速（更贴近代理单连接真实体验）"
    echo "2. iperf3 多节点双向测速（支持单线程 -P 1 与多线程 -P 8）"
    echo "0. 返回"
    read -r -p "请选择 [0-2]: " mode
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
                    echo ""
                    printf "  %-22s %-10s %-14s %s\n" "区域节点" "TTFB" "速率(Mbps)" "速率(MB/s)"
                    printf "  %-22s %-10s %-14s %s\n" "--------------------" "--------" "------------" "----------"
                    local item
                    for item in "${endpoints[@]}"; do
                        _run_https_speed_node "${item%%|*}" "${item##*|}" 52428799 8
                    done
                    ;;
                2)
                    local idx=1 item
                    for item in "${endpoints[@]}"; do
                        printf "  %d) %s\n" "$idx" "${item%%|*}"
                        ((idx++))
                    done
                    read -r -p "请选择节点编号 [1-6]: " n_ch
                    if [[ "$n_ch" =~ ^[1-6]$ ]]; then
                        item="${endpoints[$((n_ch - 1))]}"
                        echo ""
                        printf "  %-22s %-10s %-14s %s\n" "区域节点" "TTFB" "速率(Mbps)" "速率(MB/s)"
                        _run_https_speed_node "${item%%|*}" "${item##*|}" 52428799 10
                    else
                        log_warn "无效编号"
                    fi
                    ;;
                3)
                    local custom_url=""
                    read -r -p "请输入完整 HTTPS 测速 URL: " custom_url
                    if [[ ! "$custom_url" =~ ^https:// ]]; then
                        log_err "仅允许 https:// 开头的测速地址。"
                        return 1
                    fi
                    printf "  %-22s %-10s %-14s %s\n" "自定义节点" "TTFB" "速率(Mbps)" "速率(MB/s)"
                    _run_https_speed_node "Custom HTTPS" "$custom_url" 52428799 10
                    ;;
                *) log_warn "无效选择" ;;
            esac
            ;;
        2)
            if ! command -v iperf3 >/dev/null 2>&1; then
                require_root || return 1
                confirm_action "未安装 iperf3，是否从官方 APT 安装？" "Y" || return 0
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
                    [[ -n "$chost" ]] || return 0
                    iperf_nodes=("${chost}|${cport}-${cport}|Custom|${chost}")
                    ;;
                *) log_warn "无效选择"; return 1 ;;
            esac

            echo ""
            log_info "正在执行 iperf3 双向测速 (并发线程=${threads}, 时长=${sec}s)..."
            printf "  %-14s %-22s %-18s %s\n" "提供商" "位置" "上行 (Send)" "下行 (Recv)"
            printf "  %-14s %-22s %-18s %s\n" "------------" "--------------------" "----------------" "----------------"
            local row h pr pvd lc
            for row in "${iperf_nodes[@]}"; do
                IFS='|' read -r h pr pvd lc <<< "$row"
                _iperf3_single_node "$h" "$pr" "$pvd" "$lc" "$threads" "$sec"
            done
            ;;
        0) return 0 ;;
        *) log_warn "无效输入" ;;
    esac
}

# 2.5 Performance & Crypto Benchmark
bench_perf() {
    bash "${VTB_ROOT}/vendor/sys_bench.sh"
}

# 2.6 IPv4 / IPv6 Dual-Stack Priority
bench_ip_priority() {
    safe_clear
    printf '%b\n' "${C_PINK}=== IPv4 / IPv6 连通性与优先级检测 ===${C_RESET}"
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

# 2.7 Sequential Disk I/O (dd)
bench_io() {
    safe_clear
    printf '%b\n' "${C_PINK}=== 硬盘顺序 I/O 测试 (dd) ===${C_RESET}"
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

# 2.8 Standalone TCP Latency & Jitter Probe
_tcp_ping_sample() {
    local name="$1" host="$2" port="$3"
    local -a samples=()
    local ok=0 t0 t1 ms
    for _ in 1 2 3 4 5; do
        t0=$(date +%s%N)
        if timeout 3 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$host" "$port" 2>/dev/null; then
            t1=$(date +%s%N)
            ms=$(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.1f", (b-a)/1000000}')
            samples+=("$ms")
            ((ok++))
        fi
    done
    if (( ok == 0 )); then
        printf "  %-22s %-9s %-9s %-9s %-9s %s\n" "$name" "-" "-" "-" "-" "0/5"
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
    printf "  %-22s %-9s %-9s %-9s %-9s %d/5\n" "$name" "${min_v}ms" "${avg_v}ms" "${max_v}ms" "${jit_v}ms" "$ok"
}

bench_latency() {
    safe_clear
    printf '%b\n' "${C_PINK}=== 全球与三网节点 TCP 延迟与抖动测试 ===${C_RESET}"
    printf "  %-22s %-9s %-9s %-9s %-9s %s\n" "节点" "最小" "平均" "最大" "抖动" "成功"
    printf "  %-22s %-9s %-9s %-9s %-9s %s\n" "--------------------" "-------" "-------" "-------" "-------" "----"
    _tcp_ping_sample "Cloudflare (1.1.1.1)" "1.1.1.1" 443
    _tcp_ping_sample "日本东京 (Vultr)"   "hnd-jp-ping.vultr.com" 443
    _tcp_ping_sample "新加坡 (Vultr)"     "sgp-ping.vultr.com" 443
    _tcp_ping_sample "美国洛杉矶 (Vultr)" "lax-ca-us-ping.vultr.com" 443
    _tcp_ping_sample "德国法兰克福(Vultr)" "fra-de-ping.vultr.com" 443
    _tcp_ping_sample "北京电信 (DNS)"     "219.141.140.10" 53
    _tcp_ping_sample "上海联通 (DNS)"     "210.22.97.1" 53
    _tcp_ping_sample "广州移动 (DNS)"     "120.196.165.24" 53
}

# 2.9 All-in-one Proxy VPS Suite
bench_proxy_suite() {
    safe_clear
    printf '%b\n' "${C_PINK}=== 一键代理综合体检 ===${C_RESET}"
    echo "将依次执行："
    echo "  1. AES-256-GCM / ChaCha20-Poly1305 代理加密吞吐测试"
    echo "  2. IP 质量综合体检（原生/广播、风控评分、AI/流媒体解锁、DNSBL）"
    echo "  3. 网络质量综合体检（BGP/RPKI/IX、延迟抖动、北上广三网回程、跨境单线程测速）"
    confirm_action "确认开始一键代理综合体检吗？" "Y" || return 0

    bash "${VTB_ROOT}/vendor/sys_bench.sh" --crypto-only || true
    bash "${VTB_ROOT}/vendor/ip_audit.sh" --auto || true
    bash "${VTB_ROOT}/vendor/net_quality.sh" --auto || true
}

bench_menu() {
    while true; do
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
        printf '%b\n' "${C_PINK}========================${C_RESET}"
        echo "0. 返回主菜单"
        printf '%b\n' "${C_PINK}========================${C_RESET}"
        read -r -p "请输入你的选择: " sub_choice
        case "$sub_choice" in
            1) bench_ip_quality; pause_return ;;
            2) bench_net_quality; pause_return ;;
            3) bench_route; pause_return ;;
            4) bench_bandwidth; pause_return ;;
            5) bench_perf; pause_return ;;
            6) bench_ip_priority; pause_return ;;
            7) bench_io; pause_return ;;
            8) bench_latency; pause_return ;;
            9) bench_proxy_suite; pause_return ;;
            0) return 0 ;;
            *) log_warn "无效的输入!"; sleep 1 ;;
        esac
    done
}
