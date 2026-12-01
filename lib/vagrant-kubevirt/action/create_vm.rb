module VagrantPlugins
  module Kubevirt
    module Action
      class CreateVm
        def initialize(app, _env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          client = Client.for(machine)
          networks = env[:kubevirt_networks] || Networks.new(machine, client, ui: env[:ui])
          spec = VmSpec.new(machine, networks).to_h
          name = spec["metadata"]["name"]

          env[:ui].info(I18n.t("vagrant_kubevirt.creating_vm", name: name, namespace: client.namespace))
          if client.get_json("virtualmachines", name)
            # A leftover from an interrupted run (Vagrant lost its id): adopt only our own.
            existing = client.get_json("virtualmachines", name)
            if existing.dig("metadata", "labels", VmSpec::MACHINE_LABEL) != machine.name.to_s
              raise Errors::VmFailed, name: name,
                                      detail: "a VirtualMachine of that name already exists and is not this machine's"
            end
            client.apply([spec])
          else
            client.create(spec)
          end
          machine.id = name
          env[:ui].info(I18n.t("vagrant_kubevirt.vm_created", name: name))
          @app.call(env)
        end
      end

      class StartVm
        def initialize(app, _env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          env[:ui].info(I18n.t("vagrant_kubevirt.starting_vm", name: machine.id))
          Client.for(machine).patch("virtualmachines", machine.id, { "spec" => { "runStrategy" => "Always" } })
          @app.call(env)
        end
      end

      class StopVm
        def initialize(app, _env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          client = Client.for(machine)
          if machine.state.id != :stopped
            env[:ui].info(I18n.t("vagrant_kubevirt.stopping_vm", name: machine.id))
            client.patch("virtualmachines", machine.id, { "spec" => { "runStrategy" => "Halted" } })
            client.wait_until("#{machine.id} to stop", timeout: machine.provider_config.delete_timeout) do
              client.get_json("virtualmachineinstances", machine.id).nil?
            end
          end
          @app.call(env)
        end
      end

      class DestroyVm
        def initialize(app, _env)
          @app = app
        end

        # The VM's dataVolumeTemplates are owned by it, so the cloned disk is garbage-collected
        # with it. Waits until the VM is gone so that CleanupNetworks sees it no longer uses
        # its networks.
        def call(env)
          machine = env[:machine]
          client = Client.for(machine)
          env[:ui].info(I18n.t("vagrant_kubevirt.destroying_vm", name: machine.id))
          client.delete("virtualmachines", machine.id)
          client.wait_until("#{machine.id} to be deleted", timeout: machine.provider_config.delete_timeout) do
            client.get_json("virtualmachines", machine.id).nil?
          end
          machine.id = nil
          @app.call(env)
        end
      end

      class WaitForRunning
        def initialize(app, _env)
          @app = app
        end

        def call(env)
          machine = env[:machine]
          client = Client.for(machine)
          env[:ui].info(I18n.t("vagrant_kubevirt.waiting_for_vmi"))
          reader = ReadState.new(nil, env)
          client.wait_until("#{machine.id} to run", timeout: machine.provider_config.running_timeout,
                                                    interval: 5) do
            state, detail = reader.read_state(machine)
            if state == :error
              raise Errors::VmFailed, name: machine.id, detail: detail
            end
            [state == :running, "last state: #{state} #{detail}"]
          end
          vmi = client.get_json("virtualmachineinstances", machine.id) || {}
          env[:ui].info(I18n.t("vagrant_kubevirt.vmi_running", node: vmi.dig("status", "nodeName")))
          @app.call(env)
        end
      end

      # After provisioning: apply kubevirt.ready_labels to the VM template (so every later boot
      # carries them) and, best effort, to the running launcher pod. A restricted account
      # without pod patch gets the labels at the next boot instead.
      class MarkReady
        def initialize(app, _env)
          @app = app
        end

        def call(env)
          @app.call(env)
          machine = env[:machine]
          labels = machine.provider_config.ready_labels.transform_keys(&:to_s).transform_values(&:to_s)
          return if labels.empty? || machine.id.nil?

          client = Client.for(machine)
          client.patch("virtualmachines", machine.id,
                       { "spec" => { "template" => { "metadata" => { "labels" => labels } } } })
          pairs = labels.map { |k, v| "#{k}=#{v}" }
          _out, _err, status = client.kubectl(["label", "pods", "-l", "vm.kubevirt.io/name=#{machine.id}",
                                               "--overwrite"] + pairs, allow_fail: true)
          suffix = status.success? ? "" : " (from its next boot: no permission to relabel the running pod)"
          env[:ui].info(I18n.t("vagrant_kubevirt.marked_ready", name: machine.id, labels: pairs.join(",")) + suffix)
        end
      end
    end
  end
end
