#!/bin/bash
#
# pidp10-2-zoo.sh - make this PiDP-10 a host of an arpanet-zoo (e.g. MIT-AI).
#
#   pidp10-2-zoo.sh                 menu: what host should this PiDP-10 be?
#   pidp10-2-zoo.sh mit-ai          that system's host
#   pidp10-2-zoo.sh --status        what is set up here and at the zoo
#   pidp10-2-zoo.sh --check         does the zoo link still match both sides
#   pidp10-2-zoo.sh --undo mit-ai   make that host the zoo's own again
#   pidp10-2-zoo.sh --dry-run ...   say what would be done, change nothing
#
# The zoo runs on another machine (reached over ssh); it is never started
# or stopped from here.  What it needs is: the host described as an external
# host at this Pi's IPv4 address (arpa external HOST ADDRESS), the IMP
# generated with that address (arpa gen, done by arpa external), and the IMP
# restarted so it sends to the Pi.  On the Pi: systems/<sys>/zoo-imp.do holds
# the simulator's at -u imp line (taken from the zoo's arpa list --json) and
# the disk images are copied from the zoo's run/nodes/<host>/media.
#
set -u

SELF=$(readlink -f "$0" 2>/dev/null || echo "$0")
P=$(cd "$(dirname "$SELF")/.." && pwd)
STATE="$P/systems/zoo-state.json"
LOG="$P/systems/zoo.log"
DRY=0
W=""

say() { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
die() { printf 'pidp10-2-zoo: %s\n' "$*" >&2; exit 1; }

require_tools() { # require_tools CMD...
    local miss='' c
    for c in "$@"; do command -v "$c" >/dev/null 2>&1 || miss="$miss $c"; done
    [ -z "$miss" ] || die "needed command(s) not found:$miss - install them first"
}

usage() {
    sed -n '3,18p' "$SELF" | sed 's/^# \{0,1\}//'
    printf '\nSystems set up here (systems/*/zoo.conf): %s\n' "$(list_systems | tr '\n' ' ' | sed 's/ $//')"
    printf 'The zoo and this PiDP-10 must reach each other over UDP: the same local network,\n'
    printf 'or a VPN such as Tailscale.  Over the open internet that needs port forwarding\n'
    printf 'and is not something this script sets up.\n'
}

cleanup() {
    [ -n "${CTL:-}" ] && [ -n "${target:-}" ] && ssh -o "ControlPath=$CTL" -O exit "$target" >/dev/null 2>&1
    [ -n "$W" ] && rm -rf "$W"
}
trap cleanup EXIT

ask() { # ask PROMPT [DEFAULT] -> the answer on stdout
    local prompt=$1 def=${2-} ans=''
    if [ -n "$def" ]; then read -r -p "$prompt [$def]: " ans || ans=''
    else read -r -p "$prompt: " ans || ans=''; fi
    printf '%s' "${ans:-$def}"
}
ask_yn() { # ask_yn PROMPT [y|n] -> 0 for yes
    local ans
    ans=$(ask "$1 (y/n)" "${2:-y}")
    case "$ans" in [Yy]*) return 0;; *) return 1;; esac
}

jget() { # jget FILE dotted.key -> value (empty when null/missing)
    [ -f "$1" ] || return 0
    python3 - "$1" "$2" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
for k in sys.argv[2].split('.'):
    if k == '':
        continue
    if isinstance(d, list):
        try:
            d = d[int(k)]
        except Exception:
            sys.exit(0)
    elif isinstance(d, dict):
        if k not in d:
            sys.exit(0)
        d = d[k]
    else:
        sys.exit(0)
if d is None:
    print('')
elif isinstance(d, bool):
    print('true' if d else 'false')
elif isinstance(d, (dict, list)):
    print(json.dumps(d))
else:
    print(d)
PY
}

idx_of_host() { # idx_of_host FILE NAME -> index in FILE's "hosts" or nothing
    [ -f "$1" ] || return 0
    python3 - "$1" "$2" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
want = sys.argv[2].upper()
for i, h in enumerate(d.get('hosts') or []):
    names = [h.get('name', ''), h.get('id', '')]
    names += [str(x) for x in (h.get('aliases') or []) + (h.get('nicknames') or [])]
    if any(str(x).upper() == want for x in names):
        print(i)
        break
PY
}

is_ipv4() {
    case "$1" in ''|*[!0-9.]*) return 1;; esac
    local IFS=. n
    set -- $1
    [ $# -eq 4 ] || return 1
    for n in "$@"; do
        [ -n "$n" ] || return 1
        [ "$n" -ge 0 ] 2>/dev/null || return 1
        [ "$n" -le 255 ] || return 1
    done
    return 0
}

conf_get() { # conf_get SYS KEY
    sed -n "s/^$2=//p" "$P/systems/$1/zoo.conf" 2>/dev/null | head -1
}

