module VagrantPlugins
  module Kubevirt
    module Action
      # Configures the lab NICs inside the guest with Vagrant's own configure_networks guest
      # capability (the same one VirtualBox/libvirt use): a static address and netmask, no
      # gateway. KubeVirt's DHCP would hand out the same pinned address, but most images only
      # run DHCP on their first NIC, so the lab interfaces would stay down.
      #
      # Interface numbering follows Vagrant's convention: index 0 is the first NIC (the pod
      # network, which stays as the image configured it), lab networks are 1, 2, ...
      class ConfigureNetworks
        def initialize(app, _env)
          @app = app
        end

        def call(env)
          @app.call(env)
          machine = env[:machine]
          return unless machine.provider_config.configure_networks
          return unless machine.guest.capability?(:configure_networks)

          networks = Networks.new(machine, Client.for(machine)).plan.each_with_index.map do |net, index|
            next nil unless net[:ip]
            { interface: index + 1, type: :static, ip: net[:ip],
              netmask: IPAddr.new("255.255.255.255").mask(net[:cidr].split("/").last.to_i).to_s }
          end.compact
          # Images that run DHCP on every NIC (NetworkManager, e.g. Kali) already have the
          # pinned address from KubeVirt's DHCP; reconfiguring those makes ifup fail with
          # "Address already assigned", so only the NICs that lack their address are set.
          networks.reject! do |n|
            machine.communicate.test("ip -4 -o addr show | grep -q ' inet #{n[:ip]}/'")
          end
          return if networks.empty?

          env[:ui].info(I18n.t("vagrant.actions.vm.network.configuring"))
          machine.guest.capability(:configure_networks, networks)
        end
      end
    end
  end
end
