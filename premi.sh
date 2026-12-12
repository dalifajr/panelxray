#!/bin/bash
### Color
export DEBIAN_FRONTEND=noninteractive
export DEBCONF_NONINTERACTIVE_SEEN=true
export NEEDRESTART_MODE=a
export NEEDRESTART_SUSPEND=1
export UCF_FORCE_CONFFOLD=1

APT_NONINTERACTIVE_OPTS=(
    -o Dpkg::Options::="--force-confdef"
    -o Dpkg::Options::="--force-confold"
    -o Dpkg::Use-Pty=0
)

apt_noninteractive() {
    DEBIAN_FRONTEND=noninteractive \
    DEBCONF_NONINTERACTIVE_SEEN=true \
    NEEDRESTART_MODE=a \
    NEEDRESTART_SUSPEND=1 \
    UCF_FORCE_CONFFOLD=1 \
    apt-get "${APT_NONINTERACTIVE_OPTS[@]}" "$@" </dev/null
}

OFFICIAL_UBUNTU24_REPOS_ONLY="${OFFICIAL_UBUNTU24_REPOS_ONLY:-1}"

enforce_official_ubuntu24_repos() {
    local os_id os_ver src_file keep_file disabled_dir base_name
    os_id="$(. /etc/os-release && echo "$ID")"
    os_ver="$(. /etc/os-release && echo "$VERSION_ID")"

    if [[ "$OFFICIAL_UBUNTU24_REPOS_ONLY" != "1" ]]; then
        return 0
    fi

    if [[ "$os_id" != "ubuntu" ]] || [[ "$os_ver" != 24.04* ]]; then
        return 0
    fi

    disabled_dir="/etc/apt/sources.list.d/disabled-kyt"
    mkdir -p "$disabled_dir"

    # Keep only official Ubuntu source file, disable everything else.
    keep_file="/etc/apt/sources.list.d/ubuntu.sources"
    for src_file in /etc/apt/sources.list.d/*.sources /etc/apt/sources.list.d/*.list; do
        [[ -e "$src_file" ]] || continue
        [[ "$src_file" == "$keep_file" ]] && continue
        base_name="$(basename "$src_file")"
        mv -f "$src_file" "$disabled_dir/${base_name}.disabled"
    done
}

sanitize_apt_sources() {
    local codename
    codename="$(. /etc/os-release && echo "$VERSION_CODENAME")"
    local bad_patterns

    bad_patterns='vbernat/haproxy-2\.0|ppa\.launchpadcontent\.net/vbernat'

    rm -f /etc/apt/sources.list.d/vbernat-ubuntu-haproxy-2_0-*.list
    rm -f /etc/apt/sources.list.d/vbernat-ubuntu-haproxy-2_0-*.sources
    rm -f /etc/apt/sources.list.d/haproxy.list

    # Remove any source file containing known incompatible repositories.
    while IFS= read -r bad_file; do
        rm -f "$bad_file"
    done < <(grep -RlsE "$bad_patterns" /etc/apt/sources.list.d 2>/dev/null || true)

    if grep -RqsE "$bad_patterns" /etc/apt/sources.list 2>/dev/null; then
        sed -i -E '/vbernat\/haproxy-2\.0|ppa\.launchpadcontent\.net\/vbernat/d' /etc/apt/sources.list 2>/dev/null || true
    fi

    if [[ -n "$codename" ]] && [[ -f /etc/apt/sources.list.d/nginx.list ]]; then
        if ! curl -fsSL "https://nginx.org/packages/ubuntu/dists/${codename}/Release" >/dev/null 2>&1 &&
           ! curl -fsSL "https://nginx.org/packages/debian/dists/${codename}/Release" >/dev/null 2>&1; then
            rm -f /etc/apt/sources.list.d/nginx.list /etc/apt/preferences.d/99nginx
        fi
    fi
}

restore_official_ubuntu_sources() {
    local codename
    codename="$(. /etc/os-release && echo "${VERSION_CODENAME:-noble}")"

    mkdir -p /etc/apt/sources.list.d
    cat >/etc/apt/sources.list.d/ubuntu.sources <<EOF
Types: deb
URIs: http://mirrors.digitalocean.com/ubuntu/
Suites: ${codename} ${codename}-updates ${codename}-backports
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg

Types: deb
URIs: http://security.ubuntu.com/ubuntu/
Suites: ${codename}-security
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
EOF

    # Disable legacy monolithic list to avoid duplicate or stale third-party entries.
    : > /etc/apt/sources.list
}

safe_apt_update() {
    local tmplog bad_url log_file
    log_file="/var/log/kyt-apt-sanitize.log"
    tmplog="/tmp/apt-update-premi.$$"

    touch "$log_file" 2>/dev/null || true
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] premi.sh: apt update start" >> "$log_file"

    if apt-get update -y; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] premi.sh: apt update success without sanitize" >> "$log_file"
        return 0
    fi

    apt-get update -y 2>&1 | tee "$tmplog" >/dev/null || true
    while IFS= read -r bad_url; do
        [[ -z "$bad_url" ]] && continue
        grep -Rsl "$bad_url" /etc/apt/sources.list /etc/apt/sources.list.d 2>/dev/null | while IFS= read -r src_file; do
            if [[ "$src_file" == *.sources ]]; then
                rm -f "$src_file"
                echo "[$(date '+%Y-%m-%d %H:%M:%S')] premi.sh: removed invalid deb822 source $src_file for $bad_url" >> "$log_file"
            else
                sed -i "\|$bad_url| s|^deb |# disabled-invalid-repo deb |" "$src_file"
                sed -i "\|$bad_url| s|^deb-src |# disabled-invalid-repo deb-src |" "$src_file"
                echo "[$(date '+%Y-%m-%d %H:%M:%S')] premi.sh: disabled repo $bad_url in $src_file" >> "$log_file"
            fi
        done
    done < <(grep -Eo 'https?://[^ ]+' "$tmplog" | sed 's#/dists/.*##; s#/InRelease##; s#/Release##' | sort -u)

    rm -f "$tmplog"
    if apt-get update -y; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] premi.sh: apt update success after sanitize" >> "$log_file"
        return 0
    fi

    # Last resort for Ubuntu: rebuild official sources and retry.
    if [[ "$(. /etc/os-release && echo "$ID")" == "ubuntu" ]]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] premi.sh: fallback to official Ubuntu sources" >> "$log_file"
        restore_official_ubuntu_sources
        apt-get clean
        rm -rf /var/lib/apt/lists/*
        if apt-get update -y; then
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] premi.sh: apt update success after official source restore" >> "$log_file"
            return 0
        fi
    fi

    echo "[$(date '+%Y-%m-%d %H:%M:%S')] premi.sh: apt update failed after sanitize" >> "$log_file"
    return 1
}

PANELXRAY_API_BASE="${PANELXRAY_API_BASE:-https://belajaridn.id}"
PANELXRAY_LICENSE_KEY="${PANELXRAY_LICENSE_KEY:-}"
PANELXRAY_BUNDLE_DIR=""
REPO="https://raw.githubusercontent.com/dalifajr/panelxray/main/"
INSTALL_LOGIN_USER=""
INSTALL_LOGIN_EXP=""

cleanup_panelxray_bundle() {
    if [[ -n "${PANELXRAY_BUNDLE_DIR:-}" && -d "${PANELXRAY_BUNDLE_DIR}" ]]; then
        rm -rf "${PANELXRAY_BUNDLE_DIR}" 2>/dev/null || true
    fi
}
trap cleanup_panelxray_bundle EXIT

wget() {
    if [[ -n "${PANELXRAY_BUNDLE_DIR:-}" ]]; then
        local out_file="" url="" arg prev=""
        for arg in "$@"; do
            if [[ "$prev" == "-O" || "$prev" == "-qO" ]]; then
                out_file="$arg"
                prev=""
                continue
            fi
            if [[ "$arg" == "-O"* && "$arg" != "-O" ]]; then
                out_file="${arg#-O}"
            elif [[ "$arg" == "-qO"* && "$arg" != "-qO" ]]; then
                out_file="${arg#-qO}"
            elif [[ "$arg" == "${REPO}"* ]]; then
                url="$arg"
            fi
            prev="$arg"
        done
        if [[ -n "$url" && -n "$out_file" ]]; then
            local rel="${url#${REPO}}"
            if [[ -f "${PANELXRAY_BUNDLE_DIR}/${rel}" ]]; then
                mkdir -p "$(dirname "$out_file")" 2>/dev/null || true
                cp -f "${PANELXRAY_BUNDLE_DIR}/${rel}" "$out_file"
                return 0
            fi
        fi
    fi
    command wget "$@"
}

# ──────────────────────────────────────────────────────────────────────────
#  MODERN MINIMALIST TERMINAL UI ENGINE (Inspired by cli.py DosUI / S)
# ──────────────────────────────────────────────────────────────────────────
INSTALL_APP_VERSION="2.0"
INSTALL_LOG_FILE="/var/log/panelxray-install.log"
UI_R=$'\033[0m'
UI_B=$'\033[1m'
UI_D=$'\033[2m'
UI_WHITE=$'\033[97;1m'
UI_CYAN=$'\033[96;1m'
UI_GREEN=$'\033[92;1m'
UI_YELLOW=$'\033[93;1m'
UI_RED=$'\033[91;1m'
UI_GRAY=$'\033[90m'
UI_ACC=$'\033[38;5;75m'
UI_ACC2=$'\033[38;5;117m'
UI_OK=$'\033[38;5;114m'
UI_WARN=$'\033[38;5;221m'
UI_ERR=$'\033[38;5;203m'
UI_MUTED=$'\033[38;5;243m'
UI_FAINT=$'\033[38;5;238m'
UI_EL=$'\033[2K'
UI_HIDE=$'\033[?25l'
UI_SHOW=$'\033[?25h'
UI_SPIN_FRAMES=("⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏")

UI_LOGS=()
UI_RENDERED_ONCE=0
UI_LAST_SIZE=""
UI_ACTIVE_STEP_PID=""
UI_DASH_ACTIVE=0
UI_CURRENT_LABEL="Persiapan Sistem"
UI_LIVE_SUB=""
UI_META_USER="—"
UI_META_EXP="—"
UI_META_IP="—"
UI_META_OS="—"
UI_META_ARCH="—"
UI_META_RAM="—"
UI_META_DOMAIN="—"

ui_cleanup() {
    if [[ -n "${UI_ACTIVE_STEP_PID:-}" ]] && kill -0 "$UI_ACTIVE_STEP_PID" 2>/dev/null; then
        kill "$UI_ACTIVE_STEP_PID" 2>/dev/null || true
    fi
    [[ -t 1 ]] && printf '%s%s' "$UI_SHOW" "$UI_R"
}
trap ui_cleanup EXIT
trap 'ui_cleanup; printf "\n  %s▲  Instalasi dihentikan oleh pengguna.%s\n  %sLog lengkap: %s%s\n\n" "$UI_WARN" "$UI_R" "$UI_MUTED" "$INSTALL_LOG_FILE" "$UI_R"; exit 130' INT TERM

ui_get_term_size() {
    local cols=80 rows=24
    if command -v tput >/dev/null 2>&1 && [[ -t 1 ]]; then
        cols="$(tput cols 2>/dev/null || echo 80)"
        rows="$(tput lines 2>/dev/null || echo 24)"
    elif [[ -n "${COLUMNS:-}" ]]; then
        cols="$COLUMNS"
        rows="${LINES:-24}"
    fi
    [[ "$cols" =~ ^[0-9]+$ ]] || cols=80
    [[ "$rows" =~ ^[0-9]+$ ]] || rows=24
    (( cols < 52 )) && cols=52
    (( rows < 18 )) && rows=18
    UI_COLS="$cols"
    UI_ROWS="$rows"
}

ui_repeat() {
    local ch="$1" n="$2" out=""
    (( n <= 0 )) && return 0
    printf -v out '%*s' "$n" ''
    printf '%s' "${out// /$ch}"
}

ui_clip() {
    local s="${1:-—}" max="${2:-20}"
    [[ -z "$s" ]] && s="—"
    if (( max <= 1 )); then
        printf '%s' "${s:0:max}"
    elif (( ${#s} > max )); then
        printf '%s…' "${s:0:$((max - 1))}"
    else
        printf '%s' "$s"
    fi
}

ui_pad_right() {
    local txt="$1" target="$2" len pad
    len="${#txt}"
    if (( len >= target )); then
        printf '%s' "$txt"
    else
        pad=$((target - len))
        printf '%s%*s' "$txt" "$pad" ""
    fi
}

ui_rule() {
    local min_w="${1:-48}" max_w="${2:-88}" rw
    ui_get_term_size
    rw=$((UI_COLS - 4))
    (( rw < min_w )) && rw="$min_w"
    (( rw > max_w )) && rw="$max_w"
    printf '  %s%s%s\n' "$UI_FAINT" "$(ui_repeat "─" "$rw")" "$UI_R"
}

ui_banner() {
    local subtitle="${1:-Autonomous VPN Server Deployment Pipeline — Stable Edition}"
    printf '\n'
    printf '  %sPanelXray Installer%s  %sv%s%s\n' "$UI_WHITE" "$UI_R" "$UI_FAINT" "$INSTALL_APP_VERSION" "$UI_R"
    printf '  %s%s%s\n' "$UI_FAINT" "$subtitle" "$UI_R"
    ui_rule 48 88
    printf '\n'
}

ui_section() {
    local title="$1" tag="${2:-}"
    printf '\n'
    if [[ -n "$tag" ]]; then
        printf '  %s%s%s  %s%s%s\n' "$UI_WHITE" "$title" "$UI_R" "$UI_FAINT" "$tag" "$UI_R"
    else
        printf '  %s%s%s\n' "$UI_WHITE" "$title" "$UI_R"
    fi
    ui_rule 48 88
}

ui_status() {
    local tag="$1" msg="$2" col ico
    case "$tag" in
        ok)   col="$UI_OK";    ico="✔" ;;
        err)  col="$UI_ERR";   ico="✖" ;;
        warn) col="$UI_WARN";  ico="▲" ;;
        wait) col="$UI_ACC2";  ico="›" ;;
        *)    col="$UI_ACC";   ico="●" ;;
    esac
    printf '  %s%s%s  %s\n' "$col" "$ico" "$UI_R" "$msg"
}

ui_add_log() {
    local tag="$1" msg="$2" ts
    ts="$(date '+%H:%M:%S')"
    UI_LOGS+=("${ts}|${tag}|${msg}")
    if (( ${#UI_LOGS[@]} > 250 )); then
        UI_LOGS=("${UI_LOGS[@]: -250}")
    fi
}

ui_clean_stream() {
    tr '\r' '\n' \
        | sed -E $'s/\x1B\\[[0-9;?]*[ -/]*[@-~]//g; s/\x1B\\][^\x07\x1B]*(\x07|\x1B\\\\)//g; s/\x1B[()][A-Za-z0-9]//g; s/\x1B[=>]//g' \
        | sed -E 's/[[:cntrl:]]//g; s/^[[:space:]]+//; s/[[:space:]]+$//; s/[[:space:]]{2,}/ /g' \
        | grep -v '^$' \
        | grep -vE '^(=+|-+|#+|\.+|\(B|\(0)$' || true
}

ui_extract_last_line() {
    local logfile="$1"
    [[ -s "$logfile" ]] || return 0
    tail -n 16 "$logfile" 2>/dev/null | ui_clean_stream | tail -n 1
}

ui_ingest_step_log() {
    local logfile="$1" from_line="$2" to_line="$3" raw_line tag msg
    (( to_line <= from_line )) && return 0
    while IFS= read -r raw_line; do
        [[ -z "$raw_line" ]] && continue
        case "$raw_line" in
            "✔ "*)  tag="ok";   msg="${raw_line#✔ }" ;;
            "✖ "*)  tag="err";  msg="${raw_line#✖ }" ;;
            "▲ "*)  tag="warn"; msg="${raw_line#▲ }" ;;
            "● "*)  tag="info"; msg="${raw_line#● }" ;;
            *"WARNING"*|*"WARN:"*|*"Warning:"*) tag="warn"; msg="$raw_line" ;;
            *"ERROR"*|*"Error:"*|*"FAILED"*|*"E: "*) tag="err"; msg="$raw_line" ;;
            *)      tag="sub";  msg="$raw_line" ;;
        esac
        ui_add_log "$tag" "$msg"
    done < <(sed -n "$((from_line + 1)),${to_line}p" "$logfile" 2>/dev/null | ui_clean_stream)
}

ui_refresh_meta() {
    if [[ -s /etc/xray/domain ]]; then
        UI_META_DOMAIN="$(tr -d '\r\n ' < /etc/xray/domain 2>/dev/null || echo "—")"
    elif [[ -s /root/domain ]]; then
        UI_META_DOMAIN="$(tr -d '\r\n ' < /root/domain 2>/dev/null || echo "—")"
    fi
    [[ -z "$UI_META_DOMAIN" ]] && UI_META_DOMAIN="—"
    UI_META_USER="${username:-${INSTALL_LOGIN_USER:-User}}"
    UI_META_EXP="${exp:-${INSTALL_LOGIN_EXP:-Lifetime}}"
    UI_META_IP="${IP:-${ipsaya:-—}}"
    UI_META_OS="${OS_Name:-$(grep -w PRETTY_NAME /etc/os-release 2>/dev/null | head -n1 | cut -d= -f2- | tr -d '"')}"
    [[ -z "$UI_META_OS" ]] && UI_META_OS="Linux"
    UI_META_ARCH="${SYS_ARCH:-$(uname -m)}"
    if [[ -n "${Ram_Total:-}" && "${Ram_Total:-0}" -gt 0 ]]; then
        UI_META_RAM="${Ram_Usage:-0} / ${Ram_Total} MB"
    fi
}

ui_render_dashboard() {
    local spin_idx="${1:-0}" badge="${2:-[AUTO-INSTALL]}"
    [[ -t 1 ]] || return 0

    ui_get_term_size
    ui_refresh_meta

    local curr_size="${UI_COLS}x${UI_ROWS}"
    local resized=0
    if [[ -n "$UI_LAST_SIZE" && "$UI_LAST_SIZE" != "$curr_size" ]]; then
        resized=1
    fi
    UI_LAST_SIZE="$curr_size"

    local w=$((UI_COLS - 2))
    (( w < 52 )) && w=52
    (( w > 116 )) && w=116
    local rule_len=$((w - 4))
    (( rule_len < 44 )) && rule_len=44
    local sep_line="  ${UI_GRAY}$(ui_repeat "─" "$rule_len")${UI_R}"

    local now_ts elapsed mins secs time_str
    now_ts="$(date +%s)"
    elapsed=$((now_ts - ${start:-now_ts}))
    (( elapsed < 0 )) && elapsed=0
    mins=$((elapsed / 60))
    secs=$((elapsed % 60))
    printf -v time_str '%02d:%02d' "$mins" "$secs"

    local out=""
    local title_left="PANELXRAY INSTALLER PIPELINE"
    local badge_right="v${INSTALL_APP_VERSION} ${badge}"
    out+=$'\033[K\n'
    if (( w >= 72 )); then
        local pad_hdr=$((rule_len - ${#title_left} - ${#badge_right}))
        (( pad_hdr < 2 )) && pad_hdr=2
        out+="  ${UI_WHITE}${title_left}${UI_R}$(ui_repeat " " "$pad_hdr")${UI_GRAY}${badge_right}${UI_R}"$'\033[K\n'
    else
        out+="  ${UI_WHITE}${title_left}${UI_R}  ${UI_GRAY}${badge_right}${UI_R}"$'\033[K\n'
    fi
    out+="${sep_line}"$'\033[K\n'

    local u_raw="@${UI_META_USER}"
    if (( w < 76 )); then
        local c1_w=$(((rule_len - 20) / 2))
        (( c1_w < 12 )) && c1_w=12
        local c2_w=$((rule_len - 20 - c1_w))
        (( c2_w < 10 )) && c2_w=10
        local full_w=$((rule_len - 11))
        (( full_w < 20 )) && full_w=20

        local u_val exp_val ip_val arch_val os_val dom_val
        u_val="$(ui_pad_right "$(ui_clip "$u_raw" "$c1_w")" "$c1_w")"
        ip_val="$(ui_pad_right "$(ui_clip "$UI_META_IP" "$c1_w")" "$c1_w")"
        arch_val="$(ui_pad_right "$(ui_clip "$UI_META_ARCH" "$c1_w")" "$c1_w")"
        exp_val="$(ui_clip "$UI_META_EXP" "$c2_w")"
        os_val="$(ui_clip "$UI_META_OS" "$full_w")"
        dom_val="$(ui_clip "$UI_META_DOMAIN" "$full_w")"

        out+="    ${UI_GRAY}User   :${UI_R} ${UI_WHITE}${u_val}${UI_R}  ${UI_GRAY}Time :${UI_R} ${UI_WHITE}${time_str}${UI_R}"$'\033[K\n'
        out+="    ${UI_GRAY}IP VPS :${UI_R} ${UI_WHITE}${ip_val}${UI_R}  ${UI_GRAY}Exp  :${UI_R} ${UI_WHITE}${exp_val}${UI_R}"$'\033[K\n'
        out+="    ${UI_GRAY}Arch   :${UI_R} ${UI_WHITE}${arch_val}${UI_R}  ${UI_GRAY}RAM  :${UI_R} ${UI_WHITE}$(ui_clip "$UI_META_RAM" "$c2_w")${UI_R}"$'\033[K\n'
        out+="    ${UI_GRAY}OS     :${UI_R} ${UI_CYAN}${os_val}${UI_R}"$'\033[K\n'
        out+="    ${UI_GRAY}Domain :${UI_R} ${UI_WHITE}${dom_val}${UI_R}"$'\033[K\n'
    else
        local avail=$((rule_len - 29))
        (( avail < 36 )) && avail=36
        local c1_w=$((avail * 34 / 100))
        (( c1_w < 14 )) && c1_w=14
        (( c1_w > 26 )) && c1_w=26
        local c2_w=$((avail * 42 / 100))
        (( c2_w < 14 )) && c2_w=14
        (( c2_w > 36 )) && c2_w=36
        local c3_w=$((avail - c1_w - c2_w))
        (( c3_w < 8 )) && c3_w=8

        local u_val os_val ip_val arch_val exp_val dom_val ram_val
        u_val="$(ui_pad_right "$(ui_clip "$u_raw" "$c1_w")" "$c1_w")"
        os_val="$(ui_pad_right "$(ui_clip "$UI_META_OS" "$c2_w")" "$c2_w")"
        ip_val="$(ui_pad_right "$(ui_clip "$UI_META_IP" "$c1_w")" "$c1_w")"
        arch_val="$(ui_pad_right "$(ui_clip "$UI_META_ARCH" "$c2_w")" "$c2_w")"
        exp_val="$(ui_clip "$UI_META_EXP" "$c3_w")"
        dom_val="$(ui_pad_right "$(ui_clip "$UI_META_DOMAIN" "$c1_w")" "$c1_w")"
        ram_val="$(ui_clip "$UI_META_RAM" "$((c2_w + c3_w + 8))")"

        out+="    ${UI_GRAY}User   :${UI_R} ${UI_WHITE}${u_val}${UI_R} ${UI_GRAY}OS     :${UI_R} ${UI_CYAN}${os_val}${UI_R} ${UI_GRAY}Time :${UI_R} ${UI_WHITE}${time_str}${UI_R}"$'\033[K\n'
        out+="    ${UI_GRAY}IP VPS :${UI_R} ${UI_WHITE}${ip_val}${UI_R} ${UI_GRAY}Arch   :${UI_R} ${UI_WHITE}${arch_val}${UI_R} ${UI_GRAY}Exp  :${UI_R} ${UI_WHITE}${exp_val}${UI_R}"$'\033[K\n'
        out+="    ${UI_GRAY}Domain :${UI_R} ${UI_WHITE}${dom_val}${UI_R} ${UI_GRAY}RAM    :${UI_R} ${UI_WHITE}${ram_val}${UI_R}"$'\033[K\n'
    fi

    # Progress bar (exact DosUI style: ━ filled green + ┄ remaining gray)
    local total_s="${INSTALL_TOTAL_STEPS:-25}"
    local cur_s="${INSTALL_CURRENT_STEP:-0}"
    local pct=0
    if (( total_s > 0 )); then
        pct=$((cur_s * 100 / total_s))
        (( pct > 100 )) && pct=100
    fi
    local bar_len=$(((rule_len - 36) / 2))
    (( bar_len < 12 )) && bar_len=12
    (( bar_len > 32 )) && bar_len=32
    local st_max=$((rule_len - bar_len - 23))
    (( st_max < 16 )) && st_max=16

    local filled=$((bar_len * pct / 100))
    (( pct > 0 && filled == 0 )) && filled=1
    (( filled > bar_len )) && filled="$bar_len"
    local remain=$((bar_len - filled))
    local bar="${UI_GREEN}$(ui_repeat "━" "$filled")${UI_GRAY}$(ui_repeat "┄" "$remain")${UI_R}"

    local st_raw st_txt spin_ch pct_str
    printf -v st_raw '[%02d/%02d] %s' "$cur_s" "$total_s" "$UI_CURRENT_LABEL"
    st_txt="$(ui_pad_right "$(ui_clip "$st_raw" "$st_max")" "$st_max")"
    printf -v pct_str '%3d%%' "$pct"
    if [[ "$badge" == "[SELESAI]" ]]; then
        spin_ch="${UI_GREEN}✔${UI_R}"
    else
        spin_ch="${UI_ACC}${UI_SPIN_FRAMES[$((spin_idx % ${#UI_SPIN_FRAMES[@]}))]}${UI_R}"
    fi
    out+="    ${UI_GRAY}Tahap  :${UI_R} ${UI_CYAN}${st_txt}${UI_R} [${bar}] ${pct_str} ${spin_ch}"$'\033[K\n'
    out+="${sep_line}"$'\033[K\n'

    # Adaptive Full-Height Live Log Window (fills 100% of available terminal rows)
    local hdr_rows=8
    (( w < 76 )) && hdr_rows=10
    local max_logs=$((UI_ROWS - hdr_rows - 3))
    (( max_logs < 5 )) && max_logs=5

    local total_logs="${#UI_LOGS[@]}"
    local start_idx=0
    if (( total_logs > max_logs )); then
        start_idx=$((total_logs - max_logs))
    fi
    local max_tlen=$((rule_len - 16))
    (( max_tlen < 22 )) && max_tlen=22

    local i idx entry ts tag text marker
    for (( i = 0; i < max_logs; i++ )); do
        idx=$((start_idx + i))
        if (( idx < total_logs )); then
            entry="${UI_LOGS[$idx]}"
            ts="${entry%%|*}"
            entry="${entry#*|}"
            tag="${entry%%|*}"
            text="${entry#*|}"
            case "$tag" in
                ok)   marker="${UI_GREEN}✔${UI_R}" ;;
                err)  marker="${UI_RED}✖${UI_R}" ;;
                warn) marker="${UI_YELLOW}▲${UI_R}" ;;
                sub)  marker="${UI_GRAY}›${UI_R}" ;;
                *)    marker="${UI_CYAN}●${UI_R}" ;;
            esac
            out+="    ${UI_GRAY}[${ts}]${UI_R} ${marker}  $(ui_clip "$text" "$max_tlen")"$'\033[K\n'
        else
            out+=$'\033[K\n'
        fi
    done

    out+="${sep_line}"$'\033[K\n'
    local footer_left="[Ctrl+C] Hentikan Proses"
    local footer_right="[Log] ${INSTALL_LOG_FILE}"
    if (( w >= 68 )); then
        local f_pad=$((rule_len - ${#footer_left} - ${#footer_right} - 2))
        (( f_pad < 2 )) && f_pad=2
        out+="    ${UI_GRAY}${footer_left}$(ui_repeat " " "$f_pad")${footer_right}${UI_R}"$'\033[K\n'
    else
        out+="    ${UI_GRAY}${footer_left}   ${footer_right}${UI_R}"$'\033[K\n'
    fi

    if (( UI_RENDERED_ONCE == 0 || resized == 1 )); then
        clear
        printf '%s%s\033[J' "$UI_HIDE" "$out"
        UI_RENDERED_ONCE=1
    else
        printf '\033[H%s\033[J' "$out"
    fi
}

ui_run_bg_with_spinner() {
    local msg="$1"
    shift
    local tmp_log pid i=0 rc=0 sub=""
    mkdir -p "$(dirname "$INSTALL_LOG_FILE")" 2>/dev/null || true
    tmp_log="$(mktemp /tmp/panelxray-prep.XXXXXX.log)"
    ( "$@" ) </dev/null >"$tmp_log" 2>&1 &
    pid=$!
    UI_ACTIVE_STEP_PID="$pid"
    if [[ -t 1 ]]; then
        printf '%s' "$UI_HIDE"
        while kill -0 "$pid" 2>/dev/null; do
            sub="$(ui_extract_last_line "$tmp_log")"
            if [[ -n "$sub" ]]; then
                printf '\r%s  %s%s%s  %s %s— %s%s' \
                    "$UI_EL" "$UI_ACC" "${UI_SPIN_FRAMES[$((i % ${#UI_SPIN_FRAMES[@]}))]}" "$UI_R" \
                    "$msg" "$UI_MUTED" "$(ui_clip "$sub" 42)" "$UI_R"
            else
                printf '\r%s  %s%s%s  %s' \
                    "$UI_EL" "$UI_ACC" "${UI_SPIN_FRAMES[$((i % ${#UI_SPIN_FRAMES[@]}))]}" "$UI_R" "$msg"
            fi
            i=$((i + 1))
            sleep 0.12
        done
        wait "$pid" || rc=$?
        UI_ACTIVE_STEP_PID=""
        printf '\r%s%s' "$UI_EL" "$UI_SHOW"
    else
        wait "$pid" || rc=$?
        UI_ACTIVE_STEP_PID=""
    fi
    cat "$tmp_log" >>"$INSTALL_LOG_FILE" 2>/dev/null || true
    rm -f "$tmp_log"
    return "$rc"
}

bootstrap_license_library() {
    local script_dir lib_path
    script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    for lib_path in \
        "${script_dir}/scripts/lib/license.sh" \
        "${script_dir}/../lib/license.sh" \
        "/usr/local/lib/panelxray/license.sh"; do
        if [[ -r "$lib_path" ]]; then
            # shellcheck disable=SC1090
            . "$lib_path"
            return 0
        fi
    done

    mkdir -p /usr/local/lib/panelxray
    if curl -fsSL --max-time 25 "${REPO}scripts/lib/license.sh" -o /usr/local/lib/panelxray/license.sh 2>/dev/null || \
       wget -qO /usr/local/lib/panelxray/license.sh "${REPO}scripts/lib/license.sh" 2>/dev/null; then
        sed -i 's/\r$//' /usr/local/lib/panelxray/license.sh 2>/dev/null || true
        chmod 755 /usr/local/lib/panelxray/license.sh
        # shellcheck disable=SC1091
        . /usr/local/lib/panelxray/license.sh
        return 0
    fi
    return 1
}

enforce_subscription_login() {
    local input_key
    clear
    ui_banner "Autonomous VPN Server Deployment Pipeline — Ubuntu & Debian"
    ui_section "Autentikasi Lisensi ECDSA P-256" "(Pre-Install)"
    printf '  %sMasukkan License Key dari %s%s\n\n' "$UI_FAINT" "$PANELXRAY_API_BASE" "$UI_R"

    if ! bootstrap_license_library; then
        ui_status err "Gagal memuat library verifikasi lisensi."
        exit 1
    fi

    input_key="${PANELXRAY_LICENSE_KEY:-}"
    if [[ -z "$input_key" ]]; then
        printf '  %s❯%s License Key (PXR-XXXX-XXXX-XXXX-XXXX): ' "$UI_ACC" "$UI_R"
        read -r input_key
    fi
    input_key="$(echo "$input_key" | xargs)"
    if [[ -z "$input_key" ]]; then
        ui_status err "License Key tidak boleh kosong."
        exit 1
    fi

    if ! panelxray_activate "$PANELXRAY_API_BASE" "$input_key" "$INSTALL_APP_VERSION"; then
        ui_status err "Aktivasi lisensi gagal: ${PANELXRAY_LAST_ERROR:-Lisensi tidak valid.}"
        exit 1
    fi

    INSTALL_LOGIN_USER="${PANELXRAY_LABEL:-Client}"
    INSTALL_LOGIN_EXP="${PANELXRAY_EXPIRY:-Lifetime}"

    if [[ -n "${PANELXRAY_REL_URL:-}" && -n "${PANELXRAY_REL_DECRYPT_KEY:-}" ]]; then
        PANELXRAY_BUNDLE_DIR="$(mktemp -d /tmp/panelxray-bundle.XXXXXX)"
        ui_status ok "Lisensi terverifikasi (ECDSA P-256). Mengunduh & mendekripsi rilis ${PANELXRAY_REL_VERSION}..."
        if ! panelxray_fetch_and_decrypt_release "$PANELXRAY_BUNDLE_DIR"; then
            ui_status err "Gagal mendekripsi paket rilis: ${PANELXRAY_LAST_ERROR:-error}"
            exit 1
        fi
        if [[ -f "${PANELXRAY_BUNDLE_DIR}/scripts/lib/license.sh" ]]; then
            mkdir -p /usr/local/lib/panelxray
            cp -f "${PANELXRAY_BUNDLE_DIR}/scripts/lib/license.sh" /usr/local/lib/panelxray/license.sh
            chmod 755 /usr/local/lib/panelxray/license.sh
        fi
    fi

    printf '\n'
    ui_status ok "Lisensi aktif! Mempersiapkan repositori & lingkungan sistem..."
    printf '    %sClient    :%s %s%s%s\n' "$UI_GRAY" "$UI_R" "$UI_WHITE" "$INSTALL_LOGIN_USER" "$UI_R"
    printf '    %sExpiry    :%s %s%s%s\n' "$UI_GRAY" "$UI_R" "$UI_CYAN" "$INSTALL_LOGIN_EXP" "$UI_R"
    printf '    %sWatermark :%s %s%s%s\n\n' "$UI_GRAY" "$UI_R" "$UI_ACC" "${PANELXRAY_WATERMARK:--}" "$UI_R"
}

mkdir -p "$(dirname "$INSTALL_LOG_FILE")" 2>/dev/null || true
: >"$INSTALL_LOG_FILE" 2>/dev/null || true

if [ "${EUID}" -ne 0 ]; then
    ui_status err "Script ini harus dijalankan sebagai root (gunakan sudo -i atau login root)."
    exit 1
fi
if [ "$(systemd-detect-virt 2>/dev/null || true)" == "openvz" ]; then
    ui_status err "Virtualisasi OpenVZ tidak didukung."
    exit 1
fi

# Set zona waktu lebih awal agar seluruh timestamp log konsisten WIB sejak awal
timedatectl set-timezone Asia/Jakarta >/dev/null 2>&1 || ln -fs /usr/share/zoneinfo/Asia/Jakarta /etc/localtime 2>/dev/null || true

# Fungsi input domain (dipanggil sebelum instalasi otomatis dimulai)
function pasang_domain() {
    clear
    ui_banner "Konfigurasi Domain Server — Form Pra-Instalasi"
    ui_section "Pilih Mode Domain" "(SSL · Xray · Nginx · HAProxy · OpenVPN)"
    printf '\n'
    printf '  %s 1 %s %sDomain Sendiri%s              %s(Subdomain milik Anda yang sudah dipointing ke IP VPS)%s\n' "$UI_ACC" "$UI_R" "$UI_WHITE" "$UI_R" "$UI_FAINT" "$UI_R"
    printf '  %s 2 %s %sDomain Random Cloudflare%s    %s(Konfigurasi otomatis via Cloudflare API — BETA)%s\n' "$UI_ACC" "$UI_R" "$UI_WHITE" "$UI_R" "$UI_FAINT" "$UI_R"
    printf '  %s ⏎ %s %sAuto Domain (sslip.io)%s      %s(Instan menggunakan IP VPS tanpa setup DNS manual)%s\n' "$UI_MUTED" "$UI_R" "$UI_WHITE" "$UI_R" "$UI_FAINT" "$UI_R"
    printf '\n'
    printf '  %s❯%s Pilih mode [1/2/Enter]: ' "$UI_ACC" "$UI_R"
    read -r host
    printf '\n'
    if [[ "$host" == "1" ]]; then
        printf '  %s❯%s Masukkan Subdomain: ' "$UI_ACC" "$UI_R"
        read -r host1
        host1="$(printf '%s' "$host1" | tr -d '\r\n ')"
        if [[ -z "$host1" ]]; then
            fallback_ip="$(curl -fsS --max-time 8 https://ipv4.icanhazip.com 2>/dev/null || hostname -I | awk '{print $1}')"
            host1="${fallback_ip}.sslip.io"
        fi
        mkdir -p /var/lib/kyt /etc/xray
        echo "IP=" >> /var/lib/kyt/ipvps.conf
        echo "$host1" > /etc/xray/domain
        echo "$host1" > /root/domain
        ui_status ok "Domain disimpan: ${UI_WHITE}${host1}${UI_R}"
        sleep 0.6
    elif [[ "$host" == "2" ]]; then
        ui_status wait "Memuat utilitas Cloudflare DNS..."
        wget -q "${REPO}limit/cf-arm.sh" -O /root/cf.sh && sed -i 's/\r$//' /root/cf.sh && chmod +x /root/cf.sh && /root/cf.sh
        rm -f /root/cf.sh
    else
        fallback_ip="$(curl -fsS --max-time 8 https://ipv4.icanhazip.com 2>/dev/null || hostname -I | awk '{print $1}')"
        auto_domain="${fallback_ip:-localhost}"
        if [[ "$auto_domain" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            auto_domain="${auto_domain}.sslip.io"
        fi
        mkdir -p /var/lib/kyt /etc/xray
        echo "IP=" >> /var/lib/kyt/ipvps.conf
        echo "$auto_domain" > /etc/xray/domain
        echo "$auto_domain" > /root/domain
        ui_status ok "Auto Domain digunakan: ${UI_WHITE}${auto_domain}${UI_R}"
        sleep 0.6
    fi
    if [[ ! -s /etc/xray/domain && -s /root/domain ]]; then
        cp -f /root/domain /etc/xray/domain
    elif [[ -s /etc/xray/domain && ! -s /root/domain ]]; then
        cp -f /etc/xray/domain /root/domain
    fi
}

enforce_subscription_login

enforce_official_ubuntu24_repos >>"$INSTALL_LOG_FILE" 2>&1 || true
sanitize_apt_sources >>"$INSTALL_LOG_FILE" 2>&1 || true
if ! ui_run_bg_with_spinner "Memperbarui indeks paket APT..." safe_apt_update; then
    ui_status err "Repositori APT bermasalah. Periksa /var/log/kyt-apt-sanitize.log"
    exit 1
fi
ui_run_bg_with_spinner "Memasang utilitas dasar (curl, wget, gawk)..." apt_noninteractive install -y --no-install-recommends curl wget gawk || true
ui_status ok "Repositori & paket prasyarat siap"
Green="\e[92;1m"
RED="\033[31m"
YELLOW="\033[33m"
BLUE="\033[36m"
FONT="\033[0m"
GREENBG="\033[42;37m"
REDBG="\033[41;37m"
OK="${Green}✔${FONT}"
ERROR="${RED}✖${FONT}"
GRAY="\e[1;30m"
NC='\e[0m'
red='\e[1;31m'
green='\e[0;32m'
TIME=$(date '+%d %b %Y')
ipsaya="$(curl -fsS --max-time 8 https://ipinfo.io/ip 2>/dev/null || curl -fsS --max-time 8 https://ipv4.icanhazip.com 2>/dev/null || hostname -I | awk '{print $1}')"
TIMES="10"
CHATID="${INSTALL_NOTIFY_CHATID:-}"
KEY="${INSTALL_NOTIFY_TOKEN:-}"
URL="https://api.telegram.org/bot${KEY}/sendMessage"
export IP="${ipsaya}"
MYIP="${ipsaya}"

# Username & Expiry
username="${INSTALL_LOGIN_USER:-$(cat /usr/bin/user 2>/dev/null || hostname -s 2>/dev/null || echo User)}"
expx="${INSTALL_LOGIN_EXP:-$(cat /usr/bin/e 2>/dev/null || echo Lifetime)}"
echo "$username" >/usr/bin/user
echo "$expx" >/usr/bin/e
username=$(cat /usr/bin/user 2>/dev/null || echo User)
oid=$(cat /usr/bin/ver 2>/dev/null || echo "latest")
exp=$(cat /usr/bin/e 2>/dev/null || echo Lifetime)
valid="$exp"
today=$(date -d "0 days" +"%Y-%m-%d")
certifacate="Unknown"
if [[ "$valid" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
    d1=$(date -d "$valid" +%s 2>/dev/null || echo 0)
    d2=$(date -d "$today" +%s 2>/dev/null || echo 0)
    if [[ "$d1" -gt 0 && "$d2" -gt 0 ]]; then
        certifacate=$(((d1 - d2) / 86400))
    fi
fi
DATE=$(date +'%Y-%m-%d')
datediff() {
    d1=$(date -d "$1" +%s)
    d2=$(date -d "$2" +%s)
    echo -e "$COLOR1 $NC Expiry In   : $(( (d1 - d2) / 86400 )) Days"
}
Info="(${green}Active${NC})"
Error="(${RED}ExpiRED${NC})"
Exp1="$exp"
if [[ "$Exp1" == "Lifetime" ]] || [[ $today < $Exp1 ]]; then
    sts="${Info}"
else
    sts="${Error}"
fi

# System info
SYS_ARCH="$(uname -m)"
OS_ID="$(. /etc/os-release 2>/dev/null && echo "$ID")"
OS_Name="$(. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME")"
export OS_Name
export Kernel="$(uname -r)"
export Arch="$SYS_ARCH"
export tanggal="$(date -d "0 days" +"%d-%m-%Y - %X")"
mem_used=0
mem_total=0
while IFS=":" read -r a b; do
    case $a in
        "MemTotal") ((mem_used+=${b/kB})); mem_total="${b/kB}" ;;
        "Shmem") ((mem_used+=${b/kB})) ;;
        "MemFree" | "Buffers" | "Cached" | "SReclaimable")
            mem_used="$((mem_used-=${b/kB}))" ;;
    esac
done < /proc/meminfo
Ram_Usage="$((mem_used / 1024))"
Ram_Total="$((mem_total / 1024))"

# ── Form Input Pra-Instalasi (Domain & Password Default didahulukan sebelum proses otomatis) ──
pasang_domain
PRE_DOMAIN="$(tr -d '\r\n ' < /etc/xray/domain 2>/dev/null || echo "—")"
if declare -F password_default >/dev/null 2>&1; then
    clear
    ui_banner "Konfigurasi Password Default — Form Pra-Instalasi"
    ui_section "Atur Password Default" "(Pra-Instalasi)"
    password_default
fi

# Welcome & Preflight Overview Screen (semua input sudah lengkap, siap jalan otomatis 100%)
clear
ui_banner "Autonomous VPN Server Deployment Pipeline — Stable Edition"
ui_section "Informasi Server & Konfigurasi" "(Siap Instalasi Otomatis)"
printf '    %sUser   :%s %s%s%s  %sOS     :%s %s%s%s\n' "$UI_GRAY" "$UI_R" "$UI_WHITE" "$(ui_pad_right "$(ui_clip "@${username}" 22)" 22)" "$UI_R" "$UI_GRAY" "$UI_R" "$UI_CYAN" "$OS_Name" "$UI_R"
printf '    %sExpiry :%s %s%s%s  %sArch   :%s %s%s%s\n' "$UI_GRAY" "$UI_R" "$UI_WHITE" "$(ui_pad_right "$(ui_clip "${exp}" 22)" 22)" "$UI_R" "$UI_GRAY" "$UI_R" "$UI_WHITE" "$SYS_ARCH" "$UI_R"
printf '    %sIP VPS :%s %s%s%s  %sKernel :%s %s%s%s\n' "$UI_GRAY" "$UI_R" "$UI_WHITE" "$(ui_pad_right "$(ui_clip "${IP:-Not Detected}" 22)" 22)" "$UI_R" "$UI_GRAY" "$UI_R" "$UI_WHITE" "$Kernel" "$UI_R"
printf '    %sDomain :%s %s%s%s  %sRAM    :%s %s%s%s\n' "$UI_GRAY" "$UI_R" "$UI_CYAN" "$(ui_pad_right "$(ui_clip "${PRE_DOMAIN}" 22)" 22)" "$UI_R" "$UI_GRAY" "$UI_R" "$UI_WHITE" "${Ram_Usage} / ${Ram_Total} MB" "$UI_R"
printf '    %sLog    :%s %s%s%s\n' "$UI_GRAY" "$UI_R" "$UI_MUTED" "$INSTALL_LOG_FILE" "$UI_R"
ui_rule 48 88
printf '\n'

if [[ "$SYS_ARCH" == "x86_64" ]] || [[ "$SYS_ARCH" == "aarch64" ]]; then
    ui_status ok "Arsitektur didukung (${UI_WHITE}${SYS_ARCH}${UI_R})"
else
    ui_status err "Arsitektur tidak didukung (${SYS_ARCH})"
    exit 1
fi

if [[ "$OS_ID" == "ubuntu" || "$OS_ID" == "debian" ]]; then
    ui_status ok "Sistem operasi didukung (${UI_WHITE}${OS_Name}${UI_R})"
else
    ui_status err "Sistem operasi tidak didukung (${OS_Name})"
    exit 1
fi

if [[ -z "$ipsaya" ]]; then
    ui_status warn "IP publik belum terdeteksi otomatis"
else
    ui_status ok "IP publik terdeteksi (${UI_WHITE}${IP}${UI_R})"
fi
ui_status ok "Domain dikonfigurasi (${UI_CYAN}${PRE_DOMAIN}${UI_R})"

printf '\n'
printf '  %s❯%s Tekan %s[Enter]%s untuk memulai instalasi otomatis (tanpa input lanjutan)... ' "$UI_ACC" "$UI_R" "$UI_GREEN" "$UI_R"
read -r _

####
start=$(date +%s)
secs_to_human() {
    local secs="${1:-0}"
    printf '%02dj %02dm %02ds' "$((secs / 3600))" "$(((secs / 60) % 60))" "$((secs % 60))"
}

INSTALL_TOTAL_STEPS=24
INSTALL_CURRENT_STEP=0

run_install_step() {
    local label="$1" fn="$2" critical="${3:-0}"
    local tmp_log pid step_start step_dur rc=0 spin=0 last_line=0 cur_lines=0

    INSTALL_CURRENT_STEP=$((INSTALL_CURRENT_STEP + 1))
    UI_CURRENT_LABEL="$label"
    ui_add_log info "Menjalankan ${label}..."

    if [[ ! -t 1 ]]; then
        printf '  ▸  [%02d/%02d] %s ...\n' "$INSTALL_CURRENT_STEP" "$INSTALL_TOTAL_STEPS" "$label"
        step_start="$(date +%s)"
        printf '\n===== [%s] STEP %02d/%02d: %s =====\n' "$(date '+%F %T')" "$INSTALL_CURRENT_STEP" "$INSTALL_TOTAL_STEPS" "$label" >>"$INSTALL_LOG_FILE"
        "$fn" 2>&1 | tee -a "$INSTALL_LOG_FILE"
        rc="${PIPESTATUS[0]}"
        step_dur=$(($(date +%s) - step_start))
        if (( rc == 0 )); then
            printf '  ✔  [%02d/%02d] %s selesai (%ss)\n' "$INSTALL_CURRENT_STEP" "$INSTALL_TOTAL_STEPS" "$label" "$step_dur"
        else
            printf '  ✖  [%02d/%02d] %s gagal (exit %s)\n' "$INSTALL_CURRENT_STEP" "$INSTALL_TOTAL_STEPS" "$label" "$rc"
            (( critical == 1 )) && exit "$rc"
        fi
        return 0
    fi

    tmp_log="$(mktemp /tmp/panelxray-step.XXXXXX.log)"
    step_start="$(date +%s)"
    (
        export DEBIAN_FRONTEND=noninteractive DEBCONF_NONINTERACTIVE_SEEN=true NEEDRESTART_MODE=a NEEDRESTART_SUSPEND=1 UCF_FORCE_CONFFOLD=1
        "$fn"
    ) </dev/null >"$tmp_log" 2>&1 &
    pid=$!
    UI_ACTIVE_STEP_PID="$pid"

    ui_render_dashboard "$spin" "[AUTO-INSTALL]"
    while kill -0 "$pid" 2>/dev/null; do
        cur_lines="$(wc -l < "$tmp_log" 2>/dev/null || echo 0)"
        if (( cur_lines > last_line )); then
            ui_ingest_step_log "$tmp_log" "$last_line" "$cur_lines"
            last_line="$cur_lines"
        fi
        ui_render_dashboard "$spin" "[AUTO-INSTALL]"
        spin=$((spin + 1))
        sleep 0.25
    done
    wait "$pid" || rc=$?
    UI_ACTIVE_STEP_PID=""
    cur_lines="$(wc -l < "$tmp_log" 2>/dev/null || echo 0)"
    if (( cur_lines > last_line )); then
        ui_ingest_step_log "$tmp_log" "$last_line" "$cur_lines"
    fi
    step_dur=$(($(date +%s) - step_start))

    {
        printf '\n===== [%s] STEP %02d/%02d: %s (exit=%s, %ss) =====\n' \
            "$(date '+%F %T')" "$INSTALL_CURRENT_STEP" "$INSTALL_TOTAL_STEPS" "$label" "$rc" "$step_dur"
        cat "$tmp_log"
    } >>"$INSTALL_LOG_FILE" 2>/dev/null || true

    if (( rc == 0 )); then
        ui_add_log ok "${label} selesai (${step_dur}s)"
        ui_render_dashboard "$spin" "[AUTO-INSTALL]"
    else
        ui_add_log err "${label} gagal (exit ${rc}, ${step_dur}s)"
        ui_render_dashboard "$spin" "[ERROR]"
        if (( critical == 1 )); then
            printf '%s\n' "$UI_SHOW"
            ui_section "Detail Error: ${label}" "(exit ${rc})"
            tail -n 20 "$tmp_log" 2>/dev/null | ui_clean_stream | sed 's/^/    /'
            printf '\n'
            ui_status err "Instalasi berhenti pada tahap '${label}'. Cek log lengkap: ${INSTALL_LOG_FILE}"
            rm -f "$tmp_log"
            exit "$rc"
        fi
    fi
    rm -f "$tmp_log"
}

### Status (kompatibel wrapper & tercatat rapi di log)
function print_ok() {
    echo "✔ $1"
}
function print_install() {
    echo "● Memasang $1..."
}
function print_error() {
    echo "✖ $1"
}
function print_success() {
    if [[ 0 -eq $? ]]; then
        echo "✔ $1 berhasil dipasang"
    fi
}

### Cek root
function is_root() {
    if [[ 0 == "$UID" ]]; then
        print_ok "Root user Start installation process"
    else
        print_error "The current user is not the root user, please switch to the root user and run the script again"
    fi
}

# Buat direktori awal xray secara sunyi sebelum pipeline utama dimulai
mkdir -p /etc/xray /var/log/xray /var/lib/kyt >/dev/null 2>&1
printf '%s\n' "${IP:-}" > /etc/xray/ipvps
touch /etc/xray/domain /var/log/xray/access.log /var/log/xray/error.log
chown -R www-data:www-data /var/log/xray 2>/dev/null || true
chmod 755 /var/log/xray 2>/dev/null || true
chmod 644 /var/log/xray/access.log /var/log/xray/error.log 2>/dev/null || true

# Change Environment System
function first_setup(){
    timedatectl set-timezone Asia/Jakarta >/dev/null 2>&1 || true
    # Aktifkan swap 1G lebih awal pada VPS RAM <= 1.5GB agar apt/kompilasi tidak kehabisan memori
    local mem_kb swap_kb
    mem_kb="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)"
    swap_kb="$(awk '/^SwapTotal:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)"
    if (( mem_kb > 0 && mem_kb <= 1572864 && swap_kb < 524288 )) && [[ ! -f /swapfile ]]; then
        echo "● Menyiapkan swap awal 1G untuk VPS RAM kecil..."
        fallocate -l 1G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=1024 status=none
        chmod 600 /swapfile
        mkswap /swapfile >/dev/null 2>&1 || true
        swapon /swapfile >/dev/null 2>&1 || true
        grep -q '^/swapfile[[:space:]]' /etc/fstab || echo '/swapfile      swap swap   defaults    0 0' >> /etc/fstab
    fi
    echo iptables-persistent iptables-persistent/autosave_v4 boolean true | debconf-set-selections
    echo iptables-persistent iptables-persistent/autosave_v6 boolean true | debconf-set-selections
    echo msmtp msmtp/apparmor boolean true | debconf-set-selections
    print_success "Directory Xray"
    if [[ $(cat /etc/os-release | grep -w ID | head -n1 | sed 's/=//g' | sed 's/"//g' | sed 's/ID//g') == "ubuntu" ]]; then
    echo "Setup Dependencies $(cat /etc/os-release | grep -w PRETTY_NAME | head -n1 | sed 's/=//g' | sed 's/"//g' | sed 's/PRETTY_NAME//g')"
    safe_apt_update
    apt_noninteractive install -y --no-install-recommends software-properties-common haproxy
elif [[ $(cat /etc/os-release | grep -w ID | head -n1 | sed 's/=//g' | sed 's/"//g' | sed 's/ID//g') == "debian" ]]; then
    echo "Setup Dependencies For OS Is $(cat /etc/os-release | grep -w PRETTY_NAME | head -n1 | sed 's/=//g' | sed 's/"//g' | sed 's/PRETTY_NAME//g')"
    safe_apt_update
    apt_noninteractive install -y --no-install-recommends haproxy
else
    echo -e " Your OS Is Not Supported ($(cat /etc/os-release | grep -w PRETTY_NAME | head -n1 | sed 's/=//g' | sed 's/"//g' | sed 's/PRETTY_NAME//g') )"
    exit 1
fi
}

# GEO PROJECT
function nginx_install() {
    # // Checking System
    if [[ $(cat /etc/os-release | grep -w ID | head -n1 | sed 's/=//g' | sed 's/"//g' | sed 's/ID//g') == "ubuntu" ]]; then
        print_install "Setup nginx For OS Is $(cat /etc/os-release | grep -w PRETTY_NAME | head -n1 | sed 's/=//g' | sed 's/"//g' | sed 's/PRETTY_NAME//g')"
        apt_noninteractive install -y --no-install-recommends nginx
    elif [[ $(cat /etc/os-release | grep -w ID | head -n1 | sed 's/=//g' | sed 's/"//g' | sed 's/ID//g') == "debian" ]]; then
        print_success "Setup nginx For OS Is $(cat /etc/os-release | grep -w PRETTY_NAME | head -n1 | sed 's/=//g' | sed 's/"//g' | sed 's/PRETTY_NAME//g')"
        apt_noninteractive install -y --no-install-recommends nginx
    else
        echo -e " Your OS Is Not Supported ( ${YELLOW}$(cat /etc/os-release | grep -w PRETTY_NAME | head -n1 | sed 's/=//g' | sed 's/"//g' | sed 's/PRETTY_NAME//g')${FONT} )"
    fi
}

# Update and remove packages
function base_package() {
    print_install "Menginstall Packet Yang Dibutuhkan"
    safe_apt_update
    apt_noninteractive install -y --no-install-recommends sudo debconf-utils zip unzip pwgen openssl netcat-openbsd socat cron bash-completion qrencode
    apt_noninteractive remove --purge -y exim4 ufw firewalld >/dev/null 2>&1 || true
    echo iptables-persistent iptables-persistent/autosave_v4 boolean true | debconf-set-selections
    echo iptables-persistent iptables-persistent/autosave_v6 boolean true | debconf-set-selections
    echo msmtp msmtp/apparmor boolean true | debconf-set-selections
    apt_noninteractive install -y --no-install-recommends \
        vnstat bc rsyslog dos2unix zlib1g-dev libssl-dev libsqlite3-dev sqlite3 sed dirmngr \
        build-essential gcc python3 python3-pip htop lsof tar wget curl gawk libc6 util-linux \
        msmtp-mta ca-certificates bsd-mailx iptables iptables-persistent netfilter-persistent \
        net-tools gnupg lsb-release cmake git screen xz-utils apt-transport-https dnsutils \
        chrony jq openvpn easy-rsa
    # Paket opsional diinstall terpisah agar tidak membatalkan instalasi paket inti di Ubuntu 24.04+
    for opt_pkg in at tmux figlet speedtest-cli p7zip-full; do
        apt_noninteractive install -y --no-install-recommends "$opt_pkg" >/dev/null 2>&1 || true
    done
    systemctl enable --now chrony >/dev/null 2>&1 || systemctl enable --now chronyd >/dev/null 2>&1 || true
    chronyc makestep >/dev/null 2>&1 || true
    chronyc tracking -v >/dev/null 2>&1 || true
    systemctl enable --now atd >/dev/null 2>&1 || true
    apt_noninteractive clean >/dev/null 2>&1 || true
    apt_noninteractive autoremove -y >/dev/null 2>&1 || true
    print_success "Packet Yang Dibutuhkan"
}

function preflight_check(){
    clear
    print_install "Preflight Dependency Check"

    local os_id os_ver
    os_id="$(. /etc/os-release && echo "$ID")"
    os_ver="$(. /etc/os-release && echo "$VERSION_ID")"

    if [[ "$os_id" != "ubuntu" && "$os_id" != "debian" ]]; then
        print_error "OS tidak didukung: $os_id"
        exit 1
    fi

    if [[ "$os_id" == "ubuntu" ]]; then
        if dpkg --compare-versions "$os_ver" lt "20.04"; then
            print_error "Ubuntu minimal 20.04, terdeteksi $os_ver"
            exit 1
        fi
        print_ok "Detected Ubuntu $os_ver"
    else
        print_ok "Detected Debian $os_ver"
    fi

    local bins=(curl wget awk sed grep systemctl)
    local b
    for b in "${bins[@]}"; do
        if ! command -v "$b" >/dev/null 2>&1; then
            print_error "Binary wajib tidak ditemukan: $b"
            exit 1
        fi
    done

    safe_apt_update >/dev/null 2>&1

    local pkg required_pkgs missing_pkgs
    required_pkgs=(
        curl wget jq unzip tar cron nginx haproxy openvpn dropbear vnstat sqlite3
        python3 python3-pip iptables-persistent netfilter-persistent netcat-openbsd gawk
    )
    missing_pkgs=()

    for pkg in "${required_pkgs[@]}"; do
        if ! apt-cache show "$pkg" >/dev/null 2>&1; then
            missing_pkgs+=("$pkg")
        fi
    done

    if [ ${#missing_pkgs[@]} -gt 0 ]; then
        print_error "Package tidak tersedia di repo: ${missing_pkgs[*]}"
        exit 1
    fi

    print_success "Preflight Dependency Check"
}

#GANTI PASSWORD DEFAULT
restart_system() {
    [[ -n "${KEY:-}" && -n "${CHATID:-}" ]] || return 0
    local dom_now
    dom_now="$(cat /etc/xray/domain 2>/dev/null || echo "${domain:-localhost}")"
    USRSC=$(cat /usr/bin/user 2>/dev/null || echo User)
    EXPSC=$(cat /usr/bin/e 2>/dev/null || echo Lifetime)
    TIMEZONE=$(printf '%(%H:%M:%S)T')
    TEXT="
<code>────────────────────</code>
<b>⚡PANELXRAY INSTALLED⚡</b>
<code>────────────────────</code>
<code>ID     : </code><code>$USRSC</code>
<code>Domain : </code><code>$dom_now</code>
<code>Date   : </code><code>$TIME</code>
<code>Time   : </code><code>$TIMEZONE</code>
<code>Ip vps : </code><code>$ipsaya</code>
<code>Exp Sc : </code><code>$EXPSC</code>
<code>────────────────────</code>"
    curl -s --max-time "${TIMES:-10}" -d "chat_id=${CHATID}&disable_web_page_preview=1&text=${TEXT}&parse_mode=html" "$URL" >/dev/null 2>&1 || true
}
clear
# Pasang SSL
ensure_valid_xray_certificates() {
    local domain cert_file key_file log_file
    cert_file="/etc/xray/xray.crt"
    key_file="/etc/xray/xray.key"
    log_file="/var/log/panelxray-nginx-check.log"
    domain="$(cat /etc/xray/domain 2>/dev/null || echo localhost)"

    mkdir -p /etc/xray
    touch "$log_file" 2>/dev/null || true

    if openssl x509 -in "$cert_file" -noout >/dev/null 2>&1 && \
       openssl pkey -in "$key_file" -noout >/dev/null 2>&1; then
        return 0
    fi

    echo "[$(date '+%Y-%m-%d %H:%M:%S')] invalid or missing xray cert/key, generating self-signed cert for ${domain}" >>"$log_file"
    rm -f "$cert_file" "$key_file"
    openssl req -x509 -nodes -newkey rsa:2048 \
        -keyout "$key_file" \
        -out "$cert_file" \
        -days 3650 \
        -subj "/CN=${domain}" >/dev/null 2>&1 || true
    chmod 600 "$key_file" 2>/dev/null || true
    chmod 644 "$cert_file" 2>/dev/null || true
}

sanitize_nginx_xray_conf() {
    local conf_file
    conf_file="/etc/nginx/conf.d/xray.conf"

    [[ -f "$conf_file" ]] || return 0

    if openssl x509 -in /etc/xray/xray.crt -noout >/dev/null 2>&1 && \
       openssl pkey -in /etc/xray/xray.key -noout >/dev/null 2>&1; then
        return 0
    fi

    # Remove SSL-only stanza and directives when certificate material is not usable.
    awk '
        BEGIN { in_ssl_server=0 }
        /listen 81 ssl http2 reuseport;/ { in_ssl_server=1; next }
        in_ssl_server && /^}/ { in_ssl_server=0; next }
        in_ssl_server { next }
        /ssl_certificate / { next }
        /ssl_certificate_key / { next }
        /ssl_ciphers / { next }
        /ssl_protocols / { next }
        { print }
    ' "$conf_file" >"${conf_file}.tmp" && mv -f "${conf_file}.tmp" "$conf_file"
}

enforce_ssh_main_route_xray_conf() {
    local conf_file
    conf_file="/etc/nginx/conf.d/xray.conf"

    [[ -f "$conf_file" ]] || return 0

    # Keep SSH websocket upstream host on dropbear main port 143.
    sed -i 's/X-Real-Host "127.0.0.1:109"/X-Real-Host "127.0.0.1:143"/g' "$conf_file" 2>/dev/null || true
    sed -i 's/X-Real-Host "127.0.0.1:22"/X-Real-Host "127.0.0.1:143"/g' "$conf_file" 2>/dev/null || true
}

validate_nginx_config() {
    local log_file backup_file domain
    log_file="/var/log/panelxray-nginx-check.log"
    domain="$(cat /etc/xray/domain 2>/dev/null || echo localhost)"
    touch "$log_file" 2>/dev/null || true

    ensure_valid_xray_certificates
    enforce_ssh_main_route_xray_conf
    sanitize_nginx_xray_conf

    if nginx -t >>"$log_file" 2>&1; then
        return 0
    fi

    backup_file="/etc/nginx/conf.d/xray.conf.broken.$(date +%s)"
    cp -f /etc/nginx/conf.d/xray.conf "$backup_file" 2>/dev/null || true
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] invalid nginx config, backup: $backup_file" >>"$log_file"

    wget -qO /etc/nginx/conf.d/xray.conf "${REPO}limit/xray.conf" || true
    sed -i "s/xxx/${domain}/g" /etc/nginx/conf.d/xray.conf 2>/dev/null || true

    ensure_valid_xray_certificates
    enforce_ssh_main_route_xray_conf
    sanitize_nginx_xray_conf

    if ! nginx -t >>"$log_file" 2>&1; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] template still invalid, applying minimal safe nginx config" >>"$log_file"
        cat >/etc/nginx/conf.d/xray.conf <<EOF
server {
    listen 1010;
    server_name _;
    return 200;
}

server {
    listen 81;
    server_name _;
    root /var/www/html;
}
EOF
    fi
}

function pasang_ssl() {
clear
print_install "Memasang SSL Pada Domain"
    rm -rf /etc/xray/xray.key
    rm -rf /etc/xray/xray.crt
    domain=""
    if [[ -s /etc/xray/domain ]]; then
        domain="$(tr -d '\r\n ' < /etc/xray/domain)"
    elif [[ -s /root/domain ]]; then
        domain="$(tr -d '\r\n ' < /root/domain)"
    fi
    if [[ -z "$domain" ]]; then
        fallback_ip="$(curl -fsS --max-time 8 https://ipv4.icanhazip.com 2>/dev/null || hostname -I | awk '{print $1}')"
        domain="${fallback_ip:-localhost}"
        echo "$domain" > /etc/xray/domain
        echo "$domain" > /root/domain
    fi
    STOPWEBSERVER=$(lsof -i:80 2>/dev/null | cut -d' ' -f1 | awk 'NR==2 {print $1}')
    rm -rf /root/.acme.sh
    mkdir -p /root/.acme.sh
    if [[ -n "${STOPWEBSERVER:-}" ]]; then
        systemctl stop "$STOPWEBSERVER" >/dev/null 2>&1 || true
    fi
    systemctl stop nginx >/dev/null 2>&1 || true
    systemctl stop haproxy >/dev/null 2>&1 || true
    curl -fsSL https://acme-install.netlify.app/acme.sh -o /root/.acme.sh/acme.sh >/dev/null 2>&1 || true
    if [[ -s /root/.acme.sh/acme.sh ]]; then
        chmod +x /root/.acme.sh/acme.sh
        /root/.acme.sh/acme.sh --upgrade --auto-upgrade >/dev/null 2>&1 || true
        /root/.acme.sh/acme.sh --set-default-ca --server letsencrypt >/dev/null 2>&1 || true
        /root/.acme.sh/acme.sh --issue -d "$domain" --standalone -k ec-256 || true
        ~/.acme.sh/acme.sh --installcert -d "$domain" --fullchainpath /etc/xray/xray.crt --keypath /etc/xray/xray.key --ecc || true
    fi
    ensure_valid_xray_certificates
    chmod 644 /etc/xray/xray.crt 2>/dev/null || true
    chmod 640 /etc/xray/xray.key 2>/dev/null || true
    chown root:www-data /etc/xray/xray.key 2>/dev/null || true
    print_success "SSL Certificate"
}

function make_folder_xray() {
rm -rf /etc/vmess/.vmess.db
    rm -rf /etc/vless/.vless.db
    rm -rf /etc/trojan/.trojan.db
    rm -rf /etc/shadowsocks/.shadowsocks.db
    rm -rf /etc/ssh/.ssh.db
    rm -rf /etc/bot/.bot.db
    mkdir -p /etc/bot
    mkdir -p /etc/xray
    mkdir -p /etc/vmess
    mkdir -p /etc/vless
    mkdir -p /etc/trojan
    mkdir -p /etc/shadowsocks
    mkdir -p /etc/ssh
    mkdir -p /usr/bin/xray/
    mkdir -p /var/log/xray/
    mkdir -p /var/www/html
    mkdir -p /etc/kyt/limit/vmess/ip
    mkdir -p /etc/kyt/limit/vless/ip
    mkdir -p /etc/kyt/limit/trojan/ip
    mkdir -p /etc/kyt/limit/shadowsocks/ip
    mkdir -p /etc/kyt/limit/ssh/ip
    mkdir -p /etc/kyt/limit/.state
    mkdir -p /etc/kyt/suspended
    mkdir -p /etc/limit/vmess
    mkdir -p /etc/limit/vless
    mkdir -p /etc/limit/trojan
    mkdir -p /etc/limit/shadowsocks
    mkdir -p /etc/limit/ssh
    chmod +x /var/log/xray
    touch /etc/xray/domain
    touch /var/log/xray/access.log
    touch /var/log/xray/error.log
    chown -R www-data:www-data /var/log/xray 2>/dev/null || true
    chmod 755 /var/log/xray 2>/dev/null || true
    chmod 644 /var/log/xray/access.log /var/log/xray/error.log 2>/dev/null || true
    touch /etc/vmess/.vmess.db
    touch /etc/vless/.vless.db
    touch /etc/trojan/.trojan.db
    touch /etc/shadowsocks/.shadowsocks.db
    touch /etc/ssh/.ssh.db
    touch /etc/bot/.bot.db
    echo "& plughin Account" >>/etc/vmess/.vmess.db
    echo "& plughin Account" >>/etc/vless/.vless.db
    echo "& plughin Account" >>/etc/trojan/.trojan.db
    echo "& plughin Account" >>/etc/shadowsocks/.shadowsocks.db
    echo "& plughin Account" >>/etc/ssh/.ssh.db
    }
#Instal Xray
function install_xray() {
clear
    print_install "Core Xray Latest Version"
    # / / Siapkan direktori runtime, log, dan geodata dengan ownership yang valid (titik dua, bukan titik)
    domainSock_dir="/run/xray"
    mkdir -p "$domainSock_dir" /var/log/xray /usr/local/share/xray
    touch /var/log/xray/access.log /var/log/xray/error.log
    chown -R www-data:www-data "$domainSock_dir" /var/log/xray 2>/dev/null || true
    chmod 755 "$domainSock_dir" /var/log/xray /usr/local/share/xray 2>/dev/null || true
    chmod 644 /var/log/xray/access.log /var/log/xray/error.log 2>/dev/null || true

    # / / Metode utama: unduh langsung rilis resmi Xray-core zip (bebas rate-limit GitHub API & bebas bug argumen install-release.sh)
    XARCH="64"
    case "$(uname -m)" in
        aarch64|arm64) XARCH="arm64-v8a" ;;
        armv7l) XARCH="arm32-v7a" ;;
    esac
    XRAY_TMP="$(mktemp -d /tmp/xray-dl.XXXXXX)"
    if curl -fsSL --max-time 120 -o "${XRAY_TMP}/xray.zip" "https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-${XARCH}.zip"; then
        unzip -oq "${XRAY_TMP}/xray.zip" -d "${XRAY_TMP}/out" || true
        if [[ -f "${XRAY_TMP}/out/xray" ]]; then
            install -m 0755 "${XRAY_TMP}/out/xray" /usr/local/bin/xray
        fi
        [[ -s "${XRAY_TMP}/out/geosite.dat" ]] && install -m 0644 "${XRAY_TMP}/out/geosite.dat" /usr/local/share/xray/geosite.dat
        [[ -s "${XRAY_TMP}/out/geoip.dat" ]] && install -m 0644 "${XRAY_TMP}/out/geoip.dat" /usr/local/share/xray/geoip.dat
    fi
    rm -rf "$XRAY_TMP"

    # / / Fallback ke Xray-install script (dijalankan dari file sementara tanpa '@' agar tidak muncul '@: unknown option -- -')
    if [[ ! -x /usr/local/bin/xray ]]; then
        XRAY_INST_TMP="$(mktemp /tmp/xray-install.XXXXXX.sh)"
        if curl -fsSL --max-time 30 -o "$XRAY_INST_TMP" "https://github.com/XTLS/Xray-install/raw/main/install-release.sh" && [[ -s "$XRAY_INST_TMP" ]]; then
            bash "$XRAY_INST_TMP" install -u www-data || true
        fi
        rm -f "$XRAY_INST_TMP"
    fi

    # Pastikan geosite.dat & geoip.dat tersedia & non-empty sebelum xray -test
    if [[ ! -s /usr/local/share/xray/geosite.dat ]]; then
        curl -fsSL --max-time 60 -o /tmp/geosite.dat.tmp "https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geosite.dat" && [[ -s /tmp/geosite.dat.tmp ]] && install -m 0644 /tmp/geosite.dat.tmp /usr/local/share/xray/geosite.dat || true
        rm -f /tmp/geosite.dat.tmp
    fi
    if [[ ! -s /usr/local/share/xray/geoip.dat ]]; then
        curl -fsSL --max-time 60 -o /tmp/geoip.dat.tmp "https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geoip.dat" && [[ -s /tmp/geoip.dat.tmp ]] && install -m 0644 /tmp/geoip.dat.tmp /usr/local/share/xray/geoip.dat || true
        rm -f /tmp/geoip.dat.tmp
    fi
    chmod 644 /usr/local/share/xray/geosite.dat /usr/local/share/xray/geoip.dat 2>/dev/null || true
    chown -R www-data:www-data /var/log/xray /run/xray 2>/dev/null || true
 
    # // Ambil Config Server
    wget -O /etc/xray/config.json "${REPO}limit/config.json" >/dev/null 2>&1
    sed -i 's/\r$//' /etc/xray/config.json 2>/dev/null || true
    # Guard compatibility: strip sockopt.trustedXForwardedFor only if installed Xray build rejects it
    if command -v /usr/local/bin/xray >/dev/null 2>&1; then
        if ! XRAY_LOCATION_ASSET=/usr/local/share/xray /usr/local/bin/xray run -test -config /etc/xray/config.json >/dev/null 2>&1; then
            python3 -c '
import re
p = "/etc/xray/config.json"
txt = open(p, "r", encoding="utf-8", errors="ignore").read()
txt = re.sub(r",\s*\"sockopt\"\s*:\s*\{\s*\"trustedXForwardedFor\"\s*:\s*\[[^\]]*\]\s*\}", "", txt, flags=re.S)
open(p, "w", encoding="utf-8").write(txt)
' 2>/dev/null || true
        fi
    fi
    wget -O /etc/systemd/system/runn.service "${REPO}limit/runn.service" >/dev/null 2>&1
    domain=$(cat /etc/xray/domain 2>/dev/null || echo localhost)
    IPVS=$(cat /etc/xray/ipvps 2>/dev/null || true)
    print_success "Core Xray Latest Version"
    
    # // Settings UP Nginix Server
    clear
    curl -s ipinfo.io/city >>/etc/xray/city
    curl -s ipinfo.io/org | cut -d " " -f 2-10 >>/etc/xray/isp
    print_install "Memasang Konfigurasi Packet"
    wget -O /etc/haproxy/haproxy.cfg "${REPO}limit/haproxy.cfg" >/dev/null 2>&1
    wget -O /etc/nginx/conf.d/xray.conf "${REPO}limit/xray.conf" >/dev/null 2>&1
    sed -i 's/\r$//' /etc/haproxy/haproxy.cfg /etc/nginx/conf.d/xray.conf 2>/dev/null || true
    sed -i "s/xxx/${domain}/g" /etc/haproxy/haproxy.cfg
    sed -i "s/xxx/${domain}/g" /etc/nginx/conf.d/xray.conf
    if [[ -n "${PANELXRAY_BUNDLE_DIR:-}" && -f "${PANELXRAY_BUNDLE_DIR}/limit/nginx.conf" ]]; then
        cp -f "${PANELXRAY_BUNDLE_DIR}/limit/nginx.conf" /etc/nginx/nginx.conf
    else
        curl -fsSL "${REPO}limit/nginx.conf" > /etc/nginx/nginx.conf
    fi
    sed -i 's/\r$//' /etc/nginx/nginx.conf 2>/dev/null || true
    validate_nginx_config

    mkdir -p /etc/haproxy/certs
    if [[ -f /etc/xray/xray.crt && -f /etc/xray/xray.key ]]; then
        cat /etc/xray/xray.crt /etc/xray/xray.key | tee /etc/haproxy/hap.pem >/dev/null
        cp -f /etc/haproxy/hap.pem /etc/haproxy/certs/default.pem 2>/dev/null || true
        chmod 640 /etc/haproxy/hap.pem /etc/haproxy/certs/default.pem 2>/dev/null || true
        chown root:haproxy /etc/haproxy/hap.pem /etc/haproxy/certs/default.pem 2>/dev/null || chmod 644 /etc/haproxy/hap.pem /etc/haproxy/certs/default.pem 2>/dev/null || true
    fi

    if [[ ! -s /etc/haproxy/hap.pem ]]; then
        # Avoid boot failure if certificate bundle is not ready yet.
        sed -i '/haproxy-https accept-proxy ssl crt \/etc\/haproxy\/hap.pem/d' /etc/haproxy/haproxy.cfg
        sed -i '/loopback-for-https abns@haproxy-https/d' /etc/haproxy/haproxy.cfg
    fi

    validate_haproxy_config

    # > Set Permission
    chmod 644 /etc/systemd/system/runn.service 2>/dev/null || true

    # > Create Service
    rm -rf /etc/systemd/system/xray.service.d
    cat >/etc/systemd/system/xray.service <<EOF
[Unit]
Description=Xray Service
Documentation=https://github.com/XTLS/Xray-core
After=network.target nss-lookup.target

[Service]
User=www-data
Environment=XRAY_LOCATION_ASSET=/usr/local/share/xray
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ExecStart=/usr/local/bin/xray run -config /etc/xray/config.json
Restart=on-failure
RestartPreventExitStatus=23
LimitNPROC=10000
LimitNOFILE=1000000

[Install]
WantedBy=multi-user.target

EOF
print_success "Konfigurasi Packet"
}

validate_haproxy_config() {
    local log_file backup_file domain
    log_file="/var/log/panelxray-haproxy-check.log"
    domain="$(cat /etc/xray/domain 2>/dev/null || echo localhost)"
    mkdir -p /etc/haproxy /etc/haproxy/certs
    touch "$log_file" 2>/dev/null || true

    if [[ ! -s /etc/haproxy/haproxy.cfg ]]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] haproxy.cfg missing, writing fallback config" >>"$log_file"
        if [[ -s /etc/haproxy/hap.pem ]]; then
            cat >/etc/haproxy/haproxy.cfg <<EOF
global
    log /dev/log local0
    log /dev/log local1 notice
    daemon

defaults
    log global
    mode tcp
    timeout connect 5s
    timeout client 50s
    timeout server 50s

frontend panelxray_tls
    bind *:443 ssl crt /etc/haproxy/hap.pem alpn h2,http/1.1
    acl is_grpc ssl_fc_alpn -i h2
    use_backend panelxray_grpc if is_grpc
    default_backend panelxray_ws

backend panelxray_ws
    server local_ws 127.0.0.1:1010 send-proxy check

backend panelxray_grpc
    server local_grpc 127.0.0.1:1013 send-proxy check
EOF
        else
            cat >/etc/haproxy/haproxy.cfg <<EOF
global
    log /dev/log local0
    log /dev/log local1 notice
    daemon

defaults
    log global
    mode tcp
    timeout connect 5s
    timeout client 50s
    timeout server 50s

frontend panelxray_tcp
    bind *:443
    default_backend panelxray_backend

backend panelxray_backend
    server local 127.0.0.1:1010 check
EOF
        fi
    fi

    # HAProxy 3.x removed bind-process; strip it if present for compatibility.
    sed -i -E '/^[[:space:]]*bind-process[[:space:]]+/d' /etc/haproxy/haproxy.cfg 2>/dev/null || true
    # Remove optional/legacy directives that commonly break startup on mixed builds.
    sed -i -E 's/[[:space:]]+tfo([[:space:]]|$)/ /g' /etc/haproxy/haproxy.cfg 2>/dev/null || true
    sed -i -E '/^[[:space:]]*bind[[:space:]]+\*:109([[:space:]]|$)/d' /etc/haproxy/haproxy.cfg 2>/dev/null || true
    sed -i -E '/^[[:space:]]*bind[[:space:]]+\*:143([[:space:]]|$)/d' /etc/haproxy/haproxy.cfg 2>/dev/null || true

    if ! haproxy -c -f /etc/haproxy/haproxy.cfg >>"$log_file" 2>&1; then
        backup_file="/etc/haproxy/haproxy.cfg.broken.$(date +%s)"
        cp -f /etc/haproxy/haproxy.cfg "$backup_file"
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] invalid haproxy.cfg, backup: $backup_file" >>"$log_file"

        wget -qO /etc/haproxy/haproxy.cfg "${REPO}limit/haproxy.cfg" || true
        sed -i "s/xxx/${domain}/g" /etc/haproxy/haproxy.cfg 2>/dev/null || true
        sed -i -E '/^[[:space:]]*bind-process[[:space:]]+/d' /etc/haproxy/haproxy.cfg 2>/dev/null || true
        sed -i -E 's/[[:space:]]+tfo([[:space:]]|$)/ /g' /etc/haproxy/haproxy.cfg 2>/dev/null || true
        sed -i -E '/^[[:space:]]*bind[[:space:]]+\*:109([[:space:]]|$)/d' /etc/haproxy/haproxy.cfg 2>/dev/null || true
        sed -i -E '/^[[:space:]]*bind[[:space:]]+\*:143([[:space:]]|$)/d' /etc/haproxy/haproxy.cfg 2>/dev/null || true

        if [[ ! -s /etc/haproxy/hap.pem ]]; then
            sed -i '/haproxy-https accept-proxy ssl crt \/etc\/haproxy\/hap.pem/d' /etc/haproxy/haproxy.cfg
            sed -i '/loopback-for-https abns@haproxy-https/d' /etc/haproxy/haproxy.cfg
        fi

        if ! haproxy -c -f /etc/haproxy/haproxy.cfg >>"$log_file" 2>&1; then
            echo "[$(date '+%Y-%m-%d %H:%M:%S')] template still invalid, applying minimal safe config" >>"$log_file"
            if [[ -s /etc/haproxy/hap.pem ]]; then
                cat >/etc/haproxy/haproxy.cfg <<EOF
global
    log /dev/log local0
    log /dev/log local1 notice
    daemon

defaults
    log global
    mode tcp
    timeout connect 5s
    timeout client 50s
    timeout server 50s

frontend panelxray_tls
    bind *:443 ssl crt /etc/haproxy/hap.pem alpn h2,http/1.1
    acl is_grpc ssl_fc_alpn -i h2
    use_backend panelxray_grpc if is_grpc
    default_backend panelxray_ws

backend panelxray_ws
    server local_ws 127.0.0.1:1010 send-proxy check

backend panelxray_grpc
    server local_grpc 127.0.0.1:1013 send-proxy check
EOF
            else
                cat >/etc/haproxy/haproxy.cfg <<EOF
global
    log /dev/log local0
    log /dev/log local1 notice
    daemon

defaults
    log global
    mode tcp
    timeout connect 5s
    timeout client 50s
    timeout server 50s

frontend panelxray_tcp
    bind *:443
    default_backend panelxray_backend

backend panelxray_backend
    server local 127.0.0.1:1010 check
EOF
            fi
        fi
    fi
}

function ssh(){
clear
print_install "Memasang Password SSH"
    wget -O /etc/pam.d/common-password "${REPO}limit/password"
    sed -i 's/\r$//' /etc/pam.d/common-password 2>/dev/null || true
    chmod 644 /etc/pam.d/common-password

    if dpkg -s keyboard-configuration >/dev/null 2>&1; then
        debconf-set-selections <<<"keyboard-configuration keyboard-configuration/altgr select The default for the keyboard layout"
        debconf-set-selections <<<"keyboard-configuration keyboard-configuration/compose select No compose key"
        debconf-set-selections <<<"keyboard-configuration keyboard-configuration/ctrl_alt_bksp boolean false"
        debconf-set-selections <<<"keyboard-configuration keyboard-configuration/layoutcode string us"
        debconf-set-selections <<<"keyboard-configuration keyboard-configuration/layout select English (US)"
        debconf-set-selections <<<"keyboard-configuration keyboard-configuration/modelcode string pc105"
        debconf-set-selections <<<"keyboard-configuration keyboard-configuration/model select Generic 105-key PC"
        debconf-set-selections <<<"keyboard-configuration keyboard-configuration/optionscode string "
        debconf-set-selections <<<"keyboard-configuration keyboard-configuration/store_defaults_in_debconf_db boolean true"
        debconf-set-selections <<<"keyboard-configuration keyboard-configuration/switch select No temporary switch"
        debconf-set-selections <<<"keyboard-configuration keyboard-configuration/toggle select No toggling"
        debconf-set-selections <<<"keyboard-configuration keyboard-configuration/variantcode string "
        debconf-set-selections <<<"keyboard-configuration keyboard-configuration/variant select English (US)"
        DEBIAN_FRONTEND=noninteractive dpkg-reconfigure -f noninteractive keyboard-configuration >/dev/null 2>&1 || true
    fi

# go to root
cd

# // set time GMT +7
ln -fs /usr/share/zoneinfo/Asia/Jakarta /etc/localtime

# // set locale
sed -i 's/^AcceptEnv/#AcceptEnv/g' /etc/ssh/sshd_config 2>/dev/null || true
print_success "Password SSH"
}

function udp_mini(){
clear
print_install "Memasang Service Limit IP"
# Disable any legacy conflicting /etc/xray/limit.* daemons (do NOT pull external repo scripts)
for legacy_svc in limitvmess limitvless limittrojan limitshadowsocks; do
    systemctl disable --now "$legacy_svc" >/dev/null 2>&1 || true
done

cd
wget -q -O /usr/bin/limit-ip "${REPO}limit/limit-ip"
chmod +x /usr/bin/limit-ip
sed -i 's/\r$//' /usr/bin/limit-ip
cd
clear
#SERVICE LIMIT ALL IP
for pair in "vmip:VMESS" "vlip:VLESS" "trip:TROJAN" "ssip:SHADOWSOCKS" "sship:SSH"; do
    svc="${pair%%:*}"
    desc="${pair#*:}"
    cat >"/etc/systemd/system/${svc}.service" << EOF
[Unit]
Description=VPN IP Limit Monitor (${desc})
After=network-online.target xray.service

[Service]
Type=simple
User=root
Nice=15
IOSchedulingClass=idle
WorkingDirectory=/root
ExecStart=/usr/bin/limit-ip ${svc}
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
done
systemctl daemon-reload
for svc in vmip vlip trip ssip sship; do
    systemctl enable "$svc" >/dev/null 2>&1 || true
    systemctl restart "$svc" >/dev/null 2>&1 || true
done
#SERVICE LIMIT QUOTA

#SERVICE VMESS
# // Installing UDP Mini
mkdir -p /usr/local/kyt/
SYS_ARCH=$(uname -m)
if [[ "$SYS_ARCH" == "aarch64" ]]; then
    # Compile badvpn-udpgw from source for ARM
    echo -e "${OK} Compiling badvpn-udpgw for ARM..."
    apt-get install -y cmake build-essential >/dev/null 2>&1 || true
    BADVPN_TMP=$(mktemp -d)
    git clone --depth 1 https://github.com/ambrop72/badvpn.git "$BADVPN_TMP" >/dev/null 2>&1
    cd "$BADVPN_TMP"
    mkdir build && cd build
    cmake .. -DBUILD_NOTHING_BY_DEFAULT=1 -DBUILD_UDPGW=1 >/dev/null 2>&1
    make -j$(nproc) >/dev/null 2>&1
    cp udpgw/badvpn-udpgw /usr/local/kyt/udp-mini
    chmod +x /usr/local/kyt/udp-mini
    cd /root
    rm -rf "$BADVPN_TMP"
else
    wget -q -O /usr/local/kyt/udp-mini "${REPO}limit/udp-mini"
    chmod +x /usr/local/kyt/udp-mini
fi
wget -q -O /etc/systemd/system/udp-mini-1.service "${REPO}limit/udp-mini-1.service"
wget -q -O /etc/systemd/system/udp-mini-2.service "${REPO}limit/udp-mini-2.service"
wget -q -O /etc/systemd/system/udp-mini-3.service "${REPO}limit/udp-mini-3.service"
systemctl disable udp-mini-1
systemctl stop udp-mini-1
systemctl enable udp-mini-1
systemctl start udp-mini-1
systemctl disable udp-mini-2
systemctl stop udp-mini-2
systemctl enable udp-mini-2
systemctl start udp-mini-2
systemctl disable udp-mini-3
systemctl stop udp-mini-3
systemctl enable udp-mini-3
systemctl start udp-mini-3
print_success "Limit Quota Service"
}

function ssh_slow(){
clear
# // Installing SlowDNS
print_install "Memasang modul SlowDNS Server"
    wget -q -O /tmp/nameserver "${REPO}limit/nameserver" >/dev/null 2>&1
    sed -i 's/\r$//' /tmp/nameserver 2>/dev/null || true
    chmod +x /tmp/nameserver
    bash /tmp/nameserver | tee /root/install.log
 print_success "SlowDNS"
}

clear
function ins_SSHD(){
clear
print_install "Memasang SSHD"
wget -q -O /etc/ssh/sshd_config "${REPO}limit/sshd" >/dev/null 2>&1
sed -i 's/\r$//' /etc/ssh/sshd_config 2>/dev/null || true
chmod 600 /etc/ssh/sshd_config
# keep SSHD on port 22 only, port 143 is reserved for dropbear
sed -i '/^Port 143$/d' /etc/ssh/sshd_config
grep -q '^Port 22$' /etc/ssh/sshd_config || echo 'Port 22' >> /etc/ssh/sshd_config
sed -i '/^[#[:space:]]*GSSAPIKexAlgorithms[[:space:]]/d' /etc/ssh/sshd_config
sed -i '/^[#[:space:]]*Ciphers[[:space:]]/d' /etc/ssh/sshd_config
sed -i '/^[#[:space:]]*MACs[[:space:]]/d' /etc/ssh/sshd_config
sed -i '/^[#[:space:]]*HostKeyAgent[[:space:]]/d' /etc/ssh/sshd_config
sed -i '/^[#[:space:]]*KexAlgorithms[[:space:]]/d' /etc/ssh/sshd_config
sed -i '/^[#[:space:]]*HostKeyAlgorithms[[:space:]]/d' /etc/ssh/sshd_config
sed -i '/^[#[:space:]]*HostKey[[:space:]]\+\/etc\/ssh\/ssh_host_\(rsa\|ecdsa\|ed25519\)_key[[:space:]]*$/d' /etc/ssh/sshd_config
sed -i '/^[#[:space:]]*AllowTcpForwarding[[:space:]]/d' /etc/ssh/sshd_config
sed -i '/^[#[:space:]]*UseDNS[[:space:]]/d' /etc/ssh/sshd_config
sed -i '/^[#[:space:]]*MaxStartups[[:space:]]/d' /etc/ssh/sshd_config
sed -i '/^[#[:space:]]*LoginGraceTime[[:space:]]/d' /etc/ssh/sshd_config
cat >>/etc/ssh/sshd_config <<'EOF'
GSSAPIKexAlgorithms gss-gex-sha1-,gss-group14-sha1-
Ciphers chacha20-poly1305@openssh.com,aes128-ctr,aes192-ctr,aes256-ctr,aes128-gcm@openssh.com,aes256-gcm@openssh.com
MACs umac-64-etm@openssh.com,umac-128-etm@openssh.com,hmac-sha2-256-etm@openssh.com,hmac-sha2-512-etm@openssh.com,hmac-sha1-etm@openssh.com,umac-64@openssh.com,umac-128@openssh.com,hmac-sha2-256,hmac-sha2-512,hmac-sha1
HostKeyAgent none
KexAlgorithms curve25519-sha256,curve25519-sha256@libssh.org,ecdh-sha2-nistp256,ecdh-sha2-nistp384,ecdh-sha2-nistp521,diffie-hellman-group-exchange-sha256,diffie-hellman-group16-sha512,diffie-hellman-group18-sha512,diffie-hellman-group14-sha256
HostKeyAlgorithms ecdsa-sha2-nistp256-cert-v01@openssh.com,ecdsa-sha2-nistp384-cert-v01@openssh.com,ecdsa-sha2-nistp521-cert-v01@openssh.com,sk-ecdsa-sha2-nistp256-cert-v01@openssh.com,ssh-ed25519-cert-v01@openssh.com,sk-ssh-ed25519-cert-v01@openssh.com,rsa-sha2-512-cert-v01@openssh.com,rsa-sha2-256-cert-v01@openssh.com,ssh-rsa-cert-v01@openssh.com,ecdsa-sha2-nistp256,ecdsa-sha2-nistp384,ecdsa-sha2-nistp521,sk-ecdsa-sha2-nistp256@openssh.com,ssh-ed25519,sk-ssh-ed25519@openssh.com,rsa-sha2-512,rsa-sha2-256,ssh-rsa
HostKey /etc/ssh/ssh_host_rsa_key
HostKey /etc/ssh/ssh_host_ecdsa_key
HostKey /etc/ssh/ssh_host_ed25519_key
AllowTcpForwarding yes
UseDNS no
MaxStartups 100:30:200
LoginGraceTime 30
EOF

# Disable socket activation on modern systems (Ubuntu 24.04+) to avoid conflicts and force classic SSH service
if systemctl list-unit-files 2>/dev/null | grep -q '^ssh\.socket'; then
    systemctl stop ssh.socket >/dev/null 2>&1 || true
    systemctl disable ssh.socket >/dev/null 2>&1 || true
fi
mkdir -p /run/sshd
chmod 755 /run/sshd

if sshd -t >/dev/null 2>&1; then
    if [[ -x /etc/init.d/ssh ]]; then
        /etc/init.d/ssh restart >/dev/null 2>&1 || true
    fi
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable ssh >/dev/null 2>&1 || systemctl enable sshd >/dev/null 2>&1 || true
    systemctl restart ssh >/dev/null 2>&1 || systemctl restart sshd >/dev/null 2>&1 || true
fi
print_success "SSHD"
}

ensure_dropbear_legacy_runtime() {
    local target_ver cur_ver src_root src_pkg tarball src_dir url
    target_ver="2019.78"
    cur_ver=""
    src_root="/usr/local/src"
    src_pkg="dropbear-${target_ver}"
    tarball="${src_root}/${src_pkg}.tar.bz2"
    src_dir="${src_root}/${src_pkg}"
    url="https://matt.ucc.asn.au/dropbear/releases/${src_pkg}.tar.bz2"

    if command -v /usr/sbin/dropbear >/dev/null 2>&1; then
        cur_ver="$(/usr/sbin/dropbear -V 2>&1 | sed -n 's/^Dropbear v\([0-9.]*\).*/\1/p' | head -n 1)"
    fi

    if [[ "$cur_ver" != "$target_ver" ]]; then
        apt-get install -y build-essential zlib1g-dev >/dev/null 2>&1 || apt install -y build-essential zlib1g-dev >/dev/null 2>&1 || true
        mkdir -p "$src_root"
        rm -rf "$src_dir"

        if command -v curl >/dev/null 2>&1; then
            curl -fsSL "$url" -o "$tarball" >/dev/null 2>&1 || true
        else
            wget -qO "$tarball" "$url" >/dev/null 2>&1 || true
        fi

        if [[ -s "$tarball" ]]; then
            tar -xjf "$tarball" -C "$src_root" >/dev/null 2>&1 || true
            if [[ -d "$src_dir" ]]; then
                (
                    cd "$src_dir" || exit 0
                    CFLAGS="-O2 -Wno-implicit-function-declaration -Wno-incompatible-pointer-types" ./configure --prefix=/usr --sysconfdir=/etc/dropbear >/dev/null 2>&1 || exit 0
                    make -j"$(nproc)" PROGRAMS="dropbear dbclient dropbearkey dropbearconvert scp" >/dev/null 2>&1 || exit 0
                    install -m 0755 dropbear /usr/sbin/dropbear >/dev/null 2>&1 || true
                    install -m 0755 dropbearkey /usr/bin/dropbearkey >/dev/null 2>&1 || true
                    install -m 0755 dbclient /usr/bin/dbclient >/dev/null 2>&1 || true
                    install -m 0755 scp /usr/bin/scp >/dev/null 2>&1 || true
                )
            fi
        fi
    fi

    mkdir -p /etc/dropbear
    if [[ ! -s /etc/dropbear/dropbear_rsa_host_key ]]; then
        if command -v /usr/bin/dropbearkey >/dev/null 2>&1; then
            /usr/bin/dropbearkey -t rsa -f /etc/dropbear/dropbear_rsa_host_key >/dev/null 2>&1 || true
        fi
        chmod 600 /etc/dropbear/dropbear_rsa_host_key >/dev/null 2>&1 || true
    fi
}

