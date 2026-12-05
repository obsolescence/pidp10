#!/bin/bash
# MIT-AI - the ARPANET system for the PiDP-10: preparation helper.
#
# Run on the PiDP-10, as the user who owns /opt/pidp10 (not root):
#
#   /opt/pidp10/systems/mit-ai/setup.sh
#
# A fresh clone of the 'arpanet' branch still needs four things before MIT-AI can
# boot and join arpatest3:
#
#   1. the KA10 simulator: rebuild it, or use the precompiled binary in the branch;
#   2. the MIT-AI disk images (about 330 MB - they are not in the repository);
#   3. the address of the replica IMP machine (written into the two boot scripts);
#   4. the TELNET.753 patch on SYS;TS TELNET, without which :NCPTN shows nothing.
#
# Step 4 boots MIT-AI once, on a headless console, patches the file and stops the
# machine again; it is idempotent and reports what it found.  The closing block
# explains what is left (the boot, the terminals, the IMP machine's side).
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
            if [ -s "$SYS/mit-ai-system.zip" ]; then
                say "   unpacking mit-ai-system.zip (the known-good set in the branch)"
                unzip -q -o -d "$SYS" "$SYS/mit-ai-system.zip" || die "could not unpack mit-ai-system.zip"
                continue
            fi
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

# --- 4. the TELNET.753 patch -------------------------------------------------
say
say "4. :NCPTN (ITS to a foreign host over NCP) shows nothing until SYS;TS TELNET is"
say "   patched: TELNET.753 waits for 800 bytes before it prints them.  The images"
say "   ship unpatched; the patch is four words in the DDT patch area."
read -p "   Boot MIT-AI once and patch it now? [Y/n] " yn
case ${yn:-y} in
    [Nn]*)
        say "   skipped - :NCPTN will not show anything until it is done"
        ;;
    *)
        command -v expect >/dev/null || die "expect is missing (install/install.sh installs it)"
        command -v pdpcontrol >/dev/null || die "pdpcontrol is not in PATH"
        if pgrep -f 'mit-ai/boot' >/dev/null; then
            say "   MIT-AI is running: 'pdpcontrol stop' first and re-run this step"
        elif ss -tn state established "( sport = :1025 )" 2>/dev/null | grep -q ESTAB; then
            say "   something is attached to the console (port 1025): disconnect it first"
        else
            say "   booting MIT-AI on a headless console (a minute or two)..."
            pdpcontrol start 3 >/dev/null 2>&1
            EXP=/tmp/mit-ai-patch.$$.exp
            LOG=/tmp/mit-ai-patch.$$.log
            cat > "$EXP" <<'EXPEOF'
#!/usr/bin/expect -f
# Patch SYS;TS TELNET (TELNET.753) on a booted MIT-AI, or report that it is done.
# Exit 0: patched, or already patched; 1: not the TELNET we know, left alone;
# 2..: the dialogue failed.  Everything the console printed is in the log file.
set log [lindex $argv 0]
log_user 0
log_file -a $log
proc collect {secs} {
    set buf ""
    set timeout $secs
    expect {
        -re {(.|\n)+} { append buf $expect_out(buffer); exp_continue }
        timeout { }
        eof { }
    }
    return $buf
}
proc examine {loc} {
    send "$loc/"
    return [collect 2]
}
proc deposit {loc ins} {
    send "$loc/"
    collect 1
    send "$ins\r"
    collect 1
}

set timeout 60

# The CTY gets no boot banner while the Knight TV is the console; the spare mty
# line (10016) keeps it.  Poll that - it takes no input, so nothing can disturb
# the boot - and only then call the console.
set seen 0
for {set i 0} {$i < 100 && !$seen} {incr i} {
    spawn telnet 127.0.0.1 10016
    set out [collect 4]
    if {[string first "IN OPERATION" $out] >= 0} {
        set seen 1
    }
    # (telnet is not listening yet early in the boot: the id may be gone)
    catch {send "\035"}
    catch {collect 1}
    catch {send "quit\r"}
    catch {collect 1}
    if {!$seen} {
        sleep 5
    }
}
if {!$seen} {
    puts "FAILED: ITS did not come up - see $log"
    exit 2
}