list_systems() {
    local d
    for d in "$P"/systems/*/zoo.conf; do
        [ -f "$d" ] || continue
        basename "$(dirname "$d")"
    done
}

resolve_sys() { # resolve_sys NAME-OR-HOST -> system directory name
    local want=${1,,} s h
    for s in $(list_systems); do
        h=$(conf_get "$s" host)
        if [ "$want" = "${s,,}" ] || [ "$want" = "${h,,}" ]; then printf '%s' "$s"; return 0; fi
    done
    return 1
}

state_edit() { # state_edit OP ARGS... (see the python below)
    python3 - "$STATE" "$@" <<'PY'
import json, os, sys, datetime
p, op, args = sys.argv[1], sys.argv[2], sys.argv[3:]
d = {}
if os.path.exists(p):
    try:
        d = json.load(open(p))
    except Exception:
        d = {}
now = datetime.datetime.now().strftime('%Y-%m-%dT%H:%M:%S')

def save():
    os.makedirs(os.path.dirname(p), exist_ok=True)
    tmp = p + '.tmp'
    with open(tmp, 'w') as f:
        json.dump(d, f, indent=1)
        f.write('\n')
    os.replace(tmp, p)

if op == 'ssh':
    d.setdefault('ssh', {}).update({'target': args[0], 'path': args[1]})
    save()
elif op == 'image':                       # image SYS file sha256 release
    sysname, file, sha, rel = args[:4]
    d.setdefault('images', {})[sysname] = {'file': file, 'sha256': sha, 'release': rel, 'when': now}
    save()
elif op == 'system':                      # system SYS ext.json PROFILE MYADDR
    sysname, exts, profile, myaddr = args[:4]
    try:
        s = json.load(open(exts))
    except Exception:
        s = {}
    octals = str(s.get('octal') or '').lstrip('0') or str(s.get('octal') or '')
    e = {'host': s.get('host'), 'id': s.get('id'), 'octal': octals,
         'imp': s.get('imp'), 'hi': s.get('hi'),
         'host_port': s.get('host_port'), 'imp_port': s.get('imp_port'),
         'my_address': myaddr, 'link_address': s.get('link_address'),
         'imp_address': s.get('imp_address'), 'imp_address_from': s.get('imp_address_from'),
         'line': s.get('simh'), 'profile': profile, 'when': now,
         'old_telnet': s.get('old_telnet'), 'imp_options': s.get('imp_options'),
         'native_cage': s.get('native_cage')}
    d.setdefault('systems', {})[sysname] = e
    save()
elif op == 'delsystem':
    (d.get('systems') or {}).pop(args[0], None)
    if not d.get('systems'):
        d.pop('systems', None)
    save()
else:
    sys.exit('state_edit: unknown op ' + op)
PY
}

zssh() { ssh -n "${SSHOPTS[@]}" "$target" "$@"; }

zjson() { # zjson OUT SUBCOMMAND... -> arpa SUBCOMMAND on the zoo, JSON in OUT
    local out=$1; shift
    if ! zssh "cd $zpath && ./arpa $*" > "$out" 2> "$out.err"; then
        say "the zoo command failed: arpa $*"
        sed -n '1,8p' "$out.err" >&2
        die "cannot continue without the zoo"
    fi
}

zoo_stale_sources() { # names of zoo sources whose build is older than their recipe
    local code b64
    code='import sys, os
sys.path.insert(0, "lib")
import arpazoo as Z
try:
    net = Z.Net()
except Exception:
    sys.exit(0)
stale = []
for name, s in net.sources.items():
    try:
        cur = Z.recipe_id(s)
    except Exception:
        continue
    p = os.path.join("run/ext", name, ".arpa-recipe")
    if not os.path.exists(p):
        continue
    if open(p).read().strip() != cur:
        stale.append(name)
print(",".join(stale))'
    b64=$(printf '%s' "$code" | base64 -w0)
    zssh "cd $zpath && printf %s $b64 | base64 -d | python3 -" 2>/dev/null || true
}

ZOO_STALE=''
zoo_build_check() { # zoo_build_check [ask|warn] -> 1 when user declines to go on
    local mode=${1:-warn}
    ZOO_STALE=$(zoo_stale_sources)
    [ -n "$ZOO_STALE" ] || return 0
    say ""
    say "WARNING: the zoo's compiled simulators are older than its arpanet-zoo sources:"
    say "  $ZOO_STALE"
    say "On the zoo, build them:  cd $zpath && ./arpa build"
    say "and restart its IMPs and hosts to use them (see the arpanet-zoo README)."
    say "With the old simulators, hosts stay off the net after an IMP restart until"
    say "someone restarts them by hand (a PiDP-10 host included)."
    if [ "$mode" = ask ]; then
        if [ "$DRY" = 1 ]; then
            say "[dry-run] would ask whether to continue anyway"
        elif ! ask_yn "Continue anyway with the zoo's old simulators?" n; then
            say "update the zoo first (cd $zpath && ./arpa build), then run this again"
            return 1
        fi
    fi
    return 0
}

PRIV_MISSING=''
priv_missing() { # finds simulator binaries without setuid or cap_sys_nice
    local f b real mode caps miss=''
    for f in pidp10 pdp10-ka pdp10-ki pdp10-kl pdp10-ks; do
        b="$P/bin/$f"
        [ -e "$b" ] || continue
        real=$(readlink -f "$b" 2>/dev/null || echo "$b")
        mode=$(stat -c %a "$real" 2>/dev/null || echo 755)
        case "$mode" in *[!0-7]*) mode=755 ;; esac
        [ $((8#$mode & 8#4000)) -ne 0 ] || { miss="$miss $f"; continue; }
        if command -v getcap >/dev/null 2>&1; then
            caps=$(getcap "$real" 2>/dev/null || true)
            printf '%s' "$caps" | grep -q cap_sys_nice || miss="$miss $f"
        fi
    done
    PRIV_MISSING=${miss# }
    [ -z "$PRIV_MISSING" ]
}

priv_offer() { # warnings and, when asked, restores the setuid/cap bits (sudo)
    priv_missing && return 0
    say ""
    say "The simulator binaries have lost their setuid/cap_sys_nice privileges:"
    say "  $PRIV_MISSING"
    say "(a git update replaces the binary files, git does not carry those bits;"
    say "the front panel needs them)."
    if [ "$DRY" = 1 ]; then
        say "[dry-run] would offer to restore them (sudo chmod +s, setcap cap_sys_nice+ep)"
        return 0
    fi
    say "Restoring them needs sudo (setuid root and cap_sys_nice on the real files)."
    if ask_yn "Restore the simulator privileges now (sudo)?" y; then
        local f b real
        for f in $PRIV_MISSING; do
            b="$P/bin/$f"; real=$(readlink -f "$b")
            sudo chmod +s "$real" || die "sudo chmod +s $real failed"
            sudo setcap cap_sys_nice+ep "$real" || die "sudo setcap cap_sys_nice+ep $real failed"
        done
        if priv_missing; then
            say "privileges are set (setuid + cap_sys_nice)"
        else
            say "warning: simulator privileges still missing: $PRIV_MISSING"
            say "run install/install.sh later to restore them"
        fi
    else
        say "not restored: the front panel may stay dark until you run install/install.sh"
    fi
}

connect_zoo() { # connect_zoo [auto]
    local mode=${1:-ask} saved_t='' saved_p='' t pth
    if [ -f "$STATE" ]; then
        saved_t=$(jget "$STATE" ssh.target)
        saved_p=$(jget "$STATE" ssh.path)
    fi
    if [ "$mode" = auto ] && [ -n "$saved_t" ]; then
        t=$saved_t; pth=${saved_p:-~/arpanet-zoo}
    else
        say "The PiDP-10 talks to the arpanet-zoo server over ssh to see its network"
        say "description and to make this PiDP-10 one of the zoo's external hosts."
        say "(The zoo is not started or stopped from here.)"
        t=$(ask "SSH login on the zoo server (user@host)" "${saved_t:-}")
        pth=$(ask "arpanet-zoo directory on that server" "${saved_p:-~/arpanet-zoo}")
    fi
    [ -n "$t" ] || die "no ssh login given"
    [ -n "$pth" ] || die "no zoo directory given"
    target=$t; zpath=$pth
    CTL="${TMPDIR:-/tmp}/pidp10-zoo-ssh.$$"
    SSHOPTS=(-o ControlMaster=auto -o "ControlPath=$CTL" -o ControlPersist=300
             -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new)
    say "connecting to $target (ssh asks for its password if it needs one)..."
    if ! zssh true >/dev/null 2>&1; then
        die "could not log in to $target over ssh; check the login name, host and password (try: ssh $target)"
    fi
    if ! zssh "cd $zpath && [ -x ./arpa ]" >/dev/null 2>&1; then
        die "$target: no arpanet-zoo at $zpath (there is no ./arpa there)"
    fi
    if ! zssh "cd $zpath && ./arpa external --help >/dev/null 2>&1"; then
        die "$target:$zpath: this arpanet-zoo has no 'arpa external' - it is older than the external-host support. On the zoo: git pull && ./arpa build, restart its nodes; see its README 'A real machine as a host'"
    fi
    say "connected: $target, arpanet-zoo at $zpath"
    [ "$DRY" = 1 ] || state_edit ssh "$target" "$zpath"
}

get_zoo() {
    zjson "$W/profiles.json" profiles --json
    zjson "$W/list.json" list --json
    zjson "$W/status.json" status --json
    profile=$(jget "$W/profiles.json" current)
    [ -n "$profile" ] || profile='?'
}

detect_myaddr() {   # sets route_src, ssh_client, MYADDR_DETECTED
    local zh="${target#*@}" zhip r s ipbin
    ipbin=$(command -v ip 2>/dev/null || echo /usr/sbin/ip)
    # the target may be a host name (an ssh alias, MagicDNS): ip wants an address
    zhip=$(getent ahostsv4 "$zh" 2>/dev/null | awk 'NR==1 {print $1}')
    [ -n "$zhip" ] || zhip=$zh
    r=$("$ipbin" -4 route get "$zhip" 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -1)
    s=$(zssh 'echo $SSH_CLIENT' 2>/dev/null | awk '{print $1}')
    route_src=$r; ssh_client=$s
    if [ -n "$r" ] && [ "$r" != 127.0.0.1 ]; then MYADDR_DETECTED=$r
    elif [ -n "$s" ] && [ "$s" != 127.0.0.1 ]; then MYADDR_DETECTED=$s
    else MYADDR_DETECTED=$(hostname -I 2>/dev/null | awk '{print $1}')
    fi
}

status_state() { # status_state HOSTNAME
    local i
    i=$(idx_of_host "$W/status.json" "$1")
    [ -n "$i" ] && jget "$W/status.json" "hosts.$i.state"
}
status_pid() {
    local i
    i=$(idx_of_host "$W/status.json" "$1")
    [ -n "$i" ] && jget "$W/status.json" "hosts.$i.pid"
}
status_evidence() {
    local i
    i=$(idx_of_host "$W/status.json" "$1")
    [ -n "$i" ] || return 0
    python3 - "$W/status.json" "$i" <<'PY'
import json, sys
try:
    h = json.load(open(sys.argv[1]))['hosts'][int(sys.argv[2])]
except Exception:
    sys.exit(0)
ev = h.get('evidence') or []
print('; '.join(str(x) for x in ev[:2]))
PY
}

host_info() { # host_info HOSTNAME -> one line for the menu
    local h=$1 i cfg seg ext la st
    i=$(idx_of_host "$W/list.json" "$h")
    if [ -z "$i" ]; then printf 'not in the zoo profile %s' "$profile"; return; fi
    cfg=$(jget "$W/list.json" "hosts.$i.config")
    seg=$(jget "$W/list.json" "hosts.$i.segment")
    ext=$(jget "$W/list.json" "hosts.$i.external")
    la=$(jget "$W/list.json" "hosts.$i.link_address")
    st=$(status_state "$h"); [ -n "$st" ] || st='?'
    if [ "$ext" = true ]; then
        if [ "$la" = "${MYADDR:-}" ]; then printf 'external at this Pi (%s), state %s' "$la" "$st"
        else printf 'external at %s (another machine), state %s' "$la" "$st"; fi
    elif [ -n "$seg" ]; then printf 'foreign (segment %s)' "$seg"
    elif [ "$cfg" != active ]; then printf '%s in profile %s' "$cfg" "$profile"
    else printf 'simulated on the zoo, state %s' "$st"; fi
}

ensure_zoo_host_stopped() { # ensure_zoo_host_stopped HOST WHY (uses $W, asks, stops it there)
    local host=$1 why=$2 sidx spid
    sidx=$(idx_of_host "$W/status.json" "$host")
    spid=''; [ -n "$sidx" ] && spid=$(jget "$W/status.json" "hosts.$sidx.pid")
    [ -z "$spid" ] && return 0
    say "$host is running on the zoo (pid $spid): $why"
    ask_yn "Stop $host on the zoo now (arpa down $host)?" y || die "stop $host on the zoo first (arpa down $host), then run this again"
    say "zoo: arpa down $host"
    zssh "cd $zpath && ./arpa down $host" >/dev/null 2>&1 || die "arpa down $host failed on the zoo"
    sleep 2
    zjson "$W/status.json" status --json
    spid=$(status_pid "$host")
    [ -z "$spid" ] || die "$host did not stop on the zoo: check 'arpa status' there"
    say "$host is stopped on the zoo"
}

sync_images() { # sync_images SYS HOST LIST-INDEX
    local sys=$1 host=$2 idx=$3 dir="$P/systems/$1"
    local imgs f missing='' zsha zrel zfile installed lsha lrel sizes shas s total=0 free_kb
    local stage old='' old_total=0 sz l i sidx spid media

    imgs=$(conf_get "$sys" images)
    [ -n "$imgs" ] || { say "disk images: no images= list in systems/$sys/zoo.conf, nothing to sync"; return 0; }

    zsha=$(jget "$W/list.json" "hosts.$idx.installed_image.sha256")
    zrel=$(jget "$W/list.json" "hosts.$idx.installed_image.release")
    zfile=$(jget "$W/list.json" "hosts.$idx.installed_image.file")
    installed=$(jget "$W/list.json" "hosts.$idx.installed")
    lsha=$(jget "$STATE" "images.$sys.sha256"); lrel=$(jget "$STATE" "images.$sys.release")

    for f in $imgs; do [ -s "$dir/$f" ] || missing="$missing $f"; done
    missing=${missing# }

    if [ -z "$missing" ] && [ -n "$zsha" ] && [ "$lsha" = "$zsha" ] && [ "$lrel" = "$zrel" ]; then
        say "disk images: up to date with the zoo ($zrel, sha256 ${zsha:0:16}...)"
        return 0
    fi

    if [ -z "$missing" ]; then
        if [ -z "$lsha" ]; then say "disk images: already on this Pi, but no provenance is recorded here"
        else say "disk images: the zoo's copy differs from this Pi's"; fi
        say "  zoo:     ${zrel:-?} ${zsha:0:16}... (${zfile:-?})"
        say "  this Pi: ${lrel:-?} ${lsha:0:16}..."
        if [ "$DRY" = 1 ]; then say "[dry-run] would ask whether to replace the disk images from the zoo"; return 0; fi
        if ! ask_yn "Replace this Pi's $sys disk images with the zoo's copy?" n; then
            say "keeping the disk images already on this Pi"
            return 0
        fi
    else
        say "disk images: missing on this Pi: $missing"
        if [ "$installed" != true ] || [ -z "$zsha" ]; then
            die "the zoo has no installed disk image for $host to copy: on the zoo, install it first (arpa images ... or start $host once there); nothing copied"
        fi
        if [ "$DRY" = 1 ]; then say "[dry-run] would copy from the zoo: $imgs"; return 0; fi
    fi

    # the host must be stopped on the zoo while its disk files are copied
    ensure_zoo_host_stopped "$host" "its disk files are only copied while it is stopped."

    media=$(jget "$W/list.json" "hosts.$idx.media")
    [ -n "$media" ] || die "the zoo's arpa list --json gives no media directory for $host"

    # sizes and checksums on the zoo
    sizes=$(zssh "cd $media && stat -c '%s' $imgs") || die "cannot read the file sizes of $imgs on the zoo"
    shas=$(zssh "cd $media && sha256sum $imgs") || die "cannot read the checksums of $imgs on the zoo"
    declare -A ZSHA=() ZSIZE=()
    local n=0
    for f in $imgs; do
        sz=$(printf '%s\n' "$sizes" | sed -n "$((n+1))p")
        case "$sz" in ''|*[!0-9]*) die "no size for $f on the zoo ($media)" ;; esac
        ZSIZE[$f]=$sz
        total=$((total + sz))
        n=$((n+1))
    done
    while read -r l f; do
        [ -n "$l" ] && [ -n "$f" ] && ZSHA[${f#\*}]=$l
    done <<< "$shas"
    for f in $imgs; do [ -n "${ZSHA[$f]:-}" ] || die "no checksum for $f on the zoo"; done

    free_kb=$(df -Pk "$dir" | awk 'NR==2 {print $4}')
    local need_kb=$(( (total + 1023) / 1024 + 20480 ))
    if [ "${free_kb:-0}" -lt "$need_kb" ]; then
        die "not enough free space for $sys in $P: need about $(( (total + 1048575) / 1048576 )) MB, $(( free_kb / 1024 )) MB free"
    fi

    stage="$dir/.zoo-staging"
    rm -rf "$stage"; mkdir -p "$stage" || die "cannot create $stage"
    say "copying $imgs ($(( (total + 1048575) / 1048576 )) MB) from the zoo's $media ..."
    for f in $imgs; do
        say "  scp $media/$f"
        if ! scp -q -o "ControlPath=$CTL" "$target:$media/$f" "$stage/$f"; then
            rm -rf "$stage"
            die "copy of $f failed; the disk images on this Pi are untouched"
        fi
    done
    for f in $imgs; do
        l=$(sha256sum "$stage/$f" | awk '{print $1}')
        if [ "$l" != "${ZSHA[$f]}" ]; then
            rm -rf "$stage"
            die "checksum mismatch for $f ($l, wanted ${ZSHA[$f]}); the disk images on this Pi are untouched"
        fi
    done
    say "checksums: all $imgs match the zoo's sha256 values"

    for f in $imgs; do
        if [ -e "$dir/$f" ]; then old="$old $f"; old_total=$((old_total + $(stat -c %s "$dir/$f"))); fi
    done
    old=${old# }
    if [ -n "$old" ]; then
        if [ "${free_kb:-0}" -lt $(( (total + old_total + 1023) / 1024 + 20480 )) ]; then
            say "not enough free space to keep the old disks as well: removing them"
            for f in $old; do rm -f "$dir/$f"; done
        elif ask_yn "Keep the old disk images as a backup in systems/$sys.bak-$TODAY/?" n; then
            local bak="$P/systems/$sys.bak-$TODAY"
            mkdir -p "$bak"
            for f in $old; do mv "$dir/$f" "$bak/$f"; done
            say "old disk images kept in $bak"
        else
            for f in $old; do rm -f "$dir/$f"; done
        fi
    fi

    mv "$stage"/* "$dir/" || die "could not move the new disk images into $dir"
    rmdir "$stage"
    state_edit image "$sys" "$zfile" "$zsha" "$zrel"
    say "disk images: $sys now has the zoo's $zrel image (sha256 ${zsha:0:16}...)"
}

restart_imp() { # restart_imp IMP TAKE-HOST-NAME
    local imp=$1 targ=$2 names nm
    cp -f "$W/status.json" "$W/status_before.json" 2>/dev/null || true
    say "zoo: arpa down imp$imp"
    zssh "cd $zpath && ./arpa down imp$imp" >/dev/null 2>&1 || say "note: arpa down imp$imp failed (already down?)"
    say "zoo: arpa up imp$imp"
    zssh "cd $zpath && ./arpa up imp$imp" >/dev/null 2>&1 || die "arpa up imp$imp failed on the zoo"
    sleep 5
    # The ITS hosts on this IMP are left alone: the zoo's IMP drops its ready
    # line when it goes (h316-down.patch) and ITS cycles its interface by
    # itself (ka10-simh patch 0009, in src/arpanet too), about two minutes
    # later; MIT-AI on the PiDP-10 does the same.  Restarting them here is
    # only for a zoo whose simulators were built before those patches:
    # PIDP10_ZOO_RESTART_HOSTS=1 pidp10-2-zoo.sh ...
    if [ "${PIDP10_ZOO_RESTART_HOSTS:-0}" = 1 ]; then
        names=$(python3 - "$W/list.json" "$W/status_before.json" "$imp" "$targ" <<'PY'
import json, sys
lst = json.load(open(sys.argv[1])); st = json.load(open(sys.argv[2]))
imp = int(sys.argv[3]); tgt = sys.argv[4].upper()
ss = {}
for h in (st.get('hosts') or []):
    ss[str(h.get('name', '')).upper()] = h
for h in (lst.get('hosts') or []):
    if (h.get('address') or {}).get('imp') != imp:
        continue
    nm = str(h.get('name', ''))
    if nm.upper() == tgt:
        continue
    if (h.get('cage') or '') != 'its':
        continue
    if (ss.get(nm.upper()) or {}).get('state') == 'up':
        print(nm)
PY
)
        for nm in $names; do
            say "restarting $nm (ITS on IMP $imp) after the IMP restart: arpa down $nm; arpa up $nm"
            zssh "cd $zpath && ./arpa down $nm" >/dev/null 2>&1 || true
            sleep 2
            zssh "cd $zpath && ./arpa up $nm" >/dev/null 2>&1 || say "note: arpa up $nm failed on the zoo"
            sleep 2
        done
        sleep 3
    fi
    zjson "$W/status.json" status --json
    python3 - "$W/status.json" "$imp" "$targ" <<'PY'
import json, sys
st = json.load(open(sys.argv[1])); imp = int(sys.argv[2]); tgt = sys.argv[3].upper()
out = []
for h in (st.get('hosts') or []):
    if (h.get('address') or {}).get('imp') == imp and str(h.get('name', '')).upper() != tgt:
        out.append('%s %s' % (h.get('name'), h.get('state')))
if out:
    print('Other hosts on IMP %d right now: %s' % (imp, ', '.join(out)))
PY
    say "Please note: after an IMP restart its hosts go off the net for a moment and come"
    say "back by themselves - about two minutes for ITS.  No need to restart them."
}

next_steps() { # next_steps SYS
    local sys=$1 num
    num=$(awk -v s="$sys" '$2 == s {print $1; exit}' "$P/systems/selections" 2>/dev/null)
    say ""
    say "Next, on this PiDP-10: boot $sys as usual -"
    if [ -n "$num" ]; then
        say "  pdpcontrol start $num     (or selection $num on the front panel)"
    else
        say "  its selection number on the front panel (see systems/selections)"
    fi
    say "The boot script prints the zoo link (pidp10-zoo-preflight) before it starts"
    say "the machine; the zoo shows $sys up when its IMP sees the host ready."
    if [ "$(conf_get "$sys" its_boot)" = yes ]; then
        say ""
        say "Bring up ITS at the DSKDMP prompt on the console:"
        say "  its <CR>   IMPUS=$(conf_get "$sys" octal) <CR>   ESC G"
        say "(console: pdp con, pdp telcon, pdp view, or telnet localhost 1025)"
    fi
}

do_configure() {
    local want_sys=${1:-} sys='' host oct zoct idx seg cfg ext la imp myaddr_old
    local s h o num ans

    require_tools ssh scp python3 sha256sum tee
    if [ "$(id -u)" = 0 ]; then die "run this as the user who owns /opt/pidp10, not as root"; fi
    if [ -z "$(list_systems)" ]; then die "no systems/*/zoo.conf found under $P"; fi
    if [ -n "$want_sys" ]; then
        sys=$(resolve_sys "$want_sys") || die "unknown system '$want_sys' (known: $(list_systems | tr '\n' ' '))"
    fi

    local running
    running=$(ps -eo comm= | grep -Ex 'pidp10|pdp10-ka|pdp10-ki|pdp10-kl' | head -1)
    [ -z "$running" ] || die "the PiDP-10 is running ($running): stop it first (pdpcontrol stop); to look without changing anything use --status or --check"

    priv_offer

    W=$(mktemp -d "${TMPDIR:-/tmp}/pidp10-zoo.XXXXXX") || die "cannot make a temporary directory"
    step "Talking to the arpanet-zoo"
    connect_zoo ask
    if ! zoo_build_check ask; then return 0; fi
    get_zoo
    say "the zoo's current profile: $profile"

    detect_myaddr
    if [ -n "${route_src:-}" ] && [ "$route_src" != "${ssh_client:-}" ]; then
        say "this Pi reaches the zoo from $route_src; ssh shows this Pi as ${ssh_client:-?}"
    elif [ -n "${route_src:-}" ]; then
        say "this Pi reaches the zoo from $route_src"
    elif [ -n "${ssh_client:-}" ]; then
        say "ssh shows this Pi as $ssh_client"
    else
        say "this Pi's address is ${MYADDR_DETECTED:-?} (from hostname -I)"
    fi
    MYADDR=$(ask "IPv4 address of this PiDP-10 that the zoo should send IMP traffic to" "${MYADDR_DETECTED:-}")
    is_ipv4 "$MYADDR" || die "'$MYADDR' is not an IPv4 address"
    if [ -n "${ssh_client:-}" ] && [ "$ssh_client" != 127.0.0.1 ] && [ "$ssh_client" != "$MYADDR" ]; then
        say "note: ssh comes from $ssh_client, the zoo will be told to send to $MYADDR"
    fi

    if [ -z "$sys" ]; then
        while :; do
            say ""
            say "What host should this PiDP-10 be? (zoo profile: $profile)"
            num=0
            for s in $(list_systems); do
                num=$((num + 1))
                h=$(conf_get "$s" host); o=$(conf_get "$s" octal)
                printf '  %d) %-8s %-6s (%s): %s\n' "$num" "$s" "$h" "$o" "$(host_info "$h")"
            done
            ans=$(ask "Number or name" "")
            case "$ans" in
                '') die "no host chosen" ;;
                *[!0-9]*) sys=$(resolve_sys "$ans") || { say "not a known system: $ans"; continue; } ;;
                *) [ "$ans" -ge 1 ] && [ "$ans" -le "$num" ] || { say "choose 1..$num"; continue; }
                   s=$(list_systems | sed -n "${ans}p"); sys=$s ;;
            esac
            [ -n "$sys" ] && break
        done
    fi

    host=$(conf_get "$sys" host); oct=$(conf_get "$sys" octal)
    [ -n "$host" ] || die "systems/$sys/zoo.conf has no host="
    say ""
    say "This PiDP-10 will be $host ($(printf '0%s' "$oct")) of the zoo's profile '$profile'."

    idx=$(idx_of_host "$W/list.json" "$host")
    if [ -z "$idx" ]; then
        die "the zoo's profile '$profile' has no host $host (arpa list on the zoo); choose another host or another profile there"
    fi
    seg=$(jget "$W/list.json" "hosts.$idx.segment")
    [ -z "$seg" ] || die "$host belongs to segment $seg in profile '$profile': not ours to make external"
    cfg=$(jget "$W/list.json" "hosts.$idx.config")
    [ "$cfg" = active ] || die "$host is '$cfg' in profile '$profile': only an active host can be external (on the zoo: arpa use ...)"
    zoct=$(jget "$W/list.json" "hosts.$idx.address.octal")
    if [ -n "$oct" ] && [ -n "$zoct" ] && [ "$oct" != "$zoct" ]; then
        die "systems/$sys/zoo.conf says octal $oct but the zoo's $host is octal $zoct: fix zoo.conf first"
    fi

    ext=$(jget "$W/list.json" "hosts.$idx.external")
    la=$(jget "$W/list.json" "hosts.$idx.link_address")
    if [ "$ext" = true ] && [ -n "$la" ] && [ "$la" != "$MYADDR" ]; then
        say "$host is already an external host at $la (another machine)."
        if ! ask_yn "Point it at this PiDP-10 ($MYADDR) instead?" n; then
            say "left the zoo unchanged"
            return 0
        fi
    fi

    local others o
    others=$(python3 - "$STATE" "$sys" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    d = {}
for one, e in (d.get('systems') or {}).items():
    if one != sys.argv[2]:
        print('%s:%s' % (one, e.get('host') or '?'))
PY
)
    if [ -n "$others" ]; then
        say "Also set up at this PiDP-10: $(printf '%s' "$others" | sed 's/:/ (/; s/$/)/' | tr '\n' ' ')"
        say "(several hosts can be set up here; only one can be booted at a time - the zoo"
        say "shows the others down while another is booted)"
        if ! ask_yn "Keep them set up too?" y; then
            say "release them first, then run this again:"
            for o in $others; do say "  pidp10-2-zoo.sh --undo ${o%%:*}"; done
            return 0
        fi
    fi

    imp=$(jget "$W/list.json" "hosts.$idx.address.imp")
    step "Plan"
    say "This will make $host ($(printf '0%s' "$oct")) on the zoo this PiDP-10:"
    say "  zoo:     if its disk images must be copied, stop $host there first; make $host"
    say "           external at $MYADDR; restart IMP ${imp:-?} (other IMPs stay up; its hosts"
    say "           go off the net for about two minutes and come back by themselves)"
    say "  this Pi: refresh $sys's disk images from the zoo when they differ (old ones are"
    say "           replaced unless you ask for a backup); write systems/$sys/zoo-imp.do"
    if [ "$DRY" = 0 ]; then
        ask_yn "Continue?" y || { say "left everything unchanged"; return 0; }
    fi

    step "Disk images"
    sync_images "$sys" "$host" "$idx"

    if [ "$DRY" = 1 ]; then
        say ""
        say "[dry-run] would make $host ($(printf '0%s' "$oct")) external at $MYADDR on the zoo:"
        say "  zoo: arpa external $host $MYADDR $( [ "$(conf_get "$sys" old_telnet)" = yes ] && echo '--old-telnet ' )--json"
        say "  zoo: restart IMP from the zoo's response (only that IMP; its hosts)"
        say "  Pi:  write systems/$sys/zoo-imp.do (the at -u imp line from the zoo)"
        say "[dry-run] nothing was changed"
        return 0
    fi

    ensure_zoo_host_stopped "$host" "arpa external wants a host that is stopped there."

    step "Making $host an external host of the zoo"
    local cmd="external $host $MYADDR"
    [ "$(conf_get "$sys" old_telnet)" = yes ] && cmd="$cmd --old-telnet"
    [ -n "${IMPADDR_OPT:-}" ] && cmd="$cmd --imp-address $IMPADDR_OPT"
    cmd="$cmd --json"
    say "zoo: ./arpa $cmd"
    if ! zssh "cd $zpath && ./arpa $cmd" > "$W/ext.json" 2> "$W/ext.err"; then
        sed -n '1,8p' "$W/ext.err" >&2
        die "the zoo refused 'arpa $cmd' (see above); nothing on this Pi was changed"
    fi
    local line imp hi hp ip impaddr ipfrom
    line=$(jget "$W/ext.json" simh); imp=$(jget "$W/ext.json" imp); hi=$(jget "$W/ext.json" hi)
    hp=$(jget "$W/ext.json" host_port); ip=$(jget "$W/ext.json" imp_port)
    impaddr=$(jget "$W/ext.json" imp_address); ipfrom=$(jget "$W/ext.json" imp_address_from)
    [ -n "$line" ] || die "the zoo's arpa external gave no simulator line; check the zoo (nothing written here yet)"
    say "zoo: $host is external at $MYADDR: IMP $imp hi$hi; host port $hp, IMP port $ip"
    say "zoo: the real machine sends to $impaddr ($ipfrom)"
    say "zoo: this Pi's simulator line: $line"

    # the Pi's side: one at -u imp line, taken from the zoo's JSON
    {
        echo "; $host: the arpanet-zoo link line, written by pidp10-2-zoo.sh"
        echo "; zoo: $target $zpath (profile $profile), host $(printf '0%s' "$oct"), IMP $imp hi$hi"
        echo "; set up $TODAY; this Pi's address $MYADDR; the zoo sends from $impaddr"
        echo "$line"
    } > "$P/systems/$sys/zoo-imp.do" || die "cannot write systems/$sys/zoo-imp.do"
    say "Pi:  wrote systems/$sys/zoo-imp.do:  $line"
    state_edit system "$sys" "$W/ext.json" "$profile" "$MYADDR"

    if [ "$(jget "$W/ext.json" imp_running)" = true ]; then
        say ""
        say "IMP $imp is running on the zoo: it takes the new address when restarted"
        say "(arpa down imp$imp; arpa up imp$imp).  Only IMP $imp is touched; the other"
        say "IMPs and their hosts stay up."
        if ask_yn "Restart IMP $imp now (its hosts reconnect by themselves)?" y; then
            restart_imp "$imp" "$host"
        else
            say "not restarted: do it before booting $sys: on the zoo, arpa down imp$imp; arpa up imp$imp"
        fi
    else
        say "zoo: IMP $imp is not running; it will use the new address when you start the zoo."
    fi

    next_steps "$sys"
}

