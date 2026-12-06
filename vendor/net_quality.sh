#!/usr/bin/env bash
# Self-contained, clean-room Network Quality Audit for VPSToolBox.
# Covers BGP/RPKI/IX/Tier-1 upstreams, local TCP stack/NAT, global TCP latency/jitter,
# China 3-ISP return routes, and multi-region single-thread HTTPS speeds.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
VTB_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=../lib/common.sh
source "${VTB_ROOT}/lib/common.sh"

AUTO_MODE=0
SKIP_SPEED=0
OUTPUT_FILE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --auto)       AUTO_MODE=1; shift ;;
        --skip-speed) SKIP_SPEED=1; shift ;;
        -o|--output)  OUTPUT_FILE="${2:-}"; shift 2 ;;
        *)
            log_err "未知参数: $1"
            exit 1
            ;;
    esac
done

_is_ipv4() {
    [[ "${1:-}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]
}

_is_ipv6() {
    [[ "${1:-}" == *:* && "${1:-}" =~ ^[0-9a-fA-F:]+$ ]]
}

_resolve_public_ip() {
    local family="$1" url candidate=""
    shift
    for url in "$@"; do
        candidate=$(safe_curl "-${family}" --max-time 6 "$url" 2>/dev/null | tr -d '[:space:]' || true)
        if [[ "$family" == "4" ]] && _is_ipv4 "$candidate"; then
            printf '%s\n' "$candidate"
            return 0
        elif [[ "$family" == "6" ]] && _is_ipv6 "$candidate"; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

_ensure_net_deps() {
    local missing=()
    command -v curl >/dev/null 2>&1 || missing+=("curl")
    [[ -s /etc/ssl/certs/ca-certificates.crt ]] || missing+=("ca-certificates")
    command -v jq >/dev/null 2>&1 || missing+=("jq")
    command -v mtr >/dev/null 2>&1 || missing+=("mtr-tiny")
    if (( ${#missing[@]} > 0 )); then
        if [[ "${EUID}" -eq 0 ]]; then
            if (( AUTO_MODE == 1 )); then
                apt_install_safe "${missing[@]}" >/dev/null 2>&1 || true
            elif confirm_action "需要安装官方源工具 (${missing[*]}) 以运行网络审计，是否安装？" "Y"; then
                apt_install_safe "${missing[@]}" || true
            fi
        fi
    fi
}

_tier1_name() {
    case "$1" in
        174)   echo "AS174(Cogent)" ;;
        701)   echo "AS701(Verizon)" ;;
        1299)  echo "AS1299(Arelion)" ;;
        2914)  echo "AS2914(NTT)" ;;
        3257)  echo "AS3257(GTT)" ;;
        3356)  echo "AS3356(Lumen)" ;;
        3491)  echo "AS3491(PCCW)" ;;
        5511)  echo "AS5511(Orange)" ;;
        6453)  echo "AS6453(Tata)" ;;
        6762)  echo "AS6762(Sparkle)" ;;
        6939)  echo "AS6939(HE)" ;;
        7018)  echo "AS7018(AT&T)" ;;
        12956) echo "AS12956(Telxius)" ;;
        *)     return 1 ;;
    esac
}

_cn_upstream_name() {
    case "$1" in
        4809)  echo "AS4809(CN2)" ;;
        23764) echo "AS23764(CTGNet)" ;;
        4134)  echo "AS4134(163)" ;;
        9929)  echo "AS9929(CUII)" ;;
        10099) echo "AS10099(CUG)" ;;
        4837)  echo "AS4837(CU169)" ;;
        58807) echo "AS58807(CMIN2)" ;;
        58453) echo "AS58453(CMI)" ;;
        *)     return 1 ;;
    esac
}

