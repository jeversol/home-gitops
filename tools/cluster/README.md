# Talos Cluster Configuration

This directory contains the version-controlled Talos machine configuration for
the home Kubernetes cluster. The configuration uses the multi-document format
introduced incrementally by Talos and expanded substantially in Talos 1.14.

## Configuration Structure

The configuration is layered so credentials remain encrypted at rest in Git:

- `secrets.sops.yaml` is the SOPS-encrypted base configuration. It contains the
  cluster credentials, PKI, cluster name, and control-plane endpoint. Decrypt it
  only at execution time with the dedicated operator-held Talos age identity;
  never commit that private identity or a decrypted copy of this file.
- `base-controlplane.yaml` contains settings shared by all three control-plane
  nodes. It retains a minimal legacy `v1alpha1` document for settings that Talos
  1.15 has not moved to typed documents, followed by typed configuration
  documents for discovery, installation, storage, DNS, Kubernetes components,
  and node behavior.
- `k8s-node1.yaml`, `k8s-node2.yaml`, and `k8s-node3.yaml` contain typed documents
  for hostname, network link selection, static addressing, DHCPv6, the
  control-plane VIP, kernel modules, and installation disk selection.
- `bare-metal.yaml` is an Image Factory schematic, not a machine configuration
  patch. It lists the system extensions included in the bare-metal image.

The physical network interfaces are assigned the stable alias `lan0`. Node 1
selects its Intel interface with the `igc` driver; nodes 2 and 3 select their USB
interfaces with the `r8152` driver. The remaining network documents refer to the
alias instead of kernel-assigned interface names.

## Local storage

Each node selects its installation disk by WWID. When replacing an SSD, run
`talosctl get disks` against the replacement node and update its
`UnattendedInstallConfig` selector before installing. Verify the target disk
and always compose the shared patch with the matching node patch.

The shared patch caps EPHEMERAL at 50 GiB and allocates remaining system disk
space to the raw partition used by LINSTOR at
`/dev/disk/by-partlabel/r-linstor-pool`. Talos trims eligible filesystems
weekly in 1 GiB chunks with 250 ms pauses to spread I/O on the shared NVMe.
LINSTOR PVC trimming remains separate.

Talos polls SMART every 30 minutes. Use `talosctl get smart` for current
health and Scrutiny for historical measurements.

## Workload isolation

The shared patch mounts EPHEMERAL with `nosuid,nodev` and puts the container
runtime, kubelet and pods in separate PID and mount namespaces from Talos.
Even a `hostPID` pod sees the sandbox's PID namespace. Use CSI storage drivers.
The in-tree iSCSI plugin cannot reach the host's iscsid with isolation enabled.

Changing `SecurityProfileConfig.workloadIsolation` requires a reboot even
when the apply dry run reports that no reboot is required. Drain and reboot
one node at a time during maintenance. Check `/var` in `/proc/mounts` and
the kubelet's `NSpid` in `/proc/<pid>/status` through `talosctl read`.
An isolated kubelet has both a host PID and a nested PID. A running
`sandboxd` service alone does not confirm isolation.

Before continuing, verify etcd health, node readiness, Cilium, Intel GPU
resources, Scrutiny collection and LINSTOR replica synchronization. If a
workload is incompatible, stop the rollout, set `workloadIsolation: false`
on the affected node and reboot it again before retrying.

## Talos 1.15 etcd configuration

Use Talos 1.15 or newer on every control-plane node before applying these
files. The encrypted base stores the existing etcd CA as PEM in
`EtcdCAConfig.issuingCA`. The shared patch sets the metrics listener in
`EtcdMemberConfig.extraArgs`. These documents replace the entire legacy
`cluster.etcd` section. Never combine the two formats or regenerate the CA
during migration.

The encrypted base still owns the cluster name and API endpoint. Leave
`KubeClusterConfig` out of the shared patch to avoid duplicate settings.

Before applying, compare the Kubernetes image tags with the live cluster and
run the apply command below with `--dry-run` on each node. Treat the diff as
sensitive. Apply to one node at a time and check `talosctl etcd status` across
all three members and `kubectl get nodes` before continuing. Changes to etcd
arguments can restart etcd even when Talos reports no reboot is needed.

## Compose and Validate

Use talosctl 1.15 or newer. The following creates a complete configuration in a
temporary directory; the output contains credentials and must not be committed:

Set `SOPS_AGE_KEY_FILE` to the dedicated Talos age identity before running these
commands. This identity is intentionally separate from the Flux SOPS identity
stored inside the cluster.

```fish
set -gx SOPS_AGE_KEY_FILE "$HOME/.config/sops/age/talos.txt"

mkdir -p /tmp/talos-config

sops exec-file tools/cluster/secrets.sops.yaml \
  'umask 077; talosctl machineconfig patch {} \
    --patch @tools/cluster/base-controlplane.yaml \
    --patch @tools/cluster/k8s-node1.yaml \
    --output /tmp/talos-config/k8s-node1.yaml'

talosctl validate \
  --config /tmp/talos-config/k8s-node1.yaml \
  --mode metal
```

