#!/usr/bin/env bash
# Self-contained, clean-room IP quality & unlock audit for VPSToolBox.
# Strictly HTTPS-only, zero report uploads, zero external scripts.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
VTB_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=../lib/common.sh
source "${VTB_ROOT}/lib/common.sh"

AUTO_MODE=0
RUN_PORT25=0
OUTPUT_FILE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --auto) AUTO_MODE=1; shift ;;
        --port25) RUN_PORT25=1; shift ;;
        -o|--output)
            OUTPUT_FILE="${2:-}"
            shift 2
            ;;
        *)
            log_err "未知参数: $1"
            exit 1
            ;;
    esac
done

readonly CHROME_UA="Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"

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

_jq_val() {
    local json="$1" expr="$2" def="${3:--}"
    if [[ -z "$json" ]] || ! command -v jq >/dev/null 2>&1; then
        printf '%s\n' "$def"
        return 0
    fi
    local out=""
    out=$(jq -r "(${expr}) // empty" <<< "$json" 2>/dev/null || true)
    if [[ -z "$out" || "$out" == "null" ]]; then
        printf '%s\n' "$def"
    else
        printf '%s\n' "$out"
    fi
}

_ensure_audit_deps() {
    local missing=()
    command -v curl >/dev/null 2>&1 || missing+=("curl")
    [[ -s /etc/ssl/certs/ca-certificates.crt ]] || missing+=("ca-certificates")
    command -v jq >/dev/null 2>&1 || missing+=("jq")
    command -v dig >/dev/null 2>&1 || missing+=("dnsutils")
    if (( ${#missing[@]} > 0 )); then
        if [[ "${EUID}" -eq 0 ]]; then
            if (( AUTO_MODE == 1 )); then
                apt_install_safe "${missing[@]}" >/dev/null 2>&1 || true
            else
                log_info "需要安装基础检测依赖: ${missing[*]}"
                if confirm_action "是否从官方源安装 ${missing[*]}？" "Y"; then
                    apt_install_safe "${missing[@]}" || true
                fi
            fi
        else
            log_warn "缺少工具 (${missing[*]})，部分字段将降级显示。"
        fi
    fi
}

_bool_badge() {
    local v="${1,,}"
    case "$v" in
        true|yes|1) printf '%b' "${C_RED}是${C_RESET}" ;;
        false|no|0) printf '%b' "${C_GREEN}否${C_RESET}" ;;
        *)          printf '%s' "-" ;;
    esac
}

_http_probe() {
    local ip_ver="$1" url="$2"
    curl --proto '=https' --tlsv1.2 "-${ip_ver}" -s -o /dev/null \
        -w '%{http_code}|%{url_effective}' -A "$CHROME_UA" \
        --connect-timeout 6 --max-time 9 -L "$url" 2>/dev/null || echo "000|"
}

