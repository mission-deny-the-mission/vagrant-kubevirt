begin
  require "vagrant"
rescue LoadError
  raise "The Vagrant KubeVirt plugin must be run within Vagrant."
end

if Vagrant::VERSION < "2.2.0"
  raise "The Vagrant KubeVirt plugin is only compatible with Vagrant 2.2+"
end

module VagrantPlugins
  module Kubevirt
    class Plugin < Vagrant.plugin("2")
      name "kubevirt"
      description <<-DESC
      Vagrant provider for KubeVirt virtual machines, with Kube-OVN lab networks.
      DESC

      config("kubevirt", :provider) do
        require_relative "config"
        Config
      end

      # box_optional: the machine's disk comes from the cluster (a PVC to clone or a
      # container disk), not from a box, so a Vagrantfile needs no config.vm.box.
      provider("kubevirt", parallel: true, box_optional: true) do
        setup_i18n
        require_relative "provider"
        Provider
      end

      def self.setup_i18n
        I18n.load_path << File.expand_path("locales/en.yml", Kubevirt.source_root)
        I18n.reload!
      end
    end
  end
end
