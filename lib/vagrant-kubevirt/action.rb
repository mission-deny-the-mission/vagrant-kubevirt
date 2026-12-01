require "vagrant/action/builder"

module VagrantPlugins
  module Kubevirt
    module Action
      include Vagrant::Action::Builtin

      action_root = Pathname.new(File.expand_path("../action", __FILE__))
      autoload :CreateVm, action_root.join("create_vm")
      autoload :StartVm, action_root.join("create_vm")
      autoload :StopVm, action_root.join("create_vm")
      autoload :DestroyVm, action_root.join("create_vm")
      autoload :WaitForRunning, action_root.join("create_vm")
      autoload :MarkReady, action_root.join("create_vm")
      autoload :IsCreated, action_root.join("is_created")
      autoload :IsStopped, action_root.join("is_created")
      autoload :MessageAlreadyRunning, action_root.join("messages")
      autoload :MessageNotCreated, action_root.join("messages")
      autoload :MessageNotRunning, action_root.join("messages")
      autoload :ReadState, action_root.join("read_state")
      autoload :SetupNetworks, action_root.join("setup_networks")
      autoload :CleanupNetworks, action_root.join("setup_networks")
      autoload :ConfigureNetworks, action_root.join("configure_networks")

      def self.action_read_state
        Vagrant::Action::Builder.new.tap do |b|
          b.use ConfigValidate
          b.use ReadState
        end
      end

      # Boot (create or start), then the usual Vagrant boot work: wait for SSH, hostname,
      # synced folders, provisioners. Lab networks are created before the VM that needs them.
      def self.action_up
        Vagrant::Action::Builder.new.tap do |b|
          b.use HandleBox
          b.use ConfigValidate
          b.use BoxCheckOutdated
          b.use Call, IsCreated do |env, b2|
            if env[:result]
              b2.use Call, IsStopped do |env2, b3|
                if env2[:result]
                  b3.use SetupNetworks
                  b3.use StartVm
                  b3.use boot_steps
                else
                  b3.use MessageAlreadyRunning
                end
              end
            else
              b2.use SetupNetworks
              b2.use CreateVm
              b2.use boot_steps
            end
          end
        end
      end

      def self.boot_steps
        Vagrant::Action::Builder.new.tap do |b|
          b.use WaitForRunning
          b.use WaitForCommunicator, [:running]
          # MarkReady and Provision act after the rest of the chain returns: provisioners run
          # after the hostname and synced folders, then the machine is labelled ready.
          b.use MarkReady
          b.use Provision
          b.use SetHostname
          b.use ConfigureNetworks
          b.use SyncedFolderCleanup
          b.use SyncedFolders
        end
      end

      def self.action_halt
        Vagrant::Action::Builder.new.tap do |b|
          b.use ConfigValidate
          b.use Call, IsCreated do |env, b2|
            unless env[:result]
              b2.use MessageNotCreated
              next
            end
            b2.use StopVm
          end
        end
      end

      def self.action_reload
        Vagrant::Action::Builder.new.tap do |b|
          b.use ConfigValidate
          b.use Call, IsCreated do |env, b2|
            unless env[:result]
              b2.use MessageNotCreated
              next
            end
            b2.use StopVm
            b2.use SetupNetworks
            b2.use StartVm
            b2.use boot_steps
          end
        end
      end

      # Delete the VM (its cloned DataVolume goes with it), then any lab network this machine
      # used that no other VirtualMachine in the namespace still references.
      def self.action_destroy
        Vagrant::Action::Builder.new.tap do |b|
          b.use ConfigValidate
          b.use Call, IsCreated do |env, b2|
            unless env[:result]
              b2.use MessageNotCreated
              b2.use CleanupNetworks
              next
            end
            b2.use Call, DestroyConfirm do |env2, b3|
              if env2[:result]
                b3.use ProvisionerCleanup, :before
                b3.use DestroyVm
                b3.use CleanupNetworks
              end
            end
          end
        end
      end

      def self.action_provision
        Vagrant::Action::Builder.new.tap do |b|
          b.use ConfigValidate
          b.use Call, IsCreated do |env, b2|
            unless env[:result]
              b2.use MessageNotCreated
              next
            end
            b2.use Call, IsStopped do |env2, b3|
              if env2[:result]
                b3.use MessageNotRunning
                next
              end
              b3.use MarkReady
              b3.use Provision
              b3.use SyncedFolders
            end
          end
        end
      end

      def self.action_ssh
        Vagrant::Action::Builder.new.tap do |b|
          b.use ConfigValidate
          b.use Call, IsCreated do |env, b2|
            unless env[:result]
              b2.use MessageNotCreated
              next
            end
            b2.use SSHExec
          end
        end
      end

      def self.action_ssh_run
        Vagrant::Action::Builder.new.tap do |b|
          b.use ConfigValidate
          b.use Call, IsCreated do |env, b2|
            unless env[:result]
              b2.use MessageNotCreated
              next
            end
            b2.use SSHRun
          end
        end
      end
    end
  end
end
