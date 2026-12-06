#!/usr/bin/env bash
# System management, hardening, BBR, SWAP, SSH, Fail2ban, and UFW module.

if [[ -n "${_VTB_SYSTEM_LOADED:-}" ]]; then
    return 0
fi
readonly _VTB_SYSTEM_LOADED=1

# 1.1 Safe system update
system_update() {
    require_root || return 1
    check_debian_ubuntu || true
    log_info "正在刷新软件源..."
    apt-get update -y
    mark_apt_updated
    local upgradable=0
    upgradable=$(apt list --upgradable 2>/dev/null | grep -vc '^Listing' || true)
    log_info "当前可更新软件包数量: ${upgradable}"
    if (( upgradable == 0 )); then
        log_ok "系统已是最新状态。"
        return 0
    fi
    if confirm_action "是否执行 apt-get upgrade -y 更新上述软件包？" "Y"; then
        DEBIAN_FRONTEND=noninteractive apt-get upgrade -y
        log_ok "系统软件包更新完成。"
        if [[ -f /var/run/reboot-required ]]; then
            log_warn "检测到 /var/run/reboot-required（通常包含内核更新），建议在合适时机重启 VPS。"
        fi
    else
        log_info "已取消更新。"
    fi
}

# 1.2 Safe system cleanup (never truncates logs, never runs deborphan, never prunes Docker)
system_clean() {
    require_root || return 1
    local start_used end_used freed_kb
    start_used=$(df -k / | awk 'NR==2{print $3}')

    log_info "安全系统清理说明："
    echo "  • 本功能仅清理 APT 缓存、无用依赖与受控的 systemd journal 日志。"
    echo "  • 不会清空 /var/log 或用户目录中的 *.log 文件（保护安全审计线索）。"
    echo "  • 不会自动使用 deborphan，也不会清理 Docker 容器/镜像/卷（请在 Docker 管理菜单操作）。"
    echo ""

    log_info "正在预览可移除的孤立依赖 (apt-get autoremove --dry-run)..."
    apt-get autoremove --dry-run
    if confirm_action "确认执行 apt-get autoremove -y 吗？（将保留当前运行内核与最新内核）" "N"; then
        apt-get autoremove -y
    fi

    log_info "正在清理 APT 下载缓存 (autoclean / clean)..."
    apt-get autoclean -y
    apt-get clean -y

    if command -v journalctl >/dev/null 2>&1; then
        local retention=""
        read -r -p "清理 systemd journal 历史日志保留时长 (如 7d / 14d / 30d，输入 skip 跳过) [默认 14d]: " retention
        retention="${retention:-14d}"
        if [[ "$retention" == "skip" ]]; then
            log_info "已跳过 journal 日志清理。"
        elif [[ "$retention" =~ ^[0-9]+(d|h|m|s|w)$ ]]; then
            journalctl --vacuum-time="$retention"
        else
            log_warn "保留时长格式无效 (${retention})，已跳过 journal 清理。"
        fi
    fi

    if command -v systemd-tmpfiles >/dev/null 2>&1; then
        systemd-tmpfiles --clean 2>/dev/null || true
    fi

    end_used=$(df -k / | awk 'NR==2{print $3}')
    freed_kb=$((start_used - end_used))
    log_ok "安全清理完成，释放空间约 $((freed_kb / 1024)) MB。"
}

