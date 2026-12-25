#!/bin/bash
#
# Obsolescence / PiDP-10 installer
#
#   ./install.sh                 menu (normal interactive use)
#   ./install.sh --install       run the full install walk, no menu
#   ./install.sh --privileges    re-apply the simulator privileges only
#   ./install.sh --check         report the state of the installation, change nothing
#
#   DRY_RUN=1 ./install.sh --install    simulate everything, change NOTHING
#   PLAIN=1   ./install.sh              plain line-based output (also automatic
#                                       when the output is not a terminal)
#   PIDP10_DIR=/opt/pidp10 ...          the PiDP-10 directory (default /opt/pidp10)
#
# WHAT IT DOES
#   1. checks the machine (not root, /opt/pidp10, fixes ownership, git checkout, network, disk),
#   2. gives the simulator binaries the privileges the front panel needs,
#   3. puts pdp, pdpcontrol and pidp10-2-zoo.sh in /usr/local/bin,
#   4. installs the software the PiDP-10 needs at run time,
#   5. enables I2C and VNC on a Raspberry Pi,
#   6. downloads the manual,
#   7. downloads the disk images (ITS, TOPS-10, TOPS-20, WAITS),
#   8. optionally downloads Lars Brinkhoff's ITS source and its build tools,
#   9. sets up autostart, the Teletype font and the DEC desktop flavour.
#
# UI: two-zone VT-100 layout, as in the IMP installer. The step's progress is
# painted at the top (checkmarks, notes, questions) and every command's output
# streams into a log zone at the bottom. PLAIN=1 gives the same information as
# plain lines for dumb terminals, serial consoles and non-interactive runs.
#
# Privileges, and why re-running matters:
#   To drive the front panel the simulator needs root-level GPIO access and a
#   real-time thread. Both live in file metadata (the setuid bit and the
#   cap_sys_nice extended attribute). Compiling or updating a binary replaces
#   the file and silently loses both. Hence: re-run './install.sh --privileges'
#   after every update (or simply run the installer again).
#
# Exit codes: 0 ok, 1 stopped/error, 2 bad usage.

set -u

SELF_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
PIDP_DIR="${PIDP10_DIR:-/opt/pidp10}"
BIN_DIR="$PIDP_DIR/bin"

# Binary names behind bin/: pidp10 -> simulator, pdp10-ka/ki/kl/ks models.
PRIV_BINS=(pidp10 pdp10-ka pdp10-ki pdp10-kl pdp10-ks)

SUDO_OK=0
CLEANED=0
NO_FINISH_WAIT=0

case "${DRY_RUN:-0}" in 1|yes|true|on) DRY=1 ;; *) DRY=0 ;; esac

# --- modes and usage ---------------------------------------------------------
MODE=menu
usage() {
    cat <<'EOF'
PiDP-10 installer

  ./install.sh                 interactive menu
  ./install.sh --install       full install walk
  ./install.sh --privileges    only re-apply setuid + cap_sys_nice (after an update)
  ./install.sh --check         report state, change nothing
  ./install.sh --help          this text

Environment:
  DRY_RUN=1   simulate; no apt, no chmod, no downloads, no writes
  PLAIN=1     plain output (automatic when stdout is not a terminal)
  PIDP10_DIR=…  install directory (default: /opt/pidp10)
EOF
}
for arg in "$@"; do
    case "$arg" in
        --install|-i)    MODE=install ;;
        --privileges|-p) MODE=privileges ;;
        --check|-c)      MODE=check ;;
        --help|-h)       usage; exit 0 ;;
        *) printf 'unknown option: %s\n\n' "$arg" >&2; usage; exit 2 ;;
    esac
done

# --- colours (used sparingly) ------------------------------------------------
GREEN=$'\033[32m'
YELLOW=$'\033[33m'
RED=$'\033[31m'
BOLD=$'\033[1m'
DIM=$'\033[2m'
RESET=$'\033[0m'
if [ ! -t 1 ]; then
    GREEN=  YELLOW=  RED=  BOLD=  DIM=  RESET=
fi

# --- terminal geometry -------------------------------------------------------
ROWS=24
COLS=80
case "${PLAIN:-0}" in 1|yes|true) PLAIN=1 ;; *) PLAIN=0 ;; esac
[ -t 1 ] || PLAIN=1
if command -v tput >/dev/null 2>&1; then
    _r="$(tput lines 2>/dev/null)" || _r=""
    _c="$(tput cols  2>/dev/null)" || _c=""
    case "$_r" in ''|*[!0-9]*) ;; *) ROWS="$_r" ;; esac
    case "$_c" in ''|*[!0-9]*) ;; *) COLS="$_c" ;; esac
fi
[ "$ROWS" -lt 20 ] && PLAIN=1
[ "$COLS" -lt 64 ] && PLAIN=1

exec 3>&1                     # every UI byte goes to fd 3 (safe in $())

BOTTOM_H=8                        # wanted height of the log zone
_max_bottom=$((ROWS - 14))        # keep at least 14 rows for progress
[ "$BOTTOM_H" -gt "$_max_bottom" ] && BOTTOM_H="$_max_bottom"
[ "$BOTTOM_H" -lt 6 ] && PLAIN=1
SEP=$((ROWS - BOTTOM_H))          # separator row
LOG_TOP=$((SEP + 1))              # first row of the log zone

RULE="$(printf '%*s' 60 '' )"
RULE="${RULE// /-}"

# --- low level screen helpers ------------------------------------------------
at()       { printf '\033[%s;%sH' "$1" "$2" >&3; }
clr_line() { printf '\033[2K' >&3; }
ui_clear() { [ "$PLAIN" = 1 ] && return; printf '\033[r\033[2J\033[H' >&3; }
ui_region() { [ "$PLAIN" = 1 ] && return; printf '\033[%s;%sr' "$1" "$2" >&3; }
ui_out()   { printf '%s\n' "$*" >&3; }

clip_line() {  # $1 = text; cut painted rows to the terminal width (with '…')
    local s="$1" w=$((COLS - 1)) i=0 n ch out vis
    [ "$PLAIN" = 1 ] && { printf '%s' "$s"; return; }
    n=${#s}; [ "$n" -le "$w" ] && { printf '%s' "$s"; return; }
    vis=0
    while [ "$i" -lt "$n" ]; do
        ch="${s:$i:1}"
        if [ "$ch" = $'\e' ]; then
            i=$((i+1))
            while [ "$i" -lt "$n" ]; do ch="${s:$i:1}"; i=$((i+1)); case "$ch" in [a-zA-Z]) break ;; esac; done
        else vis=$((vis+1)); i=$((i+1)); fi
    done
    [ "$vis" -le "$w" ] && { printf '%s' "$s"; return; }
    out=''; vis=0; i=0
    while [ "$i" -lt "$n" ] && [ "$vis" -lt $((w - 1)) ]; do
        ch="${s:$i:1}"
        if [ "$ch" = $'\e' ]; then
            out+="$ch"; i=$((i+1))
            while [ "$i" -lt "$n" ]; do ch="${s:$i:1}"; out+="$ch"; i=$((i+1)); case "$ch" in [a-zA-Z]) break ;; esac; done
            continue
        fi
        out+="$ch"; vis=$((vis+1)); i=$((i+1))
    done
    printf '%s%s…' "$out" "$RESET"
}

