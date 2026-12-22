# Setting up a Kubernetes cluster for SecGen's KubeVirt provider

[README-KubeVirt.md](README-KubeVirt.md) describes how SecGen uses a cluster. This file is the
other side: what the cluster has to provide, and one way to build it. Everything here is set up
**once, by whoever runs the cluster** - SecGen itself only creates per-lab objects (VMs, disks,
lab networks) in a namespace it is given.

The versions below are the ones this provider was developed and tested against; nearby versions
should work, but they are the ones known to.

| component | role | tested |
|---|---|---|
| Kubernetes | | 1.37 |
| KubeVirt | runs the lab VMs | v1.9.0, v1.10.0 |
| CDI (Containerized Data Importer) | uploads golden images, clones lab root disks | v1.66.1 |
| a CSI storage class | lab root disks; must support cloning | Rook-Ceph RBD; local-path (one node) |
| Multus (thick plugin) | attaches lab networks as extra interfaces | v4.3.1, v4.3.2 (RKE2) |
| Kube-OVN, as a **secondary** CNI | lab networks that span nodes (`ovn` backend) | v1.16.14, v1.16.20 |
| bridge CNI + whereabouts | node-local lab networks (`bridge` backend), if no Kube-OVN | whereabouts v0.9.4 |
| a primary CNI with NetworkPolicy | pod network, egress control for labs | Cilium 1.20.2; Canal (RKE2 v1.37.2+rke2r1) |

## What the cluster must provide

### Nodes

- **Hardware virtualisation** (`/dev/kvm`): bare-metal nodes, or VMs with nested virtualisation.
  KubeVirt can fall back to software emulation (`useEmulation`), but lab VMs are then too slow to
  provision in a sensible time.
- **Memory** is what limits how many labs fit: each VM gets the memory its scenario asks for, plus
  KubeVirt's per-VM overhead (a few hundred MiB). A two-VM desktop + Kali lab needs about 6-8 GiB.
- **Kernel modules** for Kube-OVN: `openvswitch` and `geneve` (plus the usual bridge/veth/tun/
  conntrack/NAT). Most distribution kernels ship them as modules; immutable distributions may build
  them in (then tell Kube-OVN not to load modules, below).
- **MTU**: Kube-OVN tunnels add about 100 bytes (Geneve). Kube-OVN derives the lab MTU from the
  tunnel interface (1500 - 100 = 1400 on a standard network), and KubeVirt hands that to guests via
  DHCP, so nothing has to change on the network - but if nodes have more than one path between them
  (e.g. a jumbo-frame link and a 1500-byte backup), pin the tunnel interface to the smallest so a
  failover never black-holes full-size frames.
