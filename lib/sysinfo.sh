#!/usr/bin/env bash
# Offline local system information panel for VPSToolBox (zero outbound network calls).

if [[ -n "${_VTB_SYSINFO_LOADED:-}" ]]; then
    return 0
fi
readonly _VTB_SYSINFO_LOADED=1

_read_cpu_usage() {
    if [[ ! -r /proc/stat ]]; then
        printf '%s\n' "-"
        return 0
    fi
    local u1 n1 s1 i1 w1 q1 sq1 st1 _
    local u2 n2 s2 i2 w2 q2 sq2 st2
    read -r _ u1 n1 s1 i1 w1 q1 sq1 st1 _ < /proc/stat
    sleep 0.2
    read -r _ u2 n2 s2 i2 w2 q2 sq2 st2 _ < /proc/stat
    local idle1=$((i1 + w1))
    local idle2=$((i2 + w2))
    local non_idle1=$((u1 + n1 + s1 + q1 + sq1 + st1))
    local non_idle2=$((u2 + n2 + s2 + q2 + sq2 + st2))
    local totald=$(( (idle2 + non_idle2) - (idle1 + non_idle1) ))
    local idled=$((idle2 - idle1))
    if (( totald <= 0 )); then
        printf '%s\n' "0"
    else
        printf '%d\n' $(( (totald - idled) * 100 / totald ))
    fi
}

_service_status_text() {
    local svc="$1"
    if command -v systemctl >/dev/null 2>&1; then
        if systemctl is-active --quiet "$svc" 2>/dev/null; then
            printf '%b' "${C_GREEN}运行中${C_RESET}"
            return 0
        fi
    fi
    if command -v "$svc" >/dev/null 2>&1 || [[ -x "/usr/sbin/${svc}" ]]; then
        printf '%b' "${C_YELLOW}未启用${C_RESET}"
    else
        printf '%b' "未安装"
    fi
}

