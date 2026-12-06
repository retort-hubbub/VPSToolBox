#!/usr/bin/env bash
# Self-contained, privacy-first IP audit script for VPSToolBox.
# Strictly HTTPS-only, zero report uploads, zero credentialed streaming tokens,
# and opt-in only for TOS-sensitive probes (Port 25 / Media / AI).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
VTB_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=../lib/common.sh
source "${VTB_ROOT}/lib/common.sh"

OUTPUT_FILE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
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

_json_get() {
    local json="$1" key="$2"
    if command -v jq >/dev/null 2>&1; then
        printf '%s' "$json" | jq -r ".${key} // \"-\"" 2>/dev/null || echo "-"
    else
        printf '%s' "$json" | awk -F'"' -v k="$key" '{for(i=1;i<=NF;i++){if($i==k && $(i+1)~/:[[:space:]]*$/){print $(i+2); exit}}}' || echo "-"
    fi
}

_ensure_audit_deps() {
    local missing=()
    command -v curl >/dev/null 2>&1 || missing+=("curl")
    command -v jq >/dev/null 2>&1 || missing+=("jq")
    command -v dig >/dev/null 2>&1 || missing+=("dnsutils")
    if (( ${#missing[@]} > 0 )); then
        log_warn "建议安装官方 APT 工具以获得完整检测能力: ${missing[*]}"
        if [[ "${EUID}" -eq 0 ]]; then
            if confirm_action "是否从官方源安装 ${missing[*]}？" "Y"; then
                apt_install_safe "${missing[@]}" || true
            fi
        fi
    fi
}

_run_dnsbl_check() {
    local ipv4="$1"
    local dnsbl_file="${VTB_ROOT}/vendor/dnsbl.list"
    if [[ ! -f "$dnsbl_file" ]]; then
        log_warn "未找到本地 DNSBL 列表 (${dnsbl_file})，跳过黑名单检查。"
        return 0
    fi
    if ! command -v dig >/dev/null 2>&1; then
        log_warn "未安装 dig (dnsutils)，跳过本地 DNSBL 检查。"
        return 0
    fi
    local rev
    rev=$(awk -F. '{print $4"."$3"."$2"."$1}' <<< "$ipv4")
    log_info "正在查询本地权威 DNSBL 列表（直连 DNS，无第三方代理）..."
    local total=0 clean=0 listed=0 timeout_cnt=0
    local listed_zones=() zone res
    while IFS= read -r zone; do
        zone="${zone%%#*}"
        zone="${zone// /}"
        [[ -z "$zone" ]] && continue
        if [[ ! "$zone" =~ ^[a-zA-Z0-9.-]+$ ]]; then
            continue
        fi
        ((total++))
        res=$(dig +short +time=2 +tries=1 "${rev}.${zone}" A 2>/dev/null | head -n 1 || true)
        if [[ -z "$res" ]]; then
            ((clean++))
        elif [[ "$res" =~ ^127\.255\.255\. ]]; then
            # Spamhaus/public resolvers return 127.255.255.x on rate-limit/open-resolver error, not a listing
            ((timeout_cnt++))
        elif [[ "$res" =~ ^127\.0\.0\. ]]; then
            ((listed++))
            listed_zones+=("${zone}(${res})")
        else
            ((timeout_cnt++))
        fi
    done < "$dnsbl_file"

    echo "  DNSBL 统计: 总计 ${total} | 正常(Clean) ${clean} | 命中黑名单 ${listed} | 异常/限流 ${timeout_cnt}"
    if (( ${#listed_zones[@]} > 0 )); then
        log_warn "命中列表: ${listed_zones[*]}"
    fi
}

_run_port25_check() {
    echo ""
    log_warn "警告：部分云厂商（AWS/GCP/Azure/Vultr 等）封禁或严密监控 25 端口出站，探测 SMTP 可能触发商家反垃圾邮件告警。"
    confirm_action "确认执行有限的出站 TCP 25 端口连通性测试（最多 3 个目标，不绑定本地 25 端口）？" "N" || return 0
    local targets=("gmail-smtp-in.l.google.com" "smtp.mailgun.org" "mx3.qq.com")
    local host banner
    for host in "${targets[@]}"; do
        banner=$(timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/25" 2>/dev/null && head -n 1 <&3 | tr -d "\r\n"' _ "$host" 2>/dev/null || true)
        if [[ "$banner" == 220* ]]; then
            log_ok "25端口可达 -> ${host} (${banner:0:48})"
        else
            log_warn "25端口不可达/超时 -> ${host}"
        fi
    done
}

_http_status_only() {
    local ip_ver="$1" url="$2"
    curl --proto '=https' --tlsv1.2 "-${ip_ver}" -s -o /dev/null -w '%{http_code}' \
        --connect-timeout 6 --max-time 10 -L "$url" 2>/dev/null || echo "000"
}

_run_media_ai_check() {
    echo ""
    log_warn "提示：流媒体与 AI 接口检测仅使用无凭据公开页面只读请求（绝不拉取第三方 cookies/token），但仍可能符合部分平台风控特征。"
    confirm_action "确认执行轻量级流媒体与 AI 连通性检查？" "N" || return 0
    local ip_ver="$1"
    local nf_orig nf_all yt_body openai_code chatgpt_code
    nf_orig=$(_http_status_only "$ip_ver" "https://www.netflix.com/title/81280792")
    nf_all=$(_http_status_only "$ip_ver" "https://www.netflix.com/title/70143836")
    if [[ "$nf_all" == "200" ]]; then
        echo "  Netflix     : 完整解锁 (非自制剧返回 200)"
    elif [[ "$nf_orig" == "200" ]]; then
        echo "  Netflix     : 仅自制剧 (81280792 返回 200, 70143836 返回 ${nf_all})"
    else
        echo "  Netflix     : 不可用或受限 (HTTP ${nf_orig}/${nf_all})"
    fi

    yt_body=$(safe_curl "-${ip_ver}" --max-time 10 "https://www.youtube.com/premium" 2>/dev/null || true)
    if [[ -n "$yt_body" ]]; then
        local yt_region=""
        yt_region=$(grep -oE '"countryCode":"[A-Z]{2}"' <<< "$yt_body" | head -n1 | cut -d'"' -f4 || true)
        if grep -q "YouTube Premium is not available in your country" <<< "$yt_body"; then
            echo "  YouTube     : Premium 不可用"
        else
            echo "  YouTube     : 可访问 (检测地区: ${yt_region:-未知})"
        fi
    else
        echo "  YouTube     : 连接失败"
    fi

    openai_code=$(curl --proto '=https' --tlsv1.2 "-${ip_ver}" -s -o /dev/null -w '%{http_code}' \
        --connect-timeout 6 --max-time 10 "https://api.openai.com/v1/models" 2>/dev/null || echo "000")
    chatgpt_code=$(_http_status_only "$ip_ver" "https://chatgpt.com")
    echo "  OpenAI API  : HTTP ${openai_code} (401=IP允许访问/缺Key, 403=地区或WAF拦截)"
    echo "  ChatGPT Web : HTTP ${chatgpt_code} (200=可直达, 403=WAF/地区拦截)"
}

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

main() {
    safe_clear
    printf '%b\n' "${C_PINK}=== 隐私优先 IP 质量本地体检 ===${C_RESET}"
    echo "安全与隐私承诺："
    echo "  • 100% 本地展示，绝不上传报告或 IP 到任何第三方统计/分享站点。"
    echo "  • 全部网络请求强制使用 HTTPS (TLS 1.2+)。"
    echo "  • 即将查询的公共元数据接口: https://ipinfo.io/json , https://api.ip.sb/geoip , https://ipwho.is/"
    echo ""
    confirm_action "同意发起上述 HTTPS 查询并开始本地检测吗？" "Y" || return 0

    _ensure_audit_deps

    local report=""
    local ipv4="" ipv6="" ipinfo_json="" ipsb_json="" ipwho_json=""
    ipv4=$(_resolve_public_ip 4 "https://api.ipify.org" "https://ipv4.icanhazip.com" "https://api.ip.sb/ip" || true)
    ipv6=$(_resolve_public_ip 6 "https://api6.ipify.org" "https://ipv6.icanhazip.com" "https://api.ip.sb/ip" || true)

    report+="================ VPSToolBox 本地 IP 审计报告 ================\n"
    report+="检测时间: $(date -u '+%Y-%m-%d %H:%M:%S UTC')\n"
    report+="公网 IPv4: ${ipv4:-未检测到}\n"
    report+="公网 IPv6: ${ipv6:-未检测到}\n"

    local query_ip="" query_ver=""
    if _is_ipv4 "$ipv4"; then
        query_ip="$ipv4"; query_ver="4"
    elif _is_ipv6 "$ipv6"; then
        query_ip="$ipv6"; query_ver="6"
    fi

    if [[ -n "$query_ip" ]]; then
        ipinfo_json=$(safe_curl "-${query_ver}" --max-time 8 "https://ipinfo.io/json" 2>/dev/null || true)
        ipsb_json=$(safe_curl "-${query_ver}" --max-time 8 "https://api.ip.sb/geoip" 2>/dev/null || true)
        ipwho_json=$(safe_curl "-${query_ver}" --max-time 8 "https://ipwho.is/${query_ip}" 2>/dev/null || true)

        report+="\n--- IP 元数据 (本地汇总, IPv${query_ver}) ---\n"
        if [[ -n "$ipinfo_json" ]]; then
            report+="  [ipinfo.io] ASN/Org : $(_json_get "$ipinfo_json" "org")\n"
            report+="  [ipinfo.io] 位置    : $(_json_get "$ipinfo_json" "country") / $(_json_get "$ipinfo_json" "region") / $(_json_get "$ipinfo_json" "city")\n"
        fi
        if [[ -n "$ipsb_json" ]]; then
            report+="  [ip.sb]     ASN     : AS$(_json_get "$ipsb_json" "asn") ($(_json_get "$ipsb_json" "asn_organization"))\n"
            report+="  [ip.sb]     国家/地区: $(_json_get "$ipsb_json" "country") ($(_json_get "$ipsb_json" "country_code"))\n"
        fi
        if [[ -n "$ipwho_json" ]]; then
            report+="  [ipwho.is]  ISP     : $(_json_get "$ipwho_json" "connection.isp")\n"
            report+="  [ipwho.is]  Type    : $(_json_get "$ipwho_json" "type") | Hosting/Proxy: $(_json_get "$ipwho_json" "security.hosting") / $(_json_get "$ipwho_json" "security.proxy")\n"
        fi
    fi

    printf '%b' "$report"

    if _is_ipv4 "$ipv4"; then
        echo ""
        _run_dnsbl_check "$ipv4"
    else
        echo ""
        log_info "未检测到有效公网 IPv4，跳过 IPv4 DNSBL 黑名单检查。"
    fi

    _run_port25_check
    if _is_ipv4 "$ipv4"; then
        _run_media_ai_check 4
    elif _is_ipv6 "$ipv6"; then
        _run_media_ai_check 6
    fi

    if [[ -n "$OUTPUT_FILE" ]]; then
        printf '%b\n' "$report" > "$OUTPUT_FILE"
        log_ok "基础报告已保存至本地文件: ${OUTPUT_FILE}"
    fi
}

main
