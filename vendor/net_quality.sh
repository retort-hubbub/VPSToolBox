#!/usr/bin/env bash
# Self-contained, clean-room Network Quality Audit for VPSToolBox.
# Rich 72-column UI with BGP/RPKI/IX/Tier-1, local TCP stack, latency/jitter,
# China 3-ISP return routes, multi-region speeds, and auto-archiving.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
VTB_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=../lib/common.sh
source "${VTB_ROOT}/lib/common.sh"
# shellcheck source=../lib/ui.sh
source "${VTB_ROOT}/lib/ui.sh"

AUTO_MODE=0
SKIP_SPEED=0
NO_SAVE=0
OUTPUT_FILE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --auto)       AUTO_MODE=1; shift ;;
        --skip-speed) SKIP_SPEED=1; shift ;;
        --no-save)    NO_SAVE=1; shift ;;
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

_rpki_badge() {
    case "${1,,}" in
        valid)   ui_badge green " VALID " ;;
        invalid*) ui_badge red " INVALID " ;;
        *)       ui_badge yellow " ${1^^} " ;;
    esac
}

_section_bgp() {
    local query_ip="$1" query_ver="$2"
    ui_section "一、BGP信息"
    local net_j="" prefix="-" asn="-" rpki_j="" rpki_st="-" pdb_net="" pdb_ix="" neigh_j=""
    net_j=$(safe_curl "-${query_ver}" --max-time 10 "https://stat.ripe.net/data/network-info/data.json?resource=${query_ip}" 2>/dev/null || true)
    if [[ -n "$net_j" ]] && command -v jq >/dev/null 2>&1; then
        prefix=$(jq -r '.data.prefix // "-"' <<< "$net_j" 2>/dev/null || echo "-")
        asn=$(jq -r '.data.asns[0] // "-"' <<< "$net_j" 2>/dev/null || echo "-")
    fi

    if [[ "$asn" != "-" && "$prefix" != "-" ]]; then
        rpki_j=$(safe_curl "-${query_ver}" --max-time 10 "https://stat.ripe.net/data/rpki-validation/data.json?resource=${asn}&prefix=${prefix}" 2>/dev/null || true)
        rpki_st=$(jq -r '.data.status // "-"' <<< "$rpki_j" 2>/dev/null || echo "-")
        pdb_net=$(safe_curl "-${query_ver}" --max-time 10 "https://www.peeringdb.com/api/net?asn=${asn}" 2>/dev/null || true)
        pdb_ix=$(safe_curl "-${query_ver}" --max-time 10 "https://www.peeringdb.com/api/netixlan?asn=${asn}" 2>/dev/null || true)
        neigh_j=$(safe_curl "-${query_ver}" --max-time 10 "https://stat.ripe.net/data/asn-neighbours/data.json?resource=AS${asn}" 2>/dev/null || true)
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
                    cn_list="${cn_list:+${cn_list} }$(ui_badge cyan " ${nm} ")"
                fi
            done <<< "$all_nbrs"
        fi
    fi

    printf "  %b网络前缀 / ASN:%b  %b%s | AS%s (%s)%b\n" "$C_CYAN" "$C_RESET" "$C_GREEN" "$prefix" "$asn" "$net_name" "$C_RESET"
    printf "  %bRPKI / 类型策略:%b %b  |  类型: %s  |  Peering: %s\n" "$C_CYAN" "$C_RESET" "$(_rpki_badge "$rpki_st")" "$info_type" "$policy"
    printf "  %b互联规模:%b        IX接入 %b%s%b  |  上游 %b%s%b  |  下游 %b%s%b  |  总邻接 %b%s%b\n" \
        "$C_CYAN" "$C_RESET" "$C_GREEN" "$ix_cnt" "$C_RESET" "$C_GREEN" "$up_cnt" "$C_RESET" "$C_GREEN" "$down_cnt" "$C_RESET" "$C_GREEN" "$peer_cnt" "$C_RESET"
    printf "  %b主要 IX 节点:%b    %s\n" "$C_CYAN" "$C_RESET" "${top_ix:0:54}"
    printf "  %bTier-1 关联:%b     %b%s%b\n" "$C_CYAN" "$C_RESET" "$C_GREEN" "${t1_list:-无直接命中}" "$C_RESET"
    printf "  %b中资骨干关联:%b    %b\n" "$C_CYAN" "$C_RESET" "${cn_list:-无直接邻接(经国际中转)}"
}

