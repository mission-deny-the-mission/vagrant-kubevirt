require "pathname"

require "vagrant-kubevirt/plugin"

module VagrantPlugins
  module Kubevirt
    lib_path = Pathname.new(File.expand_path("../vagrant-kubevirt", __FILE__))
    autoload :Action, lib_path.join("action")
    autoload :Client, lib_path.join("client")
    autoload :Errors, lib_path.join("errors")
    autoload :Networks, lib_path.join("networks")
    autoload :VmSpec, lib_path.join("vm_spec")

    # This returns the path to the source of this plugin.
    #
    # @return [Pathname]
    def self.source_root
      @source_root ||= Pathname.new(File.expand_path("../../", __FILE__))
    end
  end
end
