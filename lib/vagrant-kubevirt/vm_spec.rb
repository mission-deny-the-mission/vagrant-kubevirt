module VagrantPlugins
  module Kubevirt
    # Builds the VirtualMachine object for a machine from its provider config and networks.
    class VmSpec
      DOMAIN_LABEL = "kubevirt.io/domain".freeze
      MACHINE_LABEL = "vagrant-kubevirt.io/machine".freeze
      PROJECT_LABEL = "vagrant-kubevirt.io/project".freeze
      GROUP_LABEL = "vagrant-kubevirt.io/group".freeze

      def self.vm_name(machine)
        explicit = machine.provider_config.vm_name
        return explicit if explicit

        # <project dir>-<machine name>: unique per machine (the original plugin used only the
        # project directory, so a second machine collided with the first).
        base = "#{File.basename(machine.env.root_path.to_s)}-#{machine.name}"
        name = base.downcase.gsub(/[^a-z0-9-]+/, "-").gsub(/-+/, "-").sub(/\A-+/, "")
        name = name[0, 63].sub(/-+\z/, "")
        name.empty? ? "vagrant-vm" : name
      end

      def initialize(machine, networks)
        @machine = machine
        @config = machine.provider_config
        @networks = networks
        @name = self.class.vm_name(machine)
      end

      def to_h
        {
          "apiVersion" => "kubevirt.io/v1",
          "kind" => "VirtualMachine",
          "metadata" => {
            "name" => @name,
            "namespace" => @networks.client.namespace,
            "labels" => vm_labels
          },
          "spec" => {
            "runStrategy" => "Always",
            "dataVolumeTemplates" => data_volume_templates,
            "template" => {
              "metadata" => { "labels" => pod_labels, "annotations" => pod_annotations },
              "spec" => template_spec
            }.tap { |t| t["metadata"].delete("annotations") if t["metadata"]["annotations"].empty? }
          }.tap { |s| s.delete("dataVolumeTemplates") if s["dataVolumeTemplates"].empty? }
        }
      end

      private

      def vm_labels
        base = { "app.kubernetes.io/managed-by" => Networks::MANAGED_BY,
                 MACHINE_LABEL => @machine.name.to_s }
        base.merge(stringify(@config.labels))
      end

      def pod_labels
        base = { DOMAIN_LABEL => @name, MACHINE_LABEL => @machine.name.to_s }
        base[GROUP_LABEL] = @config.group.to_s if @config.group
        base.merge(stringify(@config.pod_labels))
      end

      def pod_annotations
        stringify(@config.pod_annotations).merge(@networks.pod_annotations)
      end

      def data_volume_templates
        return [] unless @config.clone_pvc
        storage = { "accessModes" => ["ReadWriteOnce"] }
        storage["storageClassName"] = @config.storage_class if @config.storage_class
        storage["resources"] = { "requests" => { "storage" => @config.disk_size } } if @config.disk_size
        [{
          "metadata" => { "name" => root_dv },
          "spec" => {
            "source" => { "pvc" => { "name" => @config.clone_pvc,
                                     "namespace" => @config.clone_namespace || @networks.client.namespace } },
            "storage" => storage
          }
        }]
      end

      def root_dv
        "#{@name}-root"
      end

      def root_volume
        if @config.clone_pvc
          { "name" => "root", "dataVolume" => { "name" => root_dv } }
        elsif @config.pvc
          { "name" => "root", "persistentVolumeClaim" => { "claimName" => @config.pvc } }
        else
          { "name" => "root", "containerDisk" => { "image" => @config.container_disk } }
        end
      end

      def template_spec
        spec = {
          "domain" => {
            "machine" => { "type" => @config.machine_type },
            # arm64 has no BIOS boot: UEFI, without Secure Boot (which needs feature gates there)
            "firmware" => (arm64? ? { "bootloader" => { "efi" => { "secureBoot" => false } } } : nil),
            "cpu" => { "cores" => @config.cpus.to_i },
            "memory" => { "guest" => "#{@config.memory.to_i}Mi" },
            "devices" => devices
          },
          "networks" => [{ "name" => "default", "pod" => {} }] + @networks.networks,
          "volumes" => [root_volume] + cloud_init_volume
        }
        spec["domain"].delete("firmware") if spec["domain"]["firmware"].nil?
        # KubeVirt pins the launcher pod to nodes labelled kubernetes.io/arch=<architecture>
        spec["architecture"] = @config.architecture if @config.architecture
        if @config.dns_policy
          spec["dnsPolicy"] = @config.dns_policy
          dns = {}
          dns["nameservers"] = Array(@config.dns_nameservers) unless Array(@config.dns_nameservers).empty?
          dns["searches"] = Array(@config.dns_searches) unless Array(@config.dns_searches).empty?
          spec["dnsConfig"] = dns unless dns.empty?
        end
        spec.merge!(placement)
        unless @config.node_selector.empty?
          spec["nodeSelector"] = (spec["nodeSelector"] || {}).merge(stringify(@config.node_selector))
        end
        spec["tolerations"] = @config.tolerations.map { |t| stringify_keys(t) } unless @config.tolerations.empty?
        spec
      end

      def arm64?
        @config.architecture.to_s == "arm64"
      end

      def devices
        disks = [{ "name" => "root", "disk" => { "bus" => @config.disk_bus } }]
        disks << { "name" => "cloudinit", "disk" => { "bus" => "virtio" } } if @config.cloud_init
        d = {
          "disks" => disks,
          "interfaces" => [{ "name" => "default", "masquerade" => {} }] + @networks.interfaces
        }
        d["inputs"] = [{ "name" => "tablet", "type" => "tablet", "bus" => "usb" }] if @config.tablet
        d
      end

      def cloud_init_volume
        return [] unless @config.cloud_init
        [{ "name" => "cloudinit", "cloudInitNoCloud" => { "userData" => @config.cloud_init.to_s } }]
      end

      # spread / compact act on the machines of one group (kubevirt.group, e.g. one lab); any
      # other value is a node name.
      def placement
        return {} unless @config.placement
        group = { "matchLabels" => { GROUP_LABEL => (@config.group || @name).to_s } }
        case @config.placement.to_s
        when "spread"
          { "topologySpreadConstraints" => [{ "maxSkew" => 1, "topologyKey" => "kubernetes.io/hostname",
                                               "whenUnsatisfiable" => "ScheduleAnyway",
                                               "labelSelector" => group }] }
        when "compact"
          # Required, not preferred: the first machine matches its own label, so it schedules
          # anywhere and the rest follow it.
          { "affinity" => { "podAffinity" => { "requiredDuringSchedulingIgnoredDuringExecution" => [
            { "topologyKey" => "kubernetes.io/hostname", "labelSelector" => group }] } } }
        else
          { "nodeSelector" => { "kubernetes.io/hostname" => @config.placement.to_s } }
        end
      end

      # Kubernetes field names as strings; values kept as given (tolerationSeconds is a number)
      def stringify_keys(hash)
        hash.each_with_object({}) { |(k, v), out| out[k.to_s] = v }
      end

      def stringify(hash)
        (hash || {}).each_with_object({}) { |(k, v), out| out[k.to_s] = v.to_s }
      end
    end
  end
end