# 1.3 Selectable TCP tuning (Conservative vs Aggressive) & rollback
_apply_sysctl_file() {
    local conf="$1"
    local line key val
    while IFS= read -r line; do
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line// }" ]] && continue
        key="${line%%=*}"
        val="${line#*=}"
        key="${key// /}"
        val="${val#"${val%%[![:space:]]*}"}"
        val="${val%"${val##*[![:space:]]}"}"
        [[ -z "$key" || -z "$val" ]] && continue
        sysctl -w "${key}=${val}" >/dev/null 2>&1 || true
    done < "$conf"
}

_read_mem_total_mb() {
    local mb=""
    if command -v free >/dev/null 2>&1; then
        mb=$(free -m | awk '/^Mem:/{print $2}')
    elif [[ -r /proc/meminfo ]]; then
        mb=$(awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo)
    fi
    printf '%s\n' "${mb:-512}"
}

tcp_tune_apply() {
    require_root || return 1
    local profile="${1:-conservative}"
    local auto_mode="${2:-}"
    if [[ "$profile" == "--auto" ]]; then
        profile="conservative"
        auto_mode="--auto"
    fi
    if [[ "$profile" != "conservative" && "$profile" != "aggressive" ]]; then
        log_err "未知的 TCP 调优策略: ${profile}"
        return 1
    fi

    local mem_mb rmem_max wmem_max rmem_def wmem_def tcp_rmem_mid tcp_wmem_mid
    local conntrack_max somaxconn syn_backlog netdev_backlog nofile_limit
    local ssh_ports reserved_line="" tcp_mem_line="" extra_lines=""
    mem_mb=$(_read_mem_total_mb)

    ssh_ports=$(get_active_ssh_ports)
    local p reserved_list=""
    IFS=',' read -ra _ports_arr <<< "$ssh_ports"
    for p in "${_ports_arr[@]}"; do
        if [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 10000 && p <= 65000 )); then
            reserved_list="${reserved_list:+${reserved_list},}${p}"
        fi
    done
    if [[ -n "$reserved_list" ]]; then
        reserved_line="net.ipv4.ip_local_reserved_ports = ${reserved_list}"
    fi

    if [[ "$profile" == "conservative" ]]; then
        if (( mem_mb < 1024 )); then
            rmem_max=4194304; conntrack_max=65536; somaxconn=2048; nofile_limit=65536
        elif (( mem_mb < 4096 )); then
            rmem_max=8388608; conntrack_max=131072; somaxconn=4096; nofile_limit=65536
        else
            rmem_max=16777216; conntrack_max=262144; somaxconn=8192; nofile_limit=131072
        fi
        wmem_max="$rmem_max"
        rmem_def=262144
        wmem_def=262144
        tcp_rmem_mid=87380
        tcp_wmem_mid=65536
        syn_backlog="$somaxconn"
        netdev_backlog=8192

        log_info "策略: [保守/均衡] (物理内存 ${mem_mb} MB)"
        echo "  • rmem_max / wmem_max       = ${rmem_max} 字节"
        echo "  • nf_conntrack_max          = ${conntrack_max}"
        echo "  • somaxconn / max_syn_bl    = ${somaxconn}"
        echo "  • nofile 限制               = ${nofile_limit}"
        echo "  • tcp_mem                   = 保留内核默认自动管理（防 OOM）"
        echo "  • 临时端口范围              = 10000-65000"
        [[ -n "$reserved_line" ]] && echo "  • 保留端口 (SSH)            = ${reserved_list}"
    else
        if (( mem_mb < 1024 )); then
            log_warn "警告：当前物理内存仅 ${mem_mb} MB (< 1024 MB)，激进策略在大并发时存在 OOM 风险！"
            rmem_max=16777216; tcp_rmem_mid=131072; tcp_wmem_mid=131072
            conntrack_max=262144; nofile_limit=262144
        elif (( mem_mb < 4096 )); then
            rmem_max=33554432; tcp_rmem_mid=131072; tcp_wmem_mid=131072
            conntrack_max=524288; nofile_limit=524288
        else
            rmem_max=67108864; tcp_rmem_mid=262144; tcp_wmem_mid=262144
            conntrack_max=1048576; nofile_limit=1048576
        fi
        wmem_max="$rmem_max"
        rmem_def=1048576
        wmem_def=1048576
        somaxconn=16384
        syn_backlog=16384
        netdev_backlog=16384

        local total_pages tcp_low tcp_pressure tcp_high
        total_pages=$(( mem_mb * 256 ))
        tcp_low=$(( total_pages * 40 / 100 ))
        tcp_pressure=$(( total_pages * 60 / 100 ))
        tcp_high=$(( total_pages * 75 / 100 ))
        tcp_mem_line="net.ipv4.tcp_mem = ${tcp_low} ${tcp_pressure} ${tcp_high}"
        extra_lines=$(cat <<'EXTRA'
net.ipv4.tcp_notsent_lowat = 16384
net.ipv4.tcp_no_metrics_save = 1
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_max_tw_buckets = 65536
net.netfilter.nf_conntrack_tcp_timeout_established = 3600
fs.file-max = 1000000
EXTRA
)
        log_info "策略: [激进/高吞吐] (物理内存 ${mem_mb} MB，高 BDP + BBR 协同优化)"
        echo "  • rmem_max / wmem_max       = ${rmem_max} 字节 ($((rmem_max / 1048576)) MB)"
        echo "  • rmem_default/wmem_default = ${rmem_def} 字节"
        echo "  • tcp_mem (按内存比例页)    = ${tcp_low} ${tcp_pressure} ${tcp_high} (40%/60%/75%)"
        echo "  • tcp_notsent_lowat         = 16384 (降低 BBR 队列膨胀)"
        echo "  • nf_conntrack_max          = ${conntrack_max}"
        echo "  • somaxconn / max_syn_bl    = ${somaxconn}"
        echo "  • nofile 限制               = ${nofile_limit}"
        echo "  • 临时端口范围              = 10000-65000"
        [[ -n "$reserved_line" ]] && echo "  • 保留端口 (SSH)            = ${reserved_list}"
    fi

    if [[ "$auto_mode" != "--auto" ]]; then
        confirm_action "确认写入 /etc/sysctl.d/99-vtb-tcp-tune.conf 并立即应用吗？" "Y" || return 0
    fi

    cat > /etc/sysctl.d/99-vtb-tcp-tune.conf <<EOF
# Managed by VPSToolBox (RAM=${mem_mb}MB)
# VTB_TCP_PROFILE=${profile}
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_keepalive_time = 60
net.ipv4.tcp_keepalive_intvl = 10
net.ipv4.tcp_keepalive_probes = 6
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_syn_retries = 3
net.ipv4.tcp_synack_retries = 3
net.ipv4.tcp_max_syn_backlog = ${syn_backlog}
net.core.somaxconn = ${somaxconn}
net.ipv4.ip_local_port_range = 10000 65000
${reserved_line}
net.ipv4.tcp_mtu_probing = 1
net.core.rmem_default = ${rmem_def}
net.core.wmem_default = ${wmem_def}
net.core.rmem_max = ${rmem_max}
net.core.wmem_max = ${wmem_max}
net.ipv4.tcp_rmem = 4096 ${tcp_rmem_mid} ${rmem_max}
net.ipv4.tcp_wmem = 4096 ${tcp_wmem_mid} ${wmem_max}
${tcp_mem_line}
net.core.netdev_max_backlog = ${netdev_backlog}
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_sack = 1
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_window_scaling = 1
net.netfilter.nf_conntrack_max = ${conntrack_max}
${extra_lines}
EOF

    mkdir -p /etc/security/limits.d
    cat > /etc/security/limits.d/99-vtb-nofile.conf <<EOF
# Managed by VPSToolBox
* soft nofile ${nofile_limit}
* hard nofile ${nofile_limit}
root soft nofile ${nofile_limit}
root hard nofile ${nofile_limit}
EOF

    _apply_sysctl_file /etc/sysctl.d/99-vtb-tcp-tune.conf
    log_ok "TCP [${profile}] 调优配置已写入并尝试应用。"

    if [[ "$auto_mode" != "--auto" && "$profile" == "aggressive" ]]; then
        local cur_cc
        cur_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "")
        if [[ "$cur_cc" != "bbr" ]]; then
            if confirm_action "检测到尚未启用 BBR，激进缓冲建议配合 BBR 使用，是否现在启用 BBR？" "Y"; then
                enable_bbr || true
            fi
        fi
    fi
}