wrap_into() {  # $1 = text; fills CHUNKS=() with pieces no wider than the screen
    local s="$1" w=$((COLS - 1)) i=0 vis=0 ch out='' sgr='' esc n
    n=${#s}
    CHUNKS=()
    [ "$w" -lt 8 ] && w=8
    while [ "$i" -lt "$n" ]; do
        ch="${s:$i:1}"
        if [ "$ch" = $'\e' ]; then
            esc="$ch"; i=$((i+1))
            while [ "$i" -lt "$n" ]; do ch="${s:$i:1}"; esc+="$ch"; i=$((i+1)); case "$ch" in [a-zA-Z]) break ;; esac; done
            out+="$esc"; sgr="$esc"; continue
        fi
        if [ "$vis" -ge "$w" ]; then CHUNKS+=("$out$RESET"); out="$sgr"; vis=0; fi
        out+="$ch"; vis=$((vis+1)); i=$((i+1))
    done
    CHUNKS+=("$out")
}

cleanup() {
    [ "$CLEANED" = 1 ] && return 0
    CLEANED=1
    [ -n "${STREAM_TMP:-}" ] && rm -f "$STREAM_TMP"
    if [ "$PLAIN" = 0 ]; then printf '\033[r\033[?7h%s\n' "$RESET" >&3; fi
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT TERM
[ "$PLAIN" = 0 ] && printf '\033[?7l' >&3      # no autowrap while painting

# --- bottom log zone ---------------------------------------------------------
BUF=()
emit() {  # $1 = line (may contain colour; long lines wrap, never mangle)
    if [ "$PLAIN" = 1 ]; then
        printf '%s\n' "$1" >&3
    else
        if [ "${#1}" -le $((COLS - 2)) ]; then
            BUF+=("$1")
        else
            wrap_into "$1"
            BUF+=("${CHUNKS[@]}")
        fi
        while [ "${#BUF[@]}" -gt "$BOTTOM_H" ]; do BUF=("${BUF[@]:1}"); done
        redraw_log
    fi
}

redraw_log() {
    [ "$PLAIN" = 1 ] && return
    local n=${#BUF[@]} r idx
    for ((r = LOG_TOP; r <= ROWS; r++)); do
        at "$r" 1; clr_line
        idx=$(( r - (ROWS - n + 1) ))
        if [ "$n" -gt 0 ] && [ "$idx" -ge 0 ] && [ "$idx" -lt "$n" ]; then
            printf '%s' "${BUF[$idx]}" >&3
        fi
    done
    at "$ROWS" 1
}

# --- step screens ------------------------------------------------------------
NEXT_ITEM=0
STEP_CUR=0
STEP_TOT=0
STEP_TITLE=""
declare -A STEP_AT=()             # row -> rendered line (for repaint)

paint_header() {
    at 1 1; printf '%s%s%s' "$DIM" "$RULE" "$RESET" >&3
    at 2 1; printf '%sStep %s of %s — %s%s' "$BOLD" "$STEP_CUR" "$STEP_TOT" "$STEP_TITLE" "$RESET" >&3
    at 3 1; printf '%s%s%s' "$DIM" "$RULE" "$RESET" >&3
    at "$SEP" 1; printf '%s%s%s' "$DIM" "$RULE" "$RESET" >&3
}

step_begin() {  # $1 = current step, $2 = total, $3 = title
    STEP_CUR=$1; STEP_TOT=$2; STEP_TITLE=$3
    STEP_AT=()
    NEXT_ITEM=5
    ui_clear
    if [ "$PLAIN" = 1 ]; then
        printf '\n%s\nStep %s of %s — %s\n%s\n\n' "$RULE" "$1" "$2" "$3" "$RULE" >&3
    else
        paint_header
        ui_region "$LOG_TOP" "$ROWS"
        BUF=()
        at "$ROWS" 1
    fi
}

paint_line() {  # $1 = row, $2 = full line text (clipped to the screen width)
    local t
    if [ "$1" -ge "$SEP" ]; then emit "$2"; return; fi
    t="$(clip_line "$2")"
    at "$1" 1; clr_line; printf '%s' "$t" >&3
    STEP_AT[$1]="$t"
}

step_item() {  # $1 = text; green checkmark (or red cross with a 2nd arg 'bad')
    local mark="${GREEN}✓${RESET}" row=$NEXT_ITEM
    [ "${2:-ok}" = bad ] && mark="${RED}✗${RESET}"
    if [ "$PLAIN" = 1 ]; then
        printf '  %s %s\n' "$mark" "$1" >&3
    else
        paint_line "$row" "  $mark $1"
    fi
    NEXT_ITEM=$((NEXT_ITEM + 1))
}

step_note() {  # $1 = text (no icon)
    local row=$NEXT_ITEM
    if [ "$PLAIN" = 1 ]; then
        printf '  %s\n' "$1" >&3
    else
        paint_line "$row" "  $1"
    fi
    NEXT_ITEM=$((NEXT_ITEM + 1))
}

step_question() {  # paint the question in the top area (and remember the row)
    local row=$NEXT_ITEM
    if [ "$PLAIN" = 1 ]; then
        printf '%s\n' "$1" >&3
    else
        paint_line "$row" "$1"
    fi
    NEXT_ITEM=$((NEXT_ITEM + 1))
}

step_hint() {  # $1 = optional message; waits only on an interactive terminal
    local msg="${1:-Press Enter to continue...}"
    [ -t 0 ] || return 0
    if [ "$PLAIN" = 1 ]; then
        printf '\n%s ' "$msg" >&3
        read -r _ || true
        printf '\n' >&3
        return
    fi
    local row=$((NEXT_ITEM + 1)) cm
    [ "$row" -gt $((SEP - 1)) ] && row=$((SEP - 1))
    cm="$(clip_line "$msg")"
    at "$row" 1; clr_line; printf '%s%s%s' "$DIM" "$cm" "$RESET" >&3
    at "$row" $(( ${#cm} + 1 ))
    read -r _ || true
    at "$row" 1; clr_line
}

repaint() {  # re-render the current step screen (after a full-screen detour)
    [ "$PLAIN" = 1 ] && return
    ui_clear
    paint_header
    ui_region "$LOG_TOP" "$ROWS"
    local r
    for ((r = 5; r < SEP; r++)); do
        if [ -n "${STEP_AT[$r]:-}" ]; then
            at "$r" 1; clr_line; printf '%s' "${STEP_AT[$r]}" >&3
        fi
    done
    redraw_log
    at "$ROWS" 1
}

# A yes/no question: the question sits at the top, the answer prompt at the
# bottom.  0 = yes.  Default is y or n.
ui_confirm() {
    local text="$1" d="${2:-n}" prompt ans qrow=$NEXT_ITEM
    if [ "$d" = y ]; then prompt='[Y/n]'; else prompt='[y/N]'; fi
    step_question "${YELLOW}? $text${RESET}"
    if [ "$PLAIN" = 1 ]; then
        printf '  %s: ' "$prompt" >&3
        read -r ans || ans=''
        printf '\n' >&3
    else
        at "$ROWS" 1; clr_line
        printf '%s%s: %s' "$DIM" "$prompt" "$RESET" >&3
        read -r ans || ans=''
        printf '\n' >&3
    fi
    ans="${ans:-$d}"
    case "$ans" in
        [Yy]*) ans=yes ;;
        *)     ans=no ;;
    esac
    if [ "$PLAIN" = 1 ]; then
        printf '  -> %s\n' "$ans" >&3
    else
        paint_answered "$qrow" "$text" "$ans"
    fi
    [ "$ans" = yes ]
}

# A free-text question; the answer goes to stdout (call it in $(...)).
ui_input() {
    local text="$1" def="${2:-}" prompt ans='' qrow=$NEXT_ITEM
    step_question "${YELLOW}? $text${RESET}"
    if [ -n "$def" ]; then prompt="[$def]: "; else prompt="answer: "; fi
    if [ "$PLAIN" = 1 ]; then
        printf '  %s' "$prompt" >&3
        read -r ans || ans=''
        printf '\n' >&3
    else
        at "$ROWS" 1; clr_line
        printf '%s%s%s' "$DIM" "$prompt" "$RESET" >&3
        read -r ans || ans=''
        printf '\n' >&3
    fi
    ans="${ans:-$def}"
    if [ "$PLAIN" = 1 ]; then
        printf '  -> %s\n' "$ans" >&3
    else
        paint_answered "$qrow" "$text" "$ans"
    fi
    printf '%s' "$ans"
}

finish_screen() {  # $@ = message lines
    ui_clear
    if [ "$PLAIN" = 1 ]; then
        printf '\n%s\n' "$RULE" >&3
        local ln
        for ln in "$@"; do printf '  %s\n' "$ln" >&3; done
        printf '%s\n\n' "$RULE" >&3
        if [ -t 0 ] && [ "${NO_FINISH_WAIT:-0}" != 1 ]; then
            printf 'Press Enter to continue... ' >&3
            read -r _ || true
            printf '\n' >&3
        fi
        return 0
    fi
    printf '\n%s\n\n' "$RULE" >&3
    local ln
    for ln in "$@"; do
        printf '%s\n' "$(clip_line "  $ln")" >&3
    done
    printf '\n%s\n' "$RULE" >&3
    if [ -t 0 ] && [ "${NO_FINISH_WAIT:-0}" != 1 ]; then
        printf '\nPress Enter to continue... ' >&3
        read -r _ || true
    fi
    printf '\n' >&3
}

paint_answered() {  # row, question, answer: replace a top-zone question
    local row=$1 q=$2 a=$3
    [ "$PLAIN" = 1 ] && return 0
    [ "$row" -ge "$SEP" ] && return 0
    paint_line "$row" "  ${GREEN}✓${RESET} $q -> $a"
}

# --- action layer ------------------------------------------------------------
have() { command -v "$1" >/dev/null 2>&1; }

say_cmd() {  # show the (possibly redacted) command line
    emit "${DIM}\$ $1${RESET}"
}

stream() {  # run via bash -c; output line-by-line into the log zone; rc kept
    local rc=0 line
    if [ "$PLAIN" = 1 ]; then
        bash -c "$1" </dev/null >&3 2>&1
        return $?
    fi
    STREAM_TMP="$(mktemp 2>/dev/null)" || STREAM_TMP="/tmp/pidp10-install.$$.rc"
    while IFS= read -r line; do
        emit "${line%$'\r'}"
    done < <( { if have stdbuf; then stdbuf -oL -eL bash -c "$1" </dev/null 2>&1
                else bash -c "$1" </dev/null 2>&1; fi
              printf '%s' "$?" >"$STREAM_TMP"; } )
    rc="$(cat "$STREAM_TMP" 2>/dev/null)"
    rm -f "$STREAM_TMP"; STREAM_TMP=""
    case "$rc" in ''|*[!0-9]*) rc=1 ;; esac
    return "$rc"
}

act() {  # $1 = command; $2.. = dry-run simulated output lines. REAL: run it.
    local cmd="$1" l; shift
    say_cmd "$cmd"
    if [ "$DRY" = 1 ]; then
        for l in "$@"; do emit "$l"; done
        return 0
    fi
    stream "$cmd"
}

admin_access_screen() {
    if [ "$PLAIN" = 1 ]; then
        printf '\n== Administrator access ==\n' >&3
        printf '  The next steps need admin rights (package installs, file modes).\n' >&3
        printf '  sudo will ask for your password ONCE.\n\n' >&3
        if [ -t 0 ]; then
            printf '  Press Enter, then type your password when sudo asks: ' >&3
            read -r _ || true
            printf '\n' >&3
        fi
        return 0
    fi
    ui_clear
    printf '\n%s%s%s\n' "$DIM" "$RULE" "$RESET" >&3
    printf '%sAdministrator access%s\n' "$BOLD" "$RESET" >&3
    printf '%s%s%s\n\n' "$DIM" "$RULE" "$RESET" >&3
    printf '  The next steps need admin rights (package installs, file modes).\n' >&3
    printf '  sudo will ask for your password ONCE.\n\n' >&3
    if [ -t 0 ]; then
        printf '  Press Enter, then type your password when sudo asks.\n\n' >&3
        read -r _ || true
    fi
    printf '\n' >&3
}

ensure_sudo() {  # one password prompt up-front; afterwards sudo -n everywhere
    [ "$SUDO_OK" = 1 ] && return 0
    if [ "$DRY" = 1 ]; then
        emit "${DIM}(dry run — sudo would ask for your password once, at this point)${RESET}"
        SUDO_OK=1
        return 0
    fi
    if sudo -n true 2>/dev/null; then
        SUDO_OK=1
        emit "${DIM}admin rights already available (sudo wants no password)${RESET}"
        return 0
    fi
    admin_access_screen
    if sudo -v; then
        SUDO_OK=1
        repaint
        emit "${GREEN}admin rights ok — password cached for this session${RESET}"
    else
        fail_exit "sudo failed — the next steps need administrator rights"
    fi
}

act_sudo() {  # like act, for commands that already carry 'sudo -n'
    ensure_sudo
    act "$@"
    local rc=$?
    if [ "$DRY" = 0 ] && [ "$rc" = 0 ]; then sudo -n -v 2>/dev/null || true; fi
    return "$rc"
}

fail_exit() {  # $1 = message. Ends the script with the error visible.
    if [ "$NEXT_ITEM" -ge 5 ] && [ "$NEXT_ITEM" -lt $((SEP - 1)) ]; then
        step_item "$1" bad
    fi
    cleanup
    printf '\n%s✗ ERROR: %s%s\n\n' "$RED" "$1" "$RESET" >&3
    printf '%sThe installer stopped here. Fix the above, then re-run — it is safe to re-run.%s\n\n' "$DIM" "$RESET" >&3
    exit 1
}

# --- machine facts -----------------------------------------------------------
pi_model() {
    local m=""
    if [ -r /proc/device-tree/model ]; then
        m="$(tr -d '\0' < /proc/device-tree/model 2>/dev/null)"
    fi
    printf '%s' "${m:-not a Raspberry Pi (or no device-tree model)}"
}

PKG_PROVIDES_CACHE=""
pkg_installed() {  # true when the package (or a t64/maintainer name it provides) is installed
    local p="$1" prov
    dpkg -s "$p" >/dev/null 2>&1 && return 0
    dpkg -s "${p}t64" >/dev/null 2>&1 && return 0
    if [ -z "$PKG_PROVIDES_CACHE" ]; then
        PKG_PROVIDES_CACHE="$(dpkg-query -W -f='${Provides}\n' 2>/dev/null | tr ',' '\n' | awk '{print $1}')" || true
    fi
    printf '%s\n' "$PKG_PROVIDES_CACHE" | grep -qx "$p"
}

pkg_missing() {  # $@ = package names; prints the missing ones
    local p out=""
    for p in "$@"; do
        pkg_installed "$p" || out="$out $p"
    done
    printf '%s' "${out# }"
}

# Packages the PiDP-10 needs to run: front panel windows, console tools, the
# pdpcontrol helpers and Tilix (used by 'pdp view').
PKGS_RUN="libsdl2-image-dev libsdl2-net-dev libsdl2-ttf-dev libvdeplug2 libpcap-dev telnet telnetd expect screen tilix dconf-editor dconf-cli unzip wget"
# Extra packages only for building the ITS source yourself.
PKGS_BUILD="build-essential git autoconf libsdl2-dev libgtk-3-dev libvdeplug2 libegl1-mesa-dev libgles2-mesa-dev libpcap-dev libvdeplug-dev libreadline-dev libedit-dev libx11-dev libxt-dev libsdl2-mixer-dev libsdl2-ttf-dev"

# --- privileges --------------------------------------------------------------
priv_missing_list() {  # prints the binaries that lack setuid or cap_sys_nice
    local f b real mode caps miss=""
    for f in "${PRIV_BINS[@]}"; do
        b="$BIN_DIR/$f"
        [ -e "$b" ] || continue
        real="$(readlink -f "$b" 2>/dev/null || echo "$b")"
        mode="$(stat -c %a "$real" 2>/dev/null || echo 755)"
        case "$mode" in *[!0-7]*) mode=755 ;; esac
        [ $((8#$mode & 8#4000)) -ne 0 ] || { miss="$miss $f"; continue; }
        if command -v getcap >/dev/null 2>&1; then
            caps="$(getcap "$real" 2>/dev/null || true)"
            printf '%s' "$caps" | grep -q cap_sys_nice || miss="$miss $f"
        fi
    done
    printf '%s' "${miss# }"
}

ensure_owner() {  # take ownership of $PIDP_DIR when a sudo git clone left it root-owned
    local owner; owner="$(id -un):$(id -g -n)"
    [ -d "$PIDP_DIR" ] || return 0
    if [ "$(stat -c %U:%G "$PIDP_DIR" 2>/dev/null)" = "$owner" ] && [ -w "$PIDP_DIR" ]; then
        return 0
    fi
    ensure_sudo
    act_sudo "sudo -n chown -R $owner '$PIDP_DIR'" || fail_exit "chown of $PIDP_DIR failed"
    if [ "$DRY" = 0 ]; then
        touch "$PIDP_DIR/.pidp10-write-test" 2>/dev/null && rm -f "$PIDP_DIR/.pidp10-write-test" \
            || fail_exit "$PIDP_DIR is not writable by $(id -un)"
    fi
    step_item "$PIDP_DIR now belongs to $owner"
}

apply_privileges() {  # $1 = 1 to show the explanation / ask
    local f b real miss
    local owner; owner="$(id -un):$(id -g -n)"
    local need_owner=0 any=0

    if [ ! -d "$PIDP_DIR" ]; then
        fail_exit "$PIDP_DIR does not exist — clone the repository into /opt/pidp10 first"
    fi
    if [ "$(stat -c %U:%G "$PIDP_DIR" 2>/dev/null)" != "$owner" ] || [ ! -w "$PIDP_DIR" ]; then
        need_owner=1
    fi
    for f in "${PRIV_BINS[@]}"; do [ -e "$BIN_DIR/$f" ] && any=1; done
    miss="$(priv_missing_list)"

    if [ "$need_owner" = 0 ] && [ -z "$miss" ] && [ "$any" = 1 ]; then
        step_item "$PIDP_DIR belongs to $owner"
        step_item "Simulator privileges are already set (setuid + cap_sys_nice)"
        return 0
    fi
    if [ "${1:-0}" = 1 ]; then
        local question="Set up simulator privileges now?"
        [ "$need_owner" = 1 ] && question="Set up simulator privileges (and take ownership of $PIDP_DIR) now?"
        step_note "${DIM}The front panel needs these privileges; an update wipes them.${RESET}"
        if ! ui_confirm "$question" y; then
            step_note "${YELLOW}Skipped — the front panel may stay dark until this is fixed.${RESET}"
            return 0
        fi
    fi
    ensure_sudo
    if [ "$need_owner" = 1 ] || [ ! -w "$PIDP_DIR" ]; then
        ensure_owner
    else
        step_item "$PIDP_DIR belongs to $owner"
    fi
    if [ "$any" = 0 ]; then
        step_note "${YELLOW}No simulator binaries in $BIN_DIR — nothing to mark.${RESET}"
        return 0
    fi
    if [ -z "$miss" ]; then
        step_item "Simulator privileges are already set"
        return 0
    fi
    local seen_real=""
    for f in $miss; do
        b="$BIN_DIR/$f"
        real="$(readlink -f "$b" 2>/dev/null || echo "$b")"
        case " $seen_real " in *" $real "*) continue ;; esac
        seen_real="$seen_real $real"
        act_sudo "sudo -n chmod +s '$real'" || fail_exit "chmod +s failed on $f"
        act_sudo "sudo -n setcap cap_sys_nice+ep '$real'" || fail_exit "setcap failed on $f"
    done
    if [ "$DRY" = 0 ]; then
        miss="$(priv_missing_list)"
        if [ -n "$miss" ]; then
            step_item "Could not set privileges on: $miss" bad
            fail_exit "the simulator privileges are still missing"
        fi
    fi
    step_item "Simulator privileges set (setuid + cap_sys_nice)"
}

# --- command links -----------------------------------------------------------
link_target() { # $1 = name in /usr/local/bin
    case "$1" in
        pdp)              printf '%s' "$PIDP_DIR/bin/pdp.sh" ;;
        pdpcontrol)       printf '%s' "$PIDP_DIR/bin/pdpcontrol.sh" ;;
        pidp10-2-zoo.sh)  printf '%s' "$PIDP_DIR/bin/pidp10-2-zoo.sh" ;;
    esac
}

