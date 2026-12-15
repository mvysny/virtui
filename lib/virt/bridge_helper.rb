# frozen_string_literal: true

module Virt
  # Whether QEMU's `qemu-bridge-helper` lets any local user plug a port of their own into a
  # bridge: it runs with `CAP_NET_ADMIN` for everyone, and `/etc/qemu/bridge.conf` allows the
  # bridge. Stock Fedora does both for `virbr0`:
  #
  #   helper = BridgeHelper.read
  #   helper.open_to_all?('virbr0')   # => true
  #
  # Such a port can take any address on the bridge (design/research.md R_qemu_bridge_helper).
  #
  # == Implementation details
  #
  # The rules are the helper's own: `allow` or `deny` a bridge or `all`, `deny` wins, nothing is
  # allowed by default, and an `include` that cannot be read is skipped. The helper reads them
  # as its caller, so a file only some users may read is judged here as the user running virtui.
  #
  # @!attribute [r] path
  #   @return [String] the helper
  # @!attribute [r] escalates
  #   @return [Boolean] whether any local user who runs it gets `CAP_NET_ADMIN`: executable by
  #     all, and setuid root or holding the capability
  # @!attribute [r] allowed
  #   @return [Array<String>] the bridges `allow` names; `all` for every one
  # @!attribute [r] denied
  #   @return [Array<String>] the bridges `deny` names; `all` for every one
  class BridgeHelper < Data.define(:path, :escalates, :allowed, :denied)
    # The helper's rules: its `DEFAULT_ACL_FILE` on every distro's build.
    # @return [String]
    CONFIG = '/etc/qemu/bridge.conf'

    # Where distros install it: Fedora, then Debian and Ubuntu.
    # @return [Array<String>]
    PATHS = %w[/usr/libexec/qemu-bridge-helper /usr/lib/qemu/qemu-bridge-helper].freeze

    # The installed helper and the rules it would apply.
    #
    # @param paths [Array<String>] where to look for the helper
    # @param config [String] its rules
    # @return [BridgeHelper, nil] `nil` when no helper is installed
    def self.read(paths: PATHS, config: CONFIG)
      path = paths.find { File.file?(_1) } or return nil
      stat = File.stat(path)
      escalates = stat.mode.anybits?(0o001) && ((stat.setuid? && stat.uid.zero?) || capable?(path))
      allowed, denied = rules(config, ->(file) { File.read(file) })
      new(path: path, escalates: escalates, allowed: allowed, denied: denied)
    end

    # Parses the helper's rules as it does, following `include`.
    #
    #   BridgeHelper.rules('/etc/qemu/bridge.conf', ->(path) { File.read(path) })
    #   # => [["virbr0"], []]
    #
    # A line the helper rejects ends its file there; in the top file it makes the helper refuse
    # every bridge.
    #
    # @param config [String] the top file
    # @param read_file [#call] path → its contents, `String`; raises `SystemCallError` when it
    #   cannot be read
    # @return [Array(Array<String>, Array<String>)] the allowed bridges and the denied ones
    def self.rules(config, read_file)
      allowed = []
      denied = []
      return [[], []] unless parse(config, read_file, allowed, denied)

      [allowed, denied]
    rescue SystemCallError
      # The helper refuses every bridge when its top file is missing.
      [[], []]
    end

    # @param file [String]
    # @param read_file [#call] see {.rules}
    # @param allowed [Array<String>] grows with each `allow`
    # @param denied [Array<String>] grows with each `deny`
    # @return [Boolean] whether the helper accepts every line of the file
    private_class_method def self.parse(file, read_file, allowed, denied)
      read_file.call(file).each_line do |line|
        line = line.strip
        next if line.empty? || line.start_with?('#')

        command, argument = line.split(/[ \t]/, 2)
        argument = argument&.strip
        return false if argument.nil?

        case command
        when 'allow' then allowed << argument
        when 'deny' then denied << argument
        when 'include'
          begin
            parse(argument, read_file, allowed, denied)
          rescue SystemCallError
            next
          end
        else return false
        end
      end
      true
    end

    # @param path [String] the helper
    # @return [Boolean] whether a file capability gives it `CAP_NET_ADMIN`; `false` without
    #   `getcap` to ask
    private_class_method def self.capable?(path)
      return false unless ENV.fetch('PATH', '').split(File::PATH_SEPARATOR).any? { File.executable?("#{_1}/getcap") }

      Run.sync('getcap', path).include?('cap_net_admin')
    end

    # Whether the helper would put a port on `bridge`.
    # @param bridge [String]
    # @return [Boolean]
    def allows?(bridge) = !denied.intersect?(['all', bridge]) && allowed.intersect?(['all', bridge])

    # Whether any local user can put a port of their own on `bridge`.
    # @param bridge [String]
    # @return [Boolean]
    def open_to_all?(bridge) = escalates && allows?(bridge)
  end
end
