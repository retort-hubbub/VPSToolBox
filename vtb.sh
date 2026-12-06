#!/usr/bin/env bash
# VPSToolBox main entrypoint.

set -uo pipefail

VTB_SOURCE="$(readlink -f "${BASH_SOURCE[0]}")"
VTB_ROOT="$(cd "$(dirname "${VTB_SOURCE}")" && pwd)"
export VTB_ROOT

# shellcheck source=lib/common.sh
source "${VTB_ROOT}/lib/common.sh" || exit 1
safe_source "${VTB_ROOT}/lib/ui.sh" || exit 1
safe_source "${VTB_ROOT}/lib/sysinfo.sh" || exit 1
safe_source "${VTB_ROOT}/modules/system.sh" || exit 1
safe_source "${VTB_ROOT}/modules/bench.sh" || exit 1
safe_source "${VTB_ROOT}/modules/tools.sh" || exit 1
safe_source "${VTB_ROOT}/modules/docker.sh" || exit 1
safe_source "${VTB_ROOT}/modules/wizard.sh" || exit 1

show_help() {
    cat <<EOF
VPSToolBox v${VTB_VERSION} - 安全加固版 VPS 运维工具箱

用法:
  vtb [选项]

选项:
  -h, --help       显示帮助信息并退出
  -v, --version    显示版本号并退出
      --sysinfo    打印离线本地系统信息面板并退出（无外联）
      --uninstall  安全卸载 VPSToolBox
EOF
}

vtb_uninstall() {
    safe_clear
    printf '%b\n' "${C_PINK}=== 卸载 VPSToolBox ===${C_RESET}"
    echo "此操作仅移除 VPSToolBox 自身程序文件，不影响已安装的 Docker、UFW、Fail2ban 等系统服务。"
    confirm_action "确认卸载 VPSToolBox 吗？" "N" || return 0

    if [[ -L /usr/local/bin/vtb || -f /usr/local/bin/vtb ]]; then
        rm -f /usr/local/bin/vtb 2>/dev/null || true
    fi
    if [[ -L /usr/local/bin/vpstoolbox || -f /usr/local/bin/vpstoolbox ]]; then
        rm -f /usr/local/bin/vpstoolbox 2>/dev/null || true
    fi
    if [[ -d /opt/vpstoolbox ]]; then
        rm -rf /opt/vpstoolbox 2>/dev/null || true
    fi
    if [[ -d /etc/vpstoolbox || -d "${HOME}/.config/vpstoolbox" ]]; then
        if confirm_action "是否同时删除本地授权配置目录 (/etc/vpstoolbox 或 ~/.config/vpstoolbox)？" "Y"; then
            rm -rf /etc/vpstoolbox "${HOME}/.config/vpstoolbox" 2>/dev/null || true
        fi
    fi
    log_ok "VPSToolBox 已安全卸载。"
    exit 0
}

ensure_user_consent() {
    load_config
    if [[ "$CONSENT_ACCEPTED" == "true" ]]; then
        return 0
    fi
    safe_clear
    printf '%b\n' "${C_PINK}欢迎使用 VPSToolBox v${VTB_VERSION}${C_RESET}"
    echo "使用说明："
    echo "  • 本工具基于 Debian/Ubuntu 官方 APT 源与 GitHub 官方发布渠道（HTTPS + 校验和）。"
    echo "  • 面板与测试结果默认仅在本地展示；修改系统配置前均会提示确认，建议提前做好快照备份。"
    printf '%b\n' "${C_PINK}===========================================${C_RESET}"
    if confirm_action "是否已阅读并同意继续使用？" "Y"; then
        CONSENT_ACCEPTED="true"
        save_config
        safe_clear
    else
        echo "已退出。"
        exit 1
    fi
}

vtb_menu() {
    ensure_user_consent
    while true; do
        safe_clear
        printf '%b\n' "${C_PINK}==================================================================${C_RESET}"
        printf '%b\n' "${C_PINK}  VPSToolBox 【v${VTB_VERSION}】   输入 vtb 或 vpstoolbox 快速启动${C_RESET}"
        show_sysinfo
        echo "1. 系统安全与运维管理 ->"
        echo "2. 性能与网络测试     ->"
        echo "3. 常用开源工具安装   ->"
        echo "4. Docker 管理        ->"
        printf '%b\n' "${C_PINK}------------------------------------------------------------------${C_RESET}"
        echo "9. 交互式初始化向导"
        echo "555. 卸载 VPSToolBox"
        echo "0. 退出"
        printf '%b\n' "${C_PINK}==================================================================${C_RESET}"
        read -r -p "请输入你的选择: " choice
        case "$choice" in
            1)   system_related_menu ;;
            2)   bench_menu ;;
            3)   tools_menu ;;
            4)   docker_manage_menu ;;
            9)   setup_wizard; pause_return ;;
            555) vtb_uninstall ;;
            0)   safe_clear; exit 0 ;;
            *)   log_warn "无效的输入!"; sleep 1 ;;
        esac
    done
}

case "${1:-}" in
    "")
        vtb_menu
        ;;
    -h|--help)
        show_help
        ;;
    -v|--version)
        printf 'VPSToolBox v%s\n' "${VTB_VERSION}"
        ;;
    --sysinfo)
        show_sysinfo
        ;;
    --uninstall)
        vtb_uninstall
        ;;
    *)
        log_err "无效参数: $1"
        show_help
        exit 1
        ;;
esac
