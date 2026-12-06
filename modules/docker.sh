#!/usr/bin/env bash
# Docker CE management module (Official GPG fingerprint verified, atomic jq edits, tiered clean).

if [[ -n "${_VTB_DOCKER_LOADED:-}" ]]; then
    return 0
fi
readonly _VTB_DOCKER_LOADED=1

_ensure_valid_daemon_json() {
    mkdir -p /etc/docker
    if [[ ! -s /etc/docker/daemon.json ]]; then
        cat > /etc/docker/daemon.json <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "50m",
    "max-file": "3"
  }
}
EOF
        chmod 0644 /etc/docker/daemon.json
    fi
}

_jq_update_daemon_json() {
    local jq_expr="$1"
    shift
    require_root || return 1
    command -v jq >/dev/null 2>&1 || apt_install_safe jq
    _ensure_valid_daemon_json
    cp -a /etc/docker/daemon.json /etc/docker/daemon.json.vtb.bak
    local tmp
    tmp=$(mktemp)
    # shellcheck disable=SC2064
    trap "rm -f '${tmp}'" RETURN
    if jq "$@" "$jq_expr" /etc/docker/daemon.json > "$tmp" && jq empty "$tmp" >/dev/null 2>&1; then
        mv "$tmp" /etc/docker/daemon.json
        chmod 0644 /etc/docker/daemon.json
        return 0
    else
        log_err "JSON 更新失败，保留原有 /etc/docker/daemon.json。"
        return 1
    fi
}

# 4.1 Install Docker CE with strict official GPG fingerprint check
docker_install() {
    require_root || return 1
    check_debian_ubuntu || return 1
    if command -v docker >/dev/null 2>&1; then
        log_info "检测到 Docker 已安装: $(docker -v)"
        return 0
    fi

    # shellcheck source=../vendor/checksums.sha256
    safe_source "${VTB_ROOT}/vendor/checksums.sha256" || return 1

    local distro codename dpkg_arch
    distro=$(awk -F= '/^ID=/{gsub(/"/,"",$2); print tolower($2); exit}' /etc/os-release)
    codename=$(awk -F= '/^VERSION_CODENAME=/{gsub(/"/,"",$2); print $2; exit}' /etc/os-release)
    dpkg_arch=$(dpkg --print-architecture)
    if [[ -z "$distro" || -z "$codename" ]]; then
        log_err "无法识别发行版或代号 (/etc/os-release)。"
        return 1
    fi

    echo "请选择 Docker CE APT 软件源（均将强制校对 Docker 官方 GPG 指纹）："
    echo "1. Docker 官方源 (https://download.docker.com) [海外 VPS 推荐]"
    echo "2. 清华大学开源镜像站 (https://mirrors.tuna.tsinghua.edu.cn/docker-ce)"
    echo "3. 阿里云开源镜像站 (https://mirrors.aliyun.com/docker-ce)"
    read -r -p "请选择 [1-3，默认 1]: " repo_choice
    local base_url="https://download.docker.com/linux/${distro}"
    case "${repo_choice:-1}" in
        1) base_url="https://download.docker.com/linux/${distro}" ;;
        2) base_url="https://mirrors.tuna.tsinghua.edu.cn/docker-ce/linux/${distro}" ;;
        3) base_url="https://mirrors.aliyun.com/docker-ce/linux/${distro}" ;;
        *) log_warn "无效选择"; return 1 ;;
    esac

    apt_install_safe ca-certificates curl gnupg jq

    local tmp_gpg actual_fpr
    tmp_gpg=$(mktemp)
    # shellcheck disable=SC2064
    trap "rm -f '${tmp_gpg}'" RETURN

    log_info "正在下载并校验 Docker 官方 GPG 公钥 (${base_url}/gpg)..."
    safe_curl -o "$tmp_gpg" "${base_url}/gpg" || return 1
    actual_fpr=$(gpg --show-keys --with-colons "$tmp_gpg" 2>/dev/null | awk -F: '/^fpr:/{print toupper($10); exit}' || true)
    if [[ "$actual_fpr" != "${DOCKER_GPG_FPR}" ]]; then
        log_err "GPG 指纹校验失败！拒绝添加该仓库。"
        log_err "  预期指纹: ${DOCKER_GPG_FPR}"
        log_err "  实际指纹: ${actual_fpr:-空}"
        return 1
    fi
    log_ok "Docker 官方 GPG 指纹校验通过 (${actual_fpr})。"

    install -m 0755 -d /etc/apt/keyrings
    install -m 0644 "$tmp_gpg" /etc/apt/keyrings/docker.asc

    printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] %s %s stable\n' \
        "$dpkg_arch" "$base_url" "$codename" > /etc/apt/sources.list.d/docker.list

    apt-get update -y
    mark_apt_updated
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

    _ensure_valid_daemon_json
    systemctl enable docker
    systemctl restart docker
    log_ok "Docker CE 安装完成且默认日志轮转配置已就绪。"
}