tcp_tune_show_status() {
    safe_clear
    printf '%b\n' "${C_PINK}=== 当前 TCP 调优状态与内核实时参数 ===${C_RESET}"
    local prof="未应用"
    if [[ -f /etc/sysctl.d/99-vtb-tcp-tune.conf ]]; then
        prof=$(awk -F= '/^# VTB_TCP_PROFILE=/{print $2; exit}' /etc/sysctl.d/99-vtb-tcp-tune.conf 2>/dev/null || echo "已应用")
    fi
    echo "当前配置策略: ${prof}"
    echo ""
    local key val
    for key in \
        net.ipv4.tcp_congestion_control \
        net.core.default_qdisc \
        net.core.rmem_max \
        net.core.wmem_max \
        net.ipv4.tcp_rmem \
        net.ipv4.tcp_wmem \
        net.ipv4.tcp_mem \
        net.ipv4.tcp_notsent_lowat \
        net.ipv4.ip_local_port_range \
        net.ipv4.ip_local_reserved_ports \
        net.core.somaxconn \
        net.netfilter.nf_conntrack_max
    do
        val=$(sysctl -n "$key" 2>/dev/null || echo "(不可用/未加载模块)")
        printf '  %-38s = %s\n' "$key" "$val"
    done
}

tcp_tune_rollback() {
    require_root || return 1
    rm -f /etc/sysctl.d/99-vtb-tcp-tune.conf /etc/security/limits.d/99-vtb-nofile.conf
    sysctl --system >/dev/null 2>&1 || true
    log_ok "已移除 VPSToolBox TCP 调优与文件描述符配置并重载内核参数。"
}

tcp_tune_menu() {
    while true; do
        safe_clear
        printf '%b\n' "${C_PINK}=== TCP 调优管理 ===${C_RESET}"
        echo "1. 应用保守/均衡 TCP 调优（低 OOM 风险，适合通用/小内存 VPS）"
        echo "2. 应用激进/高吞吐 TCP 调优（高 BDP 大缓冲 + 动态 tcp_mem + tcp_notsent_lowat）"
        echo "3. 查看当前 TCP 调优策略与实时内核参数"
        echo "4. 回滚并移除 TCP 调优配置"
        echo "0. 返回上级菜单"
        read -r -p "请选择 [0-4]: " sub
        case "$sub" in
            1) tcp_tune_apply conservative; pause_return ;;
            2) tcp_tune_apply aggressive; pause_return ;;
            3) tcp_tune_show_status; pause_return ;;
            4) tcp_tune_rollback; pause_return ;;
            0) return 0 ;;
            *) log_warn "无效选择"; sleep 1 ;;
        esac
    done
}

# 1.4 BBR enable / disable
_check_kernel_bbr() {
    local kver major minor
    kver=$(uname -r | cut -d- -f1)
    major=$(echo "$kver" | cut -d. -f1)
    minor=$(echo "$kver" | cut -d. -f2)
    [[ "$major" =~ ^[0-9]+$ && "$minor" =~ ^[0-9]+$ ]] || return 1
    (( major > 4 || (major == 4 && minor >= 9) ))
}

enable_bbr() {
    require_root || return 1
    local cur
    cur=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "")
    if [[ "$cur" == "bbr" ]]; then
        log_ok "BBR 已处于启用状态。"
        return 0
    fi
    if ! _check_kernel_bbr; then
        log_err "当前内核 ($(uname -r)) 低于 4.9，不支持 BBR。"
        return 1
    fi
    modprobe tcp_bbr 2>/dev/null || true
    cat > /etc/sysctl.d/99-vtb-bbr.conf <<'EOF'
# Managed by VPSToolBox
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
    _apply_sysctl_file /etc/sysctl.d/99-vtb-bbr.conf
    cur=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "")
    if [[ "$cur" == "bbr" ]]; then
        log_ok "BBR 启用成功 (fq + bbr)。"
    else
        log_err "BBR 启用失败，可能受限于 LXC/OpenVZ 容器权限或内核未编译 tcp_bbr。"
        return 1
    fi
}

