# virtui

A terminal UI for the KVM/QEMU virtual machines on a Linux host, driven through `virsh`: one
screen with every VM's CPU, RAM, disk and swap next to the host's own, the power keys, and an
automatic memory balloon that grows a guest the moment it is short and shrinks it slowly as it
idles. libvirt owns the VMs and the balloon device; virtui owns the polling, the display and
the decision of how much memory to move. Requires Ruby 3.3+; tested on Linux only.

![Screenshot](docs/screenshot.png)

## Setup

- Install Ruby 3.3+. On Ubuntu 26.04, `sudo apt install ruby ruby-dev` gives you Ruby 3.3.
  On Fedora, `sudo dnf install ruby ruby-devel gcc gcc-c++ make redhat-rpm-config`.
  On other distros or if you need a specific version, [install Ruby via Mise](https://mise.jdx.dev/lang/ruby.html) instead.
- git clone this project and run `bundle install` in it. Fedora's Ruby installs the gems into
  `~/.local/share/gem` with no further setup. On Ubuntu's system-wide (apt) Ruby, first tell
  Bundler to install gems into your home directory, so `bundle install` doesn't need root:
  ```
  bundle config set --global path ~/.gem
  bundle install
  ```
- Install the `virsh` binary via `sudo apt install libvirt-clients` — virtui shells out to `virsh` to talk to the libvirt daemon.
- Optionally `sudo apt install virt-install`: the health check (`M` → Health check) turns on
  a VM's free page reporting and a disk's `discard=unmap` through its `virt-xml`.
- virtui shows the host's system-wide VMs (`qemu:///system`) as `system / <name>` and your own
  (`qemu:///session`) as `session / <name>`, side by side.
  - The system-wide ones need your user in the `libvirt` group: `sudo usermod -aG libvirt $USER`,
    then log out and in. Without it virtui shows your own VMs only, and says so in its log pane.
  - Your own appear once you have one: if you create your first while virtui runs, restart virtui.
  - To see one connection only, name it: `LIBVIRT_DEFAULT_URI=qemu:///system bin/virtui`.
  - To manage another host, run virtui there, over ssh.
- Virt-Manager provides a nice UI which sets up VMs and provides a local fast VM viewer: install `sudo apt install virt-manager`

## Running

```
bin/virtui
```

With no `virsh` on the `PATH`, virtui starts in demo mode instead: a fleet of four
simulated VMs on a simulated 32 GiB host, which you can start, stop and balloon, to try the
UI out.

Each running VM's header line ends with its IP address when the host knows one: from libvirt's
DHCP leases, or for a bridged guest from the host's ARP table.

Press `1` to focus the VM list. Select a VM using up/down arrows, then press:

- `ps` - starts a VM
- `po` - sends a shutdown signal to the guest OS which should gracefully shut down the VM.
- `pO` - forces the VM off, like pulling the plug: whatever the guest had not yet written is lost.
- `pu` - the middle way, for a Linux guest whose shutdown hangs: types Alt+SysRq S, U, O into
  its keyboard, so the kernel writes everything out, remounts its filesystems read-only and
  powers off, whatever systemd is stuck on. Takes ~6 s. The guest's `kernel.sysrq` must allow
  sync, remount and power-off (Ubuntu's 176 does; a plain 16 does not), and virtui reads it
  through `qemu-guest-agent` while the guest is healthy, so it is disabled until the agent has
  answered once since boot.
- `pr` - sends a reset signal to the guest OS to gracefully reboot the machine.
- `pb` - like `pu`, but reboots (Alt+SysRq S, U, B).
- `pR` - forcefully reboots the VM.
- `v` - runs a graphical viewer for the VM (`virt-manager` needs to be installed)
- `mb` - toggles automatic ballooning for a VM
- `mm` - disables automatic ballooning and gives the VM max memory configured for that VM. A quick mechanism
  when VM needs more memory fast.
- `d` - toggles disk stats for all VMs, not just running ones. Clutters the list a bit.
- `i` - shows what the VM is defined as: CPU and memory, UEFI or BIOS, where the disk images live,
  shared folders, network, passthrough. Also says why a VM cannot balloon or report its swap
  level, if it can't. For a running VM with `qemu-guest-agent`, each disk also lists the
  guest's partitions, how full each mounted filesystem is, and the space left after the last
  partition.
- `Mr` - grows a shut-off VM's disk image: type `+10G` to add 10 GiB, or `20G` for the new size.
  Grow only, and it cannot be canceled once it starts. The image must be in a libvirt storage
  pool (`/var/lib/libvirt/images` is the `default` one), so libvirt does the resize and no sudo
  is needed. The partitions and filesystems inside stay as they were: a cloud image grows its
  root at the next boot, otherwise use `Mg`.
- `Mg` - grows a running VM's root partition and filesystem into the free space at the end of
  its disk, after you confirm. For the simple layout only: `/` is ext4 or btrfs directly on the
  last partition (no LVM, no encryption), as an Ubuntu Desktop install has it. It runs `sfdisk`,
  `partx` and `resize2fs` as root in the guest through `qemu-guest-agent`'s `guest-exec`, which
  RHEL-family guests disable; anything else is refused with the reason.

`2` and `3` focus the System and Log panes; press the digit again to hide the pane: the other
pane takes its width, or with both hidden the VM list takes their rows. A hidden pane's
`[2]`/`[3]` stays at the right end of the bottom line; press the digit to bring the pane back.
Which panes are hidden is remembered across runs, in `$XDG_STATE_HOME/virtui/state.json`
(`~/.local/state/virtui/state.json` by default).

### Integrating Into Your Linux Desktop

Run:
```
$ bundle exec rake install_desktop
```

This creates a `.desktop` file for VirTUI and places it to
`~/.local/share/applications/`, as per the XDG spec.
The file is then picked by your Linux Desktop automatically.
The entry launches virtui in [Alacritty](https://alacritty.org/); install it, or edit
the `Exec=` line of the generated file for another terminal.

# Ballooning

"Balloon" is closely related to precise control and statistics of guest memory. When ballooning is enabled, you can see
how much memory the guest OS is using for programs, disk cache, and how much is free. There's more: you can also control
the amount of memory the guest OS can use, *while the guest OS is running*. So, if your guest OS isn't using much memory at the moment,
you can shrink its memory, decreasing the memory footprint of the VM on host and giving host back a bit of memory.

This is done by a 'balloon' program running on guest: it can 'inflate' itself by increasing its memory usage the guest OS.
Host hypervisor knows that 'balloon'-occupied memory is unused by the guest OS, and therefore free to use by the host OS.

When guest needs more memory, the balloon 'deflates': the 'balloon' program releases its memory. The VM starts using more memory on host OS,
but this gives the guest OS more memory to work with.

You can inflate and deflate the balloon as many times as you need. By default the balloon inflating and deflating is manual work:
you run `virsh setmem` to control the balloon size. However, virtui can do this automatically for you.

## Enabling Ballooning

Without ballooning properly enabled in your guest OS, virtui can't control the amount of memory
available to the guest OS. To enable ballooning:

- Make sure your VM libvirt xml file contains the `<memballoon>` device (it does by default when you create VMs via `virt-manager`)
- Guest QEMU agent is installed and running:
  - Linux: `sudo apt install qemu-guest-agent`; `systemctl status qemu-guest-agent` shows that the service is running.
  - Linux: `virtio_balloon` kernel module must be activated. Most modern Linux distros have the `virtio_balloon` kernel module baked in: it's not shown in `lsmod`,
    but it's always active so `modprobe virtio_balloon` isn't necessary.
  - Windows: Download and install `virtio-win-guest-tools.exe` from [windows virtio repo](https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/archive-virtio/?C=M;O=D).

virtui enables guest memory-stat collection automatically: whenever it sees a VM running, it
arms the libvirt collection period (via `virsh dommemstat --period`) so the balloon stats stay
fresh. You don't need to configure anything for this to work — but if you prefer, you can make
it persistent across reboots by adding the `<stats period='3' />` child element to your VM's
`<memballoon>` device in the libvirt xml.

If the memory data still looks stuck (and 🐢 is shown), the VM most likely lacks a working
balloon device or guest tools — see the bullet list above.

When ballooning is enabled properly in a VM, 🎈 is shown next to the VM name in virtui. If the balloon data is stale (not being refreshed), 🐢 is shown.

What the ballooning is doing, and why, follows 🎈 in the VM's header:

```
 ▶ 🐧 vt-ubuntu 🎈↑ raised to 2.6G: 70% used ──────────────────────── 192.168.123.239 ─
 ▶ 🐧 vt-ubuntu 🎈↓ lowered to 1.8G: 41% used ─────────────────────── 192.168.123.239 ─
 ▶ 🐧 vt-ubuntu 🎈‖ holding 58s: the guest swapped ────────────────── 192.168.123.239 ─
 ▶ 🐧 vt-ubuntu 🎈▲ at its 4G max: 92% used ───────────────────────── 192.168.123.239 ─
 ▶ 🐧 vt-ubuntu 🎈_ at its 2G floor ───────────────────────────────── 192.168.123.239 ─
 ▶ 🐧 vt-ubuntu 🎈- ───────────────────────────────────────────────── 192.168.123.239 ─
```

- `↑` / `↓` — virtui just grew or shrank the guest; shown for 10 s.
- `‖` (yellow) — the guest has memory to spare, but virtui is holding it: the guest swapped
  recently, or it just booted or was just resized and its figures are still settling.
- `▲` (red) — the guest wants more memory and is already at the maximum its definition allows.
  virtui can't help here, but you can: the memory menu's max-memory item, or a bigger `<memory>`.
- `_` — the guest is idle and as small as virtui will make it.
- `-` — nothing to do. `x` — you switched ballooning off for this VM (memory menu).

On a narrow terminal the words are cut short; the log pane gets each change in full.

A running VM whose balloon reports swap counters has a `SWAP` row under its RAM bar. It reads
in two halves, like the CPU and RAM rows above it:

```
    RAM: 50%    4G ########---------  7.9G │  16%  5.1G ##---------------   32G
   SWAP: 43%  1.8G #######----------    4G │       3M/s ##-------------- ↕ 1.8G
   SWAP:  -        -----------------       │        0/s ---------------- ↕    0
```

- **left — how full the guest's swap device is.** 1.8 GiB parked on a 4 GiB device above.
  Read it against the RAM bar directly above: that is the memory this guest wanted and did
  not get. It needs the guest agent (see below); `-` means this guest could not be asked,
  which is not the same as an empty swap device.
- **right — what that swapping costs the host,** since the guest's swap writes are writes to
  your disk: how fast pages are going out right now, then `↕` the total traffic in both
  directions since the guest booted. The rate drops back to `0/s` once the guest stops
  swapping, and the `SWAP` label turns yellow while it is non-zero.

The row itself stays whether or not the guest is swapping, so the VMs below it don't shift
around. A guest that reports no swap counters at all gets no row.

**To see the level,** virtui has to ask the guest, which needs two things:

1. `qemu-guest-agent` running in the guest — the same package the ballooning section asks for.
2. The VM's definition saying which OS it runs. virtui only asks a guest declared as Linux,
   because the level comes from the guest's `/proc/meminfo`. virt-manager and
   `virt-install --os-variant` write that declaration; a hand-written domain XML often does
   not, and `virsh metadata <vm> --uri http://libosinfo.org/xmlns/libvirt/domain/1.0` shows
   whether yours has it (`virsh edit <vm>` is where you add one).

The marker left of each VM's name is the family your definition declares — only 🐧 gets
asked for a swap level:

| | | | | | |
|---|---|---|---|---|---|
| 🐧 Linux | 🪟 Windows | 😈 FreeBSD | 🐡 OpenBSD | 🚩 NetBSD | 🐉 DragonFly BSD |
| 🍎 macOS | 🌞 Solaris | 💡 illumos | 🍃 Haiku | 💾 DOS | 🌐 NetWare |

A dim `?` means the definition names no OS at all — or names one virtui does not know, which
is worth [reporting](https://github.com/mvysny/virtui/issues), since the table covers every
OS libosinfo ships.

Guests that cannot answer — no agent, not declared Linux, or a distro that blocks the
agent's file-read commands — show `-` and are asked again a minute later.

Each disk gets a row too, for a running VM (`d` adds the stopped ones):

```
    vda: 45%   55G #########-----------  122G │   3%  111G #----------------  3.6T
```

- **left — how full the guest has filled the disk:** the filesystems it has mounted from it,
  added up, as the guest's own `df` would say. Asked every 30 seconds; needs
  `qemu-guest-agent`, any OS. `-` means the guest could not be asked (or mounts nothing from
  that disk). A stopped VM leaves it blank: there is no guest to ask.
- **right — what the disk image costs the host:** the space its blocks take on the host disk,
  as `du` counts it, out of that host disk's size. For an overlay on a base image (a VM
  cloned from a shared cloud image), only the overlay's own file: the base is shared and not
  counted here.

The right side well above the left means the image holds blocks the guest no longer uses:
time to `fstrim` in the guest (with `discard='unmap'` on the disk), or compact the image.
The other way round is normal for an overlay, which holds only what the guest has changed
since it was cloned, or for a compressed image.

More info at [VirtIO Memory Ballooning](https://pmhahn.github.io/virtio-balloon/).

## Automatic Balloon inflate/deflate

A running VM with ballooning support is observed, and a decision is made every 2 seconds. If the memory usage goes above 65%, the VM memory is
increased immediately by 30%. This helps if there's a sudden VM memory demand.
If the memory usage goes below 55%, a memory is decreased by 10%, but this only happens every 10 seconds.

In other words, if VM needs memory, the memory is given immediately. Afterwards, the memory is slowly decreased as the usage goes down.

**And separately, whenever the guest writes to its swap device**, virtui gives it the
same +30% — whatever the usage figure says — and then refuses to take memory away from it
for the next minute. Watch the SWAP row (above): a non-zero rate on the right is what
drives both.

This matters because a swapping guest *looks* like a guest with memory to spare. Pages
moved out to disk count as available memory again, so the usage figure above drops exactly
when the guest is short — it can sit unmoved at 55% while gigabytes go to disk. Left to
that figure alone a VM under load is never grown, and may even be shrunk while it swaps.

Two things to expect from it. A burst usually takes a few rounds to absorb, so the VM can
end up larger than it finally needs; the memory comes back over the following couple of
minutes as the ordinary shrink unwinds it. And a guest that writes to swap *continuously*
for reasons more memory cannot fix — a container or systemd slice with its own memory
limit inside the VM — will be grown to its configured maximum and stay there. If that is
your guest, turn ballooning off for that VM with `mb`.

The two triggers, the floor and whether a connection's VMs are ballooned at all are set in
`~/.config/virtui/config.toml`. Every key is
optional, and these are the defaults:

```toml
[ballooning]
raise_at_percent = 65   # grow a guest at or above this memory use, in percent
shrink_at_percent = 55  # shrink it at or below this; must stay below raise_at_percent
min_actual_gib = 8      # never shrink below this, in GiB; a VM with less than twice this
                        # floors at half its configured maximum instead

[connections.system]    # the system-wide VMs
ballooning = true       # false: they start with automatic ballooning off

[connections.session]   # your own VMs
ballooning = true
```

`m` still turns ballooning on or off for one VM, until virtui exits.

virtui reads the first of `$XDG_CONFIG_HOME/virtui/config.toml` (`~/.config` when unset) and
`virtui/config.toml` under each `$XDG_CONFIG_DIRS` directory (`/etc/xdg` when unset); nothing
is merged. The file is read once, at startup. A mistake in it (a misspelled key, a wrong type,
a value out of range) stops virtui before the screen opens, naming the file and the key.

The rest is still set in source. Each decision above is a small class in
`lib/virt/ballooning_vm/`, documented next to its value: the swap rate that counts as
swapping in `SwapOutRaiseVoter` and `SwapOutShrinkVetoer`, the quiet-period lengths in the
latter and in `BackOffShrinkVetoer`. How far each change moves the memory — the 30% and the
10% — is set in `Virt::BallooningVM` (`lib/virt/ballooning_vm.rb`), which is what runs them all.

## Guest Configuration

The most important setting is the guest Linux swappiness parameter. It's a value 0..100;
A higher value increases swapping, while a lower value reduces it.
Default value: 60 on most systems, meaning swap is used when RAM usage is around 40%.
This allows for bigger disk caches which improve system performance.
On guest OS however you don't need disk caches (the host OS caches qcow2 writes),
and you should prevent swapping unless absolutely necessary. The best way is to:

1. Set swappiness to 1 on guest: `echo 'vm.swappiness=1' | sudo tee /etc/sysctl.d/99-swappiness.conf`
2. Still have a swap file, to deal with sudden memory usage spikes.

# Security

## VMs on one network can take each other's addresses

On a libvirt network such as `default`, a VM with root in its guest can add another VM's address
to its own interface and announce it. The host then sends that address's traffic to it: your
`ssh 192.168.122.5` reaches the wrong VM, and so does everything the host forwards there.
libvirt's `clean-traffic` filter stops it, but only on an interface that has the filter with an
`IP` parameter of its own, and only for the VM it is on. A VM's address is safe when every
*other* port of its bridge is pinned.

`M` → Health check judges each interface and each bridge:

- `!` on the interface: no address filter, a filter without an `IP`, an `IP` that is not the
  VM's own (a clone's), or an `IP` another VM is pinned to too
- `!` on the bridge: the VMs, running or not, and the ports that can still take this VM's address
- `✗` on the address: the host already sends its traffic to another MAC. Find out what you have
  been talking to.

Its Fix button pins the interface, at once and with no restart: it reserves the VM's current
address in the network's DHCP, so the VM keeps it, then adds the filter. By hand:

```
virsh -q net-update default add ip-dhcp-host "<host mac='52:54:00:85:92:44' ip='192.168.122.5'/>" --live --config
virsh -q dumpxml --inactive VM --xpath '//devices/interface' > interface.xml
# add, inside <interface>:
#   <filterref filter='clean-traffic'><parameter name='IP' value='192.168.122.5'/></filterref>
virsh -q update-device VM interface.xml --live --config
```

What the VM gives up: the filter lets through IPv4 and ARP only, and only from that address. The
VM loses IPv6; containers or VMs bridged inside it, with MACs of their own, lose their network;
an address set inside the guest by hand is dropped. The filter's definitions come in
`libvirt-daemon-config-nwfilter`.

A clone of a pinned VM, made with `virt-clone` or virt-manager's Clone, gets a new MAC but keeps
the filter, pinned to the original's address. DHCP gives the clone another address, which its
filter drops: the clone has no network, yet can take the original's address. Health check the
clone: its Fix pins it to its own address.

## Other users' VMs on virbr0

QEMU's `qemu-bridge-helper` lets a user who is not root attach a VM of their own libvirt session
(`qemu:///session`) to any bridge `/etc/qemu/bridge.conf` allows. Fedora installs the helper
setuid root and allows `virbr0`, the bridge of libvirt's `default` network. So any local account,
another user's or a compromised service's, can put a port on the bridge your system VMs use, and
no filter covers it: from there it can take their addresses, and answer their DHCP as their
gateway. It needs neither the `libvirt` group nor a VM.

Check your host:

```
cat /etc/qemu/bridge.conf
ls -l /usr/libexec/qemu-bridge-helper /usr/lib/qemu/qemu-bridge-helper 2>/dev/null
```

An `allow` line for the bridge, or `allow all`, together with the helper's setuid `s`
(`-rwsr-xr-x`), means any local user can join the bridge. Comment the line out:

```
sudo sed -i 's/^allow virbr0/#allow virbr0/' /etc/qemu/bridge.conf
```

Fedora marks the file `%config(noreplace)`, so updates keep your change. The cost: a session VM
set up on `virbr0` no longer gets onto it, and has to use user-mode networking, the session
default. The health check warns on each bridge the helper lets anyone join, and names the ports
on a bridge that are no system VM's.

## Bridged VMs

A VM bridged to your LAN (an interface on a bridge such as `br0`, or a libvirt network in `bridge`
mode) is a machine on that LAN like any other: every machine there can take its address, and no
filter on this host reaches them. The health check only notes it. If the VM's address is fixed,
by a reservation on your router or a static address, you can still pin it by hand as above, which
stops this VM from taking others' addresses.

# Developing

If you're on Ubuntu's system-wide (apt) Ruby, first point Bundler at your home directory
so `bundle install` doesn't need root (see [Setup](#setup)):
```
$ bundle config set --local path ~/.gem
$ bundle install
```

Run the whole gate — tests, lint and the design-doc checks — via:
```
$ bundle exec rake
```
Just the tests: `bundle exec rake spec`. Contributor orientation is in `AGENTS.md`; the
design rationale under `design/`.

# Future plans

- `+-` increases/shrinks active memory by 10% and disables automatic ballooning
- Add [libvirt](https://ruby.libvirt.org/) client instead of shelling out to `virsh`: blocked by
  [bug #1](https://github.com/mvysny/virtui/issues/1). See `design/decisions.md` `D_virsh_cli`.