- **Node-to-node UDP 6081** (Geneve) must be open between all nodes.
- **AppArmor on Ubuntu 25.10 and later** (`kernel.apparmor_restrict_unprivileged_unconfined=1`,
  the default): containerd releases up to 2.3.7 / 2.4.2 stop processes in a container from
  signalling each other, and every lab VM dies on start with `qemu: cpus_kick_thread: Permission
  denied` (the kernel log shows `apparmor="DENIED" operation="signal" ...
  peer="cri-containerd.apparmor.d//&unconfined"`). Fixed in containerd
  [#14487](https://github.com/containerd/containerd/pull/14487), not yet in a containerd or RKE2
  release. `scripts/kubevirt-rke2-setup` loads containerd's profile with that fix from
  `/etc/apparmor.d/secgen-cri-containerd`, so the kernel setting can stay on, and removes it once
  RKE2's containerd has the fix. On another cluster, load the same file on each node before its
  container runtime starts.

### Storage

- A **CSI storage class that can clone** volumes. Every lab VM's root disk is a clone of a golden
  image, so cloning speed is build speed. CDI picks a clone strategy per storage class (its
  `StorageProfile`): `csi-clone` or `snapshot` are fast (copy-on-write on Ceph RBD, for example);
  `copy` (host-assisted) works anywhere but copies the whole image for every VM.
- **Golden images and lab disks must be on the same storage class** for CSI cloning.
- If the class is not the cluster's default, pass `--kubevirt-storage-class` to SecGen.
- Capacity: the golden images (tens of GiB each), plus one clone per lab VM. With copy-on-write
  clones a lab disk only grows by what provisioning writes; with `copy`, each costs the full size.

### Networking

- **A primary CNI that leaves room for Multus.** Some CNIs take over `/etc/cni/net.d` and rename
  other CNI configurations away; Cilium does this unless `cni.exclusive=false`.
- **Multus** (thick plugin) to give VMs their lab interfaces. Turn on
  `namespaceIsolation: true` so a pod can only use NetworkAttachmentDefinitions from its own
  namespace; otherwise one lab could attach itself to another lab's network.
- **For labs that span nodes: Kube-OVN as a non-primary CNI.** It provides an isolated L2 segment
  per lab network (a `Vpc` + `Subnet` each), tunnelled between nodes, with per-port addresses and
  port security, so two labs can even use the same subnet at once. It must not become the primary
  network - see the values below.
- **Without Kube-OVN: the bridge CNI and whereabouts.** Each lab network is then a Linux bridge
  on one node, so all of a lab's VMs must run on the same node.
- **A NetworkPolicy-capable primary CNI**, so the cluster can decide what lab VMs may reach (see
  [Egress](#egress-for-labs)).

### Cluster objects

- A **golden-image namespace** (default `secgen-bases`) holding one PVC per base, named
  `secgen-base-<slug>` (see README-KubeVirt.md, *Preparing golden images*).
- One or more **lab namespaces**. KubeVirt's virt-launcher pods do not pass the `restricted` Pod
  Security level; label lab namespaces `pod-security.kubernetes.io/enforce: privileged` (or
  `baseline` if your KubeVirt version allows).
- A **clone grant**: the lab namespace's service accounts need `create` on
  `datavolumes/source` (and `get`/`list` on PVCs, so SecGen can size clones) in the golden
  namespace. See README-KubeVirt.md, *Cluster RBAC*.
- A **ResourceQuota** on lab namespaces, if several people share the cluster - limit storage and
  PVC count rather than CPU/memory, so VM pods are never rejected half-way through a lab.

### The account SecGen runs as

SecGen only needs a kubeconfig; it never stores credentials in a project. For people who should
build labs but not run the cluster, a namespace-scoped account is enough:

- in the lab namespace: full access to VMs/VMIs (`kubevirt.io`), DataVolumes (`cdi.kubevirt.io`),
  PVCs and NetworkAttachmentDefinitions; the `subresources.kubevirt.io` subresources (`virtctl`
  start/stop/restart, ssh/scp/port-forward, console); `get`/`list`/`watch` on pods, `pods/log`,
  services and events; `get`/`list` on nodes (cluster-wide; the plugin places VMs by node).
  No `patch` on pods is needed (the plugin then applies `secgen.io/phase=ready` from the VM's
  next boot), and none should be given - it would let the account change a running pod's image;
- in the golden namespace: the clone grant above;
- cluster-wide, only for the `ovn` backend: Kube-OVN `vpcs` and `subnets`. These objects are
  cluster-scoped, so restrict which ones an account may create or change - for example with a
  `ValidatingAdmissionPolicy` that only admits objects labelled with, and scoped
  (`spec.namespaces`) to, that account's lab namespace. The vagrant-kubevirt plugin labels each
  `vagrant-kubevirt.io/namespace=<lab namespace>` and names them `vk-<hash>`; select on the
  label, not the name.

## Egress for labs

SecGen does not apply any policy. It labels every lab VM's virt-launcher pod:

| label | value |
|---|---|
| `secgen.io/lab-vm` | `"true"` |
| `secgen.io/lab` | the lab namespace |
| `secgen.io/phase` | `provisioning` while puppet runs, then `ready` |

Provisioning usually needs package mirrors; a finished lab usually should not reach anything
outside itself. So the policy to write selects `secgen.io/lab-vm=true` with
`secgen.io/phase notin (provisioning)` - which also catches a VM with no phase label - and allows
only what finished labs need (a shared service, or nothing). With Cilium, as a cluster-wide policy
that lab owners cannot modify:

```yaml
apiVersion: cilium.io/v2
kind: CiliumClusterwideNetworkPolicy
metadata:
  name: secgen-lab-egress
spec:
  endpointSelector:
    matchLabels:
      secgen.io/lab-vm: "true"
    matchExpressions:
      - key: secgen.io/phase
        operator: NotIn
        values: ["provisioning"]
  egress: []        # deny everything; add rules for shared services labs may use
```

A plain Kubernetes `NetworkPolicy` per lab namespace works too (`podSelector` with the same
labels, `policyTypes: [Egress]`).

Things that are easy to get wrong:

- Traffic on lab networks (Kube-OVN or bridge) never passes the primary CNI, so this policy only
  governs the guest's pod-network interface. Lab-to-lab isolation comes from separate segments.
- `virtctl ssh/scp/console` go through the API server, so a lab with no egress at all is still
  fully manageable.
- A guest on a masquerade interface cannot reach a ClusterIP service, nor a NodePort on its own
  node; publish shared services on node or LoadBalancer addresses and let labs use any node.
- With Cilium's socket-level load balancing, a NodePort connection may be translated to the
  backend pod *before* policy is checked, so allow the backend pods as well as the node port.

## Shared services

Anything several labs use (an LLM gateway for chatbot scenarios, a package mirror) is deployed
once, outside SecGen, and handed to scenarios through ordinary module inputs - the same way as on
any other provider. Do not deploy them per lab.

## Quick start: RKE2 on one machine

`scripts/kubevirt-rke2-setup` turns one Linux machine with `/dev/kvm` into a cluster with
everything above, so you can build labs without first designing a cluster. It installs:

| component | how | notes |
|---|---|---|
| RKE2 | `get.rke2.io`, `cni: [multus, canal]` | Canal (Calico policy + flannel) is the primary CNI |
| Multus (thick) + whereabouts | RKE2's bundled `rke2-multus` chart, via a `HelmChartConfig` | `namespaceIsolation: true` |
| local-path-provisioner | release manifest, made the default StorageClass | node-local; clones are host-assisted copies |
| KubeVirt, CDI | operator manifests (server-side apply) | the `local-path` StorageProfile is patched to RWO/Filesystem |
| Kube-OVN, non-primary | an RKE2 `HelmChart` with the values from step 5 below | skip with `--no-kube-ovn` |
| `virtctl` | release binary in `/usr/local/bin` | |
| Headlamp, or Rancher (+ cert-manager) | `--ui [headlamp-local\|headlamp\|rancher]`, RKE2 `HelmChart`s | optional; see below |

and the `secgen-bases` namespace, then optionally uploads a golden image and runs the checks
from [Checking the cluster](#checking-the-cluster).

```bash
# the machine must not run k3s, another Kubernetes, or a host Open vSwitch
sudo scripts/kubevirt-rke2-setup --golden-image /path/to/bookworm.qcow2
export KUBECONFIG=~/.kube/rke2.yaml
ruby secgen.rb -s scenarios/examples/network_examples/networks_default.xml \
  --kubevirt-namespace secgen-lab --kubevirt-create-namespace run
```

`--help` lists the options (node IP and tunnel interface, skipping Kube-OVN or storage, opening
ufw, where to write the kubeconfig). `--dev-container` also builds SecGen's KubeVirt development
container and runs it in the cluster with this checkout mounted, for a complete dev setup from
one script, with no Docker needed: then `docker/secgen-dev.sh shell` (see [docker/README.md](docker/README.md)).

`--ui` adds a web UI; the script prints how to open it when it finishes:

- **Headlamp, local** (`--ui`, or `--ui headlamp-local`): a single small pod with **no login**,
  at `http://127.0.0.1:4466` (`HEADLAMP_LOCAL_PORT`), always on: a tiny forwarder pod in the
  Headlamp release (`alpine/socat`) holds that port on this machine's loopback only, the way
  Traefik holds 80/443. Headlamp acts as its own cluster-admin service account for every visitor,
  so anyone logged in to this machine (and any host-network pod) can use it as cluster-admin:
  fine on a single-user machine, not on a shared one (use `--ui headlamp` there).
- Both Headlamp modes include the [KubeVirt plugin](https://github.com/naval-group/headlamp-kubevirt)
  (views and actions for virtual machines), pinned by version and sha256
  (`HEADLAMP_KUBEVIRT_VERSION`, `HEADLAMP_KUBEVIRT_SHA256`) and installed by an init container
  rather than the chart's plugin manager, which fetches the latest installer from npm on every
  start. A plugin runs with Headlamp's access, which here is cluster-admin.
- **Headlamp, served** (`--ui headlamp`): the same, at `https://headlamp.<node-ip>.sslip.io`
  through RKE2's Traefik (sslip.io resolves that name to the node's address, so no DNS setup is
  needed; the certificate is self-signed), with a service-account token to sign in
  (`kubectl -n headlamp create token headlamp`; it is cluster-admin). For use from other
  machines, with `--open-ports`.
- **Rancher** (`--ui rancher`): the fuller management UI, plus cert-manager, at
  `https://rancher.<node-ip>.sslip.io`. It wants a few GiB of RAM on top of the labs, and takes
  several minutes to come up. The current stable Rancher (2.15) does not support Kubernetes
  1.37, so the script installs the 2.16 release candidate (`RANCHER_VERSION` to override); move
  to 2.16.0 once it is released.

Versions are pinned at the top of the script and can be overridden from the environment
(`KUBE_OVN_VERSION=... sudo -E ...`). It is safe to re-run.

Things the script deliberately does not do:

- **Firewall, unless asked.** A host firewall that drops forwarded or pod-sourced traffic breaks
  pods reaching each other and the API server, and lab VMs reaching their package mirrors. The
  script warns when ufw or firewalld is active; `--configure-firewall` then lets the cluster's own
  traffic through, opening nothing to the network: `10.42.0.0/16` (pods), `10.43.0.0/16`
  (services) and Kube-OVN's `10.250.0.0/16` and `10.251.0.0/16` become sources of firewalld's
  `trusted` zone (firewalld is the default on openSUSE, Fedora and RHEL), or are allowed, routed
  too, by ufw. `--open-ports` separately opens the RKE2 / Canal / Geneve ports (and 80/443 with
  `--ui`) to the network, which only other machines need: remote `kubectl`, joining nodes, the
  UI from elsewhere. With another firewall, allow the same yourself.
- **Egress policy** for finished labs ([Egress for labs](#egress-for-labs)): Canal enforces plain
  `NetworkPolicy`, so write one per lab namespace.
- **More nodes.** To grow it, join agents the usual RKE2 way, on each new node:

  ```bash
  sudo mkdir -p /etc/rancher/rke2
  # server: https://<first node>:9345, token: from /var/lib/rancher/rke2/server/node-token there
  sudoedit /etc/rancher/rke2/config.yaml
  curl -sfL https://get.rke2.io | sudo INSTALL_RKE2_TYPE=agent INSTALL_RKE2_VERSION=<same> sh -
  sudo systemctl enable --now rke2-agent
  ```

  Kube-OVN and Multus follow automatically (DaemonSets). Two things do not: `local-path` volumes
  live on one node, so move to a replicated, clone-capable class (Longhorn, Rook-Ceph) before
  spreading labs; and three server nodes, not one, give etcd and `ovn-central` a quorum.

To remove it all: `sudo scripts/kubevirt-rke2-teardown` (deletes every VM, volume and golden image;
it lists them and asks first). `--dry-run` only lists them, `--keep-images DIR` saves the golden images'
disks, and `--remove-firewall` also removes the setup script's firewall rules. RKE2's own
`rke2-uninstall.sh` is not enough: it leaves the volumes in `/opt/local-path-provisioner` and
Kube-OVN's databases in `/etc/origin`. On a cluster of several nodes, run it on each.

### Why RKE2 rather than k3s

Both work - SecGen only uses `kubectl`, `virtctl` and standard APIs - but k3s keeps its CNI
directories under `/var/lib/rancher/k3s/...`, which Multus, whereabouts and Kube-OVN all assume
are `/etc/cni/net.d` and `/opt/cni/bin`. On k3s you have to point Multus's
`multusAutoconfigDir` at k3s's `net.d`, move whereabouts' host paths, and symlink
`/etc/cni/net.d/whereabouts.d` for whereabouts' default config lookup. RKE2 uses the standard
paths and ships Multus and whereabouts as supported options, so none of that is needed.

## Building such a cluster, step by step

Any conformant Kubernetes distribution works. The order matters mostly for networking.

1. **Nodes.** Bare metal (or nested-virt VMs) with `/dev/kvm`, the `openvswitch` and `geneve`
   modules available, and UDP 6081 open between nodes. Three nodes give etcd and Kube-OVN's
   `ovn-central` a quorum.

2. **Primary CNI.** Install it with Multus coexistence enabled - for Cilium:

   ```bash
   helm install cilium cilium/cilium -n kube-system --set cni.exclusive=false
   ```

3. **Storage.** A CSI driver with clone support and a StorageClass for VM disks (for example
   Rook-Ceph with an RBD pool). Check CDI later picks a fast strategy:
   `kubectl get storageprofile <class> -o jsonpath='{.status.cloneStrategy}'`.

4. **Multus (thick plugin)**, from its release manifest
   (`deployments/multus-daemonset-thick.yml`), with `"namespaceIsolation": true` in the daemon
   configuration. Its first CNI configuration file must be the primary CNI's (Multus's
   `multusConfigFile: auto` uses the lowest-sorted file in `/etc/cni/net.d` as every pod's
   default network).

5. **Lab networks**, one of:

   - **Kube-OVN, non-primary** (labs span nodes):

     ```bash
     helm repo add kubeovn https://kubeovn.github.io/kube-ovn/
     kubectl label node <each control node> kube-ovn/role=master
     helm install kube-ovn kubeovn/kube-ovn --version v1.16.14 -n kube-system -f values.yaml
     ```

     with, at least:

     ```yaml
     MASTER_NODES: "<comma-separated IPs of the labelled nodes>"
     networking:
       TUNNEL_TYPE: geneve
       IFACE: <the node interface tunnels should use; it also sets the MTU>
     cni_conf:
       NON_PRIMARY_CNI: true        # never the pods' default network
       CNI_CONFIG_PRIORITY: "90"    # its conflist must sort after the primary CNI's
     func:
       ENABLE_NP: false             # the primary CNI owns policy and services
       ENABLE_LB: false
       ENABLE_LB_SVC: false
     ipv4:                          # internal ranges; keep clear of everything else you route
       POD_CIDR: "10.251.0.0/16"
       POD_GATEWAY: "10.251.0.1"    # must be inside POD_CIDR, or kube-ovn-cni never gets ready
       JOIN_CIDR: "10.250.0.0/16"
       SVC_CIDR: "<the cluster's service CIDR>"
     ```

     On an immutable OS with the modules built into the kernel, also set
     `DISABLE_MODULES_MANAGEMENT: true` and point `OVN_DIR` / `OPENVSWITCH_DIR` at writable host
     paths (e.g. `/var/lib/ovn`, `/var/lib/openvswitch`).

   - **or bridge + whereabouts** (node-local labs): install the reference CNI plugins on every
     node and whereabouts from its release manifests.

6. **KubeVirt and CDI**, from their operator manifests:

   ```bash
   KV=v1.9.0; CDI=v1.66.1
   kubectl apply -f https://github.com/kubevirt/kubevirt/releases/download/$KV/kubevirt-operator.yaml
   kubectl apply -f https://github.com/kubevirt/kubevirt/releases/download/$KV/kubevirt-cr.yaml
   kubectl apply -f https://github.com/kubevirt/containerized-data-importer/releases/download/$CDI/cdi-operator.yaml
   kubectl apply -f https://github.com/kubevirt/containerized-data-importer/releases/download/$CDI/cdi-cr.yaml
   ```

   and `virtctl` (same version) on every machine that runs SecGen.

7. **SecGen namespaces and grants**: the golden namespace, lab namespace(s) with their Pod
   Security label and quota, the clone grant, and - for restricted users - the account and
   admission policy described above. Keep these in version control with the rest of the cluster.

8. **Egress policy** for lab VMs (above), and any shared services.

9. **Golden images**: upload one PVC per base into the golden namespace (README-KubeVirt.md,
   *Preparing golden images*), then boot a throwaway clone of each to check it reaches ssh.

## Checking the cluster

| check | how | expect |
|---|---|---|
| KVM is available | `kubectl get nodes -o custom-columns=N:.metadata.name,KVM:.status.allocatable.devices\.kubevirt\.io/kvm` | non-zero on every node |
| clones are fast | `kubectl get storageprofile <class> -o jsonpath='{.status.cloneStrategy}'` | `csi-clone` or `snapshot` |
| Kube-OVN is healthy | `kubectl -n kube-system get pods -l app=kube-ovn-cni` (and `ovn-central`, `ovs-ovn`) | running on every node, no restarts |
| pods keep their default network | create any pod; check `ip addr` | primary CNI address on `eth0` only |
| lab networks cross nodes | two pods or VMs on one Kube-OVN subnet, on different nodes, ping each other | no loss; full-size frames at the lab MTU |
| labs are isolated | two such subnets with the same CIDR and addresses | each works; no traffic between them |
| NADs are namespaced | a pod referencing another namespace's NetworkAttachmentDefinition | refused by Multus |
| egress | from a finished lab VM, try the internet and each allowed service | only the allowed ones answer |
| end to end | `ruby secgen.rb -s scenarios/labs/introducing_attacks/1_intro_linux.xml --kubevirt-namespace <lab ns> run` | post-provision tests pass |
