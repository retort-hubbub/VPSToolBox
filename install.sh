#!/usr/bin/env bash
# Safe installer for VPSToolBox.
# Installs into /opt/vpstoolbox with root:root ownership and non-world-writable permissions.

set -euo pipefail

INSTALL_DIR="/opt/vpstoolbox"
SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
    SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
fi
VTB_REPO="${VTB_REPO:-retort-hubbub/VPSToolBox}"

if [[ "${EUID}" -ne 0 ]]; then
    echo "[ERR] 请使用 root 权限运行安装脚本（例如使用 sudo bash）。" >&2
    exit 1
fi

install_from_dir() {
    local src_dir="$1"
    rm -rf "$INSTALL_DIR"
    mkdir -p "$INSTALL_DIR"
    cp -a "${src_dir}/vtb.sh" "${src_dir}/install.sh" "${src_dir}/LICENSE" "${src_dir}/README.md" "$INSTALL_DIR/"
    cp -a "${src_dir}/lib" "${src_dir}/modules" "${src_dir}/vendor" "$INSTALL_DIR/"

    chown -R root:root "$INSTALL_DIR"
    find "$INSTALL_DIR" -type d -exec chmod 0755 {} +
    find "$INSTALL_DIR" -type f -exec chmod 0644 {} +
    chmod 0755 "${INSTALL_DIR}/vtb.sh" "${INSTALL_DIR}/install.sh" \
        "${INSTALL_DIR}/vendor/ip_audit.sh" "${INSTALL_DIR}/vendor/net_quality.sh" \
        "${INSTALL_DIR}/vendor/route_check.sh" "${INSTALL_DIR}/vendor/sys_bench.sh"

    ln -sf "${INSTALL_DIR}/vtb.sh" /usr/local/bin/vtb
    ln -sf "${INSTALL_DIR}/vtb.sh" /usr/local/bin/vpstoolbox
    echo "[OK] VPSToolBox 已安全安装至 ${INSTALL_DIR}"
    echo "[OK] 现在可以随时输入 'vtb' 或 'vpstoolbox' 启动。"
}

if [[ -n "$SCRIPT_DIR" && -f "${SCRIPT_DIR}/vtb.sh" && -d "${SCRIPT_DIR}/lib" && -d "${SCRIPT_DIR}/modules" && -d "${SCRIPT_DIR}/vendor" ]]; then
    install_from_dir "$SCRIPT_DIR"
    exit 0
fi

# Standalone install from GitHub over strict HTTPS
if [[ ! "$VTB_REPO" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
    echo "[ERR] 无效的 GitHub 仓库格式: ${VTB_REPO}（应为 owner/repo）。" >&2
    exit 1
fi

if ! command -v curl >/dev/null 2>&1 || ! command -v tar >/dev/null 2>&1; then
    echo "[ERR] 需要 curl 和 tar 才能从 GitHub 下载归档。" >&2
    exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT INT TERM

ARCHIVE_URL="https://github.com/${VTB_REPO}/archive/refs/heads/main.tar.gz"
echo "[INFO] 正在从 GitHub 下载 (${ARCHIVE_URL})..."
curl --proto '=https' --tlsv1.2 --fail --silent --show-error --location \
    --connect-timeout 10 --max-time 60 -o "${TMP_DIR}/vtb.tar.gz" "$ARCHIVE_URL"

tar -xzf "${TMP_DIR}/vtb.tar.gz" -C "$TMP_DIR"
EXTRACTED_DIR="$(find "$TMP_DIR" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
if [[ -z "$EXTRACTED_DIR" || ! -f "${EXTRACTED_DIR}/vtb.sh" ]]; then
    echo "[ERR] 下载的归档结构异常。" >&2
    exit 1
fi

install_from_dir "$EXTRACTED_DIR"
