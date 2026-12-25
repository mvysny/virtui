# frozen_string_literal: true

class Config
  # One `[connections.<label>]` table: what holds for every VM of that connection.
  #
  # @!attribute [r] ballooning
  #   @return [Boolean] whether its VMs start with automatic ballooning on; `m` still turns it on
  #     or off for one VM
  class Connection < Data.define(:ballooning)
    # @param ballooning [Boolean]
    def initialize(ballooning: true) = super
  end
end