ensure_dropbear_port_override() {
    local banner_arg=""
    ensure_dropbear_legacy_runtime
    if [[ -s /etc/kyt.txt ]]; then
        banner_arg="-b /etc/kyt.txt"
    fi
    mkdir -p /etc/systemd/system/dropbear.service.d
    cat >/etc/systemd/system/dropbear.service.d/override.conf <<EOF
[Service]
Environment=DROPBEAR_PORT=143
Environment=DROPBEAR_EXTRA_ARGS=-p 109 -r /etc/dropbear/dropbear_rsa_host_key ${banner_arg}
ExecStart=
ExecStart=/usr/sbin/dropbear -E -F -r /etc/dropbear/dropbear_rsa_host_key ${banner_arg} -p 143 -p 109
EOF
    systemctl daemon-reload >/dev/null 2>&1 || true
}

clear
function ins_dropbear(){
clear
print_install "Menginstall Dropbear"
# // Installing Dropbear
apt_noninteractive install -y --no-install-recommends dropbear >/dev/null 2>&1
wget -q -O /etc/default/dropbear "${REPO}limit/dropbear.conf"
sed -i 's/\r$//' /etc/default/dropbear 2>/dev/null || true
chmod 644 /etc/default/dropbear
sed -i 's/^DROPBEAR_PORT=.*/DROPBEAR_PORT=143/' /etc/default/dropbear
sed -i 's|^DROPBEAR_EXTRA_ARGS=.*|DROPBEAR_EXTRA_ARGS="-p 109 -r /etc/dropbear/dropbear_rsa_host_key"|' /etc/default/dropbear
grep -q '^DROPBEAR_EXTRA_ARGS=' /etc/default/dropbear || echo 'DROPBEAR_EXTRA_ARGS="-p 109 -r /etc/dropbear/dropbear_rsa_host_key"' >> /etc/default/dropbear
ensure_dropbear_port_override
/etc/init.d/dropbear restart
/etc/init.d/dropbear status
print_success "Dropbear"
}

