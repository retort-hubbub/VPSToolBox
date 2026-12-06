#!/usr/bin/env bash
# Self-contained local performance & crypto benchmark (sysbench + fio + OpenSSL EVP).

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
VTB_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=../lib/common.sh
source "${VTB_ROOT}/lib/common.sh"
# shellcheck source=../lib/ui.sh
source "${VTB_ROOT}/lib/ui.sh"

AUTO_MODE=0
CRYPTO_ONLY=0
NO_SAVE=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --auto)        AUTO_MODE=1; shift ;;
        --crypto-only) CRYPTO_ONLY=1; shift ;;
        --no-save)     NO_SAVE=1; shift ;;
        *)
            log_err "未知参数: $1"
            exit 1
            ;;
    esac
done

TMP_BENCH_DIR=""
cleanup_bench() {
    ui_progress_stop
    if [[ -n "${TMP_BENCH_DIR}" && -d "${TMP_BENCH_DIR}" ]]; then
        rm -rf "${TMP_BENCH_DIR}"
    fi
}
trap cleanup_bench EXIT INT TERM

_ensure_bench_tools() {
    local need=()
    command -v openssl >/dev/null 2>&1 || need+=("openssl")
    if (( CRYPTO_ONLY == 0 )); then
        command -v sysbench >/dev/null 2>&1 || need+=("sysbench")
        command -v fio >/dev/null 2>&1 || need+=("fio")
    fi
    if (( ${#need[@]} > 0 )); then
        if [[ "${EUID}" -ne 0 ]]; then
            log_err "缺少工具 (${need[*]})，请以 root 运行以从官方 APT 安装。"
            return 1
        fi
        if (( AUTO_MODE == 1 )) || confirm_action "将从官方 APT 安装测试工具 (${need[*]})，确认继续？" "Y"; then
            apt_install_safe "${need[@]}" >/dev/null 2>&1 || apt_install_safe "${need[@]}"
        else
            return 1
        fi
    fi
}

_run_crypto_bench() {
    local flags_str="无"
    if [[ -r /proc/cpuinfo ]]; then
        local found=""
        found=$(grep -m1 -E '^(flags|Features)' /proc/cpuinfo | grep -oE '\b(aes|avx2|avx512f|pmull|sha_ni)\b' | sort -u | paste -sd ' ' - || true)
        [[ -n "$found" ]] && flags_str="$found"
    fi
    ui_section "二、代理核心加密吞吐 (CPU 特性: ${flags_str})"
    printf "  %b%-20s %-16s %s%b\n" "$C_CYAN" "加密算法" "1KB 块吞吐" "16KB 块吞吐" "$C_RESET"
    local algo line b1k b16k m1k m16k
    for algo in aes-256-gcm chacha20-poly1305; do
        line=$(openssl speed -seconds 1 -mr -evp "$algo" 2>/dev/null | grep -E '^\+F:' | tail -n 1 || true)
        if [[ -n "$line" ]]; then
            b1k=$(awk -F: '{print $7}' <<< "$line")
            b16k=$(awk -F: '{print $9}' <<< "$line")
            m1k=$(awk -v v="${b1k:-0}" 'BEGIN{printf "%.1f MB/s", v/1048576}')
            m16k=$(awk -v v="${b16k:-0}" 'BEGIN{printf "%.1f MB/s", v/1048576}')
            printf "  %-20s %b%-16s%b %b%s%b\n" "$algo" "$C_GREEN" "$m1k" "$C_RESET" "$C_GREEN" "$m16k" "$C_RESET"
        else
            printf "  %-20s %-16s %s\n" "$algo" "-" "-"
        fi
    done
}

_parse_fio_rw() {
    local text="$1" kind="$2"
    local line bw iops
    line=$(grep -E "^[[:space:]]*${kind}:" <<< "$text" | head -n 1 || true)
    if [[ -z "$line" ]]; then
        printf '%s\n' "-"
        return 0
    fi
    iops=$(grep -oE 'IOPS=[0-9.kKmM]+' <<< "$line" | head -n 1 | cut -d= -f2 || true)
    bw=$(grep -oE 'BW=[^ ]+' <<< "$line" | head -n 1 | cut -d= -f2 || true)
    printf '%s (%s)\n' "${bw:--}" "${iops:--}"
}

main() {
    safe_clear
    if (( CRYPTO_ONLY == 1 )); then
        _ensure_bench_tools || return 1
        _run_crypto_bench
        return 0
    fi

    local cpu_time=5 mem_size="512M" fio_mb=256 fio_time=5
    local run_cpu=1 run_mem=1 run_disk=1 run_crypto=1

    if (( AUTO_MODE == 0 )); then
        ui_banner_head "性能与加密基准测试"
        log_warn "VPS TOS / 公平使用提醒：高负载 CPU/磁盘压测可能触发共享 VPS 的 CPU 积分消耗或 I/O 限速。"
        echo ""
        echo "请选择测试档位："
        echo "1. 轻量模式（推荐）：CPU 5秒 | 内存 512MB | 4块大小 fio 256MB (5秒/项) | 加密吞吐"
        echo "2. 标准模式：CPU 10秒 | 内存 1GB | 4块大小 fio 512MB (15秒/项) | 加密吞吐"
        echo "0. 取消返回"
        read -r -p "请选择 [0-2]: " mode
        case "$mode" in
            1) ;;
            2) cpu_time=10; mem_size="1G"; fio_mb=512; fio_time=15 ;;
            0) return 0 ;;
            *) log_warn "无效选择"; return 1 ;;
        esac

        confirm_action "包含 CPU 测试？" "Y" || run_cpu=0
        confirm_action "包含 内存吞吐 测试？" "Y" || run_mem=0
        confirm_action "包含 fio 4块大小随机磁盘 IOPS 测试？" "Y" || run_disk=0
        confirm_action "包含 AES-256-GCM / ChaCha20 加密吞吐测试？" "Y" || run_crypto=0
    fi

    if (( run_cpu == 0 && run_mem == 0 && run_disk == 0 && run_crypto == 0 )); then
        log_info "未选择任何测试项，已退出。"
        return 0
    fi

    _ensure_bench_tools || return 1

    local threads
    threads=$(nproc 2>/dev/null || echo 1)

    local sec_cpu="" sec_crypto="" sec_mem="" sec_disk=""
    if (( run_cpu == 1 )); then
        ui_progress_start "正在运行 CPU 单核与多核测试 (sysbench)..."
        sec_cpu=$(
            {
                ui_section "一、CPU 算力测试 (sysbench, ${cpu_time}s)"
                echo "  单核测试:"
                sysbench cpu --cpu-max-prime=20000 --threads=1 --time="$cpu_time" run \
                    | grep -E 'events per second:|total number of events:|avg:' | sed 's/^/  /' || true
                if (( threads > 1 )); then
                    echo "  多核测试 (${threads} 线程):"
                    sysbench cpu --cpu-max-prime=20000 --threads="$threads" --time="$cpu_time" run \
                        | grep -E 'events per second:|total number of events:|avg:' | sed 's/^/  /' || true
                fi
            }
        )
        ui_progress_stop
    fi

    if (( run_crypto == 1 )); then
        ui_progress_start "正在运行 AES-256-GCM / ChaCha20-Poly1305 加密基准..."
        sec_crypto=$(_run_crypto_bench)
        ui_progress_stop
    fi

    if (( run_mem == 1 )); then
        ui_progress_start "正在运行内存顺序读写测试 (sysbench)..."
        sec_mem=$(
            {
                ui_section "三、内存吞吐测试 (${mem_size})"
                sysbench memory --memory-block-size=1M --memory-total-size="$mem_size" --threads=1 run \
                    | grep -E 'Total operations:|transferred' | sed 's/^/    /' || true
            }
        )
        ui_progress_stop
    fi

    if (( run_disk == 1 )); then
        local avail_mb need_mb
        avail_mb=$(df -m . | awk 'NR==2{print $4}')
        need_mb=$(( fio_mb * 2 + 512 ))
        if (( avail_mb < need_mb )); then
            sec_disk=$(
                ui_section "四、fio 随机磁盘 IOPS 测试"
                echo "  可用空间不足 (${avail_mb} MB < 所需 ${need_mb} MB)，已跳过。"
            )
        else
            TMP_BENCH_DIR=$(mktemp -d "${PWD}/.vtb_fio_XXXXXX")
            ui_progress_start "正在运行 fio 4K~1M 混合随机读写测试..."
            sec_disk=$(
                {
                    ui_section "四、fio 混合随机读写 (50/50, size=${fio_mb}M, ${fio_time}s/项)"
                    printf "  %b%-10s %-24s %s%b\n" "$C_CYAN" "块大小" "随机读 BW (IOPS)" "随机写 BW (IOPS)" "$C_RESET"
                    local bs fio_out fio_summary r_info w_info used_fallback=0
                    for bs in 4k 64k 512k 1m; do
                        fio_out=$(fio --name="vtb_${bs}" --directory="$TMP_BENCH_DIR" --ioengine=libaio --direct=1 \
                            --rw=randrw --rwmixread=50 --bs="$bs" --iodepth=16 --numjobs=1 \
                            --size="${fio_mb}M" --time_based --runtime="$fio_time" --group_reporting 2>&1 || true)
                        fio_summary=$(grep -E '^[[:space:]]*(read|write):' <<< "$fio_out" || true)
                        if [[ -z "$fio_summary" ]]; then
                            used_fallback=1
                            fio_out=$(fio --name="vtb_${bs}" --directory="$TMP_BENCH_DIR" --ioengine=psync --direct=0 \
                                --rw=randrw --rwmixread=50 --bs="$bs" --iodepth=1 --numjobs=1 \
                                --size="${fio_mb}M" --time_based --runtime="$fio_time" --group_reporting 2>&1 || true)
                            fio_summary=$(grep -E '^[[:space:]]*(read|write):' <<< "$fio_out" || true)
                        fi
                        r_info=$(_parse_fio_rw "$fio_summary" "read")
                        w_info=$(_parse_fio_rw "$fio_summary" "write")
                        printf "  %-10s %b%-24s%b %b%s%b\n" "$bs" "$C_GREEN" "$r_info" "$C_RESET" "$C_GREEN" "$w_info" "$C_RESET"
                    done
                    if (( used_fallback == 1 )); then
                        printf "  %b注：当前文件系统不支持 libaio+direct=1，已自动切换 psync 模式完成测试。%b\n" "$C_YELLOW" "$C_RESET"
                    fi
                }
            )
            ui_progress_stop
        fi
    fi

    local full_buf=""
    full_buf=$(
        {
            ui_banner_head "性能与加密基准测试报告"
            [[ -n "$sec_cpu" ]] && printf '%s\n' "$sec_cpu"
            [[ -n "$sec_crypto" ]] && printf '%s\n' "$sec_crypto"
            [[ -n "$sec_mem" ]] && printf '%s\n' "$sec_mem"
            [[ -n "$sec_disk" ]] && printf '%s\n' "$sec_disk"
            ui_banner_tail
        }
    )

    printf '%s\n' "$full_buf"
    if (( NO_SAVE == 0 )); then
        vtb_save_report "sys_bench" "$full_buf"
    fi
}

main