disable_bbr() {
    require_root || return 1
    rm -f /etc/sysctl.d/99-vtb-bbr.conf
    sysctl -w net.ipv4.tcp_congestion_control=cubic >/dev/null 2>&1 || true
    sysctl --system >/dev/null 2>&1 || true
    log_ok "已移除 BBR 配置并恢复默认拥塞控制。"
}

bbr_menu() {
    while true; do
        safe_clear
        printf '%b\n' "${C_PINK}=== BBR 拥塞控制 ===${C_RESET}"
        echo "当前算法: $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '-')"
        echo "1. 启用 BBR (fq + bbr)"
        echo "2. 关闭 BBR 并恢复 cubic"
        echo "0. 返回上级菜单"
        read -r -p "请选择 [0-2]: " sub
        case "$sub" in
            1) enable_bbr; pause_return ;;
            2) disable_bbr; pause_return ;;
            0) return 0 ;;
            *) log_warn "无效选择"; sleep 1 ;;
        esac
    done
}

# 1.5 Timezone
system_timezone() {
    require_root || return 1
    safe_clear
    printf '%b\n' "${C_PINK}=== 时区设置 ===${C_RESET}"
    echo "当前时区: $(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || echo '-')"
    echo "1. UTC"
    echo "2. Asia/Shanghai"
    echo "3. Asia/Tokyo"
    echo "4. Asia/Singapore"
    echo "5. America/New_York"
    echo "6. Europe/London"
    echo "7. 自定义输入"
    echo "0. 取消"
    read -r -p "请选择 [0-7]: " tz_choice
    local target_tz=""
    case "$tz_choice" in
        1) target_tz="UTC" ;;
        2) target_tz="Asia/Shanghai" ;;
        3) target_tz="Asia/Tokyo" ;;
        4) target_tz="Asia/Singapore" ;;
        5) target_tz="America/New_York" ;;
        6) target_tz="Europe/London" ;;
        7) read -r -p "请输入合法时区名 (如 Europe/Berlin): " target_tz ;;
        0) return 0 ;;
        *) log_warn "无效输入"; return 1 ;;
    esac
    if ! grep -Fxq "$target_tz" <<< "$(timedatectl list-timezones 2>/dev/null || true)"; then
        log_err "无效时区: ${target_tz}"
        return 1
    fi
    timedatectl set-timezone "$target_tz"
    log_ok "系统时区已设置为: ${target_tz}"
}

# 1.6 Safe SWAP management
_create_swapfile_mb() {
    local swap_mb="$1"
    if [[ -d /proc/vz ]]; then
        log_err "检测到 OpenVZ 环境，不支持创建 swapfile。"
        return 1
    fi
    if [[ ! "$swap_mb" =~ ^[0-9]+$ ]] || (( swap_mb <= 0 )); then
        log_err "SWAP 大小必须是正整数（单位 MB）。"
        return 1
    fi
    local avail_mb fs_type
    avail_mb=$(df -m / | awk 'NR==2{print $4}')
    if (( avail_mb - swap_mb < 1024 )); then
        log_err "根分区可用空间不足 (${avail_mb} MB)，创建 ${swap_mb} MB 后将少于 1024 MB 安全余量。"
        return 1
    fi
    if grep -qx '/swapfile' <<< "$(swapon --show=NAME --noheadings 2>/dev/null || true)" || grep -q '[[:space:]]/swapfile[[:space:]]\|^/swapfile[[:space:]]' /etc/fstab 2>/dev/null; then
        log_err "检测到 /swapfile 已存在，请先删除旧 swapfile 再重新创建。"
        return 1
    fi

    fs_type=$(df -T / | awk 'NR==2{print $2}')
    log_info "根分区文件系统为 ${fs_type}，正在创建 ${swap_mb} MB /swapfile..."
    if [[ "$fs_type" == "btrfs" ]]; then
        truncate -s 0 /swapfile
        chattr +C /swapfile 2>/dev/null || true
        dd if=/dev/zero of=/swapfile bs=1M count="$swap_mb" status=progress
    else
        if ! fallocate -l "${swap_mb}M" /swapfile 2>/dev/null; then
            dd if=/dev/zero of=/swapfile bs=1M count="$swap_mb" status=progress
        fi
    fi

    chmod 0600 /swapfile
    mkswap /swapfile
    swapon /swapfile
    [[ ! -f /etc/fstab.vtb.bak ]] && cp -a /etc/fstab /etc/fstab.vtb.bak
    if ! grep -q '^/swapfile[[:space:]]' /etc/fstab 2>/dev/null; then
        printf '/swapfile none swap defaults 0 0\n' >> /etc/fstab
    fi
    log_ok "SWAP 创建并挂载成功。"
    swapon --show
}

swap_create_interactive() {
    require_root || return 1
    local swap_mb=""
    read -r -p "请输入需要创建的 SWAP 大小 (MB，建议 512~4096): " swap_mb
    _create_swapfile_mb "$swap_mb"
}

