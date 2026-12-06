#!/usr/bin/env bash
# Common CLI tools (official APT) and SHA256-verified Starship installer.

if [[ -n "${_VTB_TOOLS_LOADED:-}" ]]; then
    return 0
fi
readonly _VTB_TOOLS_LOADED=1

tools_pkg_install() {
    require_root || return 1
    check_debian_ubuntu || true
    apt_install_safe "$@"
    log_ok "$* 安装完成。"
}

install_starship() {
    require_root || return 1
    # shellcheck source=../vendor/checksums.sha256
    safe_source "${VTB_ROOT}/vendor/checksums.sha256" || return 1

    local arch target expected_sha
    arch=$(get_system_arch)
    case "$arch" in
        amd64)
            target="x86_64-unknown-linux-musl"
            expected_sha="${STARSHIP_SHA256_X86_64_LINUX_MUSL}"
            ;;
        arm64)
            target="aarch64-unknown-linux-musl"
            expected_sha="${STARSHIP_SHA256_AARCH64_LINUX_MUSL}"
            ;;
        *)
            log_err "暂不支持架构 ${arch} 的校验安装。"
            return 1
            ;;
    esac

    local url="https://github.com/starship/starship/releases/download/${STARSHIP_VERSION}/starship-${target}.tar.gz"
    local tmp_dir archive
    tmp_dir=$(mktemp -d)
    # shellcheck disable=SC2064
    trap "rm -rf '${tmp_dir}'" RETURN
    archive="${tmp_dir}/starship.tar.gz"

    log_info "正在从 GitHub 官方 Releases 下载 Starship ${STARSHIP_VERSION}..."
    if ! safe_curl -o "$archive" "$url"; then
        log_warn "直接从 GitHub 下载失败。"
        if confirm_action "是否输入自定义 HTTPS 代理或 HTTPS 镜像前缀重试（仍将严格校验官方 SHA256）？" "N"; then
            local custom_url="" proxy_url=""
            read -r -p "输入 HTTPS_PROXY (留空跳过): " proxy_url
            if [[ -n "$proxy_url" ]]; then
                safe_curl --proxy "$proxy_url" -o "$archive" "$url" || return 1
            else
                read -r -p "输入完整 HTTPS 下载 URL (必须对应 ${STARSHIP_VERSION} 的 ${target}): " custom_url
                [[ -n "$custom_url" ]] || return 1
                safe_curl -o "$archive" "$custom_url" || return 1
            fi
        else
            return 1
        fi
    fi

    verify_sha256 "$archive" "$expected_sha" || return 1

    tar -xzf "$archive" -C "$tmp_dir"
    if [[ ! -f "${tmp_dir}/starship" || -L "${tmp_dir}/starship" ]]; then
        log_err "解压产物异常：未找到普通可执行文件 starship。"
        return 1
    fi
    install -m 0755 "${tmp_dir}/starship" /usr/local/bin/starship
    log_ok "Starship ${STARSHIP_VERSION} 已通过 SHA256 校验并安装到 /usr/local/bin/starship。"
}

setup_zsh_starship() {
    require_root || return 1
    apt_install_safe zsh curl tar
    install_starship || return 1

    local bash_line='eval "$(starship init bash)"'
    local zsh_line='eval "$(starship init zsh)"'
    touch "${HOME}/.bashrc" "${HOME}/.zshrc"
    grep -qF "$bash_line" "${HOME}/.bashrc" || printf '\n%s\n' "$bash_line" >> "${HOME}/.bashrc"
    grep -qF "$zsh_line" "${HOME}/.zshrc" || printf '\n%s\n' "$zsh_line" >> "${HOME}/.zshrc"

    local zsh_bin
    zsh_bin=$(command -v zsh)
    if [[ "${SHELL:-}" != "$zsh_bin" ]]; then
        if confirm_action "是否将当前用户默认 Shell 切换为 ${zsh_bin}？" "Y"; then
            chsh -s "$zsh_bin"
            log_ok "默认 Shell 已切换为 zsh。"
        fi
    fi
    log_ok "zsh + Starship 配置完成（重新登录终端后生效）。"
}

tools_install_all() {
    require_root || return 1
    apt_install_safe curl wget nano unzip tar tmux iftop btop gdu fzf jq mtr-tiny git
    log_ok "全部常用官方 APT 工具安装完成。"
    if confirm_action "是否同时安装并配置 zsh + Starship 终端美化？" "N"; then
        setup_zsh_starship
    fi
}

tools_menu() {
    while true; do
        safe_clear
        printf '%b\n' "${C_PINK}========================${C_RESET}"
        echo "1.  安装 curl"
        echo "2.  安装 wget"
        echo "3.  安装 nano"
        echo "4.  安装 unzip"
        echo "5.  安装 tar"
        echo "6.  安装 tmux"
        echo "7.  安装 iftop"
        echo "8.  安装 btop"
        echo "9.  安装 gdu"
        echo "10. 安装 fzf"
        echo "11. 安装 jq / mtr-tiny / git"
        echo "12. 安装 zsh + Starship (GitHub 官方 + SHA256 校验)"
        printf '%b\n' "${C_PINK}========================${C_RESET}"
        echo "13. 一键安装所有常用 APT 工具"
        printf '%b\n' "${C_PINK}========================${C_RESET}"
        echo "0. 返回主菜单"
        printf '%b\n' "${C_PINK}========================${C_RESET}"
        read -r -p "请输入你的选择: " sub_choice
        case "$sub_choice" in
            1)  tools_pkg_install curl; pause_return ;;
            2)  tools_pkg_install wget; pause_return ;;
            3)  tools_pkg_install nano; pause_return ;;
            4)  tools_pkg_install unzip; pause_return ;;
            5)  tools_pkg_install tar; pause_return ;;
            6)  tools_pkg_install tmux; pause_return ;;
            7)  tools_pkg_install iftop; pause_return ;;
            8)  tools_pkg_install btop; pause_return ;;
            9)  tools_pkg_install gdu; pause_return ;;
            10) tools_pkg_install fzf; pause_return ;;
            11) tools_pkg_install jq mtr-tiny git; pause_return ;;
            12) setup_zsh_starship; pause_return ;;
            13) tools_install_all; pause_return ;;
            0)  return 0 ;;
            *)  log_warn "无效的输入!"; sleep 1 ;;
        esac
    done
}