_section_bgp() {
    local query_ip="$1" query_ver="$2"
    printf '%b\n' "${C_CYAN}[1. BGP 与上游互联信息]${C_RESET}"
    local net_j="" prefix="-" asn="-" rpki_j="" rpki_st="-" pdb_net="" pdb_ix="" neigh_j=""
    net_j=$(safe_curl "-${query_ver}" --max-time 8 "https://stat.ripe.net/data/network-info/data.json?resource=${query_ip}" 2>/dev/null || true)
    if [[ -n "$net_j" ]] && command -v jq >/dev/null 2>&1; then
        prefix=$(jq -r '.data.prefix // "-"' <<< "$net_j" 2>/dev/null || echo "-")
        asn=$(jq -r '.data.asns[0] // "-"' <<< "$net_j" 2>/dev/null || echo "-")
    fi

    if [[ "$asn" != "-" && "$prefix" != "-" ]]; then
        rpki_j=$(safe_curl "-${query_ver}" --max-time 8 "https://stat.ripe.net/data/rpki-validation/data.json?resource=${asn}&prefix=${prefix}" 2>/dev/null || true)
        rpki_st=$(jq -r '.data.status // "-"' <<< "$rpki_j" 2>/dev/null || echo "-")
        pdb_net=$(safe_curl "-${query_ver}" --max-time 8 "https://www.peeringdb.com/api/net?asn=${asn}" 2>/dev/null || true)
        pdb_ix=$(safe_curl "-${query_ver}" --max-time 8 "https://www.peeringdb.com/api/netixlan?asn=${asn}" 2>/dev/null || true)
        neigh_j=$(safe_curl "-${query_ver}" --max-time 8 "https://stat.ripe.net/data/asn-neighbours/data.json?resource=AS${asn}" 2>/dev/null || true)
    fi

    local net_name="-" info_type="-" policy="-" ix_cnt="0" top_ix="-"
    local up_cnt="-" down_cnt="-" peer_cnt="-" t1_list="" cn_list=""
    if command -v jq >/dev/null 2>&1; then
        if [[ -n "$pdb_net" ]]; then
            net_name=$(jq -r '.data[0].name // "-"' <<< "$pdb_net" 2>/dev/null || echo "-")
            info_type=$(jq -r '.data[0].info_type // "-"' <<< "$pdb_net" 2>/dev/null || echo "-")
            policy=$(jq -r '.data[0].policy_general // "-"' <<< "$pdb_net" 2>/dev/null || echo "-")
        fi
        if [[ -n "$pdb_ix" ]]; then
            ix_cnt=$(jq -r '(.data | length) // 0' <<< "$pdb_ix" 2>/dev/null || echo "0")
            top_ix=$(jq -r '[.data[0:4][].name] | join(", ")' <<< "$pdb_ix" 2>/dev/null || echo "-")
            [[ -z "$top_ix" ]] && top_ix="-"
        fi
        if [[ -n "$neigh_j" ]]; then
            up_cnt=$(jq -r '.data.neighbour_counts.left // "-"' <<< "$neigh_j" 2>/dev/null || echo "-")
            down_cnt=$(jq -r '.data.neighbour_counts.right // "-"' <<< "$neigh_j" 2>/dev/null || echo "-")
            peer_cnt=$(jq -r '.data.neighbour_counts.unique // "-"' <<< "$neigh_j" 2>/dev/null || echo "-")
            local all_nbrs="" a nm
            all_nbrs=$(jq -r '.data.neighbours[].asn' <<< "$neigh_j" 2>/dev/null || true)
            while IFS= read -r a; do
                [[ -z "$a" ]] && continue
                if nm=$(_tier1_name "$a" 2>/dev/null); then
                    t1_list="${t1_list:+${t1_list} }${nm}"
                fi
                if nm=$(_cn_upstream_name "$a" 2>/dev/null); then
                    cn_list="${cn_list:+${cn_list} }${nm}"
                fi
            done <<< "$all_nbrs"
        fi
    fi

    printf "  BGP 前缀 / ASN   : %s | AS%s (%s)\n" "$prefix" "$asn" "$net_name"
    printf "  RPKI 状态 / 类型 : %s | 类型: %s | Peering 策略: %s\n" "$rpki_st" "$info_type" "$policy"
    printf "  邻接 ASN 数量    : 上游(Left) %s | 下游(Right) %s | 互联总计 %s\n" "$up_cnt" "$down_cnt" "$peer_cnt"
    printf "  接入 IX 数量     : %s 个 (%s)\n" "$ix_cnt" "${top_ix:0:64}"
    printf "  关联 Tier-1 运营商: %s\n" "${t1_list:-无直接命中}"
    printf "  关联中资骨干 ASN : %s\n" "${cn_list:-无直接邻接(经国际中转)}"
}

