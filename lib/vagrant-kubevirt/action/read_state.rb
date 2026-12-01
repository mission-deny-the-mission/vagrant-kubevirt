require "log4r"

module VagrantPlugins
  module Kubevirt
    module Action
      # Reads the VirtualMachine and its instance into env[:machine_state_id]:
      # :not_created, :starting, :running, :stopping, :stopped, :terminating or :error.
      class ReadState
        ERROR_STATUSES = %w[CrashLoopBackOff ErrorUnschedulable ErrImagePull ImagePullBackOff
                            ErrorPvcNotFound ErrorDataVolumeNotFound DataVolumeError Unknown].freeze

        def initialize(app, _env)
          @app = app
          @logger = Log4r::Logger.new("vagrant_kubevirt::action::read_state")
        end

        def call(env)
          env[:machine_state_id], env[:machine_state_detail] = read_state(env[:machine])
          @app.call(env)
        end

        def read_state(machine)
          return [:not_created, nil] if machine.id.nil?

          client = Client.for(machine)
          vm = client.get_json("virtualmachines", machine.id)
          if vm.nil?
            machine.id = nil
            return [:not_created, nil]
          end
          return [:terminating, nil] if vm.dig("metadata", "deletionTimestamp")

          status = vm.dig("status", "printableStatus").to_s
          return [:error, status] if ERROR_STATUSES.include?(status)

          case status
          when "Stopped" then return [:stopped, nil]
          when "Stopping" then return [:stopping, nil]
          when "Terminating" then return [:terminating, nil]
          end

          vmi = client.get_json("virtualmachineinstances", machine.id)
          return [:starting, status] if vmi.nil?
          ready = Array(vmi.dig("status", "conditions")).any? { |c| c["type"] == "Ready" && c["status"] == "True" }
          return [:running, nil] if vmi.dig("status", "phase") == "Running" && ready
          return [:stopped, nil] if %w[Succeeded Failed].include?(vmi.dig("status", "phase")) &&
                                    vm.dig("spec", "runStrategy") == "Halted"
          [:starting, status]
        end
      end
    end
  end
end