spawn telnet 127.0.0.1 1025
collect 3
send "\032"
set out [collect 4]
if {[string first "DDT" $out] < 0 && [string first "Welcome to ITS" $out] < 0 && [string first "Fair share" $out] < 0} {
    puts "FAILED: no DDT on the console - see $log"
    exit 4
}
send ":LOGIN ARPA\r"
set out [collect 6]
if {[string first "ARPA" $out] < 0} {
    puts "FAILED: no login on the console - see $log"
    exit 4
}
send ":JOB TPATCH\r"
set out [collect 5]
if {[string first "*" $out] < 0} {
    puts "FAILED: :JOB TPATCH did not reach DDT - see $log"
    exit 5
}
send ":LOAD SYS;TS TELNET\r"
set out [collect 25]
if {[string first "*" $out] < 0} {
    puts "FAILED: :LOAD SYS;TS TELNET failed - see $log"
    exit 6
}

set out [examine "NTIC2"]
if {[string first "JRST PAT" $out] >= 0} {
    puts "ALREADY: SYS;TS TELNET is patched"
} elseif {[string first "MOVEI J,1440" $out] >= 0} {
    deposit "PAT"   "CAILE J,1440"
    deposit "PAT+1" "MOVEI J,1440"
    deposit "PAT+2" "JRST NTIC2+1"
    deposit "NTIC2" "JRST PAT"
    set out [examine "NTIC2"]
    if {[string first "JRST PAT" $out] < 0} {
        puts "FAILED: the deposits did not take, nothing written - see $log"
        exit 7
    }
    send ":PDUMP SYS;TS TELNET\r"
    set out [collect 90]
    if {[string first "*" $out] >= 0} {
        puts "PATCHED: SYS;TS TELNET patched and pdumped"
    } else {
        puts "UNSURE: the patch is in core but :PDUMP did not answer - see $log"
        exit 8
    }
} else {
    puts "LEFT-ALONE: not the TELNET.753 this patch is for - see $log"
    exit 1
}

send ":KILL\r"
collect 2
send ":LOGOUT\r"
collect 5
send "\035"
collect 2
send "quit\r"
collect 2
exit 0
EXPEOF
            expect -f "$EXP" "$LOG"
            case $? in
                0) say "   done (console transcript: $LOG)" ;;
                1) say "   the file is not the TELNET this patch knows - left alone; see $LOG" ;;
                *) say "   the patch did not go through; see $LOG" ;;
            esac
            rm -f "$EXP"
            pdpcontrol stop >/dev/null 2>&1
            say "   MIT-AI stopped again"
        fi
        ;;
esac

# --- what is left ------------------------------------------------------------
say
say "What is left:"
say
say "  - Boot MIT-AI: front panel 0003, pdpcontrol start, press READ IN"
say "    (without a panel: pdpcontrol start 3)."
say "  - Local terminals: pdp vt52 (10018), pdp tvcon (Knight TV), pdp type340."
say "    The system console: pdp telcon, or telnet localhost 1025."
say "    CTRL-Z calls ITS; log in with :LOGIN ARPA"
say "  - :NCPTN 104 (ITS -> the Linux host on IMP 4) and :NCPTN 206 (the other way,"
say "    from the Linux host) now work; leave the session with 'exit' (or CTRL-^ Q)."
say
say "  - On the IMP machine: src/arpatest/network-arpatest3.local.json must carry"
say "    THIS Pi's address as MIT-AI, and then ./arpatest3.sh up."
say
say "  - A wrecked pack set is a two-minute repair, not a reinstall: remove the rp03"
say "    packs (rm $SYS/rp03.*) and run this script again.  It unpacks"
say "    mit-ai-system.zip, the known-good patched set kept in the branch, instead of"
say "    downloading.  If you have a clean, patched MIT-AI running, refresh that zip"
say "    (zip -9 mit-ai-system.zip rp03.0 rp03.1 rp03.2 rp03.3 dskdmp.rim) - it is what"
say "    makes the next corruption painless.  systems/its ships its its-system.zip for"
say "    exactly the same reason."
say
say "Done."