_section_local_stack() {
    local ipv4="$1" ipv6="$2"
    ui_section "二、本地策略"
    local cc qdisc rmem wmem tfo local_v4="" nat_badge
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
            nat_badge="$(ui_badge green ' 公网直绑 IPv4 ') (${ipv4})"
        else
            nat_badge="$(ui_badge yellow ' NAT 映射 ') (本地:${local_v4:-无} -> 公网:${ipv4})"
        fi
    else
        nat_badge="$(ui_badge gray ' 无公网 IPv4 ')"
    fi
    local prec gai_st="IPv6 优先 (默认 RFC 6724)"
    prec=$(awk '/^[[:space:]]*precedence[[:space:]]+::ffff:0:0\/96[[:space:]]+/{print $3; exit}' /etc/gai.conf 2>/dev/null || true)
    if [[ "$prec" =~ ^[0-9]+$ ]] && (( prec >= 100 )); then
        gai_st="IPv4 优先 (gai.conf precedence=${prec})"
    fi

    printf "  %bNAT/网卡模式:%b   %b\n" "$C_CYAN" "$C_RESET" "$nat_badge"
    printf "  %bTCP拥塞/队列:%b   %b%-10s%b / %b%-10s%b  %bTFO:%b %s\n" \
        "$C_CYAN" "$C_RESET" "$C_GREEN" "$cc" "$C_RESET" "$C_GREEN" "$qdisc" "$C_RESET" "$C_CYAN" "$C_RESET" "$tfo"
    printf "  %b接收/发送缓冲:%b  %b%s / %s%b 字节\n" "$C_CYAN" "$C_RESET" "$C_GREEN" "$rmem" "$wmem" "$C_RESET"
    printf "  %b双栈优先级:%b     %b%s%b  (IPv6: %s)\n" "$C_CYAN" "$C_RESET" "$C_GREEN" "$gai_st" "$C_RESET" "${ipv6:-无}"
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
    printf "  %-22s %-18b %-18b %-18b %-9s %d/5\n" \
        "$name" "$(ui_ms_color "${min_v}ms")" "$(ui_ms_color "${avg_v}ms")" "$(ui_ms_color "${max_v}ms")" "${jit_v}ms" "$ok"
}

_section_latency() {
    ui_section "三、全球核心节点延迟与抖动"
    printf "  %b%-22s %-9s %-9s %-9s %-9s %s%b\n" "$C_CYAN" "节点" "最小" "平均" "最大" "抖动" "成功" "$C_RESET"
    _measure_tcp_node "Cloudflare 1.1.1.1" "https://1.1.1.1/cdn-cgi/trace"
    _measure_tcp_node "日本东京 (Vultr)"   "https://hnd-jp-ping.vultr.com/"
    _measure_tcp_node "新加坡 (Vultr)"     "https://sgp-ping.vultr.com/"
    _measure_tcp_node "美国洛杉矶 (Vultr)" "https://lax-ca-us-ping.vultr.com/"
    _measure_tcp_node "德国法兰克福(Vultr)" "https://fra-de-ping.vultr.com/"
    _measure_tcp_node "英国伦敦 (Vultr)"   "https://lon-gb-ping.vultr.com/"
}

