# Remote hosts beside this one's VMs

**Status:** seed (2026-12-25), from Martin while the session and system VMs were merged (`D_fleet`):
the user adds a host reached over ssh, gives it a label, and its VMs show as `label / vm`.

`Virt::Fleet` takes any label and URI, so the VM list would work. What does not:

- **Everything read from this host is wrong for the other one's VMs.** `System::Info` (`/proc`, `df`)
  feeds the host half of every row; `Virsh#host_network` reads `/proc/net/arp` and `/sys`. Either a
  `System::Info` per host over ssh, or no host half for remote VMs.
- `Cache#hostinfo` is one host's CPU count, used for every VM's share.
- The ballooning knows nothing of the other host's memory, but it does not look at this one's either.

Sketch of the config, beside what is there now:

```toml
[connections.nas]
uri = "qemu+ssh://root@nas/system"
ballooning = false
```

`Config::Connections` has a member per label, so a label the user makes up needs a Hash there; does
Typemap map one, and still name a misspelled key?

- `Q_ssh_prompt`: a host key or password question from `ssh` would land on top of the screen, as
  polkit's does (`R_libvirt_polkit_prompt`). Is `BatchMode=yes` reachable through a libvirt URI?
- `Q_slow_host`: `Fleet` polls its connections one after the other, so a host that hangs holds up the
  tick for all, for up to `VirshSession::READ_TIMEOUT_SECONDS`. One thread per connection?
- `Q_or_ssh`: the README's answer today is to run virtui on that host over ssh. Is that not enough?
- `Q_ubuntu_both`: not remote, but still open: system and session together were run on Fedora only.