do_undo() {
    local sys host oct idx ext la myaddr sidx was_ext=0
    sys=$(resolve_sys "${1:-}") || die "usage: pidp10-2-zoo.sh --undo <system> (known: $(list_systems | tr '\n' ' '))"
    host=$(conf_get "$sys" host); oct=$(conf_get "$sys" octal)
    [ -n "$host" ] || die "systems/$sys/zoo.conf has no host="

    require_tools ssh python3 tee
    local running
    running=$(ps -eo comm= | grep -Ex 'pidp10|pdp10-ka|pdp10-ki|pdp10-kl' | head -1)
    [ -z "$running" ] || die "the PiDP-10 is running ($running): stop it first (pdpcontrol stop); to look without changing anything use --check"

    priv_offer

    W=$(mktemp -d "${TMPDIR:-/tmp}/pidp10-zoo.XXXXXX") || die "cannot make a temporary directory"
    step "Talking to the arpanet-zoo"
    connect_zoo auto
    if ! zoo_build_check ask; then return 0; fi
    get_zoo
    say "the zoo's current profile: $profile"
    myaddr=$(jget "$STATE" "systems.$sys.my_address")

    idx=$(idx_of_host "$W/list.json" "$host")
    [ -n "$idx" ] || die "the zoo's profile '$profile' has no host $host"
    ext=$(jget "$W/list.json" "hosts.$idx.external")
    la=$(jget "$W/list.json" "hosts.$idx.link_address")
    if [ "$ext" != true ]; then
        say "$host is not an external host in profile '$profile': nothing to undo in the zoo"
    else
        if [ -n "$myaddr" ] && [ "$la" != "$myaddr" ]; then
            die "$host is external at $la, not at this Pi ($myaddr): not removing that"
        fi
        say "This makes $host the zoo's own host again:"
        say "  zoo: arpa external $host --remove  (then its IMP is restarted; only that IMP)"
        if [ "$DRY" = 1 ]; then
            say "[dry-run] would remove $host's external entry and systems/$sys/zoo-imp.do; nothing changed"
            return 0
        fi
        ask_yn "Continue?" y || { say "left unchanged"; return 0; }
        was_ext=1
        say "zoo: ./arpa external $host --remove --json"
        if ! zssh "cd $zpath && ./arpa external $host --remove --json" > "$W/ext.json" 2> "$W/ext.err"; then
            sed -n '1,8p' "$W/ext.err" >&2
            die "the zoo refused 'arpa external $host --remove' (see above)"
        fi
        say "zoo: $host is ours again (not external)"
        if [ "$(jget "$W/ext.json" imp_running)" = true ]; then
            local impno
            impno=$(python3 - "$W/list.json" "$idx" <<'PY'
import json, sys
h = json.load(open(sys.argv[1]))['hosts'][int(sys.argv[2])]
print((h.get('address') or {}).get('imp', ''))
PY
)
            say "IMP $impno is running: restart it to send to the zoo's own host again"
            if ask_yn "Restart IMP $impno now (its hosts reconnect by themselves)?" y; then
                restart_imp "$impno" "$host"
            else
                say "not restarted: on the zoo, arpa down imp$impno; arpa up imp$impno"
            fi
        fi
    fi
    if [ "$DRY" = 1 ]; then return 0; fi
    rm -f "$P/systems/$sys/zoo-imp.do"
    say "Pi:  removed systems/$sys/zoo-imp.do"
    state_edit delsystem "$sys"
    if [ "$was_ext" = 1 ]; then
        say ""
        if ask_yn "Start the zoo's own $host again now (arpa up $host)?" y; then
            say "zoo: ./arpa up $host"
            if zssh "cd $zpath && ./arpa up $host" > "$W/up.out" 2>&1; then
                sed -n '1,3p' "$W/up.out" | sed 's/^/  /'
                say "zoo: $host is starting again as the zoo's own host"
            else
                sed -n '1,8p' "$W/up.out" >&2
                say "could not start $host on the zoo; do it there: cd $zpath && ./arpa up $host"
            fi
        else
            say "not started: on the zoo, run 'cd $zpath && ./arpa up $host' when you want it back"
        fi
    fi
}