install_links() {
    local name link want linked=0
    for name in pdp pdpcontrol pidp10-2-zoo.sh; do
        want="$(link_target "$name")"
        [ -e "$want" ] && linked=1
    done
    if [ "$linked" = 0 ]; then
        step_note "${YELLOW}No command scripts found in $PIDP_DIR/bin${RESET}"
        return 0
    fi
    ensure_sudo
    for name in pdp pdpcontrol pidp10-2-zoo.sh; do
        link="/usr/local/bin/$name"
        want="$(link_target "$name")"
        [ -e "$want" ] || { step_note "${YELLOW}Not in this checkout: $want${RESET}"; continue; }
        act_sudo "sudo -n ln -sfn '$want' '$link'" || fail_exit "could not link $link"
    done
    step_item "Commands in /usr/local/bin: pdp, pdpcontrol, pidp10-2-zoo.sh"
}

# --- packages ----------------------------------------------------------------
install_pkgs() { # $1 = human label, $2 = package list
    local label="$1" pkgs="$2" miss
    miss="$(pkg_missing $pkgs)"
    if [ -z "$miss" ]; then
        step_item "$label already installed"
        if ! ui_confirm "Re-run the dependency installation anyway?" n; then
            return 0
        fi
        miss="$pkgs"
    else
        emit "${DIM}missing: $miss${RESET}"
        if ! ui_confirm "Install required dependencies for running the PiDP-10?" y; then
            step_note "${YELLOW}Skipped — the PiDP-10 needs these to run.${RESET}"
            return 0
        fi
    fi
    ensure_sudo
    act_sudo "sudo -n apt-get update -q" || fail_exit "apt-get update failed"
    act_sudo "sudo -n env DEBIAN_FRONTEND=noninteractive apt-get install -y $miss" \
        || fail_exit "could not install: $miss"
    step_item "$label installed"
}

