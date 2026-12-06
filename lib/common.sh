#!/usr/bin/env bash
# Common utilities, security wrappers, and configuration helpers for VPSToolBox.
# shellcheck disable=SC2034

if [[ -n "${_VTB_COMMON_LOADED:-}" ]]; then
    return 0
fi
readonly _VTB_COMMON_LOADED=1

readonly VTB_VERSION="1.0.0"

# Colors
readonly C_RESET='\033[0m'
readonly C_GREEN='\033[0;32m'
readonly C_RED='\033[0;31m'
readonly C_YELLOW='\033[0;33m'
readonly C_CYAN='\033[0;36m'
readonly C_PINK='\033[38;5;218m'
readonly C_BOLD='\033[1m'

VTB_APT_UPDATED="${VTB_APT_UPDATED:-0}"
CONSENT_ACCEPTED="${CONSENT_ACCEPTED:-false}"

log_info() {
    printf '%b\n' "${C_CYAN}[INFO]${C_RESET} $*"
}

log_ok() {
    printf '%b\n' "${C_GREEN}[OK]${C_RESET} $*"
}

log_warn() {
    printf '%b\n' "${C_YELLOW}[WARN]${C_RESET} $*" >&2
}

log_err() {
    printf '%b\n' "${C_RED}[ERR]${C_RESET} $*" >&2
}

safe_clear() {
    if [[ -t 1 ]] && command -v clear >/dev/null 2>&1; then
        clear 2>/dev/null || true
    fi
}

pause_return() {
    printf '\n%b' "${C_GREEN}按任意键返回...${C_RESET}"
    read -n 1 -s -r -p "" || true
    printf '\n'
}

require_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        log_err "此操作需要 root 权限，请使用 sudo 或 root 用户运行。"
        return 1
    fi
    return 0
}

check_debian_ubuntu() {
    if [[ ! -r /etc/os-release ]]; then
        log_warn "无法读取 /etc/os-release，无法确认系统发行版。"
        return 1
    fi
    local os_id="" os_like=""
    os_id=$(awk -F= '/^ID=/{gsub(/"/,"",$2); print tolower($2); exit}' /etc/os-release)
    os_like=$(awk -F= '/^ID_LIKE=/{gsub(/"/,"",$2); print tolower($2); exit}' /etc/os-release)
    if [[ "$os_id" == "debian" || "$os_id" == "ubuntu" || "$os_like" == *debian* || "$os_like" == *ubuntu* ]]; then
        return 0
    fi
    log_warn "检测到当前系统为 ${os_id:-unknown}，本工具主要针对 Debian / Ubuntu 设计，部分功能可能不兼容。"
    return 1
}

confirm_action() {
    local prompt="${1:-确认继续？}"
    local default_choice="${2:-N}"
    local reply=""
    if [[ "$default_choice" =~ ^[Yy]$ ]]; then
        read -r -p "${prompt} [Y/n]: " reply || return 1
        reply="${reply:-Y}"
    else
        read -r -p "${prompt} [y/N]: " reply || return 1
        reply="${reply:-N}"
    fi
    [[ "$reply" =~ ^[Yy]$ ]]
}

