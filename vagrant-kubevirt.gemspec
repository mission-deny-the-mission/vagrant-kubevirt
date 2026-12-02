$:.unshift File.expand_path("../lib", __FILE__)
require "vagrant-kubevirt/version"

Gem::Specification.new do |gem|
  gem.authors       = ["Piotr Kliczewski", "Harry Hall"]
  gem.description   = %q{Vagrant provider for KubeVirt: VMs cloned from PVCs or booted from container
                         disks, SSH over virtctl (no Service or NodePort per VM), and Kube-OVN lab
                         networks created and removed with the machines that use them.}
  gem.summary       = %q{Vagrant provider for KubeVirt.}
  gem.homepage      = "https://github.com/mission-deny-the-mission/vagrant-kubevirt"
  gem.license       = "Apache-2.0"
  gem.files         = Dir["lib/**/*.rb", "locales/*.yml", "README.md", "LICENSE", "CHANGELOG.md"]
  gem.name          = "vagrant-kubevirt"
  gem.require_paths = ["lib"]
  gem.version       = VagrantPlugins::Kubevirt::VERSION
  gem.required_ruby_version = ">= 3.0"

  # No runtime gems: the provider drives the cluster through the kubectl and virtctl binaries
  # (the tools an operator already has), so it uses the kubeconfig's own auth plugins and adds
  # nothing to Vagrant's embedded Ruby.
  gem.add_development_dependency "rspec", "~> 3.4"
  gem.add_development_dependency "rake", "~> 13.0"
end
