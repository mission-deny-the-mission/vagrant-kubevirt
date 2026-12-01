module VagrantPlugins
  module Kubevirt
    module Action
      # Creates (or adopts) this machine's lab networks before its VM, which cannot start while a
      # NetworkAttachmentDefinition it references is missing. Leaves the Networks instance in
      # env[:kubevirt_networks] for CreateVm.
      class SetupNetworks
        def initialize(app, _env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          networks = Networks.new(machine, Client.for(machine), ui: env[:ui])
          networks.ensure!(timeout: machine.provider_config.network_timeout)
          env[:kubevirt_networks] = networks
          @app.call(env)
        end
      end

      # After the VM is gone: delete the lab networks this machine used that no other
      # VirtualMachine in the namespace still references.
      class CleanupNetworks
        def initialize(app, _env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          networks = Networks.new(machine, Client.for(machine), ui: env[:ui])
          networks.cleanup!(timeout: machine.provider_config.delete_timeout)
          @app.call(env)
        end
      end
    end
  end
end