clear
function ins_vnstat(){
clear
print_install "Menginstall Vnstat"
NET="${NET:-$(ip -o -4 route show to default 2>/dev/null | awk '{print $5; exit}')}"
# Use official distro vnstat package (vnStat 2.12+ on Ubuntu 24.04; flag -u was removed in vnStat 2.x)
apt-get install -y vnstat >/dev/null 2>&1 || apt -y install vnstat >/dev/null 2>&1
if [[ -f /etc/vnstat.conf && -n "${NET:-}" ]]; then
    sed -i "s/^;*Interface .*/Interface \"${NET}\"/" /etc/vnstat.conf 2>/dev/null || true
fi
mkdir -p /var/lib/vnstat
chown -R vnstat:vnstat /var/lib/vnstat 2>/dev/null || true
systemctl enable vnstat >/dev/null 2>&1 || true
systemctl restart vnstat >/dev/null 2>&1 || /etc/init.d/vnstat restart >/dev/null 2>&1 || true
if [[ -n "${NET:-}" ]]; then
    vnstat --add -i "$NET" >/dev/null 2>&1 || true
fi
print_success "Vnstat"
}

function ins_openvpn(){
clear
print_install "Menginstall OpenVPN"
#OpenVPN
wget -q -O /root/openvpn "${REPO}limit/openvpn" && sed -i 's/\r$//' /root/openvpn && chmod +x /root/openvpn && bash /root/openvpn
for ovpn_unit in openvpn-server@server-tcp openvpn-server@server-udp openvpn-server@server openvpn; do
    if systemctl list-unit-files 2>/dev/null | grep -q "^${ovpn_unit}\.service"; then
        systemctl enable --now "$ovpn_unit" >/dev/null 2>&1 || true
        systemctl restart "$ovpn_unit" >/dev/null 2>&1 || true
    fi
done
print_success "OpenVPN"
}