do_status() {
    local sys host data
    require_tools ssh python3 tee
    if [ ! -f "$STATE" ]; then
        say "no zoo state yet ($STATE): nothing is configured; run pidp10-2-zoo.sh"
        return 0
    fi
    say "zoo (ssh): $(jget "$STATE" ssh.target)  $(jget "$STATE" ssh.path)"
    for sys in $(list_systems); do
        host=$(jget "$STATE" "systems.$sys.host")
        [ -n "$host" ] || continue
        say ""
        say "$sys: $host ($(jget "$STATE" "systems.$sys.octal")) on the zoo's profile $(jget "$STATE" "systems.$sys.profile")"
        say "  this Pi's address: $(jget "$STATE" "systems.$sys.my_address") (zoo sends from $(jget "$STATE" "systems.$sys.imp_address"))"
        say "  IMP $(jget "$STATE" "systems.$sys.imp") hi$(jget "$STATE" "systems.$sys.hi"): host port $(jget "$STATE" "systems.$sys.host_port"), IMP port $(jget "$STATE" "systems.$sys.imp_port")"
        say "  line: $(jget "$STATE" "systems.$sys.line")   set up $(jget "$STATE" "systems.$sys.when")"
        say "  zoo-imp.do: $( [ -f "$P/systems/$sys/zoo-imp.do" ] && echo present || echo MISSING )"
        say "  images: $(jget "$STATE" "images.$sys.release") $(jget "$STATE" "images.$sys.sha256")"
    done
    say ""
    step "At the zoo"
    W=$(mktemp -d "${TMPDIR:-/tmp}/pidp10-zoo.XXXXXX") || die "cannot make a temporary directory"
    connect_zoo auto
    zoo_build_check warn || true
    get_zoo
    say "profile: $profile"
    for sys in $(list_systems); do
        host=$(jget "$STATE" "systems.$sys.host")
        [ -n "$host" ] || continue
        say "$host: zoo state $(status_state "$host") - $(status_evidence "$host")"
    done
}

