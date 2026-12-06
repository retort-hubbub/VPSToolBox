#!/usr/bin/env bash
# Rich 72-column terminal UI helpers and automatic local report archiving.
# shellcheck disable=SC2034

if [[ -n "${_VTB_UI_LOADED:-}" ]]; then
    return 0
fi
readonly _VTB_UI_LOADED=1

# Extended ANSI colors & background pills
readonly FG_BLACK='\033[30m'
readonly FG_WHITE_B='\033[1;37m'
readonly FG_DIM='\033[90m'
readonly FG_PURPLE='\033[35m'
readonly FG_BLUE='\033[34m'

readonly BG_GREEN='\033[42m'
readonly BG_YELLOW='\033[43m'
readonly BG_RED='\033[41m'
readonly BG_BLUE='\033[44m'
readonly BG_PURPLE='\033[45m'
readonly BG_CYAN='\033[46m'
readonly BG_GRAY='\033[100m'

readonly UI_WIDTH=72
VTB_PROGRESS_PID=""

_ui_strip_ansi() {
    sed -E 's/\x1B\[[0-9;]*[mK]//g' <<< "$1"
}

_ui_vis_width() {
    local clean
    clean=$(_ui_strip_ansi "$1")
    LC_ALL=C.UTF-8 wc -L <<< "$clean" 2>/dev/null || printf '%d' "${#clean}"
}

ui_rule() {
    local ch="${1:-#}" width="${2:-$UI_WIDTH}"
    local line=""
    printf -v line '%*s' "$width" ''
    printf '%s\n' "${line// /$ch}"
}

ui_center() {
    local text="$1" width="${2:-$UI_WIDTH}"
    local vw pad=0
    vw=$(_ui_vis_width "$text")
    if (( vw < width )); then
        pad=$(( (width - vw) / 2 ))
    fi
    printf '%*s%b\n' "$pad" '' "$text"
}

ui_banner_head() {
    local title="$1"
    local ts
    ts=$(date -u '+%Y-%m-%d %H:%M:%S UTC')
    printf '%b' "${C_CYAN}"
    ui_rule '#' "$UI_WIDTH"
    printf '%b' "${C_RESET}"
    ui_center "${C_BOLD}${C_PINK}${title}${C_RESET}" "$UI_WIDTH"
    ui_center "${FG_DIM}https://github.com/retort-hubbub/VPSToolBox${C_RESET}" "$UI_WIDTH"
    ui_center "${C_CYAN}报告时间：${ts}  v${VTB_VERSION}${C_RESET}" "$UI_WIDTH"
    printf '%b' "${C_CYAN}"
    ui_rule '#' "$UI_WIDTH"
    printf '%b' "${C_RESET}"
}

ui_banner_tail() {
    printf '%b' "${C_CYAN}"
    ui_rule '#' "$UI_WIDTH"
    printf '%b' "${C_RESET}"
}

ui_section() {
    local title="$1"
    local vw dash_len=4
    vw=$(_ui_vis_width "$title")
    if (( vw + 1 < UI_WIDTH )); then
        dash_len=$(( UI_WIDTH - vw - 1 ))
    fi
    local dashes="" i
    for ((i=0; i<dash_len; i++)); do
        dashes+="─"
    done
    printf '\n%b\n' "${C_BOLD}${C_CYAN}${title}${C_RESET} ${FG_DIM}${dashes}${C_RESET}"
}

ui_badge() {
    local color="$1" text="$2" bg=""
    case "$color" in
        green)  bg="$BG_GREEN" ;;
        yellow) bg="$BG_YELLOW" ;;
        red)    bg="$BG_RED" ;;
        blue)   bg="$BG_BLUE" ;;
        purple) bg="$BG_PURPLE" ;;
        cyan)   bg="$BG_CYAN" ;;
        *)      bg="$BG_GRAY" ;;
    esac
    if [[ "$color" == "yellow" ]]; then
        printf '%b' "${bg}${FG_BLACK}${C_BOLD}${text}${C_RESET}"
    else
        printf '%b' "${bg}${FG_WHITE_B}${text}${C_RESET}"
    fi
}

ui_factor_badge() {
    local val="${1,,}"
    case "$val" in
        true|yes|1) printf '%b' "${C_RED}[是]${C_RESET}" ;;
        false|no|0) printf '%b' "${C_GREEN}[否]${C_RESET}" ;;
        *)          printf '%b' "${FG_DIM}[无]${C_RESET}" ;;
    esac
}

ui_route_badge() {
    local line="$1"
    case "$line" in
        *GIA*|*9929*|*CMIN2*)
            ui_badge purple " ${line} "
            ;;
        *GT*|*CTGNet*|*4837*|*CMI*)
            ui_badge blue " ${line} "
            ;;
        *163*|*9808*)
            ui_badge yellow " ${line} "
            ;;
        *)
            ui_badge gray " ${line} "
            ;;
    esac
}

