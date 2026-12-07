# frozen_string_literal: true

# Start coverage before requiring the library, so its load is measured. Set COVERAGE=0
# to skip (e.g. when running a single file and the sub-100% summary would just be noise).
unless ENV['COVERAGE'] == '0'
  require 'simplecov'
  SimpleCov.start do
    enable_coverage :branch
    add_filter '/spec/'
    # Namespace-only modules and the entry point hold no branches worth covering.
    add_filter %r{/lib/(virtui|ui|virt|system|interpolator)\.rb$}
  end
end

require 'tmpdir'
require 'tty-logger'
require 'virtui'

RSpec.configure do |config|
  config.expect_with :minitest
  # A fresh, empty {State} directory per example: hiding a pane saves, and that must neither
  # reach the developer's own ~/.local/state nor leak into the next example's layout.
  config.around do |example|
    Dir.mktmpdir('virtui-state') do |dir|
      original = ENV.fetch('XDG_STATE_HOME', nil)
      ENV['XDG_STATE_HOME'] = dir
      example.run
    ensure
      ENV['XDG_STATE_HOME'] = original
    end
  end
end

# Every Screen.fake starts with VirTUI's theme, so components can read custom tokens.
Tuile::ThemeDef.default = UI::Theme::THEME_DEF

# The uptime-clock counterpart to Timecop, for specs that need a {Cooldown} to lapse.
# Cooldowns are measured on {Cooldown.now} — uptime, deliberately not wall time (see
# design/decisions.md D_cooldown_monotonic) — which is exactly the clock Timecop does not move.
module Uptime
  # Runs `block` with {Cooldown}'s clock `seconds` further on, and puts it back afterwards
  # even if the block raises, so a failing example cannot leak the shift into the next one.
  # Nests: an inner travel is measured from the outer one.
  #
  # Single-threaded only. The clock is process-global, so travelling while another thread
  # holds a live {Cooldown} moves that one too — {Virt::VirshSession}'s read deadline being
  # the one in this tree that runs off the calling thread. Those specs wait out a real
  # short `read_timeout` instead, which is what a blocking `wait_readable` needs anyway.
  #
  # @param seconds [Numeric] how far ahead to jump
  # @return [Object] whatever `block` returns
  def self.travel(seconds)
    real = Cooldown.clock
    Cooldown.clock = -> { real.call + seconds }
    yield
  ensure
    Cooldown.clock = real
  end
end

module Helpers
  # Sets a logger to `$log` and returns a {StringIO} which captures logged stuff.
  # @return [StringIO] use {StringIO.string} to get logged stuff
  def self.setup_dummy_logger
    result = StringIO.new
    $log = TTY::Logger.new { |it| it.level = :debug }
    $log.remove_handler :console
    $log.add_handler [:console, { output: result, enable_color: false }]
    result
  end

  # vt-ubuntu's guest files as recorded 2026-10-24, right after its image grew 12 → 14 GiB
  # and `/` was grown into it; pair with `spec/virt/guestinfo_vt-ubuntu.txt`.
  # @return [Hash{String => String}] guest path to contents
  def self.vt_ubuntu_guest_files
    { '/proc/partitions' => File.read('spec/virt/guest_proc_partitions.txt'),
      '/sys/class/block/vda1/start' => "2324480\n",
      '/sys/class/block/vda13/start' => "2048\n",
      '/sys/class/block/vda14/start' => "2099200\n",
      '/sys/class/block/vda15/start' => "2107392\n" }
  end

  # @return [Virt::GuestStorage] vt-ubuntu's recorded disk layout
  def self.vt_ubuntu_storage
    files = vt_ubuntu_guest_files
    Virt::GuestStorage.parse(File.read('spec/virt/guestinfo_vt-ubuntu.txt')) { files.fetch(_1) }
  end

  # vt-ubuntu's guest files as recorded 2026-10-24 with vdc hot-plugged: ext4 on LVM on LUKS
  # without `allow-discards`, mounted at /mnt/hc, and `/` grown to 15 GiB; pair with
  # `spec/virt/guestinfo_vt-ubuntu-luks.txt`.
  # @return [Hash{String => String}] guest path to contents
  def self.vt_ubuntu_luks_guest_files
    vt_ubuntu_guest_files.merge('/proc/partitions' => File.read('spec/virt/guest_proc_partitions_luks.txt'),
                                '/proc/self/mounts' => File.read('spec/virt/guest_mounts.txt'),
                                '/sys/class/block/dm-0/queue/discard_max_bytes' => "0\n",
                                '/sys/class/block/dm-1/queue/discard_max_bytes' => "0\n",
                                '/etc/systemd/system/timers.target.wants/fstrim.timer' => "[Unit]\n")
  end

  # @return [Virt::GuestStorage] vt-ubuntu's recorded disk layout with the LUKS disk
  def self.vt_ubuntu_luks_storage
    files = vt_ubuntu_luks_guest_files
    Virt::GuestStorage.parse(File.read('spec/virt/guestinfo_vt-ubuntu-luks.txt')) { files.fetch(_1) }
  end

  # vt-fedora's guest files as its agent read them 2026-12-07, fresh from Fedora 45 Cloud:
  # `/`, `/boot`, `/home` and `/var` are btrfs subvolumes of vda3 mounted `discard=async`, the
  # ESP is vfat; pair with `spec/virt/guestinfo_vt-fedora.txt`. Its SELinux keeps the agent
  # out of `/etc/systemd`, so a spec refuses `Virt::Health::TRIM_TIMER` rather than list it.
  # @return [Hash{String => String}] guest path to contents
  def self.vt_fedora_guest_files
    { '/proc/partitions' => File.read('spec/virt/guest_proc_partitions_fedora.txt'),
      '/proc/self/mounts' => File.read('spec/virt/guest_mounts_fedora.txt'),
      '/sys/class/block/vda1/start' => "2048\n",
      '/sys/class/block/vda2/start' => "6144\n",
      '/sys/class/block/vda3/start' => "210944\n" }
  end

  # @return [Virt::GuestStorage] vt-fedora's recorded disk layout
  def self.vt_fedora_storage
    files = vt_fedora_guest_files
    Virt::GuestStorage.parse(File.read('spec/virt/guestinfo_vt-fedora.txt')) { files.fetch(_1) }
  end
end

# Mounts `component` at `rect` under a {Tuile::Component::Layout::Absolute} holder, the
# one way a spec sizes a component: `rect=` raises outside the parent's `relayout`, and
# straight onto `screen.content` the pane would hand it the whole screen. A second call
# on the same component moves it within its holder.
#
# @param component [Tuile::Component]
# @param rect [Tuile::Rect]
# @return [Tuile::Component] `component`, settled
def mount_at(component, rect)
  if component.parent.nil?
    holder = Tuile::Component::Layout::Absolute.new
    holder.add(component, rect)
    Tuile::Screen.instance.content = holder
  else
    component.parent.constrain(component, rect)
  end
  Tuile::Screen.instance.flush_layout
  component
end

# Renders every row of `list` as it paints them — its renderer at its own text width — with
# the styling stripped.
#
# @param list [Tuile::Component::List]
# @return [Array<String>] one plain-text row per item
def list_rows(list)
  width = list.send(:text_width)
  list.items.map { |item| Tuile::StyledString.parse(list.renderer.call(item, width).to_s).to_s }
end
