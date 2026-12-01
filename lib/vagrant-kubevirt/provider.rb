require "vagrant"

module VagrantPlugins
  module Kubevirt
    class Provider < Vagrant.plugin("2", :provider)
      def initialize(machine)
        @machine = machine
      end

      def action(name)
        action_method = "action_#{name}"
        return Action.send(action_method) if Action.respond_to?(action_method)
        nil
      end

      # SSH goes through the KubeVirt API (virtctl port-forward --stdio as the ProxyCommand), so
      # the host only needs API access: no Service, NodePort or route to the pod network.
      def ssh_info
        return nil unless state.id == :running
        client = Client.for(@machine)
        {
          host: VmSpec.vm_name(@machine),
          port: 22,
          proxy_command: client.ssh_proxy_command(VmSpec.vm_name(@machine))
        }
      end

      def state
        env = @machine.action("read_state", lock: false)
        state_id = env[:machine_state_id] || :not_created
        short = I18n.t("vagrant_kubevirt.states.short_#{state_id}")
        long = I18n.t("vagrant_kubevirt.states.long_#{state_id}", detail: env[:machine_state_detail].to_s)
        Vagrant::MachineState.new(state_id, short, long)
      end

      def to_s
        id = @machine.id.nil? ? "new" : @machine.id
        "KubeVirt (#{id})"
      end
    end
  end
end
