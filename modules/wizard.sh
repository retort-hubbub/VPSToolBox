#!/usr/bin/env bash
# Guided interactive initialization wizard for VPSToolBox.
# Replaces blind one-click optimization with explicit checklist opt-in.

if [[ -n "${_VTB_WIZARD_LOADED:-}" ]]; then
    return 0
fi
readonly _VTB_WIZARD_LOADED=1

_mark() {
    if [[ "$1" -eq 1 ]]; then
        printf '[x]'
    else
        printf '[ ]'
    fi
}

_tcp_mode_label() {
    case "$1" in
        conservative) printf '[保守]' ;;
        aggressive)   printf '[激进]' ;;
        *)            printf '[跳过]' ;;
    esac
}

setup_wizard() {
    require_root || return 1
    local w_update=1 w_bbr=1 w_tcp_mode="conservative" w_tz=1 w_swap=1 w_tools=1
    local w_ssh=0 w_sec=0 w_docker=0

    while true; do
        safe_clear
        printf '%b\n' "${C_PINK}=== 初始化向导 (交互式清单，所见即所得) ===${C_RESET}"
        echo "说明：默认仅勾选低风险基础项；高影响操作（SSH/防火墙/Docker）需您手动勾选确认。"
        echo ""
        printf '  1. %s 更新系统软件包 (apt update && upgrade)\n' "$(_mark "$w_update")"
        printf '  2. %s 启用 BBR 拥塞控制 (fq + bbr)\n' "$(_mark "$w_bbr")"
        printf '  3. %s 应用 TCP 调优策略（按 3 切换: 保守 -> 激进 -> 跳过）\n' "$(_tcp_mode_label "$w_tcp_mode")"
        printf '  4. %s 设置时区为 Asia/Shanghai\n' "$(_mark "$w_tz")"
        printf '  5. %s 自动按内存安全创建 /swapfile\n' "$(_mark "$w_swap")"
        printf '  6. %s 安装常用官方 APT 工具 (curl/tmux/btop/jq/mtr 等)\n' "$(_mark "$w_tools")"
        printf '  7. %s [高影响] SSH 安全加固（交互修改端口/导入公钥/禁用密码）\n' "$(_mark "$w_ssh")"
        printf '  8. %s [高影响] 启用 UFW 防火墙 + 安装 Fail2ban\n' "$(_mark "$w_sec")"
        printf '  9. %s [按需]   安装 Docker CE（官方 GPG 指纹校验）\n' "$(_mark "$w_docker")"
        echo ""
        echo "输入数字 (1-9) 切换状态；输入 r 开始执行；输入 0 返回主菜单"
        read -r -p "请输入指令: " cmd
        case "$cmd" in
            1) w_update=$((1 - w_update)) ;;
            2) w_bbr=$((1 - w_bbr)) ;;
            3)
                case "$w_tcp_mode" in
                    conservative) w_tcp_mode="aggressive" ;;
                    aggressive)   w_tcp_mode="off" ;;
                    *)            w_tcp_mode="conservative" ;;
                esac
                ;;
            4) w_tz=$((1 - w_tz)) ;;
            5) w_swap=$((1 - w_swap)) ;;
            6) w_tools=$((1 - w_tools)) ;;
            7) w_ssh=$((1 - w_ssh)) ;;
            8) w_sec=$((1 - w_sec)) ;;
            9) w_docker=$((1 - w_docker)) ;;
            r|R) break ;;
            0) return 0 ;;
            *) log_warn "无效输入"; sleep 1 ;;
        esac
    done

    confirm_action "确认按以上勾选清单开始执行初始化吗？" "N" || return 0

    if (( w_update == 1 )); then
        log_info "--- [1] 更新系统软件包 ---"
        apt_update_once
        DEBIAN_FRONTEND=noninteractive apt-get upgrade -y
    fi
    if (( w_bbr == 1 )); then
        log_info "--- [2] 启用 BBR ---"
        enable_bbr || true
    fi
    if [[ "$w_tcp_mode" == "conservative" || "$w_tcp_mode" == "aggressive" ]]; then
        log_info "--- [3] TCP 调优 (${w_tcp_mode}) ---"
        tcp_tune_apply "$w_tcp_mode" --auto
    fi
    if (( w_tz == 1 )); then
        log_info "--- [4] 设置时区为 Asia/Shanghai ---"
        timedatectl set-timezone Asia/Shanghai
        log_ok "时区已设置为 Asia/Shanghai。"
    fi
    if (( w_swap == 1 )); then
        log_info "--- [5] 自动创建安全 SWAP ---"
        swap_create_auto || true
    fi
    if (( w_tools == 1 )); then
        log_info "--- [6] 安装常用官方 APT 工具 ---"
        apt_install_safe curl wget nano unzip tar tmux iftop btop gdu fzf jq mtr-tiny git
    fi
    if (( w_ssh == 1 )); then
        log_info "--- [7] SSH 安全加固 ---"
        system_ssh_menu
    fi
    if (( w_sec == 1 )); then
        log_info "--- [8] UFW + Fail2ban 安全防护 ---"
        apt_install_safe ufw
        local ssh_ports p
        ssh_ports=$(get_active_ssh_ports)
        IFS=',' read -ra _ports_arr <<< "$ssh_ports"
        for p in "${_ports_arr[@]}"; do
            ufw allow "${p}/tcp" comment "VPSToolBox SSH"
        done
        ufw default deny incoming
        ufw default allow outgoing
        ufw --force enable
        system_fail2ban || true
    fi
    if (( w_docker == 1 )); then
        log_info "--- [9] 安装 Docker CE ---"
        docker_install
    fi

    echo ""
    log_ok "初始化向导所选任务已全部执行完成。"
    if [[ -f /var/run/reboot-required ]]; then
        log_warn "检测到 /var/run/reboot-required，建议在确认新 SSH 配置可登录后再重启系统。"
    fi
}