# --- disk images -------------------------------------------------------------
# Each OS is one archive that unpacks to a known set of disk files.  "Installed"
# means those files are there (not merely the archive), so an interrupted or
# failed unpack is retried.  A fresh download is offered when all are present.
img_archive() { # $1 = its|tops10-603|tops20|waits
    case "$1" in
        its)        printf '%s' "$PIDP_DIR/systems/its/its-system.zip" ;;
        tops10-603) printf '%s' "$PIDP_DIR/systems/tops10-603/tops603ka.zip" ;;
        tops20)     printf '%s' "$PIDP_DIR/systems/tops20/tops20-panda.zip" ;;
        waits)      printf '%s' "$PIDP_DIR/waits.tar.gz" ;;
    esac
}
img_url() {
    case "$1" in
        its)        printf '%s' "https://obsolescence.dev/pidp10-sw/its-system.zip" ;;
        tops10-603) printf '%s' "https://obsolescence.dev/pidp10-sw/tops603ka.zip" ;;
        tops20)     printf '%s' "https://obsolescence.dev/pidp10-sw/tops20-panda.zip" ;;
        waits)      printf '%s' "https://obsolescence.dev/pidp10-sw/waits.tar.gz" ;;
    esac
}
img_label() {
    case "$1" in
        its)        printf '%s' "ITS" ;;
        tops10-603) printf '%s' "TOPS-10" ;;
        tops20)     printf '%s' "TOPS-20" ;;
        waits)      printf '%s' "WAITS" ;;
    esac
}
img_files() { # the disk files that prove this image is unpacked (relative to $PIDP_DIR)
    case "$1" in
        its)        printf '%s\n' systems/its/rp03.0 systems/its/rp03.1 systems/its/rp03.2 systems/its/rp03.3 systems/its/dskdmp.rim ;;
        tops10-603) printf '%s\n' systems/tops10-603/ka_dskb0.rp3 systems/tops10-603/ka_dskb1.rp3 systems/tops10-603/ka_dskb2.rp3 systems/tops10-603/ka_dskb3.rp3 ;;
        tops20)     printf '%s\n' systems/tops20/RH20.RP07.1 systems/tops20/boot.sav ;;
        waits)      printf '%s\n' systems/waits/SYS000.ckd systems/waits/SYS001.ckd systems/waits/SYS002.ckd systems/waits/SYSTEM.DMP.K17 ;;
    esac
}
img_installed() { # 0 when all the disk files of image $1 are present
    local k=$1 f
    while IFS= read -r f; do
        [ -s "$PIDP_DIR/$f" ] || return 1
    done < <(img_files "$k")
    return 0
}
get_image() { # $1 = key, $2 = 1 to download a fresh copy even when the archive is present
    local k="$1" force="${2:-0}" arc url dir label
    arc="$(img_archive "$k")"; url="$(img_url "$k")"; label="$(img_label "$k")"
    dir="$(dirname "$arc")"
    if [ "$DRY" = 1 ]; then
        act "wget --progress=dot:mega -O '$arc' '$url'" "(dry run: downloading $label)"
        case "$k" in
            waits) act "tar -xzf '$arc' -C '$PIDP_DIR/'" "(dry run: extracting WAITS)" ;;
            *)     act "unzip -o -d '$dir' '$arc'" "(dry run: unpacking $label)" ;;
        esac
        step_item "$label disk images"
        return 0
    fi
    mkdir -p "$dir" 2>/dev/null || fail_exit "cannot create the directory $dir"
    if [ "$force" != 1 ] && [ -s "$arc" ]; then
        emit "using the archive already here: $arc"
    else
        rm -f "$arc.part"
        step_note "Downloading $label disk images (this can take a few minutes)..."
        say_cmd "wget --progress=dot:mega --tries=3 --timeout=30 -O '$arc.part' '$url'"
        if ! stream "wget --progress=dot:mega --tries=3 --timeout=30 -O '$arc.part' '$url'"; then
            rm -f "$arc.part"
            fail_exit "download of $label failed — check the network and run the installer again"
        fi
        mv -f "$arc.part" "$arc" || fail_exit "could not store $arc"
    fi
    emit "unpacking $label..."
    if [ "$k" = waits ]; then
        if ! stream "tar -xzf '$arc' -C '$PIDP_DIR/'"; then
            rm -f "$arc"
            fail_exit "could not unpack the WAITS disk images (removed the archive; run the installer again)"
        fi
    else
        if ! stream "unzip -o -d '$dir' '$arc'"; then
            rm -f "$arc"
            fail_exit "could not unpack the $label disk images (removed the archive; run the installer again)"
        fi
    fi
    if ! img_installed "$k"; then
        rm -f "$arc"
        fail_exit "$label unpacked but its disk files are missing (removed the archive; run the installer again)"
    fi
    step_item "$label disk images"
}