swap_create_auto() {
    require_root || return 1
    if grep -qx '/swapfile' <<< "$(swapon --show=NAME --noheadings 2>/dev/null || true)"; then
        log_info "/swapfile 已存在且已挂载，跳过创建。"
        return 0
    fi
    local mem_mb swap_mb
    mem_mb=$(_read_mem_total_mb)
    if (( mem_mb <= 2048 )); then
        swap_mb=$(( mem_mb * 2 ))
        (( swap_mb > 4096 )) && swap_mb=4096
    elif (( mem_mb <= 8192 )); then
        swap_mb=$mem_mb
    else
        swap_mb=8192
    fi
    _create_swapfile_mb "$swap_mb"
}

swap_delete() {
    require_root || return 1
    if [[ ! -f /swapfile ]] && ! grep -q '^/swapfile[[:space:]]' /etc/fstab 2>/dev/null; then
        log_warn "未发现 /swapfile。"
        return 0
    fi
    if grep -qx '/swapfile' <<< "$(swapon --show=NAME --noheadings 2>/dev/null || true)"; then
        swapoff /swapfile
    fi
    [[ ! -f /etc/fstab.vtb.bak ]] && cp -a /etc/fstab /etc/fstab.vtb.bak
    sed -i '\|^/swapfile[[:space:]]|d' /etc/fstab
    rm -f /swapfile
    log_ok "已安全关闭并删除 /swapfile（未影响其他 swap 分区）。"
}

system_swap_menu() {
    require_root || return 1
    while true; do
        safe_clear
        printf '%b\n' "${C_PINK}=== SWAP 虚拟内存管理 ===${C_RESET}"
        swapon --show 2>/dev/null || true
        echo ""
        echo "1. 创建 /swapfile"
        echo "2. 自动按内存大小创建 /swapfile"
        echo "3. 安全删除 /swapfile"
        echo "0. 返回上级菜单"
        read -r -p "请选择 [0-3]: " sub
        case "$sub" in
            1) swap_create_interactive; pause_return ;;
            2) swap_create_auto; pause_return ;;
            3) swap_delete; pause_return ;;
            0) return 0 ;;
            *) log_warn "无效选择"; sleep 1 ;;
        esac
    done
}

# 1.7 SSH Hardening (Drop-in config + sshd -t validation + rollback + zero persistent server key)
_ensure_sshd_dropin_ready() {
    mkdir -p /etc/ssh/sshd_config.d
    if [[ ! -f /etc/ssh/sshd_config.vtb.bak ]]; then
        cp -a /etc/ssh/sshd_config /etc/ssh/sshd_config.vtb.bak
    fi
    if ! grep -qE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config; then
        local tmp
        tmp=$(mktemp)
        printf 'Include /etc/ssh/sshd_config.d/*.conf\n' > "$tmp"
        cat /etc/ssh/sshd_config >> "$tmp"
        mv "$tmp" /etc/ssh/sshd_config
        chmod 0644 /etc/ssh/sshd_config
    fi
}

_reload_sshd_safe() {
    mkdir -p /run/sshd
    if ! sshd -t 2>/dev/null; then
        log_err "sshd -t 配置语法校验失败！"
        sshd -t || true
        return 1
    fi
    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        if systemctl is-active --quiet ssh.socket 2>/dev/null; then
            systemctl daemon-reload
            systemctl restart ssh.socket
        fi
        if grep -q '^ssh\.service' <<< "$(systemctl list-unit-files 2>/dev/null || true)"; then
            systemctl reload ssh || systemctl restart ssh
        else
            systemctl reload sshd || systemctl restart sshd
        fi
    elif command -v service >/dev/null 2>&1; then
        service ssh reload 2>/dev/null || service sshd reload 2>/dev/null || true
    else
        log_warn "未检测到运行的 systemd/service 管理器，已完成 sshd -t 校验，请手动重载 sshd。"
    fi
}

_open_port_in_local_firewall() {
    local port="$1"
    if command -v ufw >/dev/null 2>&1 && grep -q "^Status: active" <<< "$(ufw status 2>/dev/null || true)"; then
        ufw allow "${port}/tcp" comment "VPSToolBox SSH" >/dev/null 2>&1 || true
        log_ok "已自动在 UFW 防火墙放行 ${port}/tcp。"
    fi
    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        firewall-cmd --permanent --add-port="${port}/tcp" >/dev/null 2>&1 || true
        firewall-cmd --reload >/dev/null 2>&1 || true
        log_ok "已自动在 firewalld 放行 ${port}/tcp。"
    fi
}

_sync_fail2ban_ssh_port() {
    local port="$1"
    local f2b_dropin="/etc/fail2ban/jail.d/vtb-sshd.local"
    if [[ -f "$f2b_dropin" ]]; then
        sed -i "s/^port = .*/port = ${port}/" "$f2b_dropin"
        systemctl restart fail2ban 2>/dev/null || true
        log_ok "已同步更新 Fail2ban SSH 监控端口为 ${port}。"
    fi
}

