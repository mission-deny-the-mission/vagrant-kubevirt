require "digest/sha1"
require "ipaddr"
require "json"
require "socket"

module VagrantPlugins
  module Kubevirt
    # Vagrant `private_network`s as KubeVirt secondary networks.
    #
    #   config.vm.network :private_network, ip: "172.16.5.10", netmask: "255.255.255.0",
    #     kubevirt__network_name: "lab-a"     # optional: NAD name (default vagrant-<cidr>)
    #     kubevirt__gateway: "172.16.5.254"   # optional: Kube-OVN subnet gateway (default: the
    #                                         #   highest address no machine in the Vagrantfile uses)
    #
    # Backends (kubevirt.network_backend, or kubevirt__backend per network):
    #   ovn    - one Kube-OVN Vpc + Subnet + NAD per network. A logical switch that spans every
    #            node; each Vpc is its own router, so two networks (or two Vagrant projects) can
    #            reuse a CIDR without seeing each other. The guest's address is pinned with the
    #            <provider>.kubernetes.io/ip_address pod annotation and handed out by KubeVirt's
    #            DHCP (no default route on the lab NIC).
    #   bridge - a node-local Linux bridge per network, one NAD per address with a pinned
    #            whereabouts pool. Machines only reach each other on the same node.
    #   auto   - ovn when the cluster serves kubeovn.io, else bridge.
    #
    # A NAD of that name that already exists and was not created by this plugin is attached
    # as-is and never deleted. Networks this plugin creates are deleted when the last
    # VirtualMachine in the namespace that uses them is destroyed.
    class Networks
      MANAGED_BY = "vagrant-kubevirt".freeze
      LABEL_MANAGED = "app.kubernetes.io/managed-by".freeze
      LABEL_NAMESPACE = "vagrant-kubevirt.io/namespace".freeze
      LABEL_NETWORK = "vagrant-kubevirt.io/network".freeze
      MASQUERADE_SUBNET = "10.0.2.0/24".freeze
      CLUSTER_RANGE_WIDENING = 16
      OVN_SOCKET = "/run/openvswitch/kube-ovn-daemon.sock".freeze

      attr_reader :machine, :config, :client

      def initialize(machine, client, ui: nil)
        @machine = machine
        @config = machine.provider_config
        @client = client
        @ui = ui
      end

      # ---------------------------------------------------------------- planning

      # This machine's lab networks, in Vagrantfile order:
      # [{ "name", "cidr", "ip", "gateway", "backend", ... }]
      def plan
        @plan ||= begin
          backend = nil
          own = private_networks(machine.config)
          all_ips = lab_wide_addresses
          own.each_with_index.map do |net, index|
            backend ||= resolve_backend(net[:backend])
            b = net[:backend] ? resolve_backend(net[:backend]) : backend
            used = all_ips.fetch(net[:name], []) | [net[:ip]].compact
            gateway = net[:gateway] || ovn_gateway(net[:cidr], used)
            if net[:ip] && net[:ip] == gateway
              network_error("#{net[:ip]} is the gateway of #{net[:name]}: give the network a " \
                            "kubevirt__gateway that no machine uses")
            end
            entry = net.merge(backend: b, gateway: gateway, iface: "net#{index + 1}")
            entry.merge(object_names(entry))
          end
        end
      end

      def any?
        !plan.empty?
      end

      # ---------------------------------------------------------------- create

      def ensure!(timeout:)
        return [] unless any?
        check_cluster_ranges! if config.check_network_ranges
        plan.each do |net|
          existing = client.get_json("network-attachment-definitions", net[:nad])
          if existing && !managed?(existing)
            # Someone else's network: attach to it, learn its Kube-OVN provider if it has one.
            net[:provider] = JSON.parse(existing.dig("spec", "config") || "{}")["provider"]
            net[:external] = true
            @ui&.info(I18n.t("vagrant_kubevirt.network_exists", network: net[:nad], cidr: "external"))
            next
          end
          net[:backend] == "ovn" ? ensure_ovn(net) : ensure_bridge(net)
        end
        plan.select { |n| n[:backend] == "ovn" && !n[:external] }.each do |net|
          wait_subnet_ready(net, timeout)
        end
        @ui&.info(I18n.t("vagrant_kubevirt.networks_ready",
                         networks: plan.map { |n| "#{n[:nad]}=#{n[:ip] || 'dhcp'}" }.join(", ")))
        plan
      end

      # VM spec fragments for this machine's interfaces.
      def interfaces
        plan.map { |n| { "name" => n[:iface], "bridge" => {} } }
      end

      def networks
        plan.map { |n| { "name" => n[:iface], "multus" => { "networkName" => "#{client.namespace}/#{n[:nad]}" } } }
      end

      def pod_annotations
        plan.each_with_object({}) do |n, out|
          next unless n[:provider] && n[:ip]
          out["#{n[:provider]}.kubernetes.io/ip_address"] = n[:ip]
        end
      end

      # ---------------------------------------------------------------- delete

      # Delete this machine's networks that no remaining VirtualMachine in the namespace uses.
      # Runs after the machine's own VM is gone, so the last machine destroyed removes them.
      def cleanup!(timeout:)
        return 0 if plan.empty?
        in_use = client.list_json("virtualmachines").each_with_object({}) do |vm, out|
          Array(vm.dig("spec", "template", "spec", "networks")).each do |n|
            ref = n.dig("multus", "networkName").to_s.split("/").last
            (out[ref] ||= []) << vm.dig("metadata", "name") if ref
          end
        end
        removed = 0
        plan.each do |net|
          nad = client.get_json("network-attachment-definitions", net[:nad])
          next if nad && !managed?(nad)
          users = in_use[net[:nad]]
          if users && !users.empty?
            @ui&.info(I18n.t("vagrant_kubevirt.network_in_use", network: net[:nad], users: users.join(", ")))
            next
          end
          @ui&.info(I18n.t("vagrant_kubevirt.deleting_network", network: net[:nad]))
          client.delete("network-attachment-definitions", net[:nad])
          delete_ovn(net, timeout) if net[:backend] == "ovn"
          removed += 1
        end
        removed
      end

      private

      # ---------------------------------------------------------------- vagrantfile parsing

      def private_networks(vm_config)
        vm_config.vm.networks.each_with_object([]) do |(type, opts), out|
          next unless type == :private_network
          ip = opts[:ip].to_s
          ip = nil if ip.empty? || opts[:type].to_s == "dhcp"
          cidr = opts[:kubevirt__cidr]
          if ip
            mask = opts[:netmask].to_s.empty? ? "255.255.255.0" : opts[:netmask].to_s
            prefix = mask.include?(".") ? IPAddr.new(mask).to_i.to_s(2).count("1") : mask.to_i
            cidr ||= "#{IPAddr.new(ip).mask(prefix)}/#{prefix}"
            unless IPAddr.new(cidr).include?(IPAddr.new(ip))
              network_error("#{ip} is outside kubevirt__cidr #{cidr}")
            end
          elsif cidr.nil?
            network_error("a private_network needs ip: (or type: 'dhcp' with kubevirt__cidr:)")
          end
          name = opts[:kubevirt__network_name] || "vagrant-#{cidr.tr('./', '--')}"
          out << { name: name.to_s, ip: ip, cidr: cidr, gateway: opts[:kubevirt__gateway],
                   backend: opts[:kubevirt__backend] }
        end
      end

      # Every address any machine in this Vagrantfile has on each network, so that every machine
      # computes the same gateway (they may be brought up in parallel).
      def lab_wide_addresses
        env = machine.env
        env.machine_names.each_with_object({}) do |name, out|
          cfg = begin
            env.vagrantfile.machine_config(name, :kubevirt, env.boxes, nil, false)[:config]
          rescue StandardError
            nil
          end
          next unless cfg
          private_networks(cfg).each { |n| (out[n[:name]] ||= []) << n[:ip] if n[:ip] }
        end
      rescue StandardError
        {}
      end

      def resolve_backend(wanted)
        wanted = (wanted || config.network_backend).to_s
        return wanted unless wanted == "auto"
        @ovn_served = client.api_group_served?("kubeovn.io") if @ovn_served.nil?
        @ovn_served ? "ovn" : "bridge"
      end

      # Cluster-scoped Kube-OVN objects are named from a hash of namespace + network, so two
      # namespaces using the same network name never collide.
      def object_names(net)
        tag = "vk-#{Digest::SHA1.hexdigest("#{client.namespace}/#{net[:name]}")[0, 10]}"
        if net[:backend] == "ovn"
          { nad: net[:name], vpc: tag, subnet: "#{tag}-net",
            provider: "#{net[:name]}.#{client.namespace}.ovn" }
        else
          suffix = net[:ip] ? "-#{net[:ip].tr('.', '-')}" : ""
          { nad: "#{net[:name]}#{suffix}"[0, 63].sub(/-+\z/, ""),
            bridge: "br-#{Digest::SHA1.hexdigest("#{client.namespace}/#{net[:name]}")[0, 8]}"[0, 15] }
        end
      end

      def ovn_gateway(cidr, used)
        range = IPAddr.new(cidr).to_range
        first = range.first.to_i
        candidate = range.last.to_i - 1
        candidate -= 1 while used.include?(IPAddr.new(candidate, Socket::AF_INET).to_s) && candidate > first + 1
        IPAddr.new(candidate, Socket::AF_INET).to_s
      end

      def labels(net)
        { LABEL_MANAGED => MANAGED_BY, LABEL_NAMESPACE => client.namespace,
          LABEL_NETWORK => net[:name] }
      end

      def managed?(obj)
        obj.dig("metadata", "labels", LABEL_MANAGED) == MANAGED_BY
      end

      # ---------------------------------------------------------------- ovn

      def ensure_ovn(net)
        subnet = client.get_json("subnets.kubeovn.io", net[:subnet], namespaced: false)
        if subnet
          owner = subnet.dig("metadata", "labels", LABEL_NAMESPACE)
          if owner != client.namespace
            raise Errors::NetworkConflict, network: net[:subnet],
                                           message: "it belongs to namespace '#{owner}'"
          end
          if subnet.dig("spec", "cidrBlock") != net[:cidr]
            raise Errors::NetworkConflict, network: net[:nad],
                                           message: "it is #{subnet.dig('spec', 'cidrBlock')}, this machine wants #{net[:cidr]}"
          end
          if subnet.dig("spec", "gateway") != net[:gateway]
            raise Errors::NetworkConflict, network: net[:nad],
                                           message: "its gateway is #{subnet.dig('spec', 'gateway')}, " \
                                                    "this machine computed #{net[:gateway]}"
          end
          @ui&.info(I18n.t("vagrant_kubevirt.network_exists", network: net[:nad], cidr: net[:cidr]))
        else
          @ui&.info(I18n.t("vagrant_kubevirt.creating_networks", network: net[:nad], cidr: net[:cidr]))
        end
        meta = ->(name, namespaced) {
          m = { "name" => name, "labels" => labels(net).merge(config.network_labels || {}) }
          m["namespace"] = client.namespace if namespaced
          m
        }
        client.apply([
          { "apiVersion" => "kubeovn.io/v1", "kind" => "Vpc", "metadata" => meta.call(net[:vpc], false),
            "spec" => { "namespaces" => [client.namespace] } },
          { "apiVersion" => "kubeovn.io/v1", "kind" => "Subnet", "metadata" => meta.call(net[:subnet], false),
            "spec" => { "vpc" => net[:vpc], "namespaces" => [client.namespace], "protocol" => "IPv4",
                        "cidrBlock" => net[:cidr], "gateway" => net[:gateway],
                        "excludeIps" => [net[:gateway]], "provider" => net[:provider],
                        "enableDHCP" => false } }
        ], namespaced: false)
        client.apply([nad_object(meta.call(net[:nad], true),
                                 "cniVersion" => "0.3.1", "type" => "kube-ovn",
                                 "server_socket" => OVN_SOCKET, "provider" => net[:provider])])
      end

      # Kube-OVN validates a Subnet asynchronously; a VM created before it is Ready gets its
      # address resolved against the default subnet and never starts (AddressOutOfRange).
      def wait_subnet_ready(net, timeout)
        client.wait_until("Kube-OVN subnet #{net[:subnet]} to be Ready", timeout: timeout, interval: 2) do
          s = client.get_json("subnets.kubeovn.io", net[:subnet], namespaced: false) || {}
          conds = Array(s.dig("status", "conditions"))
          ready = conds.any? { |c| c["type"] == "Ready" && c["status"] == "True" }
          err = conds.find { |c| c["type"] == "Error" && c["status"] == "True" }
          [ready, err && err["message"]]
        end
      end

      # A Subnet with ports still in use is held by Kube-OVN's finalizer and goes once the last
      # launcher pod has; the Vpc can only go after its Subnet.
      def delete_ovn(net, timeout)
        subnet = client.get_json("subnets.kubeovn.io", net[:subnet], namespaced: false)
        return if subnet && !managed?(subnet)
        client.delete("subnets.kubeovn.io", net[:subnet], namespaced: false)
        client.wait_until("Kube-OVN subnet #{net[:subnet]} to be deleted", timeout: timeout, interval: 3) do
          client.get_json("subnets.kubeovn.io", net[:subnet], namespaced: false).nil?
        end
        client.delete("vpcs.kubeovn.io", net[:vpc], namespaced: false)
      end

      # ---------------------------------------------------------------- bridge

      def ensure_bridge(net)
        @ui&.info(I18n.t("vagrant_kubevirt.creating_networks", network: net[:nad], cidr: net[:cidr]))
        ipam = { "type" => "whereabouts", "range" => net[:cidr] }
        ipam.merge!("range_start" => net[:ip], "range_end" => net[:ip]) if net[:ip]
        meta = { "name" => net[:nad], "namespace" => client.namespace,
                 "labels" => labels(net).merge(config.network_labels || {}) }
        client.apply([nad_object(meta, "cniVersion" => "1.0.0", "name" => net[:nad], "type" => "bridge",
                                       "bridge" => net[:bridge], "ipam" => ipam)])
      end

      def nad_object(metadata, cni)
        { "apiVersion" => "k8s.cni.cncf.io/v1", "kind" => "NetworkAttachmentDefinition",
          "metadata" => metadata, "spec" => { "config" => JSON.generate(cni) } }
      end

      # ---------------------------------------------------------------- range check

      # Refuse a lab network that overlaps the cluster's own addressing (pod, service, node
      # networks, KubeVirt's masquerade subnet): handing those addresses to guests breaks the
      # node, not just the lab. Best effort: a restricted account that cannot list nodes or
      # services gets a warning instead.
      def check_cluster_ranges!
        reserved = [[MASQUERADE_SUBNET, "KubeVirt's masquerade subnet"]]
        begin
          client.nodes.each do |node|
            Array(node.dig("spec", "podCIDRs") || node.dig("spec", "podCIDR")).compact.each do |c|
              reserved << [widen(c), "the pod network (node #{node.dig('metadata', 'name')} has #{c})"]
            end
            Array(node.dig("status", "addresses")).select { |a| a["type"] == "InternalIP" }.each do |a|
              reserved << [widen("#{a['address']}/32"), "node #{node.dig('metadata', 'name')} (#{a['address']})"]
            end
          end
          client.services_cluster_ips.each do |ip|
            reserved << [widen("#{ip}/32"), "the Service network (a ClusterIP is #{ip})"]
          end
        rescue Errors::KubectlError => e
          @ui&.warn("Could not read the cluster's address ranges to check the lab networks against " \
                    "them (#{e.message.lines.first.strip}); skipping the check.")
        end
        reserved.uniq!(&:first)
        plan.each do |net|
          lab = IPAddr.new(net[:cidr])
          reserved.each do |cidr, why|
            r = IPAddr.new(cidr) rescue next
            next unless r.include?(lab) || lab.include?(r)
            network_error("lab network #{net[:nad]} (#{net[:cidr]}) overlaps #{cidr}: #{why}")
          end
        end
      end

      def widen(cidr)
        a = IPAddr.new(cidr)
        return "#{a}/#{a.prefix}" if a.ipv6? || a.prefix <= CLUSTER_RANGE_WIDENING
        "#{a.mask(CLUSTER_RANGE_WIDENING)}/#{CLUSTER_RANGE_WIDENING}"
      rescue IPAddr::Error
        cidr.to_s
      end

      def network_error(message)
        raise Errors::NetworkConfigError, machine: machine.name, message: message
      end
    end
  end
end