Repeat with the node 2 and node 3 patch files. The rendered files contain
plaintext credentials; delete them when validation is finished:

```fish
rm -f /tmp/talos-config/k8s-node1.yaml \
  /tmp/talos-config/k8s-node2.yaml \
  /tmp/talos-config/k8s-node3.yaml
```

## Apply Configuration

Apply the layered configuration directly without writing a combined file:

```fish
sops exec-file tools/cluster/secrets.sops.yaml \
  'talosctl apply-config \
    --nodes 192.168.1.221 \
    --file {} \
    --config-patch @tools/cluster/base-controlplane.yaml \
    --config-patch @tools/cluster/k8s-node1.yaml'
```

Use `192.168.1.222` with `k8s-node2.yaml` and `192.168.1.223` with
`k8s-node3.yaml`. Apply and verify one node before moving to the next.

## Move Cilium IPv4 pod routes to VLAN 30

Keep IPv6 enabled. The kubelet selects IPv4 from `10.30.0.0/24` and retains
IPv6 selection through `::/0`. Keep the default gateway, Talos management
addresses and LoadBalancer announcements on the main LAN.

1. Wait for Flux to reconcile the Cilium HelmRelease. Check the live
   DaemonSet before restarting any agent. Expect `1 3 3` for the maximum
   unavailable, ready and desired counts.

   ```fish
   flux get helmrelease cilium -n kube-system
   kubectl -n kube-system get ds cilium -o json | jq '.spec.updateStrategy.rollingUpdate.maxUnavailable, .status.numberReady, .status.desiredNumberScheduled'
   ```

2. Use the layered Talos command above with `--mode=no-reboot --dry-run`
   for each node. Expect only the `KubeNodeConfig.nodeIP` change. Remove
   `--dry-run` to apply one node at a time. Verify each node remains Ready
   with its expected VLAN IPv4 address and existing IPv6 address.

   ```fish
   kubectl get nodes -o custom-columns='NODE:.metadata.name,ADDRESSES:.status.addresses[*].address'
   ```

3. Wait for several days of stable VLAN connectivity and verify backups.
   DRBD uses pod routes, so schedule the route change in a maintenance
   window. Check health below before starting and after each agent restart.
   Skip agents already using the VLAN address with correct peer routes.
   For a stale agent, identify the exact pod on the chosen node.

   ```fish
   kubectl -n kube-system get pods -l k8s-app=cilium -o wide
   ```

   Delete only that agent pod with `kubectl -n kube-system delete pod POD_NAME`.
   Direct deletion bypasses the DaemonSet rollout limit. Wait for a new
   Ready agent on that node and three Ready agents in total. Verify its
   CiliumNode IPv4 address and routes **to** that node from both peers.
   Other agents may still advertise LAN addresses until restarted.

   ```fish
   set nodes 192.168.1.221,192.168.1.222,192.168.1.223
   kubectl get ciliumnodes -o custom-columns='NODE:.metadata.name,ADDRESSES:.spec.addresses[*].ip'
   talosctl get routes -n $nodes | grep '10\.244\.'
   cilium status --wait --wait-duration 5m
   talosctl etcd status -n $nodes
   kubectl -n piraeus-datastore exec deploy/linstor-controller -- linstor node list
   kubectl -n piraeus-datastore exec deploy/linstor-controller -- linstor resource list --faulty
   kubectl get clusters.postgresql.cnpg.io -A
   kubectl get --raw='/readyz'
   nc -vz 192.168.1.241 32400
   nc -vz 192.168.1.243 443
   ```

   Stop on routing errors, an offline satellite, degraded replication,
   etcd disagreement, database issues or failed connectivity. After all
   agents converge, expect two remote IPv4 pod routes per node through
   `lan0.30`, with next hops in `10.30.0.0/24`. Verify IPv6 routes still
   use the LAN. To restore LAN IPv4 selection, explicitly select
   `192.168.1.0/24` alongside `::/0` in `KubeNodeConfig`, verify the node
   addresses and repeat the controlled agent refresh. Leave etcd on VLAN 30.

## Version Management

Renovate tracks the Kubernetes component images in `base-controlplane.yaml` and
groups them with the Kubernetes version used by tuppr and the cluster multitool.
The Talos installer image is also tracked in `base-controlplane.yaml`.

Talos upgrades are driven by `infrastructure/tuppr/talos-upgrade.yaml`. Review
Talos release notes before merging an upgrade, especially changes to machine
configuration, storage mounts, workload isolation, and Kubernetes component
defaults.

## Secret Rotation

Edit the encrypted base with `sops tools/cluster/secrets.sops.yaml`, or encrypt a
replacement using `--filename-override tools/cluster/secrets.sops.yaml` so SOPS
selects the dedicated Talos creation rule. Validate a fully composed
configuration before applying it. Never commit a combined configuration, Talos
PKI, kubeconfig, decrypted secret file, or age private identity. Keep a tested,
encrypted backup of the Talos age identity outside the cluster.