ssh_change_port() {
    require_root || return 1
    _ensure_sshd_dropin_ready
    local suggested="" port="" dropin="/etc/ssh/sshd_config.d/01-vtb-hardening.conf"
    suggested=$(shuf -i 20000-60000 -n 1 2>/dev/null || echo "55520")
    echo "当前 SSH 监听端口: $(get_active_ssh_ports)"
    read -r -p "请输入新的 SSH 端口 (1024-65535，直接回车使用随机端口 ${suggested}): " port
    port="${port:-$suggested}"
    if [[ ! "$port" =~ ^[0-9]+$ ]] || (( port < 1024 || port > 65535 )); then
        log_err "无效端口号: ${port}（允许范围 1024-65535）"
        return 1
    fi

    echo ""
    log_warn "重要提醒：若您的 VPS 厂商提供了外部云安全组 / 面板防火墙，请务必先放行 ${port}/tcp！"
    confirm_action "确认将 SSH 端口修改为 ${port} 吗？" "N" || return 0

    local backup_dropin=""
    if [[ -f "$dropin" ]]; then
        backup_dropin=$(mktemp)
        cp -a "$dropin" "$backup_dropin"
    fi

    # Comment explicit Port lines in main sshd_config and other drop-ins to avoid dual-port binding
    sed -i -E 's/^[[:space:]]*Port[[:space:]]+/# [VTB-disabled] Port /g' /etc/ssh/sshd_config
    local f
    for f in /etc/ssh/sshd_config.d/*.conf; do
        [[ -f "$f" && "$f" != "$dropin" ]] || continue
        sed -i -E 's/^[[:space:]]*Port[[:space:]]+/# [VTB-disabled] Port /g' "$f"
    done

    touch "$dropin"
    chmod 0644 "$dropin"
    sed -i '/^Port /d' "$dropin"
    printf 'Port %s\n' "$port" >> "$dropin"

    # Handle systemd socket activation (Ubuntu 22.10+ / 24.04)
    if systemctl is-active --quiet ssh.socket 2>/dev/null || systemctl is-enabled --quiet ssh.socket 2>/dev/null; then
        mkdir -p /etc/systemd/system/ssh.socket.d
        cat > /etc/systemd/system/ssh.socket.d/override.conf <<EOF
[Socket]
ListenStream=
ListenStream=${port}
EOF
    fi

    _open_port_in_local_firewall "$port"

    if ! _reload_sshd_safe; then
        log_err "SSH 重载失败，正在回滚端口配置..."
        if [[ -n "$backup_dropin" ]]; then
            mv "$backup_dropin" "$dropin"
        else
            rm -f "$dropin"
        fi
        rm -f /etc/systemd/system/ssh.socket.d/override.conf
        cp -a /etc/ssh/sshd_config.vtb.bak /etc/ssh/sshd_config 2>/dev/null || true
        _reload_sshd_safe || true
        return 1
    fi
    [[ -n "$backup_dropin" ]] && rm -f "$backup_dropin"
    _sync_fail2ban_ssh_port "$port"
    log_ok "SSH 端口已修改为 ${port}。请新开一个终端窗口测试 ssh -p ${port} 登录成功后，再关闭当前会话！"
}

ssh_import_pubkey() {
    require_root || return 1
    local target_ssh_dir="${HOME}/.ssh"
    local auth_file="${target_ssh_dir}/authorized_keys"
    mkdir -p "$target_ssh_dir"
    chmod 0700 "$target_ssh_dir"
    touch "$auth_file"
    chmod 0600 "$auth_file"

    safe_clear
    printf '%b\n' "${C_PINK}=== 添加 SSH 公钥 ===${C_RESET}"
    echo "1. 粘贴本地生成的 SSH 公钥（强烈推荐！在本地电脑运行 ssh-keygen -t ed25519 后粘贴 .pub 内容）"
    echo "2. [不推荐仅作兜底] 在服务器内存(/dev/shm)临时生成一次性密钥对并立即销毁服务器私钥"
    echo "0. 取消"
    read -r -p "请选择 [0-2]: " mode
    case "$mode" in
        1)
            local pubkey=""
            echo "请粘贴完整公钥（以 ssh-ed25519 / ssh-rsa / ecdsa-sha2-... 开头）："
            read -r pubkey
            if [[ -z "$pubkey" ]] || ! printf '%s\n' "$pubkey" | ssh-keygen -lf - >/dev/null 2>&1; then
                log_err "公钥格式验证失败，未修改 authorized_keys。"
                return 1
            fi
            if grep -qxF "$pubkey" "$auth_file"; then
                log_info "该公钥已存在于 ${auth_file}。"
            else
                printf '%s\n' "$pubkey" >> "$auth_file"
                log_ok "公钥已安全写入 ${auth_file}。"
            fi
            ;;
        2)
            log_warn "警告：在服务器上生成密钥会在终端打印私钥一次（请确保无录屏/日志泄露）。"
            confirm_action "确定要在服务器内存中生成一次性 Ed25519 密钥吗？" "N" || return 0
            local tmp_dir="/dev/shm"
            [[ ! -w "$tmp_dir" ]] && tmp_dir="/tmp"
            local tmp_key
            tmp_key=$(mktemp -u "${tmp_dir}/vtb_key_XXXXXX")
            ssh-keygen -t ed25519 -f "$tmp_key" -q -N ""
            cat "${tmp_key}.pub" >> "$auth_file"
            echo ""
            log_warn "请立即复制下方私钥保存到本地（仅显示这一次，随后将从服务器彻底擦除）："
            printf '%b\n' "${C_CYAN}------------------------------------------------------------${C_RESET}"
            cat "$tmp_key"
            printf '%b\n' "${C_CYAN}------------------------------------------------------------${C_RESET}"
            read -r -p "确认已完成复制并保存到本地后按回车继续擦除服务器私钥..." _
            if command -v shred >/dev/null 2>&1; then
                shred -u "$tmp_key" "${tmp_key}.pub" 2>/dev/null || rm -f "$tmp_key" "${tmp_key}.pub"
            else
                rm -f "$tmp_key" "${tmp_key}.pub"
            fi
            log_ok "服务器临时私钥已擦除，公钥已保留在 ${auth_file}。"
            ;;
        0) return 0 ;;
        *) log_warn "无效选择"; return 1 ;;
    esac
}

ssh_disable_password() {
    require_root || return 1
    local auth_file="${HOME}/.ssh/authorized_keys"
    if [[ ! -s "$auth_file" ]] || ! ssh-keygen -lf "$auth_file" >/dev/null 2>&1; then
        log_err "拒绝关闭密码登录：未在 ${auth_file} 检测到任何有效公钥！请先添加公钥以避免锁死。"
        return 1
    fi
    _ensure_sshd_dropin_ready
    local dropin="/etc/ssh/sshd_config.d/01-vtb-hardening.conf"
    local backup_dropin=""
    [[ -f "$dropin" ]] && { backup_dropin=$(mktemp); cp -a "$dropin" "$backup_dropin"; }

    touch "$dropin"
    chmod 0644 "$dropin"
    sed -i -E '/^(PubkeyAuthentication|PasswordAuthentication|KbdInteractiveAuthentication|ChallengeResponseAuthentication) /d' "$dropin"
    {
        echo "PubkeyAuthentication yes"
        echo "PasswordAuthentication no"
        echo "KbdInteractiveAuthentication no"
    } >> "$dropin"

    # Also comment PasswordAuthentication yes in secondary drop-ins (e.g., 50-cloud-init.conf) just in case
    local f
    for f in /etc/ssh/sshd_config.d/*.conf; do
        [[ -f "$f" && "$f" != "$dropin" ]] || continue
        sed -i -E 's/^[[:space:]]*PasswordAuthentication[[:space:]]+yes/# [VTB-overridden] PasswordAuthentication yes/g' "$f"
    done

    if ! _reload_sshd_safe; then
        log_err "SSH 重载失败，正在回滚..."
        if [[ -n "$backup_dropin" ]]; then mv "$backup_dropin" "$dropin"; else rm -f "$dropin"; fi
        _reload_sshd_safe || true
        return 1
    fi
    [[ -n "$backup_dropin" ]] && rm -f "$backup_dropin"

    log_ok "已关闭密码与键盘交互认证，仅允许公钥登录。"
    log_warn "请保持当前会话不断开，另开一个终端测试密钥登录！"
    if ! confirm_action "新终端测试密钥登录是否成功？（选 N 将立即回滚恢复密码登录）" "Y"; then
        sed -i -E '/^(PasswordAuthentication|KbdInteractiveAuthentication) /d' "$dropin"
        echo "PasswordAuthentication yes" >> "$dropin"
        _reload_sshd_safe || true
        log_warn "已回滚并恢复密码登录。"
    fi
}

ssh_rollback() {
    require_root || return 1
    rm -f /etc/ssh/sshd_config.d/01-vtb-hardening.conf /etc/systemd/system/ssh.socket.d/override.conf
    if [[ -f /etc/ssh/sshd_config.vtb.bak ]]; then
        cp -a /etc/ssh/sshd_config.vtb.bak /etc/ssh/sshd_config
    fi
    _reload_sshd_safe || true
    log_ok "已尝试回滚 SSH 配置。"
}

system_ssh_menu() {
    require_root || return 1
    while true; do
        safe_clear
        printf '%b\n' "${C_PINK}=== SSH 安全加固管理 ===${C_RESET}"
        echo "当前监听端口: $(get_active_ssh_ports)"
        echo "1. 修改 SSH 端口（自动兼容 ssh.socket 与防火墙）"
        echo "2. 导入 SSH 公钥（不留存私钥在服务器）"
        echo "3. 关闭 SSH 密码登录（强制校验已存在有效公钥）"
        echo "4. 回滚 SSH 配置到备份"
        echo "0. 返回上级菜单"
        read -r -p "请选择 [0-4]: " sub
        case "$sub" in
            1) ssh_change_port; pause_return ;;
            2) ssh_import_pubkey; pause_return ;;
            3) ssh_disable_password; pause_return ;;
            4) ssh_rollback; pause_return ;;
            0) return 0 ;;
            *) log_warn "无效选择"; sleep 1 ;;
        esac
    done
}

# 1.8 Fail2ban setup (IPv4+IPv6 nftables/ufw/iptables + dynamic SSH port + systemd backend)
system_fail2ban() {
    require_root || return 1
    check_debian_ubuntu || true
    log_info "正在从官方源安装 Fail2ban..."
    apt_install_safe fail2ban
    apt-get install -y --no-install-recommends python3-systemd >/dev/null 2>&1 || true

    local ssh_ports banaction ignore_ips client_ip=""
    ssh_ports=$(get_active_ssh_ports)
    if command -v nft >/dev/null 2>&1; then
        banaction="nftables-multiport"
    elif command -v ufw >/dev/null 2>&1 && grep -q "^Status: active" <<< "$(ufw status 2>/dev/null || true)"; then
        banaction="ufw"
    else
        banaction="iptables-multiport"
    fi

    ignore_ips="127.0.0.1/8 ::1"
    if [[ -n "${SSH_CLIENT:-}" ]]; then
        client_ip="${SSH_CLIENT%% *}"
        if [[ "$client_ip" =~ ^[0-9a-fA-F.:]+$ ]]; then
            if confirm_action "是否将当前登录 IP (${client_ip}) 加入 Fail2ban 白名单？" "Y"; then
                ignore_ips="${ignore_ips} ${client_ip}"
            fi
        fi
    fi

    mkdir -p /etc/fail2ban/jail.d
    cat > /etc/fail2ban/jail.d/vtb-sshd.local <<EOF
# Managed by VPSToolBox
[DEFAULT]
ignoreip = ${ignore_ips}
backend = systemd

[sshd]
enabled = true
filter = sshd
port = ${ssh_ports}
banaction = ${banaction}
maxretry = 5
findtime = 10m
bantime = 1h
bantime.increment = true
EOF

    if ! fail2ban-client --test >/dev/null 2>&1; then
        log_err "Fail2ban 配置校验失败 (fail2ban-client --test)！"
        fail2ban-client --test || true
        return 1
    fi

    if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
        systemctl enable fail2ban
        systemctl restart fail2ban
        sleep 1
        if fail2ban-client status sshd >/dev/null 2>&1; then
            log_ok "Fail2ban 安装并启动成功 (port=${ssh_ports}, banaction=${banaction})。"
            fail2ban-client status sshd
        else
            log_err "Fail2ban 启动异常，请检查 journalctl -u fail2ban。"
            return 1
        fi
    else
        log_ok "Fail2ban 配置生成并通过 fail2ban-client --test 校验 (port=${ssh_ports}, banaction=${banaction})。"
        log_warn "当前环境未以 systemd 作为 PID 1，跳过 systemctl 启动服务。"
    fi
}

# 1.9 UFW Firewall safe helper
system_firewall_menu() {
    require_root || return 1
    while true; do
        safe_clear
        printf '%b\n' "${C_PINK}=== UFW 防火墙管理 ===${C_RESET}"
        if command -v ufw >/dev/null 2>&1; then
            ufw status verbose 2>/dev/null || true
        else
            echo "UFW 尚未安装"
        fi
        echo ""
        echo "1. 安装并安全启用 UFW（自动先放行当前 SSH 端口: $(get_active_ssh_ports)）"
        echo "2. 放行常用 Web 端口 (80/tcp, 443/tcp)"
        echo "3. 放行自定义端口"
        echo "4. 关闭 UFW 防火墙"
        echo "0. 返回上级菜单"
        read -r -p "请选择 [0-4]: " sub
        case "$sub" in
            1)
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
                log_ok "UFW 已安全启用（已放行 SSH 端口 ${ssh_ports}）。"
                pause_return
                ;;
            2)
                command -v ufw >/dev/null 2>&1 || apt_install_safe ufw
                ufw allow 80/tcp
                ufw allow 443/tcp
                log_ok "已放行 80/tcp 与 443/tcp。"
                pause_return
                ;;
            3)
                command -v ufw >/dev/null 2>&1 || apt_install_safe ufw
                local custom_port="" proto=""
                read -r -p "请输入端口号 (1-65535): " custom_port
                read -r -p "请输入协议 (tcp/udp) [默认 tcp]: " proto
                proto="${proto:-tcp}"
                if [[ "$custom_port" =~ ^[0-9]+$ ]] && (( custom_port >= 1 && custom_port <= 65535 )) && [[ "$proto" == "tcp" || "$proto" == "udp" ]]; then
                    ufw allow "${custom_port}/${proto}"
                    log_ok "已放行 ${custom_port}/${proto}。"
                else
                    log_err "无效的端口或协议。"
                fi
                pause_return
                ;;
            4)
                if command -v ufw >/dev/null 2>&1; then
                    confirm_action "确认关闭 UFW 防火墙吗？" "N" && ufw disable
                fi
                pause_return
                ;;
            0) return 0 ;;
            *) log_warn "无效选择"; sleep 1 ;;
        esac
    done
}

system_related_menu() {
    while true; do
        safe_clear
        printf '%b\n' "${C_PINK}========================${C_RESET}"
        echo "1. 更新系统软件包"
        echo "2. 安全系统清理"
        echo "3. TCP 安全调优与回滚"
        echo "4. BBR 拥塞控制管理"
        echo "5. 设置系统时区"
        echo "6. SWAP 虚拟内存管理"
        echo "7. SSH 安全加固（端口/公钥/禁密码）"
        echo "8. 安装并配置 Fail2ban"
        echo "9. UFW 防火墙管理"
        printf '%b\n' "${C_PINK}========================${C_RESET}"
        echo "0. 返回主菜单"
        printf '%b\n' "${C_PINK}========================${C_RESET}"
        read -r -p "请输入你的选择: " sub_choice
        case "$sub_choice" in
            1) system_update; pause_return ;;
            2) system_clean; pause_return ;;
            3) tcp_tune_menu ;;
            4) bbr_menu ;;
            5) system_timezone; pause_return ;;
            6) system_swap_menu ;;
            7) system_ssh_menu ;;
            8) system_fail2ban; pause_return ;;
            9) system_firewall_menu ;;
            0) return 0 ;;
            *) log_warn "无效的输入!"; sleep 1 ;;
        esac
    done
}
