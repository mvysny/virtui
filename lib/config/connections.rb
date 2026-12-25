# frozen_string_literal: true

class Config
  # The `[connections]` table: settings per libvirt connection, by the label its VMs are shown
  # under ({Virt::Connection#label}).
  #
  # @!attribute [r] system
  #   @return [Config::Connection] `[connections.system]`, the host's system-wide VMs
  # @!attribute [r] session
  #   @return [Config::Connection] `[connections.session]`, the user's own VMs
  class Connections < Data.define(:system, :session)
    # @param system [Config::Connection]
    # @param session [Config::Connection]
    def initialize(system: Connection.new, session: Connection.new) = super

    # @param label [String, nil] a connection's label; `nil` for a demo VM, which has none
    # @return [Config::Connection] the defaults for a label with no table
    def of(label) = to_h.fetch(label&.to_sym) { Connection.new }
  end
end