ui_ms_color() {
    local ms="$1"
    local num="${ms%ms}"
    if [[ ! "$num" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        printf '%s' "$ms"
        return 0
    fi
    if awk -v n="$num" 'BEGIN{exit !(n < 50)}'; then
        printf '%b' "${C_GREEN}${ms}${C_RESET}"
    elif awk -v n="$num" 'BEGIN{exit !(n < 150)}'; then
        printf '%b' "${C_YELLOW}${ms}${C_RESET}"
    else
        printf '%b' "${C_RED}${ms}${C_RESET}"
    fi
}

ui_risk_scale_header() {
    printf '  %-14s %b%-11s %-11s %-11s %-11s %s%b\n' \
        "" "${FG_DIM}" "极低" "低" "中等" "高" "极高" "${C_RESET}"
}

ui_risk_bar() {
    local label="$1" score="$2" low_cut="$3" high_cut="$4" max_val="$5" risk_text="${6:-}"
    if [[ ! "$score" =~ ^[0-9]+$ ]]; then
        printf '  %-14s %s\n' "${label}:" "获取受限"
        return 0
    fi
    local pos=0
    if (( score <= 0 )); then
        pos=0
    elif (( score < low_cut )); then
        pos=$(( score * 16 / low_cut ))
    elif (( score < high_cut )); then
        pos=$(( 16 + (score - low_cut) * 16 / (high_cut - low_cut) ))
    elif (( score < max_val )); then
        pos=$(( 32 + (score - high_cut) * 16 / (max_val - high_cut) ))
    else
        pos=47
    fi
    (( pos > 47 )) && pos=47

    local marker="${score}|"
    local mlen=${#marker}
    local bar="" i=0
    local start=$(( pos - mlen + 1 ))
    (( start < 0 )) && start=0
    (( start + mlen > 48 )) && start=$(( 48 - mlen ))

    for ((i=0; i<48; i++)); do
        if (( i >= start && i < start + mlen )); then
            local idx=$(( i - start ))
            bar+="${marker:idx:1}"
        else
            bar+=" "
        fi
    done

    local seg1="${bar:0:16}" seg2="${bar:16:16}" seg3="${bar:32:16}"
    local risk_col="$C_GREEN"
    if (( score >= high_cut )); then
        risk_col="$C_RED"
    elif (( score >= low_cut )); then
        risk_col="$C_YELLOW"
    fi
    printf '  %b%-14s%b %b %b\n' \
        "$C_CYAN" "${label}:" "$C_RESET" \
        "${BG_GREEN}${FG_BLACK}${C_BOLD}${seg1}${BG_YELLOW}${seg2}${BG_RED}${FG_WHITE_B}${seg3}${C_RESET}" \
        "${risk_col}${risk_text}${C_RESET}"
}

ui_progress_start() {
    local msg="${1:-正在处理...}"
    [[ -t 2 ]] || return 0
    ui_progress_stop
    (
        local frames=('|' '/' '-' '\')
        local i=0
        while true; do
            printf '\r\033[K%b[%s]%b %s' "$C_CYAN" "${frames[i % 4]}" "$C_RESET" "$msg" >&2
            ((i++))
            sleep 0.2
        done
    ) &
    VTB_PROGRESS_PID="$!"
}

ui_progress_stop() {
    if [[ -n "${VTB_PROGRESS_PID:-}" ]]; then
        kill "$VTB_PROGRESS_PID" 2>/dev/null || true
        wait "$VTB_PROGRESS_PID" 2>/dev/null || true
        VTB_PROGRESS_PID=""
        [[ -t 2 ]] && printf '\r\033[K' >&2
    fi
}

vtb_reports_dir() {
    local dir
    if [[ "${EUID}" -eq 0 ]]; then
        dir="/var/log/vpstoolbox/reports"
        mkdir -p "$dir"
        chmod 0750 "$dir"
    else
        dir="${HOME}/.local/share/vpstoolbox/reports"
        mkdir -p "$dir"
        chmod 0700 "$dir"
    fi
    printf '%s\n' "$dir"
}

vtb_save_report() {
    local prefix="$1" content="$2"
    [[ -n "$content" ]] || return 0
    local dir ts ans_path txt_path
    dir=$(vtb_reports_dir)
    ts=$(date '+%Y%m%d_%H%M%S')
    ans_path="${dir}/${prefix}_${ts}.ans"
    txt_path="${dir}/${prefix}_${ts}.txt"
    printf '%s\n' "$content" > "$ans_path"
    _ui_strip_ansi "$content" > "$txt_path"
    chmod 0640 "$ans_path" "$txt_path" 2>/dev/null || true
    log_ok "报告已自动保存至: ${txt_path} (彩色版: ${ans_path})"
}