function ins_backup(){
clear
print_install "Memasang Backup Server"
#BackupOption
apt_noninteractive install -y --no-install-recommends rclone
printf "q\n" | rclone config
wget -O /root/.config/rclone/rclone.conf "${REPO}limit/rclone.conf"
#Install Wondershaper
WS_TMP="$(mktemp -d /tmp/wondershaper.XXXXXX)"
if git clone --depth 1 https://github.com/magnific0/wondershaper.git "$WS_TMP" >/dev/null 2>&1; then
    (cd "$WS_TMP" && make install >/dev/null 2>&1 || true)
fi
rm -rf "$WS_TMP"
cd /root
echo > /home/limit
echo msmtp msmtp/apparmor boolean true | debconf-set-selections
apt_noninteractive install -y --no-install-recommends msmtp-mta ca-certificates bsd-mailx
if [[ ! -s /etc/msmtprc ]]; then
cat >/etc/msmtprc <<'EOF'
defaults
tls on
tls_starttls on
tls_trust_file /etc/ssl/certs/ca-certificates.crt

account default
host smtp.gmail.com
port 587
auth on
user your-email@example.com
from your-email@example.com
password CHANGE_ME_APP_PASSWORD
logfile ~/.msmtp.log
EOF
chmod 600 /etc/msmtprc
fi
wget -q -O /etc/ipserver "${REPO}limit/ipserver" && sed -i 's/\r$//' /etc/ipserver && bash /etc/ipserver
print_success "Backup Server"
}