# 4.2 Status
docker_status() {
    if ! command -v docker >/dev/null 2>&1; then
        log_warn "Docker 未安装。"
        return 1
    fi
    docker -v
    docker compose version 2>/dev/null || true
    echo ""
    echo "--- 镜像列表 ---"; docker image ls
    echo ""
    echo "--- 容器列表 ---"; docker ps -a
    echo ""
    echo "--- 数据卷列表 ---"; docker volume ls
    echo ""
    echo "--- 网络列表 ---"; docker network ls
    echo ""
    if [[ -s /etc/docker/daemon.json ]]; then
        echo "--- /etc/docker/daemon.json ---"
        cat /etc/docker/daemon.json
    fi
}

# 4.3 Tiered cleanup
docker_clean() {
    require_root || return 1
    if ! command -v docker >/dev/null 2>&1; then
        log_warn "Docker 未安装。"
        return 1
    fi
    safe_clear
    printf '%b\n' "${C_PINK}=== Docker 分级清理 ===${C_RESET}"
    echo "1. [安全] 仅清理悬空镜像与构建缓存 (docker image prune -f && docker builder prune -f)"
    echo "2. [中危] 清理所有未使用的镜像、已停止容器与网络（保留所有数据卷！）"
    echo "3. [高危] 清理所有未挂载的数据卷 (docker volume prune -f，可能导致数据永久丢失！)"
    echo "0. 返回"
    read -r -p "请选择 [0-3]: " tier
    case "$tier" in
        1)
            docker image prune -f
            docker builder prune -f
            log_ok "悬空镜像与构建缓存清理完成。"
            ;;
        2)
            log_warn "注意：当前处于停止状态的容器将被删除！"
            if confirm_action "确认清理已停止容器与未使用镜像（保留数据卷）？" "N"; then
                docker system prune -af
            fi
            ;;
        3)
            log_err "高危操作：未挂载的数据卷将被永久销毁且不可恢复！"
            local phrase=""
            read -r -p "请输入大写 DELETE VOLUMES 以确认执行: " phrase
            if [[ "$phrase" == "DELETE VOLUMES" ]]; then
                docker volume prune -f
            else
                log_info "输入不匹配，已取消。"
            fi
            ;;
        0) return 0 ;;
        *) log_warn "无效选择" ;;
    esac
}

# 4.4 Registry mirrors (HTTPS only + atomic jq merge)
docker_mirrors() {
    require_root || return 1
    if ! command -v docker >/dev/null 2>&1; then
        log_err "Docker 未安装。"
        return 1
    fi
    safe_clear
    printf '%b\n' "${C_PINK}=== Docker 镜像加速源配置 ===${C_RESET}"
    log_warn "安全与隐私提示：第三方 Registry 镜像会看到您拉取的镜像名称；仅在可信环境使用，且重要镜像建议固定 @sha256 digest。"
    echo "1. 设置 / 更换 HTTPS 镜像加速地址"
    echo "2. 移除已配置的 registry-mirrors（恢复直连 Docker Hub）"
    echo "0. 返回"
    read -r -p "请选择 [0-2]: " act
    case "$act" in
        1)
            local mirror_url=""
            read -r -p "请输入完整 HTTPS 镜像地址 (如 https://mirror.example.com): " mirror_url
            if [[ ! "$mirror_url" =~ ^https://[a-zA-Z0-9._:/-]+$ ]]; then
                log_err "无效地址：出于安全策略，仅允许格式合法的 https:// 镜像地址。"
                return 1
            fi
            _jq_update_daemon_json '.["registry-mirrors"] = [$m]' --arg m "$mirror_url" || return 1
            systemctl restart docker
            log_ok "已更新 registry-mirrors 为 ${mirror_url} 并重启 Docker。"
            ;;
        2)
            _jq_update_daemon_json 'del(.["registry-mirrors"])' || return 1
            systemctl restart docker
            log_ok "已移除 registry-mirrors 并重启 Docker。"
            ;;
        0) return 0 ;;
        *) log_warn "无效选择" ;;
    esac
}

