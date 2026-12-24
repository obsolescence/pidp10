![image](https://user-images.githubusercontent.com/7725197/209851202-7e9bab6d-1ec1-4161-99de-54106cb87166.png)

# Github repository for the PiDP-10 project

Main web sites:

https://obsolescence.dev/pdp10 - Overview & context

https://obsolescence.wixsite.com/obsolescence/pidp10 - Details on how to build & use

The core components in to the PiDP-10 project are Lars Brinkhoff's ITS Reconstruction Project (https://github.com/PDP-10/its) and Richard Cornwell's simh simulators (https://github.com/rcornwell/sims).

## 0. What is this?

The PiDP-10 is a replica of the PDP-10, a 1960s mainframe, complete with glorious Blinkenlights. Inside sits a Raspberry Pi with two concurrent hearts beating: a virtualised PDP-10 and a physical Linux.  
<br>One core may be virtual rather than silicon, but no matter.

The world inside the PiDP-10 is not just the PDP-10 alone, but the entire MIT AI Lab (of myth and lore) consisting of dozens of interlinked computers and other hardware. It normally runs the ITS operating system, with 400 software projects recovered from MIT tape archives. You can also boot into TOPS-10, DEC's own operating system, with its own storied history.
<br><br>
![image](https://obsolescence.dev/images/pidp10/PiDP-10_130127.jpg)
<br><br>


## 1. Quick install & lookaround

    cd /opt
    sudo git clone --depth 1 https://github.com/obsolescence/pidp10.git
    /opt/pidp10/install/install.sh

The installer has a menu (install/update, re-apply the simulator privileges, check the installation).
It walks through the steps on a two-zone screen: progress and questions at the top, the commands
and their output scrolling below.  The questions are self-explanatory: normally all are answered
with Y, except for installing the ITS source code and its dependencies - do those later to save
time.  Already finished steps are recognised and skipped, so it is safe to run it again; after a
git update, `install/install.sh --privileges` restores the simulator privileges.

What the installer does: it keeps itself limited to things in /opt/pidp10; except for creating
links in /usr/local/bin, setting the simulator privileges and, if desired, adding a line to
~/.profile to autostart the PDP-10 at log in.


## 2. Explaining the setup

This repository is really for the PiDP-10 - or a regular Raspberry Pi (4 or 5 recommended). But it will work just fine on regular X86/64 Linux too if you do not have a Pi at hand. See below.

Explanation: there's lots of simulator programs next to the PDP-10 engine itself (they're all in /opt/pidp10/bin) to simulate various hooked-up hardware from the MIT AI lab. Some PDP-11s, a PDP-6, other computers, terminals, etc. 
<br>This is the hardware farm that becomes your playground. Most of the simulator programs connect with each other through telnet links (even if the simulated machines think it's serial ports and other cabling, it is all telnet in truth).

So not everything has to run on the PiDP-10 itself. It is quite normal to run the Knight TV terminal simulator on your laptop, logging in to the PiDP-10 remotely. You might even invite others for a  multiplayer Mazewar session, each connecting to the PiDP-10 from their own location. See https://github.com/obsolescence/rpdp for installing the terminal simulators on your laptop/desktop.

Two control scripts regulate the PDP-10:

- **pdpcontrol** \[start/stop/status\]
> If you run this *without* PiDP-10 hardware, then you *must* do `pdpcontrol start 1` instead of `pdpcontrol start`. Because you don't have the front panel switches.
> The relevant boot numbers: 0 = blinkenlights demo, 1 = boot ITS, 2 = boot TOPS-10.

- **pdp**: if run without any command line arguments, inspect the simulation engine. Enter `CTRL-A` `d` to exit again.
> If run with command line arguments, start up peripheral simulators. So `pdp con` will get you the Teletype, `pdp tvcon` the Knight terminal, `pdp vt52` a - well, vt52. `pdp view` is a nice all-in one setup. Do `pdp ?` for all options.


## 3. Installing on a Linux X86/64 system instead of a Pi

The project will actually run just fine on a Linux laptop instead of a Pi. There is only one thing to do: after running the install script, **untar the X86 binaries in /opt/pidp10/bin**. They will overwrite the Pi binaries and that is all you need to do. Not elegant, but effective.


## 4. Using terminals on a Linux laptop to connect with the PiDP-10

Install https://github.com/obsolescence/rpdp on your X86 Linux machine (Windows 11 with WSL also works). After installing that, `rpdp tvcon` will  connect your Knight TV to the PiDP-10.
Note: rpdp will work on raspberry Pi's as well.


## 5. Command & Control your hardware lab

More detailed information on two command line scripts:

- **pdpcontrol**: power up/power down the PDP-10 itself

`pidpcontrol start` starts the PDP-10 engine in the background, wrapped in a 'screen' session; `pidpcontrol stop` kills the PDP-10. Do make sure you have shut down any operating system on the PDP-10 before. This is a power switch, not a shutdown command. `pidpcontrol stat` and `pidpcontrol stat` tell you whether the PDP-10 is up or not. As mentioned, do pdpcontrol start 1 if you don't actually have the PiDP-10 front panel.

- **pdp**: monitor the PDP-10 engine

`pdp` will get you into the 'screen' session that contains the simh PDP-10 engine. This is seldomly necessary, but it allows you to set the simh settings interactively. You can leave the screen session if you started it from the command line with `Ctrl-A` `d`. 
<br>Inside simh, you can use CTRL-E to interrupt the simulations, read the simh manuals for what to do, and enter `cont` to resume the simulation.

<br>`pdp view` will open a handy all-in one display. 

<br>`pdp -h` will show how to start all the various terminals and devices. `pdp con` gets you to the Teletype Model 33 simulator for instance, needed for the ITS boot process. The noisy Teletype simulation of `pdp con` is fun for a while, when you tire of the noise use `pdp telcon` instead. 

Please note that `pdpcontrol` and `pdp` interact with the PDP-10 engine, but are not part of it. They are just scripts in /opt/pidp10/bin. You can run and close them as you see fit. The PDP-10 just runs.


## 6. Exploring the AI Labs playground

See the two main project web sites mentioned at the top of the page to explore the system.
<br><br>
![image](https://pidp.net/images/pidp10/ai-lab-hardware.png)
<br><br>
**Source code and hacking about**
<br>Assuming you let the installer run though all its options, you will find nearly a dozen software projects (the PDP-10, the terminals, the hooked-up other computers from the AI Lab). Edit-compile-run, and install your enhanced binaries in /opt/pidp10 once you are satisfied. Note that almost all these tools are projects stored here as live git submodules.
<br>`pidp10/src/pdp10`: source code for Richard Cornwell's PDP-10 simulator. Use make X86=1 if you do not have a PiDP-10 front panel, it will run fine. 
<br>`pidp10/src/arpanet`: the KA10/KI10/KL10 simulator source this package ships (aap's ka10-simh with arpanet-zoo's PDP-10 patches: the NCP IMP interface for the ARPANET). `bin/pdp10-ka`, `bin/pdp10-ki`, `bin/pdp10-kl` and `bin/pidp10` are symlinks to its `BIN/`; built binaries are committed, rebuilding is optional (see src/arpanet/PROVENANCE).
<br>`pidp10/src/its`: the heart of the ITS beast. 
<br>`pidp10/src/its/tools` you will find the peripheral projects.
<br>`pidp10/src/sty`: a Teletype Model 33simulator with satisfying noises. But it is a quick hack, we had finish this in a hurry. Still, works fine.


## 7. Joining an ARPANET: the arpanet-zoo

The ARPA systems here (`systems/mit-ai` = MIT-AI, host 0206; `systems/su-ai` =
SU-AI, host 013) can be hosts of an arpanet-zoo (github.com/aap/arpanet-zoo):
the zoo runs the simulated IMPs and the network, while this PiDP-10 is a real
machine at the zoo's IMP, running ITS or WAITS in its own simulator.  You need
a zoo already installed and configured on another machine (a server on your
network, reachable over ssh), and a zoo version with `arpa external`.

### Getting the zoo branch

The ARPANET link is in the `zoo` branch of the PiDP-10 repository.  A branch is
a second copy of the code kept beside the normal one in the same repository:
`master` is the ordinary PiDP-10, `zoo` is the ordinary PiDP-10 plus this link
(`pidp10-2-zoo.sh`, the boot hook, and the patched simulator tree in
`src/arpanet`).  Until the link is merged into `master`, use `zoo`.  You do not
need to know git for either track below - type the lines that fit your case.

A fresh PiDP-10 (new SD card, or no /opt/pidp10 yet): clone with `--depth 1`
(only the current files, no years of history), then switch to the zoo branch:

    cd /opt
    sudo git clone --depth 1 https://github.com/obsolescence/pidp10.git pidp10
    sudo chown -R $USER:$USER /opt/pidp10
    cd /opt/pidp10
    git fetch --depth 1 origin zoo
    git switch -c zoo FETCH_HEAD
    /opt/pidp10/install/install.sh

A PiDP-10 you already have, maybe installed years ago:

    cd /opt/pidp10
    git fetch --depth 1 origin zoo
    git switch --discard-changes -C zoo FETCH_HEAD
    ./install/install.sh

The `--discard-changes` throws away local changes inside /opt/pidp10 and just
puts the zoo branch there ("override and just do it"); that is normally exactly
what you want, and nothing outside /opt/pidp10 is touched.  If git refuses
because of untracked files ("untracked working tree files would be overwritten
by checkout"), delete the files it names and run the last two commands again.
If it says permission denied, put sudo in front of the git commands.

If git still gives trouble, the simple fallback is to throw /opt/pidp10 away
and do the fresh install:

    sudo rm -rf /opt/pidp10
    cd /opt
    sudo git clone --depth 1 https://github.com/obsolescence/pidp10.git pidp10
    sudo chown -R $USER:$USER /opt/pidp10
    cd /opt/pidp10
    git fetch --depth 1 origin zoo
    git switch -c zoo FETCH_HEAD
    /opt/pidp10/install/install.sh

That costs you the disk images and anything else you put in /opt/pidp10
yourself; your zoo server is untouched.  Run `pidp10-2-zoo.sh` again afterwards
to set the link up (it copies the disk images from the zoo).

Later updates, while on the zoo branch:

    cd /opt/pidp10
    git fetch --depth 1 origin zoo
    git switch --discard-changes -C zoo FETCH_HEAD
    ./install/install.sh

(Still on `zoo`; install/install.sh is needed again because git does not keep
the setuid bits of the updated simulator binaries.)

### Requirements

- the zoo and this PiDP-10 must be able to send UDP to each other: the host port
  (`21xxx`) and the IMP port (`20xxx`) of the link.  On the same local network that is
  nothing to set up; across networks use a VPN such as Tailscale.  (The script's ssh
  connection is only for configuring the zoo - the ARPANET link itself is plain UDP.)
  Over the open internet without a VPN that needs port forwarding, which this script
  does not set up.
- a zoo that is up to date and built: `git pull && ./arpa build` on the zoo.  With
  simulators built before the zoo's latest patches, the zoo's hosts do not come back
  by themselves after an IMP restart; the script warns when it finds that.
- after a `git pull` of this PiDP-10 repository: run `install/install.sh` once.  Git
  does not carry the setuid/cap_sys_nice bits of the simulator binaries, and the front
  panel needs them; the script offers to restore them when they are missing.

One script does the PiDP-10 end and tells the zoo where this Pi is:

    pidp10-2-zoo.sh                 interactive menu: set up, check, show status, undo
    pidp10-2-zoo.sh mit-ai          MIT-AI (or su-ai for SU-AI), straight away
    pidp10-2-zoo.sh --status        what is set up here and at the zoo
    pidp10-2-zoo.sh --check         does the zoo link still match both sides
    pidp10-2-zoo.sh --undo mit-ai   make that host the zoo's own again
    pidp10-2-zoo.sh --dry-run ...   say what would be done, change nothing

It shows its steps on the same two-zone screen as the installer (progress and
questions at the top, commands and output below) and stops to ask: the ssh
login and arpanet-zoo directory on the zoo server (ssh asks for its password if
it needs one), and which IPv4 address of this Pi the zoo should send IMP
traffic to.  Then it:

  - copies the system's disk images from the zoo's `run/nodes/<host>/media`
    (only while that host is stopped on the zoo; checksummed; the old disks are
    replaced unless you ask for a backup) - the images are the zoo's own,
    already prepared, the same ones its simulated host uses;
  - runs `arpa external HOST <this Pi's address>` on the zoo (MIT-AI also with
    `--old-telnet`), which writes the host's `network.local.json` entry as an
    external host at this address and runs `arpa gen`;
  - restarts only that host's IMP on the zoo so it sends to the Pi (the rest
    of the zoo stays up; the other hosts on that IMP bring their interface
    back by themselves, about two minutes for ITS);
  - writes `systems/<sys>/zoo-imp.do`: the simulator's `at -u imp` line, taken
    from the zoo's `arpa list --json`.  The boot scripts of the ARPA systems
    run it if it is there; without it they print "no zoo link - run
    pidp10-2-zoo.sh first" and stop.  A preflight banner before the IMP block
    shows the line and warns when this Pi no longer has the address that was
    given to the zoo.

Boot the system as usual (`pdpcontrol start 3` for MIT-AI via `boot.pi`, or
selection 0003 from the front panel for `boot.pidp` - both read the paper tape
themselves, no READ IN).  For MIT-AI the machine stops at
the DSKDMP prompt: bring up ITS on the PDP-10 console with `its<CR>`,
`IMPUS=206<CR>` and `ESC G` (the console is `pdp con`, `pdp telcon`, `pdp view`
or `telnet localhost 1025`; the preflight banner prints these lines too).  SU-AI
(WAITS) starts by itself.  `arpa status` on the zoo then shows the host up when
its IMP sees the host ready.  Re-run the script for another host (several can be
configured at this Pi; boot one at a time), or `--undo` to give the host back to
the zoo's own simulator (it asks whether to start it there again).  The
transcript is kept in `systems/zoo.log`; the state is `systems/zoo-state.json`.


# Credit where credit is due

I only wrapped up other people's genius into a physical front panel. There is a whole community behind this body of code. 

@rcornwell wrote the PDP-10 KA10 simulator (the Engine),
@larsbrinkhoff did much of the work on the ITS Reconstruction Project,
@aap added the PDP-6, Knight TV and many other elements.

But they too built on a community of dozens, going back a long time. Ken Harrenstein's emulator in 1992 was the start, and he did the first work to make a Personal ITS distribution available. In the early 2000's ITS was also running on Supnik's SIMH. Huge strides were enabled by @rcornwell adding ITS support to his KA10 emulator. Work with @larsbrinkhoff during fall 2017 resulted in ultimately booting the very accurate KA10 simulator successfully on January 8, 2018. Much of the following AI lab emulation followed from of this. 
<br>@eswenson1 and @atsampson did almost everything related to Maclisp, Macsyma, Muddle, and Zork. @philbudne's 340 emulation was the first of the KA10 specific "exotic" devices that were adding over time.
<br>@bictorv is the cherished champion of Chaosnet.
<br>Without the effort of @lisper et al we probably wouldn't have the wealth of backup data to draw from. Without that, ITS would only have been a whisper of a ghost of its former grandeur.
<br>And of course, ITS preservation started already in the 80s with @bawden and many others, most of which are unsung heroes.
