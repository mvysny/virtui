# Architecture

How the pieces compose — what no single symbol can say and what would be expensive to overturn:
wiring and dependency direction, the lifecycle / threading / data-flow story, the flows a newcomer
needs, where to start reading. **Normative: the code conforms.** Change this file first, then the
code. Not here: why (`decisions.md` — cite the `D_`), what upstream does (`research.md` — cite
the `R_`), one symbol's behaviour (its doc comment), the module map (`AGENTS.md`). Only the
sections with content; the worked example in each is the ruler. Cap 12 KB — over it, research or
doc-comment content has crept in.

---

## Wiring

- Dependencies point down: `lib/ui/` → `lib/virt/` + `lib/system/` → the top-level helpers
  (`Run`, `Cooldown`, `Cancellation`, `ResourceUsage`, `Interpolator`). Nothing under `lib/virt/` or
  `lib/system/` references `UI::`; a presentation choice (a glyph, a colour) is a table in
  `lib/ui/` keyed by the data `Virt::` exposes.
- `bin/virtui` constructs everything once and hands objects in as constructor arguments; the
  only global is `$log`. It loads `Config` first, before the `virsh` session and the screen; a
  `Config::Error` is logged fatal and exits 1. The graph, top down: `UI::AppLayout(cache, ballooning)` →
  `Virt::Ballooning(cache, config.ballooning, config.connections)` → `Virt::Cache(fleet, System::Info)` →
  `Virt::Fleet` → one `Virt::Virsh(runner, guest_sampler, uri)` per `Virt::Connection` → `Virt::GuestSampler(Virt::GuestAgent(runner))` and
  `Virt::VirshSession`.
- Config flows down as data: `Virt::Ballooning` hands its `Config::Ballooning` to each
  `BallooningVM`, which hands each voter its own trigger (`trigger_at:`). Nothing below
  `bin/virtui` sees the whole `Config`.
- `Virt::Fleet` merges the connections into one backend (`D_fleet`). Above it a VM is an opaque id,
  `system / vt-ubuntu`; below it, the bare name libvirt knows. Only `Fleet` takes an id apart, and
  `Fleet.split` is what shows the label or finds its config table. A connection that fails loses
  its own VMs until it answers; the tick fails only when all of them do. Each connection's polled
  reads go through its `Fleet::Lane`, which gives up on one that hangs.
- The backend is a role, not a class: `Virt::Fleet`, `Virt::Virsh` and `Virt::VMEmulator` answer the same calls
  (`domain_data`, `guest_os`, `guest_swap`, `guest_fs_usage`, `ip_address`, `domain_config`, `set_actual`, the
  power commands), so
  demo mode and most specs run the whole stack over the emulator with nothing faked apart.
  Demo mode pairs it with `System::Emulator` for the host: the demo's disk images exist
  nowhere, so the real `df` on them would fail.
- Under `Virt::Virsh` sits the *runner* seam — `query` / `sync` / `async`, a subcommand without
  the word `virsh`, splatted one argument per word — with two implementations: the long-lived
  `Virt::VirshSession` serves `query`, `Virt::VirshSpawn` runs `sync` / `async` as one process
  each, and the session falls back to spawning when its child misbehaves. The parsers take a
  fixture parameter, so parser specs bypass the runner entirely. Both are
  given their connection's URI, never left to `virsh`'s default (`R_libvirt_default_uri`).
- `Virt::Cache` is the one thing the UI reads: thread-safe, an immutable `VMCache` per domain
  plus the host figures from `System::Info`. Every per-domain memo of a backend read (the
  guest-OS lookup, the 30 s guest filesystem usage, the once-per-boot SysRq mask) lives here, on the timer thread's side of the seam, never on `Virsh`.
- Every subprocess goes through `Run` as argv. `Virt::Ballooning` acts on a VM only through
  `Virt::Cache#set_actual`, which validates against the VM's limits before delegating to
  `Virsh#set_actual`; the UI's memory keys take the same path.

## Threads

Two long-lived threads and one hand-off, plus short-lived workers. The **timer thread** (`Concurrent::TimerTask`, 2 s fixed rate, in
`bin/virtui`) owns every backend and host read: `Virt::Cache#update` runs the fleet `domstats`,
the guest-OS lookup for a domain not seen before, one swap-level read per running Linux guest
(three `qemu-agent-command` RPCs into a guest that may be sick), a filesystem read per running
guest every 30 s, then the host's `/proc` and
`df`. The backend reads run one at a time on a short-lived worker of the connection's `Fleet::Lane`,
which the timer thread waits for up to 8 s, so a libvirt that hangs does not take the thread with it.
It arms guest mem-stat collection through `Run.async` on every not-running → running
transition. When the cache is rebuilt it submits one block to tuile's `screen.event_queue`. The
**UI thread** (tuile's event loop) runs that block — `Virt::Ballooning#update`, then
`UI::AppLayout#update_data` — and every keypress. Keys reach the backend too, for the power
and memory commands, but only through `sync` / `async`, which spawn their own process; nothing
on the UI thread calls `query`. That is the reason for the split: `Virt::VirshSession`
serialises reads behind one mutex and one child, so a read from the UI thread would block the
screen on a slow guest. A key that needs a *read* hands it to a **background task**
(`UI::BackgroundTask`): a worker thread behind a modal progress dialog, reading through a
spawned process — never the session, whose mutex would queue it behind the tick's guest-agent
RPCs — and submitting its result to the UI thread the same way. ESC cancels the task's
`Cancellation`, which the worker checks between steps and `Run.sync` honours by stopping its
child (`D_background_task`). The objects several threads touch are `Virt::Cache` (readers get
immutable snapshots), a task's `Cancellation`, and `Cooldown` values (the session's read
deadline; all others are UI-thread-confined).