_section_local_stack() {
    local ipv4="$1" ipv6="$2"
    printf '%b\n' "${C_CYAN}[2. 本地网络策略与协议栈]${C_RESET}"
    local cc qdisc rmem wmem tfo local_v4="" nat_mode="未知"
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "-")
    qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo "-")
    rmem=$(sysctl -n net.core.rmem_max 2>/dev/null || echo "-")
    wmem=$(sysctl -n net.core.wmem_max 2>/dev/null || echo "-")
    tfo=$(sysctl -n net.ipv4.tcp_fastopen 2>/dev/null || echo "-")
    if command -v ip >/dev/null 2>&1; then
        local_v4=$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | paste -sd ',' - || true)
    fi
    if _is_ipv4 "$ipv4"; then
        if grep -qF "$ipv4" <<< "$local_v4"; then
            nat_mode="公网直绑 IPv4 (${ipv4})"
        else
            nat_mode="NAT 映射 (本地: ${local_v4:-无} -> 公网: ${ipv4})"
        fi
    else
        nat_mode="无公网 IPv4"
    fi
    local prec gai_st="IPv6 优先 (默认 RFC 6724)"
    prec=$(awk '/^[[:space:]]*precedence[[:space:]]+::ffff:0:0\/96[[:space:]]+/{print $3; exit}' /etc/gai.conf 2>/dev/null || true)
    if [[ "$prec" =~ ^[0-9]+$ ]] && (( prec >= 100 )); then
        gai_st="IPv4 优先 (gai.conf precedence=${prec})"
    fi

    printf "  拥塞控制 / 队列  : %s / %s | tcp_fastopen=%s\n" "$cc" "$qdisc" "$tfo"
    printf "  rmem_max / wmem  : %s / %s 字节\n" "$rmem" "$wmem"
    printf "  IPv4 网卡模式    : %s | IPv6: %s\n" "$nat_mode" "${ipv6:-无}"
    printf "  双栈优先级       : %s\n" "$gai_st"
}