show_sysinfo() {
    local host_name os_info kernel cpu_arch cpu_model cpu_cores cpu_pct
    local mem_total mem_used mem_pct swap_total swap_used disk_used disk_total disk_pct
    local local_ipv4 local_ipv6 congestion qdisc bbr_st tcp_st ssh_ports f2b_st ufw_st uptime_str tz_str

    if command -v hostname >/dev/null 2>&1; then
        host_name=$(hostname 2>/dev/null || uname -n)
    else
        host_name=$(uname -n 2>/dev/null || echo "-")
    fi
    os_info=$(awk -F= '/^PRETTY_NAME=/{gsub(/"/,"",$2); print $2; exit}' /etc/os-release 2>/dev/null || uname -s)
    kernel=$(uname -r)
    cpu_arch=$(uname -m)
    if command -v lscpu >/dev/null 2>&1; then
        cpu_model=$(lscpu 2>/dev/null | awk -F': +' '/^Model name:/{print $2; exit}')
    fi
    if [[ -z "${cpu_model:-}" && -r /proc/cpuinfo ]]; then
        cpu_model=$(awk -F': +' '/^model name/{print $2; exit}' /proc/cpuinfo)
    fi
    cpu_model="${cpu_model:-Unknown CPU}"
    cpu_cores=$(nproc 2>/dev/null || echo "1")
    cpu_pct=$(_read_cpu_usage)

    if command -v free >/dev/null 2>&1; then
        read -r mem_total mem_used < <(free -m | awk '/^Mem:/{print $2, $3}')
        read -r swap_total swap_used < <(free -m | awk '/^Swap:/{print $2, $3}')
    elif [[ -r /proc/meminfo ]]; then
        read -r mem_total mem_used swap_total swap_used < <(awk '
            /^MemTotal:/{mt=$2}
            /^MemAvailable:/{ma=$2}
            /^SwapTotal:/{st=$2}
            /^SwapFree:/{sf=$2}
            END{
                printf "%d %d %d %d\n", int(mt/1024), int((mt-ma)/1024), int(st/1024), int((st-sf)/1024)
            }' /proc/meminfo)
    fi
    mem_total="${mem_total:-0}"
    mem_used="${mem_used:-0}"
    swap_total="${swap_total:-0}"
    swap_used="${swap_used:-0}"
    mem_pct=$(( mem_total > 0 ? mem_used * 100 / mem_total : 0 ))
    if command -v df >/dev/null 2>&1; then
        read -r disk_used disk_total disk_pct < <(df -h / 2>/dev/null | awk 'NR==2{print $3, $2, $5}')
    fi
    disk_used="${disk_used:--}"
    disk_total="${disk_total:--}"
    disk_pct="${disk_pct:--}"

    if command -v ip >/dev/null 2>&1; then
        local_ipv4=$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | paste -sd ',' -)
        local_ipv6=$(ip -6 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 2 | paste -sd ',' -)
    fi
    local_ipv4="${local_ipv4:-无(或仅私网/未配置)}"
    local_ipv6="${local_ipv6:-无}"

    if command -v sysctl >/dev/null 2>&1; then
        congestion=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "-")
        qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo "-")
    else
        congestion=$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || echo "-")
        qdisc=$(cat /proc/sys/net/core/default_qdisc 2>/dev/null || echo "-")
    fi
    if [[ "$congestion" == "bbr" ]]; then
        bbr_st="${C_GREEN}已启用${C_RESET}"
    else
        bbr_st="${C_YELLOW}未启用${C_RESET}"
    fi
    if [[ -f /etc/sysctl.d/99-vtb-tcp-tune.conf ]]; then
        local tcp_prof=""
        tcp_prof=$(awk -F= '/^# VTB_TCP_PROFILE=/{print $2; exit}' /etc/sysctl.d/99-vtb-tcp-tune.conf 2>/dev/null || true)
        case "$tcp_prof" in
            conservative) tcp_st="${C_GREEN}已应用(保守)${C_RESET}" ;;
            aggressive)   tcp_st="${C_GREEN}已应用(激进)${C_RESET}" ;;
            *)            tcp_st="${C_GREEN}已应用${C_RESET}" ;;
        esac
    else
        tcp_st="${C_YELLOW}未应用${C_RESET}"
    fi

    ssh_ports=$(get_active_ssh_ports)
    f2b_st=$(_service_status_text fail2ban)
    if command -v ufw >/dev/null 2>&1; then
        if grep -q "^Status: active" <<< "$(ufw status 2>/dev/null || true)"; then
            ufw_st="${C_GREEN}已启用${C_RESET}"
        else
            ufw_st="${C_YELLOW}未启用${C_RESET}"
        fi
    else
        ufw_st="未安装"
    fi

    uptime_str=$(awk -F. '{d=int($1/86400);h=int(($1%86400)/3600);m=int(($1%3600)/60);
        s=""; if(d)s=s d"天 "; if(h)s=s h"时 "; printf "%s%d分", s, m}' /proc/uptime 2>/dev/null || echo "-")
    if command -v timedatectl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        tz_str=$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || echo "-")
    else
        tz_str=$(cat /etc/timezone 2>/dev/null || date +%Z 2>/dev/null || echo "-")
    fi

    local line="${C_PINK}──────────────────────────────────────────────────────────────────${C_RESET}"
    printf '%b\n' "$line"
    printf " ${C_CYAN}主机:${C_RESET} %-24s  ${C_CYAN}系统:${C_RESET} %s\n" "$host_name" "$os_info"
    printf " ${C_CYAN}内核:${C_RESET} %-24s  ${C_CYAN}架构:${C_RESET} %s\n" "$kernel" "$cpu_arch"
    printf '%b\n' "$line"
    printf " ${C_CYAN}CPU :${C_RESET} %s (%s核)  ${C_CYAN}占用:${C_RESET} %s%%\n" "$cpu_model" "$cpu_cores" "$cpu_pct"
    printf " ${C_CYAN}内存:${C_RESET} %s/%s MB (%s%%)  ${C_CYAN}硬盘:${C_RESET} %s/%s (%s)  ${C_CYAN}交换:${C_RESET} %s/%s MB\n" \
        "$mem_used" "$mem_total" "$mem_pct" "$disk_used" "$disk_total" "$disk_pct" "$swap_used" "$swap_total"
    printf '%b\n' "$line"
    printf " ${C_CYAN}网卡IPv4:${C_RESET} %s  ${C_CYAN}网卡IPv6:${C_RESET} %s  ${C_YELLOW}(纯本地检测，无外联)${C_RESET}\n" "$local_ipv4" "$local_ipv6"
    printf " ${C_CYAN}拥塞:${C_RESET} %-10s ${C_CYAN}队列:${C_RESET} %-10s ${C_CYAN}BBR:${C_RESET} %b  ${C_CYAN}TCP调优:${C_RESET} %b\n" \
        "$congestion" "$qdisc" "$bbr_st" "$tcp_st"
    printf " ${C_CYAN}SSH端口:${C_RESET} %-7s ${C_CYAN}Fail2ban:${C_RESET} %b   ${C_CYAN}UFW防火墙:${C_RESET} %b\n" \
        "$ssh_ports" "$f2b_st" "$ufw_st"
    printf " ${C_CYAN}运行:${C_RESET} %-24s  ${C_CYAN}时区:${C_RESET} %s\n" "$uptime_str" "$tz_str"
    printf '%b\n' "$line"
}
