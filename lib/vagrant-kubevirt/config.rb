require "vagrant"

module VagrantPlugins
  module Kubevirt
    # Provider configuration: `config.vm.provider :kubevirt do |kv| ... end`.
    #
    # The machine's disk comes from one of:
    #   kv.clone_pvc       = "golden-image"   # cloned per machine (CDI DataVolume template)
    #   kv.clone_namespace = "golden"         # where clone_pvc lives (default: kv.namespace)
    #   kv.pvc             = "existing-pvc"   # attached as-is (not deleted on destroy)
    #   kv.container_disk  = "quay.io/containerdisks/fedora:latest"
    #
    # Lab networks are Vagrant's own `config.vm.network :private_network, ip: ...` (see
    # Networks for the kubevirt__ options).
    class Config < Vagrant.plugin("2", :config)
      PLACEMENTS = %w[spread compact].freeze
      ARCHITECTURES = %w[amd64 arm64].freeze
      # KubeVirt's machine type per guest architecture (q35 is x86 only; arm64 has only virt)
      DEFAULT_MACHINE_TYPES = { "amd64" => "q35", "arm64" => "virt" }.freeze

      # Cluster access
      attr_accessor :namespace, :kubeconfig, :context, :kubectl, :virtctl

      # The VirtualMachine
      attr_accessor :vm_name, :cpus, :memory, :machine_type, :tablet
      attr_accessor :clone_pvc, :clone_namespace, :pvc, :container_disk
      attr_accessor :disk_size, :storage_class, :disk_bus
      attr_accessor :labels, :pod_labels, :pod_annotations, :ready_labels
      attr_accessor :dns_policy, :dns_nameservers, :dns_searches
      attr_accessor :placement, :group, :cloud_init
      # Guest CPU architecture (amd64, arm64; nil = the cluster's default). KubeVirt schedules the
      # VM onto nodes of that architecture; arm64 guests boot UEFI on the virt machine type.
      attr_accessor :architecture
      # Extra scheduling: node labels the VM's node must carry, and tolerations for tainted nodes
      # (e.g. arm64 nodes reserved by a NoSchedule taint)
      attr_accessor :node_selector, :tolerations

      # Lab networks
      attr_accessor :network_backend, :check_network_ranges, :network_labels, :configure_networks

      # Timeouts (seconds)
      attr_accessor :running_timeout, :network_timeout, :delete_timeout

      def initialize
        @namespace = UNSET_VALUE
        @kubeconfig = UNSET_VALUE
        @context = UNSET_VALUE
        @kubectl = UNSET_VALUE
        @virtctl = UNSET_VALUE

        @vm_name = UNSET_VALUE
        @cpus = UNSET_VALUE
        @memory = UNSET_VALUE
        @machine_type = UNSET_VALUE
        @tablet = UNSET_VALUE
        @clone_pvc = UNSET_VALUE
        @clone_namespace = UNSET_VALUE
        @pvc = UNSET_VALUE
        @container_disk = UNSET_VALUE
        @disk_size = UNSET_VALUE
        @storage_class = UNSET_VALUE
        @disk_bus = UNSET_VALUE
        @labels = UNSET_VALUE
        @pod_labels = UNSET_VALUE
        @pod_annotations = UNSET_VALUE
        @ready_labels = UNSET_VALUE
        @dns_policy = UNSET_VALUE
        @dns_nameservers = UNSET_VALUE
        @dns_searches = UNSET_VALUE
        @placement = UNSET_VALUE
        @group = UNSET_VALUE
        @cloud_init = UNSET_VALUE
        @architecture = UNSET_VALUE
        @node_selector = UNSET_VALUE
        @tolerations = UNSET_VALUE

        @network_backend = UNSET_VALUE
        @check_network_ranges = UNSET_VALUE
        @network_labels = UNSET_VALUE
        @configure_networks = UNSET_VALUE

        @running_timeout = UNSET_VALUE
        @network_timeout = UNSET_VALUE
        @delete_timeout = UNSET_VALUE
      end

      def finalize!
        @namespace = ENV["KUBEVIRT_NAMESPACE"] || "default" if @namespace == UNSET_VALUE
        @kubeconfig = ENV["KUBECONFIG"] if @kubeconfig == UNSET_VALUE
        @kubeconfig = nil if @kubeconfig.to_s.empty?
        @context = nil if @context == UNSET_VALUE
        @kubectl = "kubectl" if @kubectl == UNSET_VALUE
        @virtctl = "virtctl" if @virtctl == UNSET_VALUE

        @vm_name = nil if @vm_name == UNSET_VALUE
        @cpus = 1 if @cpus == UNSET_VALUE
        @memory = 512 if @memory == UNSET_VALUE
        @architecture = nil if @architecture == UNSET_VALUE || @architecture.to_s.empty?
        @architecture = @architecture.to_s if @architecture
        @machine_type = DEFAULT_MACHINE_TYPES.fetch(@architecture.to_s, "q35") if @machine_type == UNSET_VALUE
        @tablet = true if @tablet == UNSET_VALUE
        @clone_pvc = nil if @clone_pvc == UNSET_VALUE
        @clone_namespace = nil if @clone_namespace == UNSET_VALUE
        @pvc = nil if @pvc == UNSET_VALUE
        @container_disk = nil if @container_disk == UNSET_VALUE
        @disk_size = nil if @disk_size == UNSET_VALUE
        @storage_class = nil if @storage_class == UNSET_VALUE
        @disk_bus = "virtio" if @disk_bus == UNSET_VALUE
        @labels = {} if @labels == UNSET_VALUE
        @pod_labels = {} if @pod_labels == UNSET_VALUE
        @pod_annotations = {} if @pod_annotations == UNSET_VALUE
        @ready_labels = {} if @ready_labels == UNSET_VALUE
        @dns_policy = nil if @dns_policy == UNSET_VALUE
        @dns_nameservers = [] if @dns_nameservers == UNSET_VALUE
        @dns_searches = [] if @dns_searches == UNSET_VALUE
        @placement = nil if @placement == UNSET_VALUE
        @group = nil if @group == UNSET_VALUE
        @cloud_init = nil if @cloud_init == UNSET_VALUE
        @node_selector = {} if @node_selector == UNSET_VALUE
        @tolerations = [] if @tolerations == UNSET_VALUE

        @network_backend = "auto" if @network_backend == UNSET_VALUE
        @check_network_ranges = true if @check_network_ranges == UNSET_VALUE
        @network_labels = {} if @network_labels == UNSET_VALUE
        @configure_networks = true if @configure_networks == UNSET_VALUE

        @running_timeout = 1800 if @running_timeout == UNSET_VALUE
        @network_timeout = 120 if @network_timeout == UNSET_VALUE
        @delete_timeout = 300 if @delete_timeout == UNSET_VALUE
      end

      def validate(machine)
        errors = _detected_errors

        sources = [@clone_pvc, @pvc, @container_disk].compact
        if sources.size != 1
          errors << "kubevirt: set exactly one of clone_pvc, pvc or container_disk (got #{sources.size})"
        end
        unless dns1123?(@namespace)
          errors << "kubevirt.namespace '#{@namespace}' is not a valid namespace name"
        end
        if @vm_name && !dns1123?(@vm_name)
          errors << "kubevirt.vm_name '#{@vm_name}' must be a lowercase DNS-1123 label (a-z, 0-9, '-')"
        end
        unless %w[auto ovn bridge].include?(@network_backend.to_s)
          errors << "kubevirt.network_backend must be auto, ovn or bridge (got '#{@network_backend}')"
        end
        if @dns_policy == "None" && Array(@dns_nameservers).empty?
          errors << "kubevirt.dns_policy 'None' needs at least one kubevirt.dns_nameservers entry"
        end
        if @architecture && !ARCHITECTURES.include?(@architecture)
          errors << "kubevirt.architecture must be one of #{ARCHITECTURES.join(', ')} (got '#{@architecture}')"
        end
        if @architecture == "arm64" && @machine_type.to_s.start_with?("q35", "pc")
          errors << "kubevirt.machine_type '#{@machine_type}' is x86 only: arm64 guests need 'virt'"
        end
        if @architecture == "arm64" && !%w[virtio scsi].include?(@disk_bus.to_s)
          errors << "kubevirt.disk_bus '#{@disk_bus}' is not supported on arm64 (use virtio or scsi)"
        end
        unless @tolerations.is_a?(Array) && @tolerations.all? { |t| t.is_a?(Hash) }
          errors << "kubevirt.tolerations must be an Array of Hashes (Kubernetes tolerations)"
        end
        %w[labels pod_labels pod_annotations ready_labels network_labels node_selector].each do |attr|
          errors << "kubevirt.#{attr} must be a Hash" unless send(attr).is_a?(Hash)
        end

        { "KubeVirt Provider" => errors }
      end

      private

      def dns1123?(name)
        name.to_s.match?(/\A[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?\z/)
      end
    end
  end
end