install_images() {
    local k label
    step_note "${DIM}Disk images are the operating systems you can boot; big downloads.${RESET}"
    for k in its tops10-603 tops20 waits; do
        label="$(img_label "$k")"
        if img_installed "$k"; then
            step_item "$label disk images already present"
            if ui_confirm "Download a fresh copy of the $label disk images?" n; then
                get_image "$k" 1
            fi
        elif ui_confirm "Download the $label disk images?" y; then
            get_image "$k"
        else
            step_note "${YELLOW}$label disk images skipped.${RESET}"
        fi
    done
}

# --- optional ITS source -----------------------------------------------------
install_its_source() {
    local dir="$PIDP_DIR/src/its"
    if [ -d "$dir/.git" ]; then
        step_item "ITS source code already present (src/its)"
    else
        step_note "${DIM}Only needed if you want to build ITS yourself — most people don't.${RESET}"
        if ! ui_confirm "Download Lars Brinkhoff's ITS source code?" n; then
            step_item "ITS source code skipped"
        else
            act "cd '$PIDP_DIR/src' && rm -rf its && git clone https://github.com/PDP-10/its.git" \
                "Cloning into 'its'..." \
                || fail_exit "git clone of the ITS source failed"
            act "cd '$PIDP_DIR/src/its' && git submodule sync && git submodule update --init --recursive" \
                "Submodule update..." || fail_exit "the ITS submodules could not be fetched"
            step_item "ITS source code in src/its"
        fi
    fi
    install_build_deps
}
install_build_deps() {
    local miss
    miss="$(pkg_missing $PKGS_BUILD)"
    if [ -z "$miss" ]; then
        step_item "Build tools already installed"
        return 0
    fi
    if ! ui_confirm "Install the extra build tools for compiling source code?" n; then
        step_item "Build tools skipped"
        return 0
    fi
    ensure_sudo
    act_sudo "sudo -n apt-get update -q" || fail_exit "apt-get update failed"
    act_sudo "sudo -n env DEBIAN_FRONTEND=noninteractive apt-get install -y $miss" \
        || fail_exit "could not install the build tools"
    step_item "Build tools installed"
}

