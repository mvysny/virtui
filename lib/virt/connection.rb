# frozen_string_literal: true

require 'etc'
require 'uri'

module Virt
  # One libvirt to show the VMs of. libvirt keeps a host's system-wide VMs (`qemu:///system`)
  # apart from each user's own (`qemu:///session`), and {.all} picks the ones to open:
  #
  #   Connection.all.map(&:label)   # => ["system", "session"]
  #
  # @!attribute [r] label
  #   @return [String] what its VMs are shown under (see {Fleet}), and its table in the config
  #     file's `[connections]`
  # @!attribute [r] uri
  #   @return [String] what `virsh -c` takes
  class Connection < Data.define(:label, :uri)
    # The group's name on Debian, Ubuntu and Fedora alike.
    # @return [String]
    GROUP = 'libvirt'

    # The connections virtui opens: the system-wide one if the user may, and the user's own if it
    # can hold a VM. `$LIBVIRT_DEFAULT_URI`, when set, is the only one. Logs what it leaves out.
    #
    # Goes by the group and never tries: `virsh` would ask an outsider for a password on the
    # terminal, on top of the screen, and no flag stops it (design/research.md
    # R_libvirt_polkit_prompt).
    #
    # @param env [Hash{String => String}] the environment
    # @param uid [Integer] the effective user; root needs no group, and has no VMs of its own
    # @param member [Boolean] whether the user is in the {GROUP}
    # @return [Array<Connection>] at least one
    def self.all(env = ENV, uid: Process.euid, member: group?)
      only = env['LIBVIRT_DEFAULT_URI'].to_s
      unless only.empty?
        $log.info("LIBVIRT_DEFAULT_URI is set: showing only the VMs of #{only}")
        return [new(label: label_of(only), uri: only)]
      end

      system = new(label: 'system', uri: 'qemu:///system')
      session = new(label: 'session', uri: 'qemu:///session')
      return [system] if uid.zero?
      return [system, *(session if session_vms?(env))] if member

      $log.warn("Not showing the system-wide VMs: your user is not in the '#{GROUP}' group. " \
                "Run `sudo usermod -aG #{GROUP} $USER`, then log out and in")
      [session]
    end

    # The process's own groups, not `/etc/group`'s: a `usermod` counts only from the next login.
    # @param name [String] the group; the specs pass their own
    # @return [Boolean] whether this process runs with it; `false` when the host has no such group
    def self.group?(name = GROUP)
      Process.groups.include?(Etc.getgrnam(name).gid)
    rescue ArgumentError
      false # no such group on this host
    end

    # Whether the user's own libvirt has a VM defined or is running. Asked because connecting to
    # it starts it, and polling would then keep it up for a user who has no VMs there.
    #
    # @param env [Hash{String => String}] the environment
    # @return [Boolean]
    def self.session_vms?(env)
      config = env['XDG_CONFIG_HOME'].to_s
      config = File.join(env.fetch('HOME'), '.config') if config.empty?
      runtime = env['XDG_RUNTIME_DIR'].to_s
      !Dir.glob('libvirt/qemu/*.xml', base: config).empty? ||
        (!runtime.empty? && %w[virtqemud-sock libvirt-sock].any? { File.socket?(File.join(runtime, 'libvirt', _1)) })
    end

    # @param uri [String] e.g. `qemu:///system`, or an alias from `libvirt.conf`
    # @return [String] the host of a remote one, else the last part of its path, else its scheme:
    #   `lxc` for `lxc:///`
    def self.label_of(uri)
      parsed = URI.parse(uri)
      [parsed.host, parsed.path.to_s.split('/').last, parsed.scheme].find { !_1.to_s.empty? }
    end
  end
end
