require "vagrant"

module VagrantPlugins
  module Kubevirt
    module Errors
      class VagrantKubevirtError < Vagrant::Errors::VagrantError
        error_namespace("vagrant_kubevirt.errors")
      end

      class KubectlError < VagrantKubevirtError
        error_key(:kubectl_error)
      end

      class ToolMissing < VagrantKubevirtError
        error_key(:tool_missing)
      end

      class NetworkConfigError < VagrantKubevirtError
        error_key(:network_config)
      end

      class NetworkConflict < VagrantKubevirtError
        error_key(:network_conflict)
      end

      class WaitTimeout < VagrantKubevirtError
        error_key(:wait_timeout)
      end

      class VmFailed < VagrantKubevirtError
        error_key(:vm_failed)
      end
    end
  end
end