# --- autostart ---------------------------------------------------------------
autostart_have() { # $1 = file; does it already start autostart.sh?
    [ -f "$1" ] && grep -qx "$PIDP_DIR/bin/autostart.sh" "$1"
}
remove_old_autostart() { # the old ways: pdpcontrol start in a profile or Wayland autostart
    local f
    if [ -f "$HOME/.profile" ] && grep -qx "pdpcontrol start" "$HOME/.profile"; then
        emit "removing old autostart from .profile"
        [ "$DRY" = 1 ] || sed -i '/pdpcontrol start/d' "$HOME/.profile"
    fi
    if [ -f "$HOME/.bash_profile" ] && grep -qx "pdpcontrol start" "$HOME/.bash_profile"; then
        emit "removing old autostart from .bash_profile"
        [ "$DRY" = 1 ] || sed -i '/pdpcontrol start/d' "$HOME/.bash_profile"
    fi
    for f in "$HOME/.config/wayfire.ini" "$HOME/.config/labwc/autostart"; do
        if [ -f "$f" ] && grep -q "pdpcontrol start" "$f"; then
            emit "removing old style autostart from $f"
            [ "$DRY" = 1 ] || sed -i '/pdpcontrol start/d' "$f"
        fi
    done
}
install_autostart() {
    local f main=''
    for f in "$HOME/.profile" "$HOME/.bash_profile"; do
        if autostart_have "$f"; then
            remove_old_autostart
            step_item "Autostart already set up in $f"
            return 0
        fi
    done
    if ! ui_confirm "Start the PiDP-10 automatically when you log in?" y; then
        step_item "Autostart skipped"
        return 0
    fi
    remove_old_autostart

    if [ -f "$HOME/.profile" ]; then main="$HOME/.profile"
    elif [ -f "$HOME/.bash_profile" ]; then main="$HOME/.bash_profile"; fi
    if [ -z "$main" ]; then
        step_note "${YELLOW}No ~/.profile or ~/.bash_profile found — start the PiDP-10 by hand.${RESET}"
        return 0
    fi
    if [ "$DRY" = 1 ]; then
        act "append '$PIDP_DIR/bin/autostart.sh' to $main" "(dry run: profile unchanged)"
        step_item "Autostart in $main"
        return 0
    fi
    [ -f "$main.backup" ] || cp -p "$main" "$main.backup"
    sed -e "\$a$PIDP_DIR/bin/autostart.sh" -i "$main"
    step_item "Autostart in $main (backup: $main.backup)"
}

# --- finishing touches -------------------------------------------------------
install_font() {
    local dest="$HOME/.fonts/TELETYPE1945-1985.ttf"
    if [ -s "$dest" ]; then
        step_item "Teletype font already installed"
        return 0
    fi
    if ! ui_confirm "Install the Teletype font?" y; then
        step_item "Teletype font skipped"
        return 0
    fi
    if [ "$DRY" = 1 ]; then
        act "mkdir -p ~/.fonts && cp '$PIDP_DIR/install/TELETYPE1945-1985.ttf' ~/.fonts/ && fc-cache -f" \
            "(dry run: font not installed)"
        step_item "Teletype font installed"
        return 0
    fi
    mkdir -p "$HOME/.fonts"
    cp "$PIDP_DIR/install/TELETYPE1945-1985.ttf" "$dest" || fail_exit "could not copy the Teletype font"
    fc-cache -f >/dev/null 2>&1 || true
    step_item "Teletype font installed"
}

install_desktop() {
    if ! have pcmanfm || [ ! -d "$HOME/Desktop" ]; then
        step_note "${DIM}No Pi desktop found — desktop flavour skipped.${RESET}"
        return 0
    fi
    if ! ui_confirm "Add the DEC flavour to the Pi's desktop (wallpaper, menu entries)?" y; then
        step_item "DEC desktop flavour skipped"
        return 0
    fi
    if [ "$DRY" = 1 ]; then
        act "pcmanfm --set-wallpaper '$PIDP_DIR/install/turist.png' --wallpaper-mode=fit" "(dry run)"
        act "cp '$PIDP_DIR/install/desktop-files/'* ~/.local/share/applications/" "(dry run)"
        act "cp '$PIDP_DIR/install/desktop-files/'*.desktop ~/Desktop/" "(dry run)"
        step_item "DEC desktop flavour installed"
        return 0
    fi
    pcmanfm --set-wallpaper "$PIDP_DIR/install/turist.png" --wallpaper-mode=fit >/dev/null 2>&1 || true
    mkdir -p "$HOME/.local/share/applications"
    cp "$PIDP_DIR/install/desktop-files/"* "$HOME/.local/share/applications/" 2>/dev/null || true
    cp "$PIDP_DIR/install/desktop-files/"*.desktop "$HOME/Desktop/" 2>/dev/null || true
    if [ -f "$HOME/.config/libfm/libfm.conf" ]; then
        sed -i 's/^quick_exec=.*/quick_exec=1/' "$HOME/.config/libfm/libfm.conf" || true
    else
        emit "${DIM}Desktop icons on the Pi ask before running; you can turn that off in"
        emit "the file manager's preferences (Edit > Preferences > General).${RESET}"
    fi
    step_item "DEC desktop flavour installed"
}