_section_https_speed() {
    ui_section "五、多区域单线程下载测速"
    printf "  %b%-22s %-10s %-14s %s%b\n" "$C_CYAN" "区域节点" "TTFB" "速率(Mbps)" "速率(MB/s)" "$C_RESET"
    local -a endpoints=(
        "Cloudflare Anycast|https://speed.cloudflare.com/__down?bytes=52428800"
        "日本东京 (Vultr)|https://hnd-jp-ping.vultr.com/vultr.com.100MB.bin"
        "新加坡 (Vultr)|https://sgp-ping.vultr.com/vultr.com.100MB.bin"
        "美国洛杉矶 (Vultr)|https://lax-ca-us-ping.vultr.com/vultr.com.100MB.bin"
        "德国法兰克福(Vultr)|https://fra-de-ping.vultr.com/vultr.com.100MB.bin"
        "英国伦敦 (Vultr)|https://lon-gb-ping.vultr.com/vultr.com.100MB.bin"
    )
    local item name url metrics ttfb spd sz ttfb_ms mbps mbs spd_col
    for item in "${endpoints[@]}"; do
        name="${item%%|*}"
        url="${item##*|}"
        metrics=$(curl --proto '=https' --tlsv1.2 -4 -s -o /dev/null --connect-timeout 4 --max-time 6 \
            --range 0-52428799 -w '%{time_starttransfer}|%{speed_download}|%{size_download}' "$url" 2>/dev/null || true)
        IFS='|' read -r ttfb spd sz <<< "$metrics"
        if [[ "${sz:-0}" =~ ^[0-9]+$ ]] && (( sz > 0 )); then
            ttfb_ms=$(awk -v t="${ttfb:-0}" 'BEGIN{printf "%.0fms", t*1000}')
            mbps=$(awk -v s="${spd:-0}" 'BEGIN{printf "%.2f", (s*8)/1000000}')
            mbs=$(awk -v s="${spd:-0}" 'BEGIN{printf "%.2f MB/s", s/1000000}')
            if awk -v m="$mbps" 'BEGIN{exit !(m >= 100)}'; then
                spd_col="$C_GREEN"
            elif awk -v m="$mbps" 'BEGIN{exit !(m >= 20)}'; then
                spd_col="$C_YELLOW"
            else
                spd_col="$C_RED"
            fi
            printf "  %-22s %-10s %b%-14s%b %s\n" "$name" "$ttfb_ms" "$spd_col" "${mbps} Mbps" "$C_RESET" "$mbs"
        else
            printf "  %-22s %-10s %b%-14s%b %s\n" "$name" "-" "$C_RED" "连接失败" "$C_RESET" "-"
        fi
    done
}

main() {
    trap ui_progress_stop EXIT INT TERM
    safe_clear
    if (( AUTO_MODE == 0 )); then
        ui_banner_head "网络质量体检"
        echo "说明：将查询 BGP/RPKI/IX 上游互联、测试延迟抖动、追踪三网回程及多区域单线程测速，结果自动保存。"
        confirm_action "确认开始检测吗？" "Y" || return 0
    fi

    _ensure_net_deps

    local ipv4="" ipv6="" query_ip="" query_ver=""
    ui_progress_start "正在探测公网 IP 与 BGP/PeeringDB 数据..."
    ipv4=$(_resolve_public_ip 4 "https://api.ipify.org" "https://ipv4.icanhazip.com" "https://api.ip.sb/ip" || true)
    ipv6=$(_resolve_public_ip 6 "https://api6.ipify.org" "https://ipv6.icanhazip.com" "https://api.ip.sb/ip" || true)
    if _is_ipv4 "$ipv4"; then
        query_ip="$ipv4"; query_ver="4"
    elif _is_ipv6 "$ipv6"; then
        query_ip="$ipv6"; query_ver="6"
    else
        ui_progress_stop
        log_err "未能获取有效公网 IP。"
        return 1
    fi

    local sec_bgp sec_local sec_lat sec_route sec_spd=""
    sec_bgp=$(_section_bgp "$query_ip" "$query_ver")
    sec_local=$(_section_local_stack "$ipv4" "$ipv6")
    ui_progress_start "正在测试全球核心节点 TCP 握手延迟..."
    sec_lat=$(_section_latency)
    ui_progress_stop

    sec_route=$(
        ui_section "四、中国三网回程路由"
        bash "${VTB_ROOT}/vendor/route_check.sh" --auto --embedded || true
    )

    if (( SKIP_SPEED == 0 )); then
        ui_progress_start "正在测试多区域 HTTPS 单线程下载速率..."
        sec_spd=$(_section_https_speed)
        ui_progress_stop
    fi

    local report_buf=""
    report_buf=$(
        {
            ui_banner_head "网络质量体检报告：${query_ip}"
            printf '%s\n' "$sec_bgp"
            printf '%s\n' "$sec_local"
            printf '%s\n' "$sec_lat"
            printf '%s\n' "$sec_route"
            [[ -n "$sec_spd" ]] && printf '%s\n' "$sec_spd"
            ui_banner_tail
        }
    )

    printf '%s\n' "$report_buf"

    if (( NO_SAVE == 0 )); then
        vtb_save_report "net_quality" "$report_buf"
    fi

    if [[ -n "$OUTPUT_FILE" ]]; then
        _ui_strip_ansi "$report_buf" > "$OUTPUT_FILE"
        log_ok "网络质量报告已额外导出至: ${OUTPUT_FILE}"
    fi
}

main
