#!/bin/bash
# MIT-AI - the ARPANET system for the PiDP-10: preparation helper.
#
# Run on the PiDP-10, as the user who owns /opt/pidp10 (not root):
#
#   /opt/pidp10/systems/mit-ai/setup.sh
#
# A fresh clone of the 'arpanet' branch still needs three local things before
# systems/mit-ai can boot and join arpatest3:
#
#   1. the KA10 simulator: rebuild it, or use the precompiled binary in the branch;
#   2. the MIT-AI disk images (about 330 MB - they are not in the repository);
#   3. the address of the replica IMP machine (written into the two boot scripts).
#
# It does not set up the IMP machine, and it does not patch TELNET.753; the closing
# "next" block explains both.
set -u

P=${P:-/opt/pidp10}
SYS=$P/systems/mit-ai
TREE=$P/src/pdp10-arpanet-zoo
BIN=$TREE/BIN/pdp10-ka
RAW=https://raw.githubusercontent.com/obsolescence/arpanet/main/mini/host134/134
IMAGES="rp03.0 rp03.1 rp03.2 rp03.3 dskdmp.rim"

say() { printf '%s\n' "$*"; }
die() { say "mit-ai: $*" >&2; exit 1; }

[ -d "$SYS" ] || die "no $SYS - is this the arpanet branch of obsolescence/pidp10?"
[ -f "$SYS/boot.pi" ] && [ -f "$SYS/boot.pidp" ] || die "no boot scripts in $SYS"

say
say "MIT-AI preparation (the PiDP-10 end of arpatest3)"
say "================================================"

# --- 1. the simulator ---------------------------------------------------------
say
say "1. The KA10 simulator, with NCP and the front panel."
if [ "$(uname -m)" = aarch64 ] && [ -x "$BIN" ]; then
    say "   The branch ships a precompiled one (aarch64, Debian 13/trixie) and the"
    say "   source in src/pdp10-arpanet-zoo."
    read -p "   Recompile from source instead of using it? [y/N] " yn
else
    say "   No usable precompiled binary here ($(uname -m)): it must be built."
    yn=y
fi
case ${yn:-n} in
    [Yy]*)
        [ -d "$TREE" ] || die "no $TREE"
        command -v make >/dev/null || die "make is missing - run /opt/pidp10/install/install.sh first"
        say "   building (a few minutes)..."
        ( cd "$TREE" && make -j4 TESTS=0 PIDP10=1 pdp10-ka ) || die "the build failed"
        ;;
    *)
        [ -x "$BIN" ] || die "no precompiled binary at $BIN - choose recompile"
        say "   using $BIN"
        ;;
esac
chmod 6755 "$BIN" 2>/dev/null || say "   note: could not chmod $BIN"
sudo setcap cap_sys_nice+ep "$BIN" 2>/dev/null || {
    say "   note: could not set cap_sys_nice; harmless, the panel prints an RT warning"
}
say "   $(ls -l "$BIN" | awk '{print $1, $5, $9}')"

# --- 2. the disk images -------------------------------------------------------
say
say "2. The MIT-AI disk images: 4 x 82,534,400 bytes + dskdmp.rim, about 330 MB,"
say "   fetched from github.com/obsolescence/arpanet (mini/host134)."
read -p "   Pull them into $SYS? [Y/n] " yn
case ${yn:-y} in
    [Nn]*)
        say "   skipped - put rp03.0..3 and dskdmp.rim in $SYS yourself"
        ;;
    *)
        mkdir -p "$SYS"
        for f in $IMAGES; do
            if [ -s "$SYS/$f" ]; then say "   $f: already there"; continue; fi
            say "   $f"
            curl -fL -o "$SYS/$f" "$RAW/$f" || die "download of $f failed"
        done
        ;;
esac
for f in $IMAGES; do
    [ -s "$SYS/$f" ] || continue
    case $f in rp03.*) want=82534400 ;; *) want=6470 ;; esac
    got=$(stat -c %s "$SYS/$f" 2>/dev/null || echo 0)
    if [ "$got" = "$want" ]; then
        say "   $f: $got bytes, ok"
    else
        say "   $f: $got bytes, expected $want - incomplete or wrong file?"
    fi
done
for f in $IMAGES; do
    [ -s "$SYS/$f" ] || die "$SYS/$f is missing - the system will not boot"
done

# --- 3. where the IMP machine is ---------------------------------------------
say
say "3. The replica IMP machine: arpatest3 runs IMP 6 there (the one with the front"
say "   panel), and this Pi attaches to its hi3 as MIT-AI, host 0206."
cur=$(grep -h '^at -u imp' "$SYS/boot.pi" 2>/dev/null | sed 's/.*36206:\(.*\):35206.*/\1/')
read -p "   Its IP address [$cur] " ip
ip=${ip:-$cur}
[ -n "$ip" ] || die "no address given"
sed -i "s#^at -u imp 36206:.*:35206\$#at -u imp 36206:$ip:35206#" "$SYS/boot.pi" "$SYS/boot.pidp"
grep -h '^at -u imp' "$SYS/boot.pi" "$SYS/boot.pidp" | sed 's/^/   /'

# --- what is left ------------------------------------------------------------
say
say "What is left (it cannot be done from this script):"
say
say "  - Boot MIT-AI: front panel 0003, pdpcontrol start, press READ IN"
say "    (without a panel: pdpcontrol start 3)."
say "  - Local terminals: pdp vt52 (10018), pdp tvcon (Knight TV), pdp type340."
say "    The system console: pdp telcon, or telnet localhost 1025."
say "    CTRL-Z calls ITS; log in with :LOGIN ARPA"
say
say "  - :NCPTN 104 (ITS -> the Linux host on IMP 4) needs the TELNET.753 patch on"
say "    the disk images: they ship unpatched, and without it the session prints"
say "    nothing.  Once, on the console:"
say
say "        CTRL-Z   :LOGIN ARPA   :JOB TPATCH   :LOAD SYS;TS TELNET"
say "        NTIC2/      should answer   MOVEI J,1440"
say "        PAT/    CAILE J,1440"
say "        PAT+1/  MOVEI J,1440"
say "        PAT+2/  JRST NTIC2+1"
say "        NTIC2/  JRST PAT"
say "        :PDUMP SYS;TS TELNET"
say
say "      Type the location and '/', no CR, then the instruction and CR."
say "    Or copy rp03.* from a machine where arpanet-zoo's 'arpa install mit-ai'"
say "    has already patched them."
say
say "  - On the IMP machine: src/arpatest/network-arpatest3.local.json must carry"
say "    THIS Pi's address as MIT-AI, and then ./arpatest3.sh up."
say
say "Done."