# 4.5 IPv6 toggle using RFC 4193 ULA and atomic jq merge
_gen_ula_cidr() {
    local hex
    hex=$(od -An -N5 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
    if [[ ${#hex} -eq 10 ]]; then
        printf 'fd%s:%s:%s:1::/64\n' "${hex:0:2}" "${hex:2:4}" "${hex:6:4}"
    else
        printf 'fd10:7674:6200:1::/64\n'
    fi
}

docker_ipv6_toggle() {
    require_root || return 1
    if ! command -v docker >/dev/null 2>&1; then
        log_err "Docker 未安装。"
        return 1
    fi
    safe_clear
    printf '%b\n' "${C_PINK}=== Docker IPv6 配置 (安全合并 daemon.json) ===${C_RESET}"
    echo "1. 开启 Docker IPv6（使用 RFC 4193 私有 ULA 网段 + ip6tables）"
    echo "2. 关闭 Docker IPv6（仅移除 ipv6 相关字段，保留其他配置）"
    echo "0. 返回"
    read -r -p "请选择 [0-2]: " sub
    case "$sub" in
        1)
            local def_cidr custom_cidr cidr
            def_cidr=$(_gen_ula_cidr)
            read -r -p "请输入 IPv6 子网 CIDR [回车使用随机 ULA ${def_cidr}]: " custom_cidr
            cidr="${custom_cidr:-$def_cidr}"
            if [[ "$cidr" == 2001:db8:* ]]; then
                log_err "拒绝使用文档示例网段 2001:db8::/32。"
                return 1
            fi
            if [[ ! "$cidr" =~ ^[0-9a-fA-F:]+/[0-9]{1,3}$ ]]; then
                log_err "无效 IPv6 CIDR: ${cidr}"
                return 1
            fi
            _jq_update_daemon_json '.ipv6 = true | .["fixed-cidr-v6"] = $c | .ip6tables = true' --arg c "$cidr" || return 1
            systemctl restart docker
            log_ok "Docker IPv6 已开启 (${cidr})。"
            ;;
        2)
            _jq_update_daemon_json 'del(.ipv6, .["fixed-cidr-v6"], .ip6tables)' || return 1
            systemctl restart docker
            log_ok "已关闭 Docker IPv6（保留了其他 daemon.json 配置）。"
            ;;
        0) return 0 ;;
        *) log_warn "无效选择" ;;
    esac
}

# 4.9 Safe uninstall
docker_uninstall() {
    require_root || return 1
    safe_clear
    log_warn "即将卸载 Docker CE 引擎与相关软件包。"
    confirm_action "确定卸载 Docker 吗？" "N" || return 0
    systemctl stop docker docker.socket containerd 2>/dev/null || true
    DEBIAN_FRONTEND=noninteractive apt-get purge -y \
        docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin \
        docker.io docker-doc docker-compose podman-docker 2>/dev/null || true
    apt-get autoremove -y 2>/dev/null || true
    rm -f /etc/apt/sources.list.d/docker.list /etc/apt/keyrings/docker.asc
    log_ok "Docker 软件包与软件源已清理。"

    if [[ -d /var/lib/docker || -d /etc/docker ]]; then
        log_err "注意：/var/lib/docker 和 /etc/docker 中可能包含您的容器镜像、配置与持久化数据卷！"
        if confirm_action "是否一并永久删除 /var/lib/docker 与 /etc/docker？" "N"; then
            rm -rf /var/lib/docker /etc/docker
            log_ok "已删除 Docker 数据目录与配置目录。"
        else
            log_info "已保留 /var/lib/docker 与 /etc/docker。"
        fi
    fi
}

docker_manage_menu() {
    while true; do
        safe_clear
        printf '%b\n' "${C_PINK}========================${C_RESET}"
        echo "1. 安装 Docker CE (官方 GPG 指纹校验)"
        echo "2. 查看 Docker 全局状态"
        echo "3. Docker 分级安全清理"
        echo "4. 更换/移除 Docker 镜像源 (仅 HTTPS)"
        echo "5. Docker IPv6 开关 (RFC 4193 ULA)"
        printf '%b\n' "${C_PINK}========================${C_RESET}"
        echo "9. 卸载 Docker 环境"
        printf '%b\n' "${C_PINK}========================${C_RESET}"
        echo "0. 返回主菜单"
        printf '%b\n' "${C_PINK}========================${C_RESET}"
        read -r -p "请输入你的选择: " sub_choice
        case "$sub_choice" in
            1) docker_install; pause_return ;;
            2) docker_status; pause_return ;;
            3) docker_clean; pause_return ;;
            4) docker_mirrors; pause_return ;;
            5) docker_ipv6_toggle; pause_return ;;
            9) docker_uninstall; pause_return ;;
            0) return 0 ;;
            *) log_warn "无效的输入!"; sleep 1 ;;
        esac
    done
}