_measure_tcp_node() {
    local name="$1" url="$2"
    local -a samples=()
    local t_sec t_ms ok=0
    for _ in 1 2 3 4 5; do
        t_sec=$(curl --proto '=https' --tlsv1.2 -4 -s -o /dev/null -w '%{time_connect}' \
            --connect-timeout 3 --max-time 4 "$url" 2>/dev/null || echo "0")
        if awk -v v="$t_sec" 'BEGIN{exit !(v+0 > 0)}'; then
            t_ms=$(awk -v v="$t_sec" 'BEGIN{printf "%.1f", v*1000}')
            samples+=("$t_ms")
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

_section_latency() {
    printf '%b\n' "${C_CYAN}[3. 全球核心节点 TCP 握手延迟与抖动 (5次采样)]${C_RESET}"
    printf "  %-22s %-9s %-9s %-9s %-9s %s\n" "节点" "最小" "平均" "最大" "抖动" "成功"
    printf "  %-22s %-9s %-9s %-9s %-9s %s\n" "--------------------" "-------" "-------" "-------" "-------" "----"
    _measure_tcp_node "Cloudflare 1.1.1.1" "https://1.1.1.1/cdn-cgi/trace"
    _measure_tcp_node "日本东京 (Vultr)"   "https://hnd-jp-ping.vultr.com/"
    _measure_tcp_node "新加坡 (Vultr)"     "https://sgp-ping.vultr.com/"
    _measure_tcp_node "美国洛杉矶 (Vultr)" "https://lax-ca-us-ping.vultr.com/"
    _measure_tcp_node "德国法兰克福(Vultr)" "https://fra-de-ping.vultr.com/"
    _measure_tcp_node "英国伦敦 (Vultr)"   "https://lon-gb-ping.vultr.com/"
}

_section_https_speed() {
    printf '%b\n' "${C_CYAN}[5. 多区域 HTTPS 单线程实测下载速率 (限时6秒/节点)]${C_RESET}"
    printf "  %-22s %-10s %-14s %s\n" "区域节点" "TTFB" "速率(Mbps)" "速率(MB/s)"
    printf "  %-22s %-10s %-14s %s\n" "--------------------" "--------" "------------" "----------"
    local -a endpoints=(
        "Cloudflare Anycast|https://speed.cloudflare.com/__down?bytes=52428800"
        "日本东京 (Vultr)|https://hnd-jp-ping.vultr.com/vultr.com.100MB.bin"
        "新加坡 (Vultr)|https://sgp-ping.vultr.com/vultr.com.100MB.bin"
        "美国洛杉矶 (Vultr)|https://lax-ca-us-ping.vultr.com/vultr.com.100MB.bin"
        "德国法兰克福(Vultr)|https://fra-de-ping.vultr.com/vultr.com.100MB.bin"
        "英国伦敦 (Vultr)|https://lon-gb-ping.vultr.com/vultr.com.100MB.bin"
    )
    local item name url metrics ttfb spd sz ttfb_ms mbps mbs
    for item in "${endpoints[@]}"; do
        name="${item%%|*}"
        url="${item##*|}"
        metrics=$(curl --proto '=https' --tlsv1.2 -4 -s -o /dev/null --connect-timeout 4 --max-time 6 \
            --range 0-52428799 -w '%{time_starttransfer}|%{speed_download}|%{size_download}' "$url" 2>/dev/null || true)
        IFS='|' read -r ttfb spd sz <<< "$metrics"
        if [[ "${sz:-0}" =~ ^[0-9]+$ ]] && (( sz > 0 )); then
            ttfb_ms=$(awk -v t="${ttfb:-0}" 'BEGIN{printf "%.0fms", t*1000}')
            mbps=$(awk -v s="${spd:-0}" 'BEGIN{printf "%.2f Mbps", (s*8)/1000000}')
            mbs=$(awk -v s="${spd:-0}" 'BEGIN{printf "%.2f MB/s", s/1000000}')
            printf "  %-22s %-10s %-14s %s\n" "$name" "$ttfb_ms" "$mbps" "$mbs"
        else
            printf "  %-22s %-10s %-14s %s\n" "$name" "-" "连接失败" "-"
        fi
    done
}

main() {
    safe_clear
    printf '%b\n' "${C_PINK}=== 网络质量综合体检 ===${C_RESET}"
    if (( AUTO_MODE == 0 )); then
        echo "说明：将查询 BGP/RPKI/IX 上游互联、测试全球 TCP 延迟抖动、追踪北上广三网回程及多区域单线程下行速率。"
        confirm_action "确认开始检测吗？" "Y" || return 0
    fi

    _ensure_net_deps

    local ipv4="" ipv6="" query_ip="" query_ver=""
    ipv4=$(_resolve_public_ip 4 "https://api.ipify.org" "https://ipv4.icanhazip.com" "https://api.ip.sb/ip" || true)
    ipv6=$(_resolve_public_ip 6 "https://api6.ipify.org" "https://ipv6.icanhazip.com" "https://api.ip.sb/ip" || true)
    if _is_ipv4 "$ipv4"; then
        query_ip="$ipv4"; query_ver="4"
    elif _is_ipv6 "$ipv6"; then
        query_ip="$ipv6"; query_ver="6"
    else
        log_err "未能获取有效公网 IP。"
        return 1
    fi

    local report_buf=""
    report_buf=$(
        {
            printf '%b\n' "${C_PINK}==================================================================${C_RESET}"
            printf '%b\n' "  ${C_BOLD}VPSToolBox 网络质量综合体检报告${C_RESET}   ($(date -u '+%Y-%m-%d %H:%M UTC'))"
            printf '%b\n' "${C_PINK}==================================================================${C_RESET}"
            _section_bgp "$query_ip" "$query_ver"
            echo ""
            _section_local_stack "$ipv4" "$ipv6"
            echo ""
            _section_latency
            echo ""
            printf '%b\n' "${C_CYAN}[4. 中国三网回程路由识别]${C_RESET}"
            bash "${VTB_ROOT}/vendor/route_check.sh" --auto || true
            if (( SKIP_SPEED == 0 )); then
                echo ""
                _section_https_speed
            fi
        }
    )

    printf '%s\n' "$report_buf"

    if [[ -n "$OUTPUT_FILE" ]]; then
        sed -E 's/\x1B\[[0-9;]*[mK]//g' <<< "$report_buf" > "$OUTPUT_FILE"
        log_ok "网络质量报告已保存至: ${OUTPUT_FILE}"
    fi
}

main
