# Vagrant KubeVirt Provider

A [Vagrant](https://www.vagrantup.com) provider that runs machines as
[KubeVirt](https://kubevirt.io) `VirtualMachine`s, with Vagrant's `private_network`s as real
lab networks (Kube-OVN or a Linux bridge, attached through Multus).

This is a rewrite of the unmaintained
[kubevirt/vagrant-kubevirt](https://github.com/kubevirt/vagrant-kubevirt) (0.1.0, last released
2019). Its configuration is not compatible with the original: there is no fog, no token
login, no templates and no box format. It was written for
[SecGen](https://github.com/cliffe/SecGen), whose KubeVirt provider builds labs through it,
but nothing in it is SecGen-specific.

## What it does

- `vagrant up`, `halt`, `reload`, `status`, `ssh`, `provision` and `destroy`, and parallel `up`
  of a multi-machine Vagrantfile.
- One `VirtualMachine` per machine, named `<project dir>-<machine>` (or `kv.vm_name`). Its root
  disk is a clone of a PVC (`kv.clone_pvc`, a CDI `DataVolume` template, so it is deleted with
  the VM), an existing PVC attached as-is (`kv.pvc`, never deleted), or a container disk
  image (`kv.container_disk`). No box is needed.
- **SSH through the API server.** The communicator's `ProxyCommand` is
  `virtctl port-forward --stdio vmi/<vm>/<namespace> 22`, so Vagrant (and anything using
  `vagrant ssh-config`) reaches the guest with no network path into it: no NodePort, no
  LoadBalancer, no route to the pod network.
- **Lab networks from `private_network`.** Each network is created on first use, and the
  machine's address on it is pinned. The plugin then configures the guest's interface and
  deletes the network with the last VM that uses it. See [Networks](#networks).
- Rsync synced folders and every built-in provisioner.
- Labels for policy: labels go on the VM and on its virt-launcher pod. `ready_labels` are added
  once the machine has been provisioned, so a NetworkPolicy can give machines egress only while
  they are being provisioned.

It shells out to `kubectl` and `virtctl` and parses their JSON. It has **no runtime gem
dependencies**, so it installs into Vagrant's bundled Ruby without compiling anything. It uses
your kubeconfig exactly as `kubectl` does (contexts, exec plugins, TLS verification).

## Requirements

- Vagrant with Ruby 3.0+ (tested with Vagrant 2.4.9).
- `kubectl` and `virtctl` on `PATH` (or `kv.kubectl` / `kv.virtctl`), and a kubeconfig.
- `rsync` on the host, for synced folders.
- A cluster with KubeVirt, and CDI if you use `clone_pvc`.
- For `private_network`s: Multus, plus either Kube-OVN (as a secondary CNI) or the reference
  `bridge` CNI with whereabouts IPAM.

## Install

```bash
git clone -b feat/kubevirt-v1-networks https://github.com/mission-deny-the-mission/vagrant-kubevirt
cd vagrant-kubevirt
gem build vagrant-kubevirt.gemspec
vagrant plugin install ./vagrant-kubevirt-2.0.0.pre1.gem
```

To bake it into an image for every user, install the gem into `/opt/vagrant/embedded/gems` and
register it in `/opt/vagrant/embedded/plugins.json` (SecGen's `docker/Dockerfile.dev` does this).

## Example

```ruby
Vagrant.configure("2") do |config|
  config.ssh.username = "vagrant"
  config.ssh.insert_key = false

  %w[web db].each_with_index do |name, i|
    config.vm.define name do |m|
      m.vm.network :private_network, ip: "172.16.10.#{i + 2}", netmask: "255.255.255.0",
                   kubevirt__network_name: "lab"
      m.vm.provider :kubevirt do |kv|
        kv.namespace       = "my-lab"
        kv.cpus            = 2
        kv.memory          = 2048
        kv.clone_pvc       = "debian-12-golden"
        kv.clone_namespace = "golden-images"
        kv.storage_class   = "ceph-block"
        kv.placement       = "spread"
        kv.group           = "my-lab"
      end
    end
  end
end
```

```bash
vagrant up --provider=kubevirt     # both machines in parallel; network "lab" is created once
vagrant ssh web -c 'ping -c1 172.16.10.3'
vagrant destroy -f                 # VMs and cloned disks, then the network once no VM uses it
```

## Configuration

All settings go in `config.vm.provider :kubevirt do |kv| ... end`.

### Cluster access

| setting | default | |
|---|---|---|
| `namespace` | `$KUBEVIRT_NAMESPACE`, else `default` | where the VMs and network attachments live |
| `kubeconfig` | `$KUBECONFIG` (then kubectl's default) | |
| `context` | the current context | |
| `kubectl`, `virtctl` | `kubectl`, `virtctl` | binaries |

### The VM

| setting | default | |
|---|---|---|
| `vm_name` | `<project dir>-<machine>` | a DNS-1123 label |
| `cpus` | `1` | |
| `memory` | `512` | MiB |
| `architecture` | the cluster's default | guest CPU architecture, `amd64` or `arm64`. KubeVirt schedules the VM onto nodes of that architecture (`kubernetes.io/arch`); an `arm64` guest boots UEFI (Secure Boot off) on the `virt` machine type |
| `machine_type` | `q35` (`virt` for `arm64`) | |
| `tablet` | `true` | a USB tablet, for a usable VNC pointer |
| `clone_pvc`, `clone_namespace` | -, `namespace` | root disk: a clone of this PVC. Set exactly one of `clone_pvc`, `pvc`, `container_disk` |
| `pvc` | - | root disk: this PVC, attached as-is and never deleted |
| `container_disk` | - | root disk: a container disk image |
| `disk_size` | the source PVC's size | the clone's size, e.g. `"40Gi"`; at least the source's |
| `storage_class` | the cluster default | for the clone |
| `disk_bus` | `virtio` | |
| `cloud_init` | - | `cloudInitNoCloud` user data, as a string |
| `dns_policy`, `dns_nameservers`, `dns_searches` | the pod defaults | the launcher pod's DNS, which KubeVirt's DHCP hands to the guest. A masquerade guest cannot reach cluster DNS, so set `dns_policy = "None"` with nameservers it can reach |
| `labels` | - | on the `VirtualMachine` |
| `pod_labels`, `pod_annotations` | - | on the virt-launcher pod |
| `ready_labels` | - | added to the pod template once provisioned. They also go on the running pod if the account may patch pods; otherwise they apply from the next boot |
| `placement` | none | `spread` (topology spread, `ScheduleAnyway`), `compact` (required pod affinity: all on one node), or a node name |
| `group` | the VM name | the machines `spread` and `compact` consider together |
| `node_selector` | - | node labels the VM's node must carry, e.g. `{ "node-role.example/lab" => "true" }` |
| `tolerations` | - | Kubernetes tolerations, e.g. `[{ key: "example.com/gpu", operator: "Exists", effect: "NoSchedule" }]` for nodes kept for other work by a taint |

Start and stop set the VM's `runStrategy` (`Always` / `Halted`).

### Timeouts (seconds)

| setting | default | |
|---|---|---|
| `running_timeout` | `1800` | until the VM is running, including the disk clone |
| `network_timeout` | `120` | until a Kube-OVN `Subnet` is ready |
| `delete_timeout` | `300` | |

## Networks

Every machine gets a `masquerade` interface on the pod network, which SSH uses and which
carries the default route. Each `private_network` adds another interface (`net1`, `net2`, ...
in Vagrantfile order) on an L2 segment of its own:

```ruby
m.vm.network :private_network, ip: "172.16.5.10", netmask: "255.255.255.0",
  kubevirt__network_name: "lab-a",       # NAD name (default vagrant-<cidr>)
  kubevirt__gateway: "172.16.5.254",     # Kube-OVN gateway (default: highest unused address)
  kubevirt__backend: "ovn"               # per-network override of kv.network_backend
```

Machines that name the same network share it, and the address given is the address the guest
gets.

| `kv.network_backend` | a network becomes | spans nodes | address pinned by |
|---|---|---|---|
| `ovn` | a Kube-OVN `Vpc` + `Subnet` + NAD | yes (Geneve) | the `<provider>.kubernetes.io/ip_address` pod annotation, handed out by KubeVirt's DHCP |
| `bridge` | a Linux bridge per node, and one NAD per address | no: only machines on the same node reach each other | a whereabouts pool holding exactly that address |
| `auto` (default) | `ovn` if the cluster serves `kubeovn.io`, else `bridge` | | |

- **Isolation.** With `ovn`, every network has its own `Vpc`, an OVN router with no routes
  out. Two projects can use the same CIDR without seeing each other.
- **Names and ownership.** `Vpc` and `Subnet` are cluster-scoped. The plugin names them from a
  hash of the namespace and network (`vk-<hash>`, `vk-<hash>-net`) and labels them:
  - `app.kubernetes.io/managed-by=vagrant-kubevirt`;
  - `vagrant-kubevirt.io/namespace=<namespace>`;
  - `vagrant-kubevirt.io/network=<name>`.

  The plugin never touches a `Subnet` that belongs to another namespace. To fence restricted
  accounts, select on the namespace label in an admission policy. `kv.network_labels` adds
  more labels to everything the plugin creates for a network.
- **Existing NADs.** A NAD of that name that already exists and wasn't created by the plugin is
  attached as-is and never deleted.
- **Cluster ranges.** `kv.check_network_ranges` (default on) refuses a network that overlaps the
  cluster's pod, Service or node addresses, or KubeVirt's masquerade subnet; giving a guest
  those addresses breaks the node's networking, not just the lab's. An account that can't list
  nodes or services gets a warning instead.
- **Guest interfaces.** `kv.configure_networks` (default on) brings each lab interface up in the
  guest through Vagrant's `configure_networks` guest capability. An interface that already
  holds its pinned address is left alone, which covers images that run DHCP on every NIC.
- **Cleanup.** `vagrant destroy` deletes a network once no `VirtualMachine` in the namespace
  uses it, so destroying one of several machines keeps the shared network.

Not supported on a lab network: 802.1Q tags, and routes or a default gateway for the guest. A
machine can still route between lab networks itself. `type: "dhcp"` (with `kubevirt__cidr:`)
attaches the interface without pinning an address.

## Permissions

In `namespace`:
- full access to `virtualmachines` and `virtualmachineinstances` (`kubevirt.io`), `datavolumes`
  (`cdi.kubevirt.io`), `persistentvolumeclaims` and `network-attachment-definitions`;
- `virtualmachineinstances/portforward` (`subresources.kubevirt.io`), for SSH.

In `clone_namespace`: `create` on `datavolumes/source`, CDI's grant for cross-namespace clones.

With `ovn`: `vpcs` and `subnets` (`kubeovn.io`, cluster-scoped).

Optional: `list` on `nodes` and `services`; without it, the range check is skipped. Also
optional: `patch` on `pods`; without it, `ready_labels` apply from the next boot.

## Development

```bash
gem build vagrant-kubevirt.gemspec        # no runtime dependencies to resolve
vagrant plugin install ./vagrant-kubevirt-*.gem
VAGRANT_LOG=debug vagrant up              # logs every kubectl/virtctl call
```

There is no automated test suite yet. Changes have been tested by hand on RKE2 (one node,
Kube-OVN) and on Talos (three nodes, Kube-OVN beside Cilium), using two-machine labs on Debian 12
and Kali images:
- the full lifecycle;
- `destroy` leaving nothing behind;
- SecGen's end-to-end build and post-provision tests.

## License

Apache 2.0, like the original (see `LICENSE`).