_run_dnsbl_concurrent() {
    local ipv4="$1"
    local dnsbl_file="${VTB_ROOT}/vendor/dnsbl.list"
    if [[ ! -f "$dnsbl_file" ]] || ! command -v dig >/dev/null 2>&1; then
        echo "  DNSBL 统计: 跳过（缺少列表或 dig）"
        return 0
    fi
    local rev
    rev=$(awk -F. '{print $4"."$3"."$2"."$1}' <<< "$ipv4")
    local -a zones=()
    local line
    while IFS= read -r line; do
        line="${line%%#*}"
        line="${line// /}"
        [[ -z "$line" ]] && continue
        [[ "$line" =~ ^[a-zA-Z0-9.-]+$ ]] && zones+=("$line")
    done < "$dnsbl_file"

    local results=""
    results=$(printf '%s\n' "${zones[@]}" | xargs -P 15 -n 1 bash -c \
        'res=$(dig +short +time=2 +tries=1 "$1.$2" A 2>/dev/null | head -n 1); printf "%s|%s\n" "$2" "$res"' _ "$rev" 2>/dev/null || true)

    local total=0 clean=0 listed=0 err_cnt=0
    local listed_zones=() z r
    while IFS='|' read -r z r; do
        [[ -z "$z" ]] && continue
        ((total++))
        if [[ -z "$r" ]]; then
            ((clean++))
        elif [[ "$r" =~ ^127\.255\.255\. ]]; then
            ((err_cnt++))
        elif [[ "$r" =~ ^127\.0\.0\. ]]; then
            ((listed++))
            listed_zones+=("${z}(${r})")
        else
            ((err_cnt++))
        fi
    done <<< "$results"

    printf "  DNSBL 统计: 总计 %d | 正常 %b%d%b | 命中黑名单 %b%d%b | 超时/限流 %d\n" \
        "$total" "$C_GREEN" "$clean" "$C_RESET" "$( (( listed > 0 )) && echo "$C_RED" || echo "$C_GREEN" )" "$listed" "$C_RESET" "$err_cnt"
    if (( ${#listed_zones[@]} > 0 )); then
        echo "  命中列表  : ${listed_zones[*]}"
    fi
}

_run_port25_check() {
    echo ""
    log_warn "部分云厂商默认限制或监控 25 端口出站，探测 SMTP 可能触发商家反垃圾邮件告警。"
    if (( RUN_PORT25 == 0 )); then
        confirm_action "是否探测常见邮件服务商 TCP 25 端口出站连通性？" "N" || return 0
    fi
    local targets=("gmail-smtp-in.l.google.com" "smtp.mailgun.org" "mx3.qq.com")
    local host banner
    for host in "${targets[@]}"; do
        banner=$(timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/25" 2>/dev/null && head -n 1 <&3 | tr -d "\r\n"' _ "$host" 2>/dev/null || true)
        if [[ "$banner" == 220* ]]; then
            log_ok "25端口可达 -> ${host} (${banner:0:45})"
        else
            log_warn "25端口不可达 -> ${host}"
        fi
    done
}

_run_unlock_matrix() {
    local ver="$1"
    local trace_out trace_loc openai_code chatgpt_probe chatgpt_code claude_probe claude_code
    local gemini_body gemini_st gsearch_probe gsearch_code gsearch_url google_st
    local nf_orig_hdr nf_all_probe nf_orig_code nf_all_code nf_region nf_st
    local yt_body yt_cc yt_st dp_probe dp_code dp_url dp_st
    local tt_body tt_cc tt_st pv_body pv_cc pv_st
    local sp_probe sp_code rd_probe rd_code wk_probe wk_code

    trace_out=$(safe_curl "-${ver}" --max-time 6 "https://chatgpt.com/cdn-cgi/trace" 2>/dev/null || true)
    trace_loc=$(awk -F= '/^loc=/{print $2; exit}' <<< "$trace_out")
    openai_code=$(curl --proto '=https' --tlsv1.2 "-${ver}" -s -o /dev/null -w '%{http_code}' \
        --connect-timeout 6 --max-time 8 "https://api.openai.com/v1/models" 2>/dev/null || echo "000")
    chatgpt_probe=$(_http_probe "$ver" "https://chatgpt.com")
    chatgpt_code="${chatgpt_probe%%|*}"

    claude_probe=$(_http_probe "$ver" "https://claude.ai/login")
    claude_code="${claude_probe%%|*}"

    gemini_body=$(curl --proto '=https' --tlsv1.2 "-${ver}" -s -L -A "$CHROME_UA" --max-time 8 "https://gemini.google.com/" 2>/dev/null || true)
    if grep -qi 'Gemini' <<< "$gemini_body"; then
        gemini_st="${C_GREEN}解锁 (可访问)${C_RESET}"
    else
        gemini_st="${C_RED}受限/不可用${C_RESET}"
    fi

    gsearch_probe=$(_http_probe "$ver" "https://www.google.com/search?q=test")
    gsearch_code="${gsearch_probe%%|*}"
    gsearch_url="${gsearch_probe#*|}"
    if [[ "$gsearch_code" == "200" && "$gsearch_url" != *"/sorry/"* ]]; then
        google_st="${C_GREEN}免验证码 (纯净)${C_RESET}"
    elif [[ "$gsearch_code" == "429" || "$gsearch_url" == *"/sorry/"* ]]; then
        google_st="${C_YELLOW}触发验证码/风控 (HTTP ${gsearch_code})${C_RESET}"
    else
        google_st="${C_YELLOW}异常 (HTTP ${gsearch_code})${C_RESET}"
    fi

    nf_orig_hdr=$(curl --proto '=https' --tlsv1.2 "-${ver}" -s -i -A "$CHROME_UA" --max-time 8 "https://www.netflix.com/title/81280792" 2>/dev/null || true)
    nf_orig_code=$(awk 'NR==1{print $2}' <<< "$nf_orig_hdr")
    nf_all_probe=$(_http_probe "$ver" "https://www.netflix.com/title/70143836")
    nf_all_code="${nf_all_probe%%|*}"
    nf_region=$(grep -i '^x-originating-url:' <<< "$nf_orig_hdr" | grep -oE '/[a-z]{2}/title/' | tr -d '/' | sed 's/title//' | tr '[:lower:]' '[:upper:]' || true)
    [[ -z "$nf_region" ]] && nf_region=$(grep -oE '/[a-z]{2}/title/' <<< "${nf_all_probe#*|}" | tr -d '/' | sed 's/title//' | tr '[:lower:]' '[:upper:]' || true)
    nf_region="${nf_region:-US}"
    if [[ "$nf_all_code" == "200" ]]; then
        nf_st="${C_GREEN}完整解锁 [${nf_region}]${C_RESET}"
    elif [[ "$nf_orig_code" == "200" ]]; then
        nf_st="${C_YELLOW}仅自制剧 [${nf_region}]${C_RESET}"
    else
        nf_st="${C_RED}不可用 (HTTP ${nf_orig_code:-000}/${nf_all_code})${C_RESET}"
    fi

    yt_body=$(curl --proto '=https' --tlsv1.2 "-${ver}" -s -L -A "$CHROME_UA" --max-time 8 "https://www.youtube.com/premium" 2>/dev/null || true)
    yt_cc=$(grep -oE '"countryCode":"[A-Z]{2}"' <<< "$yt_body" | head -n 1 | cut -d'"' -f4 || true)
    if grep -q "YouTube Premium is not available in your country" <<< "$yt_body"; then
        yt_st="${C_RED}不可用 [${yt_cc:-N/A}]${C_RESET}"
    elif [[ "$yt_cc" == "CN" ]]; then
        yt_st="${C_RED}送中 [CN]${C_RESET}"
    elif [[ -n "$yt_cc" ]]; then
        yt_st="${C_GREEN}解锁 [${yt_cc}]${C_RESET}"
    else
        yt_st="${C_YELLOW}未知${C_RESET}"
    fi

    dp_probe=$(_http_probe "$ver" "https://www.disneyplus.com/")
    dp_code="${dp_probe%%|*}"
    dp_url="${dp_probe#*|}"
    if [[ "$dp_url" == *"unavailable"* ]]; then
        dp_st="${C_RED}地区不可用${C_RESET}"
    elif [[ "$dp_code" == "200" ]]; then
        dp_st="${C_GREEN}可访问 (HTTP 200)${C_RESET}"
    else
        dp_st="${C_YELLOW}受限/拦截 (HTTP ${dp_code})${C_RESET}"
    fi

    tt_body=$(curl --proto '=https' --tlsv1.2 "-${ver}" -s -L -A "$CHROME_UA" --max-time 8 "https://www.tiktok.com/" 2>/dev/null || true)
    tt_cc=$(grep -oE '"region":"[A-Z]{2}"' <<< "$tt_body" | head -n 1 | cut -d'"' -f4 || true)
    if [[ -n "$tt_cc" ]]; then
        tt_st="${C_GREEN}解锁 [${tt_cc}]${C_RESET}"
    else
        tt_st="${C_YELLOW}受限或未识别${C_RESET}"
    fi

    pv_body=$(curl --proto '=https' --tlsv1.2 "-${ver}" -s -L -A "$CHROME_UA" --max-time 8 "https://www.primevideo.com/" 2>/dev/null || true)
    pv_cc=$(grep -oE '"currentTerritory":"[A-Z]{2}"' <<< "$pv_body" | head -n 1 | cut -d'"' -f4 || true)
    if [[ -n "$pv_cc" ]]; then
        pv_st="${C_GREEN}解锁 [${pv_cc}]${C_RESET}"
    else
        pv_st="${C_YELLOW}受限或未识别${C_RESET}"
    fi

    sp_probe=$(_http_probe "$ver" "https://open.spotify.com/")
    sp_code="${sp_probe%%|*}"
    rd_probe=$(_http_probe "$ver" "https://www.reddit.com/")
    rd_code="${rd_probe%%|*}"
    wk_probe=$(_http_probe "$ver" "https://en.wikipedia.org/wiki/Main_Page")
    wk_code="${wk_probe%%|*}"

    printf "  %-16s : %b\n" "OpenAI / ChatGPT" "$(
        if [[ "$openai_code" == "401" && "$chatgpt_code" == "200" ]]; then
            printf '%b' "${C_GREEN}API & Web 全解锁 [${trace_loc:-?}]${C_RESET}"
        elif [[ "$openai_code" == "401" ]]; then
            printf '%b' "${C_YELLOW}仅 API 可用 / Web HTTP ${chatgpt_code} [${trace_loc:-?}]${C_RESET}"
        else
            printf '%b' "${C_RED}受限 (API ${openai_code}, Web ${chatgpt_code}) [${trace_loc:-?}]${C_RESET}"
        fi
    )"
    printf "  %-16s : %b\n" "Claude" "$(
        if [[ "$claude_code" == "200" || "$claude_code" == "302" ]]; then
            printf '%b' "${C_GREEN}可达 (HTTP ${claude_code})${C_RESET}"
        else
            printf '%b' "${C_YELLOW}受限/WAF (HTTP ${claude_code})${C_RESET}"
        fi
    )"
    printf "  %-16s : %b\n" "Google Gemini" "$gemini_st"
    printf "  %-16s : %b\n" "Google 搜索" "$google_st"
    printf "  %-16s : %b\n" "Netflix" "$nf_st"
    printf "  %-16s : %b\n" "YouTube Premium" "$yt_st"
    printf "  %-16s : %b\n" "Disney+" "$dp_st"
    printf "  %-16s : %b\n" "TikTok" "$tt_st"
    printf "  %-16s : %b\n" "Prime Video" "$pv_st"
    printf "  %-16s : %b\n" "Spotify" "$([[ "$sp_code" == "200" ]] && printf '%b' "${C_GREEN}解锁 (HTTP 200)${C_RESET}" || printf '%b' "${C_YELLOW}HTTP ${sp_code}${C_RESET}")"
    printf "  %-16s : %b\n" "Reddit" "$([[ "$rd_code" == "200" ]] && printf '%b' "${C_GREEN}正常 (HTTP 200)${C_RESET}" || printf '%b' "${C_YELLOW}受限 (HTTP ${rd_code})${C_RESET}")"
    printf "  %-16s : %b\n" "Wikipedia" "$([[ "$wk_code" == "200" ]] && printf '%b' "${C_GREEN}正常 (HTTP 200)${C_RESET}" || printf '%b' "${C_YELLOW}超时/受限 (HTTP ${wk_code})${C_RESET}")"
}

main() {
    safe_clear
    printf '%b\n' "${C_PINK}=== IP 质量综合体检 ===${C_RESET}"
    if (( AUTO_MODE == 0 )); then
        echo "说明：全部查询通过 HTTPS 在本地完成，不上传报告；将检测基础归属、原生/广播属性、多库风控、AI/流媒体解锁及 DNSBL。"
        confirm_action "确认开始检测吗？" "Y" || return 0
    fi

    _ensure_audit_deps

    local ipv4="" ipv6=""
    ipv4=$(_resolve_public_ip 4 "https://api.ipify.org" "https://ipv4.icanhazip.com" "https://api.ip.sb/ip" || true)
    ipv6=$(_resolve_public_ip 6 "https://api6.ipify.org" "https://ipv6.icanhazip.com" "https://api.ip.sb/ip" || true)

    local query_ip="" query_ver=""
    if _is_ipv4 "$ipv4"; then
        query_ip="$ipv4"; query_ver="4"
    elif _is_ipv6 "$ipv6"; then
        query_ip="$ipv6"; query_ver="6"
    else
        log_err "未能获取有效公网 IPv4 或 IPv6 地址。"
        return 1
    fi

    log_info "正在查询 RIPE Stat / IPinfo / IPwhois / DB-IP / ProxyCheck / Scamalytics..."

    local ripe_net="" ripe_rir="" ipinfo_w="" ipinfo_j="" ipwho_j="" dbip_j="" pcheck_j="" scam_html="" ptr_name="-"
    ripe_net=$(safe_curl "-${query_ver}" --max-time 12 "https://stat.ripe.net/data/network-info/data.json?resource=${query_ip}" 2>/dev/null || true)
    ripe_rir=$(safe_curl "-${query_ver}" --max-time 12 "https://stat.ripe.net/data/rir-stats-country/data.json?resource=${query_ip}" 2>/dev/null || true)
    if [[ -z "$ripe_rir" ]]; then
        sleep 1
        ripe_rir=$(safe_curl "-${query_ver}" --max-time 12 "https://stat.ripe.net/data/rir-stats-country/data.json?resource=${query_ip}" 2>/dev/null || true)
    fi
    ipinfo_w=$(safe_curl "-${query_ver}" --max-time 8 -H "Referer: https://ipinfo.io/" "https://ipinfo.io/widget/demo/${query_ip}" 2>/dev/null || true)
    [[ -z "$ipinfo_w" ]] && ipinfo_j=$(safe_curl "-${query_ver}" --max-time 8 "https://ipinfo.io/json" 2>/dev/null || true)
    ipwho_j=$(safe_curl "-${query_ver}" --max-time 8 "https://ipwho.is/${query_ip}" 2>/dev/null || true)
    dbip_j=$(safe_curl "-${query_ver}" --max-time 8 "https://api.db-ip.com/v2/free/${query_ip}" 2>/dev/null || true)
    pcheck_j=$(safe_curl "-${query_ver}" --max-time 8 "https://proxycheck.io/v2/${query_ip}?vpn=1&asn=1&risk=1" 2>/dev/null || true)
    scam_html=$(curl --proto '=https' --tlsv1.2 "-${query_ver}" -sL -A "$CHROME_UA" --max-time 8 "https://scamalytics.com/ip/${query_ip}" 2>/dev/null || true)

    if command -v dig >/dev/null 2>&1; then
        ptr_name=$(dig +short +time=2 +tries=1 -x "$query_ip" 2>/dev/null | head -n 1 || true)
        ptr_name="${ptr_name:-无 PTR}"
    fi

    local prefix asn_num asn_org asn_type comp_name comp_type geo_cc geo_city rir_cc native_label
    prefix=$(_jq_val "$ripe_net" '.data.prefix' "-")
    asn_num=$(_jq_val "$ripe_net" '.data.asns[0]' "-")
    rir_cc=$(_jq_val "$ripe_rir" '.data.located_resources[0].location' "-")

    if [[ -n "$ipinfo_w" ]]; then
        asn_org=$(_jq_val "$ipinfo_w" '.data.asn.name' "-")
        asn_type=$(_jq_val "$ipinfo_w" '.data.asn.type' "-")
        comp_name=$(_jq_val "$ipinfo_w" '.data.company.name' "-")
        comp_type=$(_jq_val "$ipinfo_w" '.data.company.type' "-")
        geo_cc=$(_jq_val "$ipinfo_w" '.data.country' "-")
        [[ "$prefix" == "-" ]] && prefix=$(_jq_val "$ipinfo_w" '.data.asn.route' "-")
        [[ "$asn_num" == "-" ]] && asn_num=$(_jq_val "$ipinfo_w" '.data.asn.asn' "-")
    else
        asn_org=$(_jq_val "$ipinfo_j" '.org' "-")
        asn_type="-"; comp_name="$asn_org"; comp_type="-"
        geo_cc=$(_jq_val "$ipinfo_j" '.country' "-")
    fi

    local ipwho_cc ipwho_city ipwho_isp dbip_cc dbip_city
    ipwho_cc=$(_jq_val "$ipwho_j" '.country_code' "-")
    ipwho_city=$(_jq_val "$ipwho_j" '.city' "-")
    ipwho_isp=$(_jq_val "$ipwho_j" '.connection.isp' "-")
    dbip_cc=$(_jq_val "$dbip_j" '.countryCode' "-")
    dbip_city=$(_jq_val "$dbip_j" '.city' "-")
    [[ "$geo_cc" == "-" ]] && geo_cc="$ipwho_cc"
    geo_city="${ipwho_city}"
    [[ "$geo_city" == "-" ]] && geo_city="$dbip_city"

    if [[ "$rir_cc" != "-" && "$geo_cc" != "-" ]]; then
        if [[ "${rir_cc^^}" == "${geo_cc^^}" ]]; then
            native_label="${C_GREEN}原生 IP (Native: ${rir_cc})${C_RESET}"
        else
            native_label="${C_YELLOW}广播 IP (Broadcast: RIR=${rir_cc} -> 使用地=${geo_cc})${C_RESET}"
        fi
    else
        native_label="未知 (RIR=${rir_cc}, Geo=${geo_cc})"
    fi

    local pc_type pc_proxy pc_risk pc_subnet
    pc_type=$(_jq_val "$pcheck_j" ".\"${query_ip}\".type" "-")
    pc_proxy=$(_jq_val "$pcheck_j" ".\"${query_ip}\".proxy" "-")
    pc_risk=$(_jq_val "$pcheck_j" ".\"${query_ip}\".risk" "-")
    pc_subnet=$(_jq_val "$pcheck_j" ".\"${query_ip}\".devices.subnet" "-")

    local scam_score scam_risk scam_disp
    scam_score=$(grep -oE '"score":"[0-9]+"' <<< "$scam_html" | head -n 1 | cut -d'"' -f4 || true)
    scam_risk=$(grep -oE '"risk":"[^"]+"' <<< "$scam_html" | head -n 1 | cut -d'"' -f4 || true)
    if [[ "$scam_score" =~ ^[0-9]+$ ]]; then
        if (( scam_score < 20 )); then
            scam_disp="${C_GREEN}${scam_score}/100 (${scam_risk:-low})${C_RESET}"
        elif (( scam_score < 50 )); then
            scam_disp="${C_YELLOW}${scam_score}/100 (${scam_risk:-medium})${C_RESET}"
        else
            scam_disp="${C_RED}${scam_score}/100 (${scam_risk:-high})${C_RESET}"
        fi
    else
        scam_disp="获取受限"
    fi

    local p_vpn p_proxy p_tor p_relay p_hosting
    p_vpn=$(_jq_val "$ipinfo_w" '.data.privacy.vpn' "-")
    p_proxy=$(_jq_val "$ipinfo_w" '.data.privacy.proxy' "-")
    p_tor=$(_jq_val "$ipinfo_w" '.data.privacy.tor' "-")
    p_relay=$(_jq_val "$ipinfo_w" '.data.privacy.relay' "-")
    p_hosting=$(_jq_val "$ipinfo_w" '.data.privacy.hosting' "-")

    local out_buf=""
    out_buf=$(
        {
            printf '%b\n' "${C_PINK}==================================================================${C_RESET}"
            printf '%b\n' "  ${C_BOLD}VPSToolBox IP 质量综合体检报告${C_RESET}   ($(date -u '+%Y-%m-%d %H:%M UTC'))"
            printf '%b\n' "${C_PINK}==================================================================${C_RESET}"
            printf '%b\n' "${C_CYAN}[1. 基础信息与原生判定]${C_RESET}"
            printf "  公网 IPv4 / IPv6 : %s / %s\n" "${ipv4:-无}" "${ipv6:-无}"
            printf "  自治系统 / 路由段: AS%s (%s) | %s\n" "${asn_num#AS}" "$asn_org" "$prefix"
            printf "  所属机构 / rDNS  : %s | PTR: %s\n" "$comp_name" "$ptr_name"
            printf "  地理位置         : %s (%s)\n" "$geo_cc" "$geo_city"
            printf "  IP 归属性质      : %b\n" "$native_label"
            echo ""
            printf '%b\n' "${C_CYAN}[2. 多库 IP 类型与地理交叉对比]${C_RESET}"
            printf "  %-14s %-16s %-16s %s\n" "数据源" "类型/属性" "地区" "运营商/备注"
            printf "  %-14s %-16s %-16s %s\n" "IPinfo" "${asn_type}/${comp_type}" "${geo_cc}" "${asn_org}"
            printf "  %-14s %-16s %-16s %s\n" "ProxyCheck" "${pc_type}" "-" "proxy=${pc_proxy}"
            printf "  %-14s %-16s %-16s %s\n" "IPwhois" "-" "${ipwho_cc}/${ipwho_city}" "${ipwho_isp}"
            printf "  %-14s %-16s %-16s %s\n" "DB-IP" "-" "${dbip_cc}/${dbip_city}" "-"
            printf "  %-14s %-16s %-16s %s\n" "RIPE RIR" "注册国" "${rir_cc}" "${prefix}"
            echo ""
            printf '%b\n' "${C_CYAN}[3. 欺诈风险评分]${C_RESET}"
            printf "  Scamalytics 欺诈分 : %b\n" "$scam_disp"
            printf "  ProxyCheck  风险分 : %s/100 (同段标记设备: %s)\n" "$pc_risk" "$pc_subnet"
            echo ""
            printf '%b\n' "${C_CYAN}[4. 安全风险因子]${C_RESET}"
            printf "  VPN: %b  |  Proxy: %b  |  Tor: %b  |  Relay: %b  |  机房(Hosting): %b\n" \
                "$(_bool_badge "$p_vpn")" "$(_bool_badge "$p_proxy")" "$(_bool_badge "$p_tor")" \
                "$(_bool_badge "$p_relay")" "$(_bool_badge "$p_hosting")"
            echo ""
            printf '%b\n' "${C_CYAN}[5. AI 与流媒体解锁状态]${C_RESET}"
            _run_unlock_matrix "$query_ver"
            echo ""
            printf '%b\n' "${C_CYAN}[6. 邮件黑名单 (DNSBL)]${C_RESET}"
            if _is_ipv4 "$ipv4"; then
                _run_dnsbl_concurrent "$ipv4"
            else
                echo "  无公网 IPv4，跳过 IPv4 DNSBL 核查。"
            fi
        }
    )

    printf '%s\n' "$out_buf"

    if (( AUTO_MODE == 0 )) || (( RUN_PORT25 == 1 )); then
        _run_port25_check
    fi

    if [[ -n "$OUTPUT_FILE" ]]; then
        sed -E 's/\x1B\[[0-9;]*[mK]//g' <<< "$out_buf" > "$OUTPUT_FILE"
        log_ok "IP 质量报告已保存至: ${OUTPUT_FILE}"
    fi
}

main
