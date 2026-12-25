# Show session VMs and system-wide VMs side by side

**Status:** direction set by Martin 2026-12-25, not built. Came from a Fedora box where
`horda-gateway` runs in `qemu:///session`, and `horda-fedora` and the `vt-*` VMs live in
`qemu:///system`: no setting shows all five, since virtui shows whichever one libvirt `virsh`
defaults to (`R_libvirt_default_uri`).

## Decided

- **Both connections by default**, whatever `virsh` itself defaults to.
- **The process's groups decide on `qemu:///system`:** in `libvirt`, open it; not in it, never try,
  log a warning and show the session VMs only. Trying and falling back is out: `virsh` would ask
  for a password on top of the TUI and hang, and no flag stops it (`R_libvirt_polkit_prompt`).
  Accepted cost: someone let in by a polkit rule of their own, without the group, is not served.

## Proposed, on top

- Root opens `qemu:///system` without the group, and no session.
- `LIBVIRT_DEFAULT_URI`, when set, means that one connection only, as today. The specs and
  `bin/test-vms.sh` use it. `uri_default` in `libvirt.conf` is ignored: the README has been telling
  Fedora users to set it.
- The session is opened only when it can hold a VM (a definition in `~/.config/libvirt/qemu`, or a
  live socket in `$XDG_RUNTIME_DIR/libvirt`), because connecting spawns the user's `virtqemud`.

## Shape

- **A composite backend, `Virt::Fleet`,** holding one `Virt::Virsh` per connection and answering the
  same calls, so `Cache`, `Ballooning` and the UI keep talking to one backend. `domain_data`
  merges the connections; a call naming a VM is routed to its connection under its libvirt name.
- **The key stays an opaque String.** Names are unique per connection only, so a session VM is
  always keyed and shown as `horda-gateway (session)`, and a system VM by its bare name. Always, not
  only on a clash: a key that changed when a namesake appeared could point an open power menu at
  the other VM.
- **The URI goes to every transport:** `VirshSession` takes `uri:` already; `VirshSpawn` must, and
  so must the two `VirshSpawn.new` that `Virsh#initialize` makes. Also `--connect` for `virt-xml`
  and for the commands `Health` prints.
- `volume(path)` and `resize_volume(path)` name no VM, so they gain one to be routed by.
- **One dead connection does not take the other down:** its VMs drop out with an error logged once,
  and it is retried. Both dead raises, as today.
- `Virt::Connection#warning` goes by the group instead of the URI.
- Host figures stay one per host. One more resident `virsh` child, about 5 ms a tick.

Steps: URI through the transports → session fixes below → `Fleet` with specs → `bin/virtui`, README,
`architecture.md`, `D_` entry.

## Wrong today on a session connection, fixable first

- `v` runs `virt-manager --connect qemu:///system`, so a session VM's console does not open.
- The health check fails: `Virsh#host_network` runs `nwfilter-list`, which a session refuses.

## Open questions

- `Q_setmem`: does `setmem` move a session VM's balloon? `domstats` reports it, the write is untried.
  Try it on a `vt-session`, which `bin/test-vms.sh` should build.
- `Q_ubuntu`: both connections on Ubuntu, untried.
- `Q_ballooning_default`: ballooning starts enabled for every VM virtui sees, so on this box it
  would begin to drive `horda-gateway` and `horda-fedora` together. Right?
