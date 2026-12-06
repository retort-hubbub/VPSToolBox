#!/usr/bin/env bash
# Self-contained open-source performance benchmark (sysbench + fio from official APT).
# Replaces closed-source Geekbench and unverified remote yabs.sh; zero public uploads.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
VTB_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=../lib/common.sh
source "${VTB_ROOT}/lib/common.sh"

TMP_BENCH_DIR=""
cleanup_bench() {
    if [[ -n "${TMP_BENCH_DIR}" && -d "${TMP_BENCH_DIR}" ]]; then
        rm -rf "${TMP_BENCH_DIR}"
    fi
}
trap cleanup_bench EXIT INT TERM

_ensure_bench_tools() {
    local need=()
    command -v sysbench >/dev/null 2>&1 || need+=("sysbench")
    command -v fio >/dev/null 2>&1 || need+=("fio")
    if (( ${#need[@]} > 0 )); then
        if [[ "${EUID}" -ne 0 ]]; then
            log_err "缺少开源压测工具 (${need[*]})，请以 root 运行以从官方 APT 安装。"
            return 1
        fi
        log_info "将从 Debian/Ubuntu 官方 APT 安装开源压测工具: ${need[*]}"
        confirm_action "确认安装 ${need[*]} 吗？" "Y" || return 1
        apt_install_safe "${need[@]}"
    fi
}

main() {
    safe_clear
    printf '%b\n' "${C_PINK}=== 开源本地性能基准测试 (sysbench + fio) ===${C_RESET}"
    echo "安全与隐私说明："
    echo "  • 已移除闭源 Geekbench 与远程 yabs.sh，全部工具来自官方 APT 且源码公开。"
    echo "  • 100% 本地运行，绝不上传硬件指纹或跑分到任何公网网站。"
    echo ""
    log_warn "VPS TOS / 公平使用提醒：高负载 CPU/磁盘压测可能触发共享 VPS 的 CPU 积分消耗或 I/O 限速。"
    echo ""
    echo "请选择测试档位："
    echo "1. 轻量模式（推荐，降低 TOS 风险）：CPU 5秒 | 内存 512MB | fio 256MB (10秒)"
    echo "2. 标准模式：CPU 10秒 | 内存 1GB | fio 512MB (20秒)"
    echo "0. 取消返回"
    read -r -p "请选择 [0-2]: " mode

    local cpu_time=5 mem_size="512M" fio_mb=256 fio_time=10
    case "$mode" in
        1) ;;
        2) cpu_time=10; mem_size="1G"; fio_mb=512; fio_time=20 ;;
        0) return 0 ;;
        *) log_warn "无效选择"; return 1 ;;
    esac

    local run_cpu=1 run_mem=1 run_disk=1
    confirm_action "包含 CPU 测试？" "Y" || run_cpu=0
    confirm_action "包含 内存吞吐 测试？" "Y" || run_mem=0
    confirm_action "包含 fio 随机磁盘 IOPS 测试？" "Y" || run_disk=0

    if (( run_cpu == 0 && run_mem == 0 && run_disk == 0 )); then
        log_info "未选择任何测试项，已退出。"
        return 0
    fi

    _ensure_bench_tools || return 1

    local threads
    threads=$(nproc 2>/dev/null || echo 1)

    if (( run_cpu == 1 )); then
        echo ""
        log_info ">>> 1. CPU 单核测试 (sysbench, ${cpu_time}s)..."
        sysbench cpu --cpu-max-prime=20000 --threads=1 --time="$cpu_time" run \
            | grep -E 'events per second:|total number of events:|avg:' || true
        if (( threads > 1 )); then
            log_info ">>> 2. CPU 多核测试 (sysbench, ${threads} 线程, ${cpu_time}s)..."
            sysbench cpu --cpu-max-prime=20000 --threads="$threads" --time="$cpu_time" run \
                | grep -E 'events per second:|total number of events:|avg:' || true
        fi
    fi

    if (( run_mem == 1 )); then
        echo ""
        log_info ">>> 3. 内存顺序读写测试 (sysbench, ${mem_size})..."
        sysbench memory --memory-block-size=1M --memory-total-size="$mem_size" --threads=1 run \
            | grep -E 'Total operations:|transferred' || true
    fi

    if (( run_disk == 1 )); then
        echo ""
        local avail_mb need_mb
        avail_mb=$(df -m . | awk 'NR==2{print $4}')
        need_mb=$(( fio_mb * 2 + 512 ))
        if (( avail_mb < need_mb )); then
            log_err "当前目录可用空间不足 (${avail_mb} MB < 所需 ${need_mb} MB)，已跳过磁盘测试。"
            return 1
        fi
        TMP_BENCH_DIR=$(mktemp -d "${PWD}/.vtb_fio_XXXXXX")
        local bs fio_out fio_summary
        for bs in 4k 64k; do
            log_info ">>> 4. fio 混合随机读写 (50/50, bs=${bs}, size=${fio_mb}M, ${fio_time}s)..."
            fio_out=$(fio --name="vtb_${bs}" --directory="$TMP_BENCH_DIR" --ioengine=libaio --direct=1 \
                --rw=randrw --rwmixread=50 --bs="$bs" --iodepth=16 --numjobs=1 \
                --size="${fio_mb}M" --time_based --runtime="$fio_time" --group_reporting 2>&1 || true)
            fio_summary=$(grep -E '^[[:space:]]*(read|write):' <<< "$fio_out" || true)
            if [[ -z "$fio_summary" ]]; then
                log_warn "当前文件系统/内核不支持 libaio+direct=1，自动回退至 psync 缓冲模式..."
                fio_out=$(fio --name="vtb_${bs}" --directory="$TMP_BENCH_DIR" --ioengine=psync --direct=0 \
                    --rw=randrw --rwmixread=50 --bs="$bs" --iodepth=1 --numjobs=1 \
                    --size="${fio_mb}M" --time_based --runtime="$fio_time" --group_reporting 2>&1 || true)
                fio_summary=$(grep -E '^[[:space:]]*(read|write):' <<< "$fio_out" || true)
            fi
            if [[ -n "$fio_summary" ]]; then
                printf '%s\n' "$fio_summary"
            else
                log_warn "fio (${bs}) 未产生摘要输出，详情: ${fio_out:0:200}"
            fi
        done
    fi

    echo ""
    log_ok "全部本地基准测试已完成，临时文件已自动清理。"
}

main