# Strictly HTTPS-only curl wrapper; rejects plaintext HTTP URLs.
safe_curl() {
    local arg
    for arg in "$@"; do
        if [[ "$arg" =~ ^http:// ]]; then
            log_err "安全策略拦截：禁止使用明文 HTTP 请求 (${arg})，仅允许 HTTPS。"
            return 1
        fi
    done
    if ! command -v curl >/dev/null 2>&1; then
        log_err "未找到 curl，请先安装 curl。"
        return 1
    fi
    curl --proto '=https' --tlsv1.2 --fail --silent --show-error --location \
        --connect-timeout 10 --max-time 60 "$@"
}

verify_sha256() {
    local file_path="$1"
    local expected_sha="$2"
    if [[ ! -f "$file_path" ]]; then
        log_err "校验失败：文件不存在 (${file_path})"
        return 1
    fi
    if [[ ! "$expected_sha" =~ ^[a-fA-F0-9]{64}$ ]]; then
        log_err "校验失败：无效的 SHA256 预期值。"
        return 1
    fi
    local actual_sha=""
    actual_sha=$(sha256sum "$file_path" | awk '{print tolower($1)}')
    expected_sha="${expected_sha,,}"
    if [[ "$actual_sha" != "$expected_sha" ]]; then
        log_err "SHA256 校验失败！"
        log_err "  预期: ${expected_sha}"
        log_err "  实际: ${actual_sha}"
        return 1
    fi
    log_ok "SHA256 校验通过 (${actual_sha:0:16}...)"
    return 0
}

# Verify file permissions before sourcing as root to prevent local tampering.
safe_source() {
    local target="$1"
    if [[ ! -f "$target" || -L "$target" ]]; then
        log_err "拒绝加载：目标不是普通文件 (${target})"
        return 1
    fi
    local mode="" owner=""
    mode=$(stat -c '%a' "$target" 2>/dev/null) || {
        log_err "无法获取文件权限 (${target})"
        return 1
    }
    owner=$(stat -c '%u' "$target" 2>/dev/null) || return 1
    # Check group/other write bits (2,3,6,7 in octal digit 2 or 3)
    local g_digit="${mode: -2:1}"
    local o_digit="${mode: -1:1}"
    if (( (10#$g_digit & 2) != 0 || (10#$o_digit & 2) != 0 )); then
        log_err "安全拦截：文件权限不安全 (${mode})，禁止以可写权限加载 (${target})"
        return 1
    fi
    if [[ "${EUID}" -eq 0 && "$owner" != "0" ]]; then
        log_warn "注意：以 root 运行但文件 ${target} 所有者 UID=${owner}（建议通过 install.sh 安装到 /opt/vpstoolbox）。"
    fi
    # shellcheck source=/dev/null
    source "$target"
}

get_config_file() {
    if [[ "${EUID}" -eq 0 ]]; then
        printf '%s\n' "/etc/vpstoolbox/config"
    else
        printf '%s\n' "${HOME}/.config/vpstoolbox/config"
    fi
}

load_config() {
    local cfg
    cfg=$(get_config_file)
    if [[ -f "$cfg" && ! -L "$cfg" ]]; then
        local val=""
        val=$(awk -F= '/^CONSENT_ACCEPTED=/{print $2; exit}' "$cfg" 2>/dev/null || true)
        if [[ "$val" == "true" ]]; then
            CONSENT_ACCEPTED="true"
        fi
    fi
}

save_config() {
    local cfg cfg_dir
    cfg=$(get_config_file)
    cfg_dir=$(dirname "$cfg")
    mkdir -p "$cfg_dir"
    chmod 0700 "$cfg_dir"
    printf 'CONSENT_ACCEPTED=%s\n' "${CONSENT_ACCEPTED}" > "$cfg"
    chmod 0600 "$cfg"
}

mark_apt_updated() {
    VTB_APT_UPDATED=1
}

apt_update_once() {
    require_root || return 1
    if [[ "${VTB_APT_UPDATED}" -eq 0 ]]; then
        log_info "正在刷新 APT 软件源索引..."
        apt-get update -y
        VTB_APT_UPDATED=1
    fi
}

apt_install_safe() {
    require_root || return 1
    apt_update_once || return 1
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$@"
}

get_active_ssh_ports() {
    local ports=""
    if command -v sshd >/dev/null 2>&1; then
        ports=$(sshd -T 2>/dev/null | awk '/^port /{print $2}' | sort -nu | tr '\n' ',' | sed 's/,$//' || true)
    fi
    if [[ -z "$ports" ]]; then
        ports=$(grep -hE '^[[:space:]]*Port[[:space:]]+[0-9]+' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null \
            | awk '{print $2}' | sort -nu | tr '\n' ',' | sed 's/,$//' || true)
    fi
    printf '%s\n' "${ports:-22}"
}

get_system_arch() {
    local arch=""
    arch=$(uname -m)
    case "$arch" in
        x86_64|amd64) printf '%s\n' "amd64" ;;
        aarch64|arm64) printf '%s\n' "arm64" ;;
        *) printf '%s\n' "$arch" ;;
    esac
}
