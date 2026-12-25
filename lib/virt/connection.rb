# frozen_string_literal: true

require 'etc'

module Virt
  # Which libvirt `virsh` reached, and whether that leaves the host's system-wide VMs out.
  # libvirt keeps those (`qemu:///system`) apart from each user's own (`qemu:///session`), and
  # one connection sees one of the two; which one plain `virsh` picks depends on the distro
  # (design/research.md R_libvirt_default_uri).
  #
  #   Connection.read(runner).warning   # => "Showing only your own VMs (qemu:///session), …"
  #
  # @!attribute [r] uri
  #   @return [String] the connection's URI, e.g. `qemu:///system`
  # @!attribute [r] libvirt_group
  #   @return [Boolean] whether this process runs with the `libvirt` group, which lets a user
  #     manage the system-wide VMs
  class Connection < Data.define(:uri, :libvirt_group)
    # The group's name on Debian, Ubuntu and Fedora alike.
    # @return [String]
    GROUP = 'libvirt'

    # @param runner [VirshSpawn, VirshSession] transport to ask through
    # @return [Connection]
    # @raise [RuntimeError] if `virsh` cannot connect
    def self.read(runner)
      new(uri: runner.query('uri').strip, libvirt_group: libvirt_group?)
    end

    # The process's own groups, not `/etc/group`'s: a `usermod` counts only from the next login.
    # @param name [String] the group; the specs pass their own
    # @return [Boolean] whether this process runs with it; `false` when the host has no such group
    def self.libvirt_group?(name = GROUP)
      Process.groups.include?(Etc.getgrnam(name).gid)
    rescue ArgumentError
      false # no such group on this host
    end

    # @return [Boolean] whether this is a user's own libvirt rather than the system-wide one
    def session? = uri.match?(%r{/session(\?|\z)})

    # Goes by the URI, not by the group: a member still gets the session one on Fedora, and root
    # needs no group. The group only decides the advice.
    #
    # @return [String, nil] that the system-wide VMs are not shown, and what to do about it;
    #   `nil` when they are
    def warning
      return unless session?

      join = "add yourself to the '#{GROUP}' group (sudo usermod -aG #{GROUP} $USER), log out and in, then "
      "Showing only your own VMs (#{uri}), not the system-wide ones. To see those instead, " \
        "#{join unless libvirt_group}put uri_default = \"qemu:///system\" into ~/.config/libvirt/libvirt.conf"
    end
  end
end