clear
function ins_swab(){
clear
print_install "Memasang Swap 1 G"
    gotop_latest="$(curl -fsSL --max-time 15 https://api.github.com/repos/xxxserxxx/gotop/releases/latest 2>/dev/null | grep -m1 '"tag_name"' | sed -E 's/.*"v([^"]+)".*/\1/' || true)"
    SYS_ARCH=$(uname -m)
    if [[ "$SYS_ARCH" == "aarch64" ]]; then
        GOTOP_ARCH="arm64"
    else
        GOTOP_ARCH="amd64"
    fi
    if [[ -n "$gotop_latest" ]]; then
        gotop_link="https://github.com/xxxserxxx/gotop/releases/download/v${gotop_latest}/gotop_v${gotop_latest}_linux_${GOTOP_ARCH}.deb"
        if curl -fsSL --max-time 30 "$gotop_link" -o /tmp/gotop.deb && dpkg-deb -I /tmp/gotop.deb >/dev/null 2>&1; then
            dpkg -i /tmp/gotop.deb >/dev/null 2>&1 || true
        fi
        rm -f /tmp/gotop.deb
    fi
    
    # > Buat swap sebesar 1G (idempoten, aman bila /swapfile sudah ada)
    if [[ ! -f /swapfile ]]; then
        dd if=/dev/zero of=/swapfile bs=1024 count=1048576
        mkswap /swapfile
        chown root:root /swapfile
        chmod 0600 /swapfile >/dev/null 2>&1
    fi
    swapon /swapfile >/dev/null 2>&1 || true
    grep -q '^/swapfile[[:space:]]' /etc/fstab || echo '/swapfile      swap swap   defaults    0 0' >> /etc/fstab

    # > Sinkronisasi jam via chrony aktif (hindari bentrok 'chronyd -q' saat daemon berjalan)
    systemctl restart chrony >/dev/null 2>&1 || systemctl restart chronyd >/dev/null 2>&1 || true
    chronyc makestep >/dev/null 2>&1 || true
    chronyc tracking -v >/dev/null 2>&1 || true
    
    # > Aktifkan TCP BBR menggunakan script transparan lintas-arsitektur (x86_64 & ARM64)
    wget -q "${REPO}limit/bbr-arm.sh" -O /tmp/bbr.sh && sed -i 's/\r$//' /tmp/bbr.sh && chmod +x /tmp/bbr.sh && bash /tmp/bbr.sh || true
    rm -f /tmp/bbr.sh
print_success "Swap 1 G"
}

function ins_Fail2ban(){
clear
print_install "Menginstall Fail2ban"
if ! dpkg -s fail2ban >/dev/null 2>&1; then
    apt_noninteractive install -y --no-install-recommends fail2ban >/dev/null 2>&1 || true
fi
if command -v fail2ban-client >/dev/null 2>&1 && [[ -d /etc/fail2ban/jail.d ]]; then
    cat >/etc/fail2ban/jail.d/panelxray-sshd.local <<'EOF'
[DEFAULT]
ignoreip = 127.0.0.1/8 ::1

[sshd]
enabled = true
port = 22,2222,2223
filter = sshd
maxretry = 5
findtime = 10m
bantime = 1h
EOF
    chmod 644 /etc/fail2ban/jail.d/panelxray-sshd.local 2>/dev/null || true
    if ! fail2ban-client -t >/dev/null 2>&1; then
        rm -f /etc/fail2ban/jail.d/panelxray-sshd.local 2>/dev/null || true
    fi
fi
systemctl daemon-reload >/dev/null 2>&1
systemctl enable --now fail2ban >/dev/null 2>&1 || true
if systemctl is-active --quiet fail2ban; then
    print_success "Fail2ban service active"
else
    print_error "Fail2ban service failed to start"
fi

# Instal DDOS Flate
if [ -d '/usr/local/ddos' ]; then
    echo; echo; echo "Info: /usr/local/ddos already exists, continue setup"
else
	mkdir /usr/local/ddos
fi

clear
# Ganti Banner (unduh dulu lalu ganti directive Banner agar tidak tertutup 'Banner /etc/issue.net')
wget -q -O /etc/kyt.txt "${REPO}limit/issue.net" || touch /etc/kyt.txt
sed -i 's/\r$//' /etc/kyt.txt 2>/dev/null || true
sed -i '/^[#[:space:]]*Banner[[:space:]]/d' /etc/ssh/sshd_config 2>/dev/null || true
echo "Banner /etc/kyt.txt" >>/etc/ssh/sshd_config
sed -i 's|^DROPBEAR_BANNER=.*|DROPBEAR_BANNER="/etc/kyt.txt"|g' /etc/default/dropbear 2>/dev/null || true
grep -q '^DROPBEAR_BANNER=' /etc/default/dropbear 2>/dev/null || echo 'DROPBEAR_BANNER="/etc/kyt.txt"' >> /etc/default/dropbear
print_success "Fail2ban"
}

function ins_epro(){
clear
print_install "Menginstall ePro WebSocket Proxy"
    SYS_ARCH=$(uname -m)
    # Download ws Go binary only on x86_64 (not used by systemd service, ws.py is used instead)
    if [[ "$SYS_ARCH" == "x86_64" ]]; then
        wget -O /usr/bin/ws "${REPO}limit/ws" >/dev/null 2>&1
        chmod +x /usr/bin/ws
    fi
    mkdir -p /etc/whoiamluna
    wget -O /etc/whoiamluna/ws.py "${REPO}limit/ws.py" >/dev/null 2>&1
    wget -O /usr/bin/tun.conf "${REPO}limit/tun.conf" >/dev/null 2>&1
    wget -O /etc/systemd/system/ws.service "${REPO}limit/ws.service" >/dev/null 2>&1
    sed -i 's/\r$//' /etc/whoiamluna/ws.py /usr/bin/tun.conf /etc/systemd/system/ws.service 2>/dev/null || true
    chmod 644 /etc/systemd/system/ws.service
    chmod 755 /etc/whoiamluna/ws.py >/dev/null 2>&1 || true
    rm -f /usr/bin/ws.py >/dev/null 2>&1 || true
    chmod 644 /usr/bin/tun.conf
systemctl disable ws
systemctl stop ws
systemctl enable ws
systemctl start ws
systemctl restart ws
mkdir -p /usr/local/share/xray
if [[ ! -s /usr/local/share/xray/geosite.dat ]]; then
    curl -fsSL --max-time 60 -o /tmp/geosite.dat.tmp "https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geosite.dat" >/dev/null 2>&1 && [[ -s /tmp/geosite.dat.tmp ]] && install -m 0644 /tmp/geosite.dat.tmp /usr/local/share/xray/geosite.dat || true
    rm -f /tmp/geosite.dat.tmp
fi
if [[ ! -s /usr/local/share/xray/geoip.dat ]]; then
    curl -fsSL --max-time 60 -o /tmp/geoip.dat.tmp "https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geoip.dat" >/dev/null 2>&1 && [[ -s /tmp/geoip.dat.tmp ]] && install -m 0644 /tmp/geoip.dat.tmp /usr/local/share/xray/geoip.dat || true
    rm -f /tmp/geoip.dat.tmp
fi
# Gunakan HAProxy resmi dari APT untuk /usr/sbin/ftvpn (lintas x86_64 & ARM64)
if command -v /usr/sbin/haproxy >/dev/null 2>&1; then
    ln -sf /usr/sbin/haproxy /usr/sbin/ftvpn
else
    apt-get install -y haproxy >/dev/null 2>&1 || true
    ln -sf /usr/sbin/haproxy /usr/sbin/ftvpn
fi
for bt_str in "get_peers" "announce_peer" "find_node" "BitTorrent" "BitTorrent protocol" "peer_id=" ".torrent" "announce.php?passkey=" "torrent" "announce" "info_hash"; do
    iptables -C FORWARD -m string --algo bm --string "$bt_str" -j DROP >/dev/null 2>&1 || \
        iptables -A FORWARD -m string --algo bm --string "$bt_str" -j DROP >/dev/null 2>&1 || true
done
iptables-save > /etc/iptables.up.rules
iptables-restore -t < /etc/iptables.up.rules >/dev/null 2>&1 || true
if command -v netfilter-persistent >/dev/null 2>&1; then
    netfilter-persistent save >/dev/null 2>&1 || true
    netfilter-persistent reload >/dev/null 2>&1 || true
fi

# remove unnecessary files
cd
apt autoclean -y >/dev/null 2>&1
apt autoremove -y >/dev/null 2>&1
print_success "ePro WebSocket Proxy"
}

function ins_restart(){
clear
print_install "Restarting  All Packet"
validate_nginx_config
ensure_dropbear_port_override
if [[ -x /etc/init.d/nginx ]]; then /etc/init.d/nginx restart >/dev/null 2>&1 || true; else systemctl restart nginx >/dev/null 2>&1 || true; fi
for ovpn_unit in openvpn-server@server-tcp openvpn-server@server-udp openvpn-server@server openvpn; do
    if systemctl list-unit-files 2>/dev/null | grep -q "^${ovpn_unit}\.service"; then
        systemctl enable --now "$ovpn_unit" >/dev/null 2>&1 || true
        systemctl restart "$ovpn_unit" >/dev/null 2>&1 || true
    fi
done
if [[ -x /etc/init.d/ssh ]]; then /etc/init.d/ssh restart >/dev/null 2>&1 || true; else systemctl restart ssh >/dev/null 2>&1 || true; fi
if [[ -x /etc/init.d/dropbear ]]; then /etc/init.d/dropbear restart >/dev/null 2>&1 || true; else systemctl restart dropbear >/dev/null 2>&1 || true; fi
if systemctl list-unit-files 2>/dev/null | grep -q '^fail2ban\.service'; then
    systemctl restart fail2ban >/dev/null 2>&1 || true
fi
if [[ -x /etc/init.d/vnstat ]]; then /etc/init.d/vnstat restart >/dev/null 2>&1 || true; else systemctl restart vnstat >/dev/null 2>&1 || true; fi
systemctl restart haproxy >/dev/null 2>&1 || true
if [[ -x /etc/init.d/cron ]]; then /etc/init.d/cron restart >/dev/null 2>&1 || true; else systemctl restart cron >/dev/null 2>&1 || true; fi
    systemctl daemon-reload
    if systemctl list-unit-files 2>/dev/null | grep -q '^netfilter-persistent\.service'; then
        systemctl start netfilter-persistent >/dev/null 2>&1 || true
    fi
    systemctl enable --now nginx >/dev/null 2>&1 || true
    systemctl enable --now xray >/dev/null 2>&1 || true
    systemctl enable --now rc-local >/dev/null 2>&1 || true
    systemctl enable --now dropbear >/dev/null 2>&1 || true
    if systemctl list-unit-files 2>/dev/null | grep -q '^openvpn\.service'; then
        systemctl enable --now openvpn >/dev/null 2>&1 || true
    elif systemctl list-unit-files 2>/dev/null | grep -q '^openvpn-server@server\.service'; then
        systemctl enable --now openvpn-server@server >/dev/null 2>&1 || true
    fi
    systemctl enable --now cron >/dev/null 2>&1 || true
    systemctl enable --now haproxy >/dev/null 2>&1 || true
    if systemctl list-unit-files 2>/dev/null | grep -q '^netfilter-persistent\.service'; then
        systemctl enable --now netfilter-persistent >/dev/null 2>&1 || true
    fi
    systemctl enable --now ws >/dev/null 2>&1 || true
    systemctl enable --now fail2ban >/dev/null 2>&1 || true
history -c
echo "unset HISTFILE" >> /etc/profile

cd
rm -f /root/openvpn
rm -f /root/key.pem
rm -f /root/cert.pem
print_success "All Packet"
}

#Instal Menu
function menu(){
    clear
    print_install "Memasang Menu Packet"
    local script_dir repo_root menu_src tmp_repo
    script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    repo_root="$(cd "${script_dir}/../.." && pwd)"
    menu_src=""
    if [[ -n "${PANELXRAY_BUNDLE_DIR:-}" && -d "${PANELXRAY_BUNDLE_DIR}/limit/menu" ]]; then
        menu_src="${PANELXRAY_BUNDLE_DIR}/limit/menu"
    elif [ -d "${repo_root}/limit/menu" ]; then
        menu_src="${repo_root}/limit/menu"
    fi

    if [ -z "${menu_src}" ] || [ ! -d "${menu_src}" ]; then
        tmp_repo="/tmp/panelxray-assets"
        rm -rf "${tmp_repo}"
        git clone --depth 1 https://github.com/dalifajr/panelxray.git "${tmp_repo}" >/dev/null 2>&1 || {
            print_error "Gagal mengambil source menu dari repository"
            return 1
        }
        menu_src="${tmp_repo}/limit/menu"
    fi

    mkdir -p /usr/local/sbin /usr/local/lib/panelxray
    cp -rf "${menu_src}/." /usr/local/sbin/
    if [[ -n "${PANELXRAY_BUNDLE_DIR:-}" && -f "${PANELXRAY_BUNDLE_DIR}/scripts/lib/license.sh" ]]; then
        cp -f "${PANELXRAY_BUNDLE_DIR}/scripts/lib/license.sh" /usr/local/lib/panelxray/license.sh
        chmod 755 /usr/local/lib/panelxray/license.sh
    elif [[ -f "${repo_root}/scripts/lib/license.sh" ]]; then
        cp -f "${repo_root}/scripts/lib/license.sh" /usr/local/lib/panelxray/license.sh
        chmod 755 /usr/local/lib/panelxray/license.sh
    fi
    if [[ -n "${PANELXRAY_BUNDLE_DIR:-}" && -f "${PANELXRAY_BUNDLE_DIR}/scripts/agent/panelxray-sync-agent.py" ]]; then
        cp -f "${PANELXRAY_BUNDLE_DIR}/scripts/agent/panelxray-sync-agent.py" /usr/local/lib/panelxray/panelxray-sync-agent.py
        chmod 755 /usr/local/lib/panelxray/panelxray-sync-agent.py
    elif [[ -f "${repo_root}/scripts/agent/panelxray-sync-agent.py" ]]; then
        cp -f "${repo_root}/scripts/agent/panelxray-sync-agent.py" /usr/local/lib/panelxray/panelxray-sync-agent.py
        chmod 755 /usr/local/lib/panelxray/panelxray-sync-agent.py
    fi
    for f in /usr/local/sbin/*; do
        [ -f "$f" ] || continue
        sed -i 's/\r$//' "$f" 2>/dev/null || true
    done
    chmod +x /usr/local/sbin/*
    rm -rf /tmp/panelxray-assets
}

# Membaut Default Menu 
function profile(){
clear
    cat >/root/.profile <<'EOF'
# ~/.profile: executed by Bourne-compatible login shells.
if [ "$BASH" ]; then
    if [ -f ~/.bashrc ]; then
        . ~/.bashrc
    fi
fi
mesg n || true
if [ -t 0 ] && [ -t 1 ] && [ "${PANELXRAY_SSH_LOCKED:-0}" != "1" ] && command -v menu >/dev/null 2>&1; then
    menu
fi
EOF

cat >/etc/cron.d/xp_all <<-END
		SHELL=/bin/sh
		PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
		2 0 * * * root /usr/local/sbin/xp
	END
	cat >/etc/cron.d/logclean <<-END
		SHELL=/bin/sh
		PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
		*/10 * * * * root /usr/local/sbin/clearlog
		END
	cat >/etc/cron.d/vpn-quota <<-END
		SHELL=/bin/sh
		PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
		*/3 * * * * root /usr/local/sbin/vpn-quota-sync >/dev/null 2>&1
		END
	cat >/etc/cron.d/vpn-ssh-traffic <<-END
		SHELL=/bin/sh
		PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
		*/5 * * * * root /usr/local/sbin/vpn-ssh-traffic-sync >/dev/null 2>&1
		END
	cat >/etc/cron.d/panelxray-license <<-END
		SHELL=/bin/sh
		PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin
		* * * * * root flock -n /run/panelxray-license-sync.lock /usr/local/sbin/panelxray-license-sync refresh >/dev/null 2>&1
		END
    chmod 644 /etc/cron.d/xp_all /etc/cron.d/logclean /etc/cron.d/vpn-quota /etc/cron.d/vpn-ssh-traffic /etc/cron.d/panelxray-license 2>/dev/null || true
    if [[ -r /usr/local/lib/panelxray/license.sh ]]; then
        # shellcheck disable=SC1091
        . /usr/local/lib/panelxray/license.sh
        panelxray_ensure_license_cron >/dev/null 2>&1 || true
        panelxray_install_ssh_profile_hook >/dev/null 2>&1 || true
        panelxray_ensure_push_agent >/dev/null 2>&1 || true
        if [[ -n "${PANELXRAY_REL_MANIFEST_B64:-}" && -n "${PANELXRAY_REL_MANIFEST_SIG:-}" ]]; then
            panelxray_store_manifest "$PANELXRAY_REL_MANIFEST_B64" "$PANELXRAY_REL_MANIFEST_SIG" >/dev/null 2>&1 || true
        fi
        panelxray_lock_immutable_files >/dev/null 2>&1 || true
        if [[ -x /usr/local/sbin/panelxray-license-sync ]]; then
            flock -n /run/panelxray-license-sync.lock /usr/local/sbin/panelxray-license-sync refresh >/dev/null 2>&1 || true
        fi
    fi
    if [[ ! -f /etc/default/limit-ip ]]; then
        cat >/etc/default/limit-ip <<'EOF'
# Konfigurasi opsional daemon limit-ip (vmip/vlip/trip/ssip/sship)
# Ubah LIMIT_DUALSTACK_GRACE=1 bila ingin memberi kelonggaran APN dual-stack IPv4+IPv6 pada 1 perangkat.
LIMIT_DUALSTACK_GRACE=0
LIMIT_REQUIRED_STRIKES=4
LIMIT_CONCURRENCY_GAP_SECONDS=12
EOF
        chmod 644 /etc/default/limit-ip
    fi
    if [[ -x /usr/local/sbin/vpn-ssh-traffic-sync ]]; then
        /usr/local/sbin/vpn-ssh-traffic-sync >/dev/null 2>&1 || true
    fi
    chmod 644 /root/.profile

    # Do not enable hidden reboot scheduler by default.
    rm -f /etc/cron.d/daily_reboot

    # Do not truncate xray/access.log every minute (would break limit-ip strike tracking!)
    rm -f /etc/cron.d/log.xray /etc/cron.d/log.nginx
    cat >/etc/logrotate.d/panelxray <<'LOGROTATE'
/var/log/xray/access.log /var/log/xray/error.log /var/log/nginx/access.log {
    daily
    maxsize 50M
    rotate 3
    missingok
    notifempty
    compress
    delaycompress
    copytruncate
}
LOGROTATE
    chmod 644 /etc/logrotate.d/panelxray
    service cron restart || systemctl restart cron || true
    cat >/home/daily_reboot <<-END
		0
	END

cat >/etc/systemd/system/rc-local.service <<EOF
[Unit]
Description=/etc/rc.local
ConditionPathExists=/etc/rc.local
[Service]
Type=forking
ExecStart=/etc/rc.local start
TimeoutSec=0
StandardOutput=tty
RemainAfterExit=yes
SysVStartPriority=99
[Install]
WantedBy=multi-user.target
EOF

grep -qxF '/bin/false' /etc/shells || echo '/bin/false' >>/etc/shells
grep -qxF '/usr/sbin/nologin' /etc/shells || echo '/usr/sbin/nologin' >>/etc/shells
cat >/etc/rc.local <<'EOF'
#!/bin/sh -e
# rc.local
rm -f /etc/cron.d/daily_reboot /etc/cron.d/reboot_otomatis
for p in 22 2222 2223 143 109; do
iptables -C INPUT -p tcp --dport "${p}" -j ACCEPT >/dev/null 2>&1 || iptables -I INPUT -p tcp --dport "${p}" -j ACCEPT
done
if systemctl is-enabled --quiet dnstt-server.service 2>/dev/null; then
iptables -C INPUT -p udp --dport 53 -j ACCEPT >/dev/null 2>&1 || iptables -I INPUT -p udp --dport 53 -j ACCEPT
iptables -C INPUT -p udp --dport 5300 -j ACCEPT >/dev/null 2>&1 || iptables -I INPUT -p udp --dport 5300 -j ACCEPT
iptables -t nat -C PREROUTING ! -i lo -p udp --dport 53 -j REDIRECT --to-ports 5300 >/dev/null 2>&1 || iptables -t nat -I PREROUTING 1 ! -i lo -p udp --dport 53 -j REDIRECT --to-ports 5300
fi
if systemctl list-unit-files 2>/dev/null | grep -q '^netfilter-persistent\.service'; then
systemctl restart netfilter-persistent >/dev/null 2>&1 || true
fi
exit 0
EOF

    chmod +x /etc/rc.local

cat >/usr/local/sbin/panelxray-boot-guard <<'EOF'
#!/bin/bash
set -u

rm -f /etc/cron.d/daily_reboot /etc/cron.d/reboot_otomatis >/dev/null 2>&1 || true

for p in 22 2222 2223 143 109; do
iptables -C INPUT -p tcp --dport "${p}" -j ACCEPT >/dev/null 2>&1 || iptables -I INPUT -p tcp --dport "${p}" -j ACCEPT >/dev/null 2>&1 || true
done

if command -v netfilter-persistent >/dev/null 2>&1; then
netfilter-persistent save >/dev/null 2>&1 || true
netfilter-persistent reload >/dev/null 2>&1 || true
elif command -v iptables-save >/dev/null 2>&1; then
mkdir -p /etc/iptables
iptables-save >/etc/iptables/rules.v4 2>/dev/null || true
fi

for unit in ssh sshd dropbear ws xray cron nginx haproxy panelxray-sync-agent vmip vlip trip ssip sship udp-mini-1 udp-mini-2 udp-mini-3 openvpn-server@server-tcp openvpn-server@server-udp; do
if systemctl list-unit-files 2>/dev/null | grep -q "^${unit}\.service" || [[ -f "/etc/systemd/system/${unit}.service" ]] || [[ "${unit}" == openvpn-server@* && -f "/etc/openvpn/server/${unit#openvpn-server@}.conf" ]]; then
systemctl reset-failed "${unit}" >/dev/null 2>&1 || true
systemctl enable "${unit}" >/dev/null 2>&1 || true
systemctl restart "${unit}" >/dev/null 2>&1 || true
fi
done

if [[ -s /usr/bin/kyt/var.txt ]] && systemctl list-unit-files 2>/dev/null | grep -q '^kyt\.service'; then
systemctl reset-failed kyt >/dev/null 2>&1 || true
systemctl enable kyt >/dev/null 2>&1 || true
systemctl restart kyt >/dev/null 2>&1 || true
fi

if [[ -f /etc/systemd/system/dnstt-server.service || -f /lib/systemd/system/dnstt-server.service ]] && systemctl is-enabled --quiet dnstt-server.service 2>/dev/null; then
if command -v iptables >/dev/null 2>&1; then
while iptables -t nat -D PREROUTING -p udp --dport 53 -j REDIRECT --to-ports 5300 >/dev/null 2>&1; do :; done
while iptables -t nat -D PREROUTING ! -i lo -p udp --dport 53 -j REDIRECT --to-ports 5300 >/dev/null 2>&1; do :; done
iptables -C INPUT -p udp --dport 53 -j ACCEPT >/dev/null 2>&1 || iptables -I INPUT -p udp --dport 53 -j ACCEPT >/dev/null 2>&1 || true
iptables -C INPUT -p udp --dport 5300 -j ACCEPT >/dev/null 2>&1 || iptables -I INPUT -p udp --dport 5300 -j ACCEPT >/dev/null 2>&1 || true
iptables -t nat -I PREROUTING 1 ! -i lo -p udp --dport 53 -j REDIRECT --to-ports 5300 >/dev/null 2>&1 || true
fi
if [[ -f /proc/net/if_inet6 ]] && command -v ip6tables >/dev/null 2>&1; then
while ip6tables -t nat -D PREROUTING -p udp --dport 53 -j REDIRECT --to-ports 5300 >/dev/null 2>&1; do :; done
while ip6tables -t nat -D PREROUTING ! -i lo -p udp --dport 53 -j REDIRECT --to-ports 5300 >/dev/null 2>&1; do :; done
ip6tables -C INPUT -p udp --dport 53 -j ACCEPT >/dev/null 2>&1 || ip6tables -I INPUT -p udp --dport 53 -j ACCEPT >/dev/null 2>&1 || true
ip6tables -C INPUT -p udp --dport 5300 -j ACCEPT >/dev/null 2>&1 || ip6tables -I INPUT -p udp --dport 5300 -j ACCEPT >/dev/null 2>&1 || true
ip6tables -t nat -I PREROUTING 1 ! -i lo -p udp --dport 53 -j REDIRECT --to-ports 5300 >/dev/null 2>&1 || true
fi
systemctl reset-failed dnstt-server >/dev/null 2>&1 || true
systemctl restart dnstt-server >/dev/null 2>&1 || true
if [[ -f /etc/systemd/system/slowdns-hc.service || -f /lib/systemd/system/slowdns-hc.service ]] && systemctl is-enabled --quiet slowdns-hc.service 2>/dev/null; then
systemctl reset-failed slowdns-hc >/dev/null 2>&1 || true
systemctl restart slowdns-hc >/dev/null 2>&1 || true
fi
if [[ -f /etc/systemd/system/panelxray-dns-mux.service || -f /lib/systemd/system/panelxray-dns-mux.service ]] && systemctl is-enabled --quiet panelxray-dns-mux.service 2>/dev/null; then
systemctl reset-failed panelxray-dns-mux >/dev/null 2>&1 || true
systemctl restart panelxray-dns-mux >/dev/null 2>&1 || true
fi
fi

# Keep ssh.socket disabled on Ubuntu 24.04+ so classic ssh.service owns port 22 cleanly
if systemctl list-unit-files 2>/dev/null | grep -q '^ssh\.socket'; then
systemctl stop ssh.socket >/dev/null 2>&1 || true
systemctl disable ssh.socket >/dev/null 2>&1 || true
fi

exit 0
EOF
chmod 755 /usr/local/sbin/panelxray-boot-guard

cat >/etc/systemd/system/panelxray-boot-guard.service <<'EOF'
[Unit]
Description=PanelXray boot recovery guard
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/panelxray-boot-guard
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload >/dev/null 2>&1 || true
systemctl enable --now panelxray-boot-guard >/dev/null 2>&1 || true
    
    AUTOREB=$(cat /home/daily_reboot)
    SETT=11
    if [ $AUTOREB -gt $SETT ]; then
        TIME_DATE="PM"
    else
        TIME_DATE="AM"
    fi
print_success "Menu Packet"
}

# Restart layanan after install
function enable_services(){
clear
print_install "Enable Service"
    validate_nginx_config
    systemctl daemon-reload
    if systemctl list-unit-files 2>/dev/null | grep -q '^netfilter-persistent\.service'; then
        systemctl start netfilter-persistent >/dev/null 2>&1 || true
        systemctl enable --now netfilter-persistent >/dev/null 2>&1 || true
    fi
    systemctl enable --now rc-local >/dev/null 2>&1 || true
    systemctl enable --now cron >/dev/null 2>&1 || true
    systemctl restart nginx >/dev/null 2>&1 || true
    systemctl restart xray >/dev/null 2>&1 || true
    systemctl restart cron >/dev/null 2>&1 || true
    systemctl restart haproxy >/dev/null 2>&1 || true
    print_success "Enable Service"
    clear
}

function verify_xray_health(){
clear
print_install "Verifikasi Layanan Xray"

mkdir -p /var/log/xray /run/xray /usr/local/share/xray
touch /var/log/xray/access.log /var/log/xray/error.log
chown -R www-data:www-data /var/log/xray /run/xray 2>/dev/null || true
chmod 755 /var/log/xray 2>/dev/null || true
chmod 644 /var/log/xray/access.log /var/log/xray/error.log 2>/dev/null || true

if [[ ! -f /etc/systemd/system/xray.service ]] || ! grep -q '^\[Unit\]' /etc/systemd/system/xray.service 2>/dev/null; then
cat >/etc/systemd/system/xray.service <<EOF
[Unit]
Description=Xray Service
Documentation=https://github.com/XTLS/Xray-core
After=network.target nss-lookup.target

[Service]
User=www-data
Environment=XRAY_LOCATION_ASSET=/usr/local/share/xray
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ExecStart=/usr/local/bin/xray run -config /etc/xray/config.json
Restart=on-failure
RestartPreventExitStatus=23
LimitNPROC=10000
LimitNOFILE=1000000

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload >/dev/null 2>&1 || true
fi

if command -v /usr/local/bin/xray >/dev/null 2>&1; then
    XRAY_LOCATION_ASSET=/usr/local/share/xray /usr/local/bin/xray run -test -config /etc/xray/config.json >/tmp/xray-test.log 2>&1 || {
        print_error "Konfigurasi Xray tidak valid. Cek /tmp/xray-test.log"
        return 1
    }
fi

systemctl restart xray >/dev/null 2>&1 || true
sleep 2
if ! systemctl is-active --quiet xray; then
    print_error "Service xray tidak aktif setelah restart"
    journalctl -u xray --no-pager -n 40
    return 1
fi

print_success "Verifikasi Xray"
}

# Fingsi Install Script (100% otomatis — semua form input sudah diselesaikan sebelum mulai)
function instal(){
    INSTALL_TOTAL_STEPS=24
    UI_RENDERED_ONCE=0
    run_install_step "Preflight Check" preflight_check 1
    run_install_step "Setup Dasar Sistem" first_setup 1
    run_install_step "Install Nginx" nginx_install
    run_install_step "Install Paket Dasar" base_package
    run_install_step "Siapkan Folder Xray" make_folder_xray
    run_install_step "Pasang Sertifikat SSL" pasang_ssl
    run_install_step "Install Xray Core" install_xray
    run_install_step "Setup SSH" ssh
    run_install_step "Setup Limit/UDP" udp_mini
    run_install_step "Setup SlowDNS" ssh_slow
    run_install_step "Konfigurasi SSHD" ins_SSHD
    run_install_step "Install Dropbear" ins_dropbear
    run_install_step "Install Vnstat" ins_vnstat
    run_install_step "Install OpenVPN" ins_openvpn
    run_install_step "Setup Backup" ins_backup
    run_install_step "Setup Swap & BBR" ins_swab
    run_install_step "Setup Fail2ban" ins_Fail2ban
    run_install_step "Setup WebSocket Proxy" ins_epro
    run_install_step "Restart Semua Layanan" ins_restart
    run_install_step "Install Menu" menu
    run_install_step "Setup Profil & Cron" profile
    run_install_step "Enable Service" enable_services
    run_install_step "Verifikasi Xray" verify_xray_health 1
    run_install_step "Kirim Notifikasi" restart_system

    UI_CURRENT_LABEL="Semua Tahap Selesai"
    ui_add_log ok "Seluruh layanan PanelXray siap digunakan"
    ui_render_dashboard 0 "[SELESAI]"
    [[ -t 1 ]] && printf '%s' "$UI_SHOW"
}
instal
history -c 2>/dev/null || true
rm -rf /root/menu
rm -rf /root/*.zip
rm -rf /root/*.sh
rm -rf /root/LICENSE
rm -rf /root/README.md
if [[ -s /etc/xray/domain ]]; then
    cp -f /etc/xray/domain /root/domain 2>/dev/null || true
fi
final_domain="$(cat /etc/xray/domain 2>/dev/null || echo "—")"
total_elapsed="$(secs_to_human "$(($(date +%s) - ${start}))")"
printf '\n'
ui_status ok "${UI_WHITE}Instalasi PanelXray Selesai!${UI_R}"
printf '    %sUser     :%s %s@%s%s\n' "$UI_GRAY" "$UI_R" "$UI_WHITE" "${username:-User}" "$UI_R"
printf '    %sDomain   :%s %s%s%s\n' "$UI_GRAY" "$UI_R" "$UI_CYAN" "$final_domain" "$UI_R"
printf '    %sIP VPS   :%s %s%s%s\n' "$UI_GRAY" "$UI_R" "$UI_WHITE" "${IP:-$ipsaya}" "$UI_R"
printf '    %sDurasi   :%s %s%s%s\n' "$UI_GRAY" "$UI_R" "$UI_WHITE" "$total_elapsed" "$UI_R"
printf '    %sLog File :%s %s%s%s\n\n' "$UI_GRAY" "$UI_R" "$UI_MUTED" "$INSTALL_LOG_FILE" "$UI_R"
ui_rule 48 88
printf '  %s❯%s Tekan %s[Enter]%s untuk reboot server... ' "$UI_ACC" "$UI_R" "$UI_YELLOW" "$UI_R"
read -r _
if [ -x /usr/local/sbin/panelxray-boot-guard ]; then
    /usr/local/sbin/panelxray-boot-guard >/dev/null 2>&1 || true
fi
reboot