do_check() {
    local sys host myaddr line file l2 i ext la il si stt ev fail=0 first=1
    require_tools ssh python3 tee
    [ -f "$STATE" ] || die "no $STATE: nothing configured (run pidp10-2-zoo.sh first)"
    W=$(mktemp -d "${TMPDIR:-/tmp}/pidp10-zoo.XXXXXX") || die "cannot make a temporary directory"
    step "Checking the zoo link"
    connect_zoo auto
    zoo_build_check warn || true
    get_zoo
    say "zoo: $target $zpath; profile: $profile"
    for sys in $(list_systems); do
        host=$(jget "$STATE" "systems.$sys.host")
        [ -n "$host" ] || continue
        first=0
        myaddr=$(jget "$STATE" "systems.$sys.my_address")
        line=$(jget "$STATE" "systems.$sys.line")
        local ok=1 msgs=''
        file="$P/systems/$sys/zoo-imp.do"
        if [ ! -f "$file" ]; then msgs="$msgs; zoo-imp.do is MISSING"; ok=0
        else
            l2=$(grep '^at -u imp ' "$file" | tail -1)
            if [ "$l2" != "$line" ]; then msgs="$msgs; zoo-imp.do has '$l2' (state: '$line')"; ok=0; fi
        fi
        i=$(idx_of_host "$W/list.json" "$host")
        if [ -z "$i" ]; then msgs="$msgs; $host is not in the zoo profile"; ok=0
        else
            ext=$(jget "$W/list.json" "hosts.$i.external")
            la=$(jget "$W/list.json" "hosts.$i.link_address")
            il=$(jget "$W/list.json" "hosts.$i.imp_link.simh")
            [ "$ext" = true ] || { msgs="$msgs; the zoo does not have it external"; ok=0; }
            [ "$la" = "$myaddr" ] || { msgs="$msgs; the zoo sends to '$la', not $myaddr"; ok=0; }
            if [ -n "$il" ] && [ "$il" != "$line" ]; then msgs="$msgs; the zoo's line is '$il'"; ok=0; fi
        fi
        stt=$(status_state "$host"); [ -n "$stt" ] || stt='?'
        ev=$(status_evidence "$host")
        if [ "$ok" = 1 ]; then
            say "OK   $sys ($host): external at $myaddr; zoo state $stt${ev:+ - $ev}"
        else
            say "FAIL $sys ($host):${msgs}; zoo state $stt"
            fail=1
        fi
    done
    [ "$first" = 1 ] && say "nothing is configured in $STATE"
    if ! priv_missing; then
        say ""
        say "NOTE: simulator privileges missing: $PRIV_MISSING (the front panel needs setuid"
        say "      and cap_sys_nice; run pidp10-2-zoo.sh or install/install.sh to restore them)"
    fi
    return $fail
}

# --------------------------------------------------------------------------
DRY=0
IMPADDR_OPT=""
TODAY=$(date +%Y-%m-%d)
mode=configure
arg=""
while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY=1 ;;
        --imp-address) shift; [ $# -gt 0 ] || die "--imp-address needs an address"; IMPADDR_OPT=$1 ;;
        --status) mode=status ;;
        --check) mode=check ;;
        --undo) mode=undo; shift; [ $# -gt 0 ] || die "--undo needs a system name"; arg=$1 ;;
        --help|-h) usage; exit 0 ;;
        -*) die "unknown option $1 (try --help)" ;;
        *) arg=$1 ;;
    esac
    shift
done

if [ "$mode" != status ] && [ "$mode" != check ]; then
    exec > >(tee -a "$LOG") 2>&1
    say ""
    say "pidp10-2-zoo.sh  $TODAY  (transcript: $LOG)"
fi

case "$mode" in
    configure)
        do_configure "$arg"
        ;;
    undo)
        do_undo "$arg"
        ;;
    status)
        do_status
        ;;
    check)
        do_check || exit 1
        ;;
esac