# --- mode: install -----------------------------------------------------------
walk_install() {
    local total=9 arch os gm free miss dconf_note

    # 1 -------------------------------------------------------------- system
    step_begin 1 $total "Checking your PiDP-10"
    arch="$(uname -m)"
    act "uname -m" "$arch"
    step_item "System type: $arch"
    os="$(. /etc/os-release 2>/dev/null; printf '%s' "${PRETTY_NAME:-unknown}")"
    act "grep PRETTY_NAME /etc/os-release" "PRETTY_NAME=\"$os\""
    step_item "Operating system: $os"
    gm="$(pi_model)"
    act "cat /proc/device-tree/model" "$gm"
    case "$gm" in
        "Raspberry Pi"*) step_item "Hardware: $gm" ;;
        *) step_note "${YELLOW}Not a Pi — the simulator builds, but the front panel needs a Pi.${RESET}" ;;
    esac
    if [ -d "$PIDP_DIR" ]; then
        step_item "PiDP-10 directory: $PIDP_DIR"
        ensure_owner
        if git -c safe.directory="$PIDP_DIR" -C "$PIDP_DIR" rev-parse --show-toplevel >/dev/null 2>&1; then
            step_item "Git checkout recognised"
        else
            step_note "${YELLOW}Not a git checkout — updates will have to be copied in by hand.${RESET}"
        fi
    else
        step_item "No PiDP-10 directory at $PIDP_DIR" bad
        fail_exit "$PIDP_DIR does not exist — clone the repository into /opt/pidp10 first (see README)"
    fi
    if have curl; then
        if [ "$DRY" = 1 ]; then
            act "curl -sI --max-time 5 https://github.com | head -1" "HTTP/2 200"
            step_item "Internet connection available"
        elif curl -sI --max-time 5 https://github.com >/dev/null 2>&1; then
            say_cmd "curl -sI --max-time 5 https://github.com | head -1"
            emit "HTTP/2 200"
            step_item "Internet connection available"
        else
            step_item "No internet connection" bad
            fail_exit "no internet — connect the Pi to the network, then re-run"
        fi
    else
        step_note "${DIM}curl not found — internet check skipped${RESET}"
    fi
    free="$(df -Pk "$PIDP_DIR" | awk 'NR==2 {print int($4/1024)}')"
    step_item "Free space on $PIDP_DIR: ${free:-?} MB"
    if [ "${free:-0}" -lt 3072 ]; then
        step_note "${YELLOW}Under 3 GB free — the disk images need more room; downloads may fail.${RESET}"
    fi
    step_hint

    # 2 ---------------------------------------------------------- privileges
    step_begin 2 $total "Setting up access to the front panel"
    apply_privileges 1
    step_hint

    # 3 -------------------------------------------------------------- links
    step_begin 3 $total "Installing the commands"
    step_note "${DIM}These let you type pdpcontrol and pdp from anywhere.${RESET}"
    install_links
    step_hint

    # 4 -------------------------------------------------------- runtime deps
    step_begin 4 $total "Installing dependencies that the PiDP-10 needs"
    install_pkgs "PiDP-10 software" "$PKGS_RUN"
    if have dconf && [ -f "$PIDP_DIR/install/pidp10tilix.conf" ]; then
        if [ "$DRY" = 1 ]; then
            act "dconf load /com/gexperts/Tilix/ < '$PIDP_DIR/install/pidp10tilix.conf'" "(dry run)"
        else
            stream "dconf load /com/gexperts/Tilix/ < '$PIDP_DIR/install/pidp10tilix.conf'" \
                || emit "${DIM}note: Tilix settings not loaded (no desktop session?)${RESET}"
        fi
    fi
    step_hint

    # 5 -------------------------------------------------------- Pi settings
    step_begin 5 $total "Turning on the Pi features"
    if have raspi-config; then
        if [ "$(raspi-config nonint get_i2c 2>/dev/null)" = 0 ] && \
           [ "$(raspi-config nonint get_vnc 2>/dev/null)" = 0 ] && \
           [ "$(raspi-config nonint get_ssh 2>/dev/null)" = 0 ]; then
            step_item "I2C, VNC and SSH already enabled"
        else
            step_note "${DIM}The front panel uses I2C; VNC and SSH let you use the Pi remotely.${RESET}"
            if ui_confirm "Turn on I2C, VNC and SSH now?" y; then
                ensure_sudo
                act_sudo "sudo -n raspi-config nonint do_i2c 0" || fail_exit "could not enable I2C"
                act_sudo "sudo -n raspi-config nonint do_vnc 0" || fail_exit "could not enable VNC"
                act_sudo "sudo -n raspi-config nonint do_ssh 0" || fail_exit "could not enable SSH"
                step_item "I2C, VNC and SSH enabled"
            else
                step_item "Pi settings skipped"
            fi
        fi
    else
        step_note "${DIM}Not a Raspberry Pi (no raspi-config) — skipped.${RESET}"
    fi
    step_hint

    # 6 -------------------------------------------------------------- manual
    step_begin 6 $total "Downloading the manual"
    if [ -s "$PIDP_DIR/manual.docx" ]; then
        step_item "Manual already present: $PIDP_DIR/manual.docx"
    elif ui_confirm "Download the PiDP-10 manual (MS Word document)?" y; then
        act "wget -O '$PIDP_DIR/manual.docx' https://obsolescence.dev/pidp10-sw/manual.docx" \
            "Saving to: '$PIDP_DIR/manual.docx'" "100% ... done." \
            || fail_exit "could not download the manual"
        step_item "Manual saved: $PIDP_DIR/manual.docx"
    else
        step_item "Manual skipped"
    fi
    step_hint

    # 7 -------------------------------------------------------- disk images
    step_begin 7 $total "Downloading the operating systems (disk images)"
    install_images
    step_hint

    # 8 ------------------------------------------------------ optional source
    step_begin 8 $total "Optional: ITS source code and build tools"
    install_its_source
    step_hint

    # 9 ---------------------------------------------------- finishing touches
    step_begin 9 $total "Finishing touches"
    install_autostart
    install_font
    install_desktop
    step_hint

    finish_screen \
        "${GREEN}PiDP-10 installation finished.${RESET}" \
        "" \
        "Ready for regular PiDP-10 operation:" \
        "       pdpcontrol start 1    (regular PiDP-10 ITS)" \
        "       (or any other boot option for which you loaded system disks)" \
        "" \
        "Or: continue to configure Arpanet setup:" \
        "       pidp10-2-zoo.sh mit-ai   to join the arpanet-zoo" \
        "       pdpcontrol start 3    (MIT-AI ITS)" \
        "       pdpcontrol start 5    (WAITS/SU-AI)" \
        "" \
        "Remember: Re-apply simulator privileges after any program update:" \
        "          with  \"install.sh --privileges\"" \
        "Please reboot for all changes to take effect."
}

# --- mode: privileges only ---------------------------------------------------
walk_privileges() {
    step_begin 1 1 "Re-applying simulator privileges"
    apply_privileges 0
    step_hint
    finish_screen \
        "${GREEN}Simulator privileges re-applied.${RESET}" \
        "" \
        "Run this again after every update — a new binary loses" \
        "the setuid bit and the cap_sys_nice attribute."
}

# --- mode: check -------------------------------------------------------------
CHECK_LINES=()
check_item() {  # $1 = text; green checkmark (or red cross with a 2nd arg 'bad')
    local mark="${GREEN}✓${RESET}"
    [ "${2:-ok}" = bad ] && mark="${RED}✗${RESET}"
    CHECK_LINES+=("$mark $1")
}
check_note() {
    CHECK_LINES+=("$1")
}