## Flows

**A tick** (every 2 s):

1. The `TimerTask` fires on the timer thread → `Virt::Cache#update`.
2. `Virsh#domain_data` → one `virsh domstats` through the session → a `DomainData` per domain.
3. Per domain: `guest_os` from the memo or one `virsh metadata` read; if running and declared
   Linux, `Virsh#guest_swap` → `GuestSampler#swap` → `GuestAgent#swap` (open / read / close
   of the guest's `/proc/meminfo`), or `nil` when the guest is written off or the read fails.
   If running and its last good filesystem read is over 30 s old, `Virsh#guest_fs_usage` →
   `GuestSampler#fs_usage` → `GuestAgent#fs_usage` (`guest-ping`, then `virsh guestinfo
   --filesystem`); otherwise the last read is carried over.
   If running, `Virsh#ip_address` → `virsh domifaddr --source lease`, then `--source arp` if
   the lease table is empty.
   One of these that fails is logged and blanks that VM's figures for the tick.
   `VMCache.diff` derives CPU usage, swap-out rate and balloon-data age from the previous entry.
4. `System::Info` reads host memory and CPU, and `df` for every qcow2 file the fleet uses.
5. `screen.event_queue.submit { ballooning.update; layout.update_data }` — the hand-off.
6. On the UI thread, `Virt::Ballooning#update` runs one `BallooningVM#update` per domain: each
   voter and vetoer `observe`s the `VMCache`, the three rules decide, and a move goes
   `Cache#set_actual` → `Virsh#set_actual` → `runner.sync('setmem', …)` → a spawned process.
   `AppLayout#update_data` refreshes the panes; dirty components repaint.

**A power key** (UI thread only):

1. `UI::VMPane#handle_key?` sees `p` and opens `UI::VMPane::PowerPickerDialog` for the selected
   VM; the user picks a letter.
2. `@virt_cache.virt.start(name)` → `Virsh#start` → `runner.async('start', name)` →
   `VirshSpawn#async` → `Run.async`: a process of its own, failure logged rather than raised.
3. Nothing on screen changes until the next tick's `domstats` reports the new state.

**An info key** (UI thread, then a worker):

1. `UI::VMPane#handle_key?` sees `i`; `UI::VMInfoDialog.start` starts a `UI::BackgroundTask` and
   the progress dialog opens.
2. On the worker, `Virsh#domain_config` → `runner.sync('dumpxml', name)`, a process of its own
   even though it is a read → `Virt::DomainConfig.from_xml`.
3. Back on the UI thread, `UI::VMInfoDialog.new(config, disk_stats).open` with the disk capacities
   from `Virt::Cache`; the dialog is a snapshot and follows no later tick.

**A guest that cannot answer** (timer thread):

1. `GuestAgent#swap` raises `GuestAgent::Unavailable` for a phrasing in `EXPECTED_FAILURES`,
   anything else for a reply it does not understand.
2. `GuestSampler` counts a strike for that read and answers `nil`; on the third it arms a 60 s `Cooldown`
   write-off, logging `debug` for an expected failure and `warn` once otherwise.
3. The `VMCache` carries `guest_swap: nil` or `guest_fs_usage: nil`; the SWAP or disk row
   draws a dashed guest cell with a `-`.
4. `Cache#update` calls `forget_guest` for a domain it sees not running, so shutdown strikes
   do not greet the next boot.

## Where to start reading

`bin/virtui` — eighty lines that construct every object and show the whole dependency graph and
both threads — then `Virt::Cache` for the data model everything else reads, then
`Virt::BallooningVM#update` for the control loop.

## What is deliberately absent

- **No ruby-libvirt binding** — every backend call is a `virsh` process or REPL (`D_virsh_cli`).
- **No agent shipped into the guest, and no `guest-exec`** — the polled guest channel only reads
  (`D_guest_swap_level`, `D_no_force_drain`).
- **No per-VM `virsh` sessions or circuit breakers** — one child serves a connection
  (`D_virsh_session`).
- **No swap drain** — parked swap is left to demand paging (`D_no_force_drain`).
