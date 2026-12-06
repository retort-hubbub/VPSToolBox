#!/usr/bin/env bash
# Self-contained, clean-room IP quality & unlock audit for VPSToolBox.
# Strictly HTTPS-only, zero report uploads, rich 72-column UI with auto-archiving.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
VTB_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=../lib/common.sh
source "${VTB_ROOT}/lib/common.sh"
# shellcheck source=../lib/ui.sh
source "${VTB_ROOT}/lib/ui.sh"

AUTO_MODE=0
RUN_PORT25=0
NO_SAVE=0
OUTPUT_FILE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --auto)    AUTO_MODE=1; shift ;;
        --port25)  RUN_PORT25=1; shift ;;
        --no-save) NO_SAVE=1; shift ;;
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

_type_badge() {
    local raw="${1,,}"
    case "$raw" in
        isp|residential)   ui_badge green " 住宅 " ;;
        business|commercial) ui_badge cyan " 商业 " ;;
        hosting|datacenter) ui_badge yellow " 机房 " ;;
        vpn|proxy)         ui_badge red " VPN " ;;
        -)                 printf '%-6s' "-" ;;
        *)                 ui_badge gray " ${1} " ;;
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
        printf "  %bDNSBL 黑名单:%b 跳过（缺少列表或 dig）\n" "$C_CYAN" "$C_RESET"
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
        'out=$(dig +noall +answer +time=2 +tries=1 "$1.$2" A 2>/dev/null); rc=$?; res=$(awk "\$4==\"A\"{print \$5; exit}" <<< "$out"); if (( rc != 0 )); then printf "%s|__TIMEOUT__\n" "$2"; else printf "%s|%s\n" "$2" "$res"; fi' _ "$rev" 2>/dev/null || true)

    local total=0 clean=0 listed=0 skip_cnt=0 err_cnt=0
    local listed_zones=() z r
    while IFS='|' read -r z r; do
        [[ -z "$z" ]] && continue
        total=$((total + 1))
        if [[ -z "$r" ]]; then
            clean=$((clean + 1))
        elif [[ "$r" == "__TIMEOUT__" ]]; then
            err_cnt=$((err_cnt + 1))
        elif [[ "$r" =~ ^127\.255\.255\. ]]; then
            skip_cnt=$((skip_cnt + 1))
        elif [[ "$r" =~ ^127\.0\.0\. ]]; then
            listed=$((listed + 1))
            listed_zones+=("${z}(${r})")
        else
            err_cnt=$((err_cnt + 1))
        fi
    done <<< "$results"

    local list_col="$C_GREEN"
    (( listed > 0 )) && list_col="$C_RED"
    printf "  %bDNSBL 黑名单:%b  库总数 %b%d%b  |  正常 %b%d%b  |  命中黑名单 %b%d%b  |  跳过 %d  |  超时 %d\n" \
        "$C_CYAN" "$C_RESET" "$C_GREEN" "$total" "$C_RESET" "$C_GREEN" "$clean" "$C_RESET" "$list_col" "$listed" "$C_RESET" "$skip_cnt" "$err_cnt"
    if (( ${#listed_zones[@]} > 0 )); then
        printf "  %b命中列表:%b      %s\n" "$C_RED" "$C_RESET" "${listed_zones[*]}"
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
            printf "  %-30s %b\n" "$host" "$(ui_badge green " 25端口可达 ")"
        else
            printf "  %-30s %b\n" "$host" "$(ui_badge red " 25端口受限 ")"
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
        gemini_st="$(ui_badge green ' 解锁 ')"
    else
        gemini_st="$(ui_badge red ' 受限 ')"
    fi

    gsearch_probe=$(_http_probe "$ver" "https://www.google.com/search?q=test")
    gsearch_code="${gsearch_probe%%|*}"
    gsearch_url="${gsearch_probe#*|}"
    if [[ "$gsearch_code" == "200" && "$gsearch_url" != *"/sorry/"* ]]; then
        google_st="$(ui_badge green ' 免验证码 ')"
    elif [[ "$gsearch_code" == "429" || "$gsearch_url" == *"/sorry/"* ]]; then
        google_st="$(ui_badge yellow " 触发验证码(${gsearch_code}) ")"
    else
        google_st="$(ui_badge gray " 异常(${gsearch_code}) ")"
    fi

    nf_orig_hdr=$(curl --proto '=https' --tlsv1.2 "-${ver}" -s -i -A "$CHROME_UA" --max-time 8 "https://www.netflix.com/title/81280792" 2>/dev/null || true)
    nf_orig_code=$(awk 'NR==1{print $2}' <<< "$nf_orig_hdr")
    nf_all_probe=$(_http_probe "$ver" "https://www.netflix.com/title/70143836")
    nf_all_code="${nf_all_probe%%|*}"
    nf_region=$(grep -i '^x-originating-url:' <<< "$nf_orig_hdr" | grep -oE '/[a-z]{2}/title/' | tr -d '/' | sed 's/title//' | tr '[:lower:]' '[:upper:]' || true)
    [[ -z "$nf_region" ]] && nf_region=$(grep -oE '/[a-z]{2}/title/' <<< "${nf_all_probe#*|}" | tr -d '/' | sed 's/title//' | tr '[:lower:]' '[:upper:]' || true)
    nf_region="${nf_region:-US}"
    if [[ "$nf_all_code" == "200" ]]; then
        nf_st="$(ui_badge green ' 完整解锁 ') [${nf_region}]"
    elif [[ "$nf_orig_code" == "200" ]]; then
        nf_st="$(ui_badge yellow ' 仅自制剧 ') [${nf_region}]"
    else
        nf_st="$(ui_badge red ' 不可用 ') (${nf_orig_code:-000}/${nf_all_code})"
    fi

    yt_body=$(curl --proto '=https' --tlsv1.2 "-${ver}" -s -L -A "$CHROME_UA" --max-time 8 "https://www.youtube.com/premium" 2>/dev/null || true)
    yt_cc=$(grep -oE '"countryCode":"[A-Z]{2}"' <<< "$yt_body" | head -n 1 | cut -d'"' -f4 || true)
    if grep -q "YouTube Premium is not available in your country" <<< "$yt_body"; then
        yt_st="$(ui_badge red ' 不可用 ') [${yt_cc:-N/A}]"
    elif [[ "$yt_cc" == "CN" ]]; then
        yt_st="$(ui_badge red ' 送中 ') [CN]"
    elif [[ -n "$yt_cc" ]]; then
        yt_st="$(ui_badge green ' 解锁 ') [${yt_cc}]"
    else
        yt_st="$(ui_badge gray ' 未知 ')"
    fi

    dp_probe=$(_http_probe "$ver" "https://www.disneyplus.com/")
    dp_code="${dp_probe%%|*}"
    dp_url="${dp_probe#*|}"
    if [[ "$dp_url" == *"unavailable"* ]]; then
        dp_st="$(ui_badge red ' 地区不可用 ')"
    elif [[ "$dp_code" == "200" ]]; then
        dp_st="$(ui_badge green ' 可访问 ')"
    else
        dp_st="$(ui_badge yellow " 受限(${dp_code}) ")"
    fi

    tt_body=$(curl --proto '=https' --tlsv1.2 "-${ver}" -s -L -A "$CHROME_UA" --max-time 8 "https://www.tiktok.com/" 2>/dev/null || true)
    tt_cc=$(grep -oE '"region":"[A-Z]{2}"' <<< "$tt_body" | head -n 1 | cut -d'"' -f4 || true)
    if [[ -n "$tt_cc" ]]; then
        tt_st="$(ui_badge green ' 解锁 ') [${tt_cc}]"
    else
        tt_st="$(ui_badge yellow ' 受限/未识别 ')"
    fi

    pv_body=$(curl --proto '=https' --tlsv1.2 "-${ver}" -s -L -A "$CHROME_UA" --max-time 8 "https://www.primevideo.com/" 2>/dev/null || true)
    pv_cc=$(grep -oE '"currentTerritory":"[A-Z]{2}"' <<< "$pv_body" | head -n 1 | cut -d'"' -f4 || true)
    if [[ -n "$pv_cc" ]]; then
        pv_st="$(ui_badge green ' 解锁 ') [${pv_cc}]"
    else
        pv_st="$(ui_badge yellow ' 受限/未识别 ')"
    fi

    sp_probe=$(_http_probe "$ver" "https://open.spotify.com/")
    sp_code="${sp_probe%%|*}"
    rd_probe=$(_http_probe "$ver" "https://www.reddit.com/")
    rd_code="${rd_probe%%|*}"
    wk_probe=$(_http_probe "$ver" "https://en.wikipedia.org/wiki/Main_Page")
    wk_code="${wk_probe%%|*}"

    local oai_st cld_st sp_st rd_st wk_st
    if [[ "$openai_code" == "401" && "$chatgpt_code" == "200" ]]; then
        oai_st="$(ui_badge green ' 全解锁 ') [${trace_loc:-?}]"
    elif [[ "$openai_code" == "401" ]]; then
        oai_st="$(ui_badge yellow ' 仅API ') [${trace_loc:-?}]"
    else
        oai_st="$(ui_badge red " 受限(${openai_code}/${chatgpt_code}) ") [${trace_loc:-?}]"
    fi
    if [[ "$claude_code" == "200" || "$claude_code" == "302" ]]; then
        cld_st="$(ui_badge green ' 可达 ')"
    else
        cld_st="$(ui_badge yellow " 受限(${claude_code}) ")"
    fi
    [[ "$sp_code" == "200" ]] && sp_st="$(ui_badge green ' 解锁 ')" || sp_st="$(ui_badge yellow " HTTP ${sp_code} ")"
    [[ "$rd_code" == "200" ]] && rd_st="$(ui_badge green ' 正常 ')" || rd_st="$(ui_badge yellow " 受限(${rd_code}) ")"
    [[ "$wk_code" == "200" ]] && wk_st="$(ui_badge green ' 正常 ')" || wk_st="$(ui_badge yellow " 超时(${wk_code}) ")"

    printf "  %b%-16s%b %b\n" "$C_CYAN" "OpenAI/ChatGPT:" "$C_RESET" "$oai_st"
    printf "  %b%-16s%b %b\n" "$C_CYAN" "Claude:"         "$C_RESET" "$cld_st"
    printf "  %b%-16s%b %b\n" "$C_CYAN" "Google Gemini:"  "$C_RESET" "$gemini_st"
    printf "  %b%-16s%b %b\n" "$C_CYAN" "Google 搜索:"    "$C_RESET" "$google_st"
    printf "  %b%-16s%b %b\n" "$C_CYAN" "Netflix:"        "$C_RESET" "$nf_st"
    printf "  %b%-16s%b %b\n" "$C_CYAN" "YouTube:"        "$C_RESET" "$yt_st"
    printf "  %b%-16s%b %b\n" "$C_CYAN" "Disney+:"        "$C_RESET" "$dp_st"
    printf "  %b%-16s%b %b\n" "$C_CYAN" "TikTok:"         "$C_RESET" "$tt_st"
    printf "  %b%-16s%b %b\n" "$C_CYAN" "Prime Video:"    "$C_RESET" "$pv_st"
    printf "  %b%-16s%b %b\n" "$C_CYAN" "Spotify:"        "$C_RESET" "$sp_st"
    printf "  %b%-16s%b %b\n" "$C_CYAN" "Reddit:"         "$C_RESET" "$rd_st"
    printf "  %b%-16s%b %b\n" "$C_CYAN" "Wikipedia:"      "$C_RESET" "$wk_st"
}

main() {
    trap ui_progress_stop EXIT INT TERM
    safe_clear
    if (( AUTO_MODE == 0 )); then
        ui_banner_head "IP质量体检"
        echo "说明：全部查询通过 HTTPS 在本地完成，测试结果自动保存至本地日志目录。"
        confirm_action "确认开始检测吗？" "Y" || return 0
    fi

    _ensure_audit_deps

    local ipv4="" ipv6=""
    ui_progress_start "正在探测公网 IP 与多库数据..."
    ipv4=$(_resolve_public_ip 4 "https://api.ipify.org" "https://ipv4.icanhazip.com" "https://api.ip.sb/ip" || true)
    ipv6=$(_resolve_public_ip 6 "https://api6.ipify.org" "https://ipv6.icanhazip.com" "https://api.ip.sb/ip" || true)

    local query_ip="" query_ver=""
    if _is_ipv4 "$ipv4"; then
        query_ip="$ipv4"; query_ver="4"
    elif _is_ipv6 "$ipv6"; then
        query_ip="$ipv6"; query_ver="6"
    else
        ui_progress_stop
        log_err "未能获取有效公网 IPv4 或 IPv6 地址。"
        return 1
    fi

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
    ui_progress_stop

    local prefix asn_num asn_org asn_type comp_name comp_type geo_cc geo_city rir_cc native_badge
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
            native_badge="$(ui_badge green ' 原生IP ') (${rir_cc})"
        else
            native_badge="$(ui_badge yellow ' 广播IP ') (RIR=${rir_cc} -> ${geo_cc})"
        fi
    else
        native_badge="$(ui_badge gray ' 未知 ') (RIR=${rir_cc}, Geo=${geo_cc})"
    fi

    local pc_type pc_proxy pc_risk pc_subnet
    pc_type=$(_jq_val "$pcheck_j" ".\"${query_ip}\".type" "-")
    pc_proxy=$(_jq_val "$pcheck_j" ".\"${query_ip}\".proxy" "-")
    pc_risk=$(_jq_val "$pcheck_j" ".\"${query_ip}\".risk" "-")
    pc_subnet=$(_jq_val "$pcheck_j" ".\"${query_ip}\".devices.subnet" "-")

    local scam_score scam_risk
    scam_score=$(grep -oE '"score":"[0-9]+"' <<< "$scam_html" | head -n 1 | cut -d'"' -f4 || true)
    scam_risk=$(grep -oE '"risk":"[^"]+"' <<< "$scam_html" | head -n 1 | cut -d'"' -f4 || true)

    local p_vpn p_proxy p_tor p_relay p_hosting
    p_vpn=$(_jq_val "$ipinfo_w" '.data.privacy.vpn' "-")
    p_proxy=$(_jq_val "$ipinfo_w" '.data.privacy.proxy' "-")
    p_tor=$(_jq_val "$ipinfo_w" '.data.privacy.tor' "-")
    p_relay=$(_jq_val "$ipinfo_w" '.data.privacy.relay' "-")
    p_hosting=$(_jq_val "$ipinfo_w" '.data.privacy.hosting' "-")

    ui_progress_start "正在检测 AI 与流媒体解锁及 DNSBL..."
    local unlock_block dnsbl_block
    unlock_block=$(_run_unlock_matrix "$query_ver")
    if _is_ipv4 "$ipv4"; then
        dnsbl_block=$(_run_dnsbl_concurrent "$ipv4")
    else
        dnsbl_block="  无公网 IPv4，跳过 IPv4 DNSBL 核查。"
    fi
    ui_progress_stop

    local out_buf=""
    out_buf=$(
        {
            ui_banner_head "IP质量体检报告：${query_ip}"
            ui_section "一、基础信息"
            printf "  %b公网 IPv4/IPv6:%b  %b%s / %s%b\n" "$C_CYAN" "$C_RESET" "$C_GREEN" "${ipv4:-无}" "${ipv6:-无}" "$C_RESET"
            printf "  %b自治系统(ASN):%b  %bAS%s (%s)%b  |  %s\n" "$C_CYAN" "$C_RESET" "$C_GREEN" "${asn_num#AS}" "$asn_org" "$C_RESET" "$prefix"
            printf "  %b使用机构/rDNS:%b  %b%s%b  |  PTR: %s\n" "$C_CYAN" "$C_RESET" "$C_GREEN" "$comp_name" "$C_RESET" "$ptr_name"
            printf "  %b地理位置:%b       %b%s (%s)%b\n" "$C_CYAN" "$C_RESET" "$C_GREEN" "$geo_cc" "$geo_city" "$C_RESET"
            printf "  %b原生/广播判定:%b  %b\n" "$C_CYAN" "$C_RESET" "$native_badge"

            ui_section "二、IP类型属性"
            printf "  %b%-14s %-13s %-13s %-12s %s%b\n" "$C_CYAN" "数据库" "使用类型" "公司类型" "地区" "运营商/详情" "$C_RESET"
            printf "  %-14s %b  %b  %-12s %s\n" "IPinfo" "$(_type_badge "$asn_type")" "$(_type_badge "$comp_type")" "$geo_cc" "$asn_org"
            printf "  %-14s %b  %-13s %-12s %s\n" "ProxyCheck" "$(_type_badge "$pc_type")" "-" "-" "proxy=${pc_proxy}"
            printf "  %-14s %-13s %-13s %-12s %s\n" "IPwhois" "-" "-" "${ipwho_cc}/${ipwho_city}" "$ipwho_isp"
            printf "  %-14s %-13s %-13s %-12s %s\n" "DB-IP" "-" "-" "${dbip_cc}/${dbip_city}" "-"
            printf "  %-14s %-13s %-13s %-12s %s\n" "RIPE RIR" "注册国" "-" "$rir_cc" "$prefix"

            ui_section "三、风险评分"
            ui_risk_scale_header
            ui_risk_bar "Scamalytics" "${scam_score:-N/A}" 20 60 100 "${scam_risk:-}"
            local pc_label="low"
            if [[ "$pc_risk" =~ ^[0-9]+$ ]]; then
                (( pc_risk >= 66 )) && pc_label="high (同段设备:${pc_subnet})" || { (( pc_risk >= 33 )) && pc_label="medium (同段设备:${pc_subnet})" || pc_label="low (同段设备:${pc_subnet})"; }
            fi
            ui_risk_bar "ProxyCheck" "${pc_risk:-N/A}" 33 66 100 "$pc_label"

            ui_section "四、安全风险因子"
            printf "  %b%-14s %-10s %-10s %-10s %-10s %s%b\n" "$C_CYAN" "数据源" "VPN" "代理" "Tor" "中继" "机房" "$C_RESET"
            printf "  %-14s %b     %b     %b     %b     %b\n" "IPinfo" \
                "$(ui_factor_badge "$p_vpn")" "$(ui_factor_badge "$p_proxy")" "$(ui_factor_badge "$p_tor")" \
                "$(ui_factor_badge "$p_relay")" "$(ui_factor_badge "$p_hosting")"
            printf "  %-14s %b     %b     %-10s %-10s %s\n" "ProxyCheck" \
                "$(ui_factor_badge "$([[ "${pc_type,,}" == "vpn" ]] && echo true || echo false)")" \
                "$(ui_factor_badge "$pc_proxy")" "-" "-" "-"

            ui_section "五、流媒体及AI服务解锁状态"
            printf '%s\n' "$unlock_block"

            ui_section "六、邮局与黑名单检测"
            printf '%s\n' "$dnsbl_block"
            ui_banner_tail
        }
    )

    printf '%s\n' "$out_buf"

    if (( AUTO_MODE == 0 )) || (( RUN_PORT25 == 1 )); then
        _run_port25_check
    fi

    if (( NO_SAVE == 0 )); then
        vtb_save_report "ip_quality" "$out_buf"
    fi

    if [[ -n "$OUTPUT_FILE" ]]; then
        _ui_strip_ansi "$out_buf" > "$OUTPUT_FILE"
        log_ok "报告已额外导出至: ${OUTPUT_FILE}"
    fi
}

main