walk_check() {
    local miss ok=1 name link want
    CHECK_LINES=()
    step_begin 1 1 "Checking the installation (nothing is changed)"
    if [ ! -d "$PIDP_DIR" ]; then
        check_item "No PiDP-10 directory at $PIDP_DIR" bad
        finish_screen "${CHECK_LINES[@]}" "" "Not installed yet at $PIDP_DIR."
        return 0
    fi
    check_item "PiDP-10 directory: $PIDP_DIR"
    check_item "Owned by: $(stat -c '%U:%G' "$PIDP_DIR" 2>/dev/null || echo '?')"
    if git -c safe.directory="$PIDP_DIR" -C "$PIDP_DIR" rev-parse --show-toplevel >/dev/null 2>&1; then
        check_item "Git checkout: yes"
    else
        check_note "${YELLOW}Not a git checkout${RESET}"
    fi
    miss="$(pkg_missing $PKGS_RUN)"
    if [ -z "$miss" ]; then check_item "Runtime software: all present"
    else check_item "Runtime software missing: $miss" bad; ok=0; fi
    miss="$(priv_missing_list)"
    if [ -z "$miss" ]; then check_item "Simulator privileges: set"
    else check_item "Simulator privileges missing: $miss" bad; ok=0; fi
    for name in pdp pdpcontrol pidp10-2-zoo.sh; do
        link="/usr/local/bin/$name"; want="$(link_target "$name")"
        if [ -L "$link" ] && [ "$(readlink -f "$link" 2>/dev/null)" = "$(readlink -f "$want")" ]; then
            check_item "Command linked: $name"
        else
            check_item "Command not linked: $name" bad; ok=0
        fi
    done
    if have raspi-config; then
        if [ "$(raspi-config nonint get_i2c 2>/dev/null)" = 0 ] && \
           [ "$(raspi-config nonint get_vnc 2>/dev/null)" = 0 ] && \
           [ "$(raspi-config nonint get_ssh 2>/dev/null)" = 0 ]; then
            check_item "I2C, VNC and SSH: enabled"
        else
            check_note "${YELLOW}I2C, VNC and/or SSH: not enabled${RESET}"
        fi
    fi
    if autostart_have "$HOME/.profile" || autostart_have "$HOME/.bash_profile"; then
        check_item "Autostart: set up"
    else
        check_note "${YELLOW}Autostart: not set up${RESET}"
    fi
    if [ -s "$PIDP_DIR/manual.docx" ]; then
        check_item "Manual: present"
    else
        check_note "${YELLOW}Manual: not downloaded${RESET}"
    fi
    for name in its tops10-603 tops20 waits; do
        if img_installed "$name"; then check_item "Disk images $(img_label "$name"): present"
        else check_note "${YELLOW}Disk images $(img_label "$name"): not downloaded${RESET}"; ok=0; fi
    done
    [ -d "$PIDP_DIR/src/its/.git" ] && check_note "${DIM}ITS source: present (optional)${RESET}"
    if [ "$ok" = 1 ]; then
        finish_screen "${CHECK_LINES[@]}" "" "${GREEN}Ready.${RESET}"
    else
        finish_screen "${CHECK_LINES[@]}" "" "${YELLOW}Not ready yet — run:  ./install.sh --install${RESET}"
    fi
}

# --- intro -------------------------------------------------------------------
intro_screen() {
    if [ "$PLAIN" = 1 ]; then
        printf '\n\nPiDP-10 INSTALLER\n\n' >&3
        printf 'This prepares a Raspberry Pi to run the PiDP-10 (the PDP-10\n' >&3
        printf 'with its front panel).  It installs the software, sets the\n' >&3
        printf 'privileges, downloads the disk images and optionally the\n' >&3
        printf 'manual, the ITS source code, autostart and desktop extras.\n\n' >&3
        printf 'Please see github.com/obsolescence/pidp10 for details.\n\n' >&3
        if [ "$DRY" = 1 ]; then printf '*** DRY RUN — nothing will be installed or changed. ***\n\n' >&3; fi
        if [ -t 0 ]; then
            printf '[ Enter ] to continue\n' >&3
            read -r _ || exit 0
        fi
        printf '\n' >&3
        return
    fi
    ui_clear
    local w=62 hl pad ind=''
    hl="$(printf '%*s' "$w" '' )"; hl="${hl// /─}"
    if [ "$COLS" -ge 70 ]; then
        pad=$(( (COLS - w - 2) / 2 )); ind="$(printf '%*s' "$pad" '' )"
    fi
    boxrow() {
        local s="$1" pl pr
        if [ "${2:-l}" = c ]; then
            pl=$(( (w - ${#s}) / 2 )); pr=$(( w - pl - ${#s} ))
            printf '%*s%s%*s' "$pl" '' "$s" "$pr" ''
        else
            printf '%s%*s' "$s" "$(( w - ${#s} ))" ''
        fi
    }
    printf '\n\n%s┌%s┐\n' "$ind" "$hl" >&3
    printf '%s│%s│\n' "$ind" "$(boxrow '')" >&3
    printf '%s│%s│\n' "$ind" "$(boxrow 'PiDP-10 INSTALLER' c)" >&3
    printf '%s│%s│\n' "$ind" "$(boxrow '')" >&3
    printf '%s│%s│\n' "$ind" "$(boxrow '  Prepares a Raspberry Pi to run the PiDP-10:')" >&3
    printf '%s│%s│\n' "$ind" "$(boxrow '  front panel access, software, disk images,')" >&3
    printf '%s│%s│\n' "$ind" "$(boxrow '  manual, optional extras.')" >&3
    printf '%s│%s│\n' "$ind" "$(boxrow '')" >&3
    printf '%s│%s│\n' "$ind" "$(boxrow '  github.com/obsolescence/pidp10')" >&3
    printf '%s│%s│\n' "$ind" "$(boxrow '')" >&3
    printf '%s│%s│\n' "$ind" "$(boxrow '[ Enter ] to continue' c)" >&3
    printf '%s│%s│\n' "$ind" "$(boxrow '')" >&3
    printf '%s└%s┘\n' "$ind" "$hl" >&3
    if [ "$DRY" = 1 ]; then
        printf '\n%s  *** DRY RUN — nothing will be installed or changed. ***%s\n' "$YELLOW" "$RESET" >&3
    fi
    if [ -t 0 ]; then
        printf '\n  Press Enter to continue... ' >&3
        read -r _ || exit 0
    fi
    printf '\n' >&3
}

# --- main --------------------------------------------------------------------
main() {
    if [ "$(id -u)" = "0" ]; then
        printf 'script must NOT be run as root — run it as the normal user and let sudo ask.\n' >&2
        exit 2
    fi
    case "$MODE" in
        check)      walk_check; exit 0 ;;
        privileges) intro_screen; walk_privileges; exit 0 ;;
        install)    intro_screen; walk_install; exit 0 ;;
    esac
    intro_screen
    local choice
    while :; do
        ui_clear
        if [ "$PLAIN" = 1 ]; then
            printf '\nPiDP-10 INSTALLER\n' >&3
        else
            printf '\n%sPiDP-10 INSTALLER%s\n' "$BOLD" "$RESET" >&3
        fi
        if [ "$DRY" = 1 ]; then
            printf '%s(dry run — nothing will be installed or changed)%s\n' "$DIM" "$RESET" >&3
        fi
        printf '\nWhat would you like to do?\n\n' >&3
        printf '  1) Install / update: everything the PiDP-10 needs\n' >&3
        printf '  2) Re-apply simulator privileges (after an update)\n' >&3
        printf '  3) Check the installation, change nothing\n' >&3
        printf '  4) Exit\n\n' >&3
        printf 'Choice [1-4]: ' >&3
        read -r choice || exit 0
        printf '\n' >&3
        case "$choice" in
            1) walk_install ;;
            2) walk_privileges ;;
            3) walk_check ;;
            4) ui_clear; printf '\n  Exiting — nothing else was changed.\n\n' >&3; exit 0 ;;
            *) printf '%s  Please enter 1, 2, 3 or 4.%s\n' "$YELLOW" "$RESET" >&3; sleep 1 ;;
        esac
    done
}

main "$@"
