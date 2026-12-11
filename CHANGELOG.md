# Unreleased

* `architecture` (`amd64`/`arm64`): arm64 guests get `spec.architecture`, the `virt` machine type
  and UEFI boot; `node_selector` and `tolerations` for nodes reserved by a taint.

# 2.0.0.pre1

* Rewrite: drives kubectl/virtctl (no fog, no runtime gems), kubevirt.io/v1, CDI clones,
  SSH through virtctl port-forward, private_network lab networks (Kube-OVN or bridge),
  placement, labels for egress policy.

# 0.1.0

* Initial release (upstream kubevirt/vagrant-kubevirt).
