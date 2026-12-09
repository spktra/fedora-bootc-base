# fedora-bootc-images

[Fedora bootc](https://docs.fedoraproject.org/en-US/bootc/) images for the servers in my homelab,
built daily and published to `ghcr.io/spktra`.

| Image | Built from | Purpose |
| --- | --- | --- |
| `fedora-bootc-base` | `quay.io/fedora/fedora-bootc` | tailscale, wireguard, cloud-init, qemu-guest-agent, vim |
| `fedora-bootc-podman` | base | podman / quadlet container host |
| `fedora-bootc-k3s-server` | base | k3s control-plane node |
| `fedora-bootc-k3s-agent` | base | k3s worker node |

Each image is tagged `<fedora version>` and `<fedora version>-<YYYYMMDD>`, e.g. `fedora-bootc-k3s-server:45-20261203`.
The k3s images are also tagged `<fedora version>-<k3s version>`, with the `+` of the k3s version
replaced by `-` (not allowed in tags), e.g. `fedora-bootc-k3s-server:45-v1.37.2-k3s1`. That tag
moves to each new build with the same k3s version; use the dated tag to pin an exact build.

## Layout

```
base/Containerfile
podman/Containerfile
k3s/Containerfile        # targets: k3s-server, k3s-agent
k3s/common/              # files copied into both k3s images
k3s/server/              # files copied into the server image only
k3s/agent/               # files copied into the agent image only
Makefile                 # used by CI and for local builds
```

The Fedora version is a build argument (`FEDORA_VERSION`), not a directory, so adding a release
is a one-line change to the matrix in `.github/workflows/build.yml`.

## Building locally

```sh
make                              # all images, default Fedora version
make k3s-server FEDORA_VERSION=44
make K3S_VERSION=v1.37.3+k3s1 k3s-agent
```

## Building a qcow2 disk image

```sh
make qcow2 IMAGE=k3s-server                    # -> output/fedora-bootc-k3s-server-45.qcow2
make qcow2 IMAGE=k3s-server COMPRESS=1         # zstd-compressed qcow2 (needs qemu-img)
make qcow2 IMAGE=podman ROOTFS=btrfs CONFIG=config.toml
```

In CI, the `build qcow2 images` workflow builds compressed disk images from the published container
images. Run it manually to get workflow artifacts (kept 3 days), or tick `release` to publish a
GitHub release. It also runs on the 2nd of every month and publishes a release.

Images are built and pulled with rootless podman: a local `make <image>` build is used if present,
otherwise the image is pulled from the registry. [bootc-image-builder](https://github.com/osbuild/bootc-image-builder)
itself has to run rootful, so the image is copied into root's container storage and only that step
runs via `sudo`. `CONFIG` optionally points to a
bootc-image-builder `config.toml` (users, SSH keys, filesystem sizes); usually cloud-init covers this.

## Proxmox VE template

Copy a qcow2 image to the Proxmox host (either a local `make qcow2` build or one from a
`qcow2-*` GitHub release), then create a VM from it and turn it into a template:

```sh
qm create 9010 --name fedora-bootc-k3s-server \
  --memory 4096 --cores 2 --cpu host \
  --machine q35 --bios ovmf \
  --efidisk0 local-lvm:0,efitype=4m \
  --scsihw virtio-scsi-single \
  --scsi0 local-lvm:0,import-from=/tmp/fedora-bootc-k3s-server-45.qcow2,discard=on,ssd=1 \
  --ide2 local-lvm:cloudinit \
  --net0 virtio,bridge=vmbr0 \
  --boot order=scsi0 \
  --serial0 socket --vga serial0 \
  --agent enabled=1 \
  --ostype l26
qm template 9010
```

- `import-from` needs a size of `0` (`local-lvm:0,...`); the disk gets the size of the qcow2.
  Grow it after cloning with `qm disk resize <vmid> scsi0 <size>`, before the first boot.
- `--serial0 socket --vga serial0` makes the serial console the VM's display (`qm terminal <vmid>`
  or noVNC/xterm.js in the web UI).
- `--agent enabled=1` lets Proxmox use the qemu-guest-agent in the image (IP addresses in the
  UI, clean shutdown, fs-freeze for backups). The agent is started by udev once the virtio
  serial port shows up, so nothing has to be enabled in the image.

Create nodes from the template with a full or linked clone and give each its own cloud-init
settings, e.g. the k3s `config.yaml` from the next section as a snippet:

```sh
qm clone 9010 101 --name k3s-server-1 --full
qm set 101 --ciuser core --sshkeys ~/.ssh/id_ed25519.pub --ipconfig0 ip=dhcp
qm set 101 --cicustom user=local:snippets/k3s-server-1.yaml   # snippets must be enabled on the storage
qm disk resize 101 scsi0 32G
qm start 101
```

`--cicustom user=` replaces the user-data Proxmox generates, so put users and SSH keys in the
snippet as well when using it.

## k3s nodes

- The k3s binary (pinned by `K3S_VERSION`, checksum verified) lives in `/usr/bin`, so it is
  upgraded together with the OS by `bootc upgrade`. `kubectl`, `crictl` and `ctr` are symlinks to it.
- SELinux policy comes from Rancher's `k3s-selinux` (coreos build) package.
- Server images ship `/etc/rancher/k3s/config.yaml.d/00-cilium.yaml`
  (`flannel-backend: none`, `disable-kube-proxy`, `disable-network-policy`), so a CNI such as Cilium
  has to be installed after the first server comes up.
- The services (`k3s.service` / `k3s-agent.service`) are **not enabled** by default. Node specific
  settings go in `/etc/rancher/k3s/config.yaml`, typically via cloud-init:

```yaml
#cloud-config
# first server
write_files:
  - path: /etc/rancher/k3s/config.yaml
    content: |
      cluster-init: true
      token: <shared secret>
      tls-san:
        - k3s.example.lan
runcmd:
  - systemctl enable --now k3s
```

```yaml
#cloud-config
# agent
write_files:
  - path: /etc/rancher/k3s/config.yaml
    content: |
      server: https://k3s.example.lan:6443
      token: <shared secret>
runcmd:
  - systemctl enable --now k3s-agent
```

Additional servers use `server:` + `token:` like an agent, but enable `k3s` instead of `k3s-agent`.

Both k3s images ship `/usr/lib/NetworkManager/conf.d/90-k3s-unmanaged.conf`, which keeps
NetworkManager away from CNI and tailscale interfaces (`cilium_*`, `lxc*`, `veth*`, `cni*`,
`flannel*`, `tailscale*`).

### Bootstrapping Cilium, then handing it to Argo CD

Until a CNI is installed, nodes stay `NotReady` and pods fail with
`cni plugin not initialized`. Cilium is **not** part of the image: it is cluster configuration
that Argo CD should own. Content under `/var` (such as k3s's `server/manifests`) is also only
copied in on first install and never updated by `bootc upgrade`.

Don't bootstrap Cilium with a k3s `HelmChart` manifest either. k3s keeps re-applying it and would
fight with Argo CD, and deleting the `HelmChart` later runs `helm uninstall`, which removes the
cluster network.

1. **Install Cilium once with Helm** on the first server, after k3s is up:

   ```sh
   # where k3s's containerd expects CNI config and binaries (has changed between k3s releases)
   grep -E 'bin_dir|conf_dir' /var/lib/rancher/k3s/agent/etc/containerd/config.toml

   helm repo add cilium https://helm.cilium.io
   helm install cilium cilium/cilium --version <version> -n kube-system -f cilium-values.yaml
   ```

   ```yaml
   # cilium-values.yaml: keep this file in the Argo CD repo, it is reused in step 3
   kubeProxyReplacement: true
   # no kube-proxy, so Cilium cannot reach the API server through the service IP
   k8sServiceHost: k3s.example.lan   # reachable from every node, never 127.0.0.1
   k8sServicePort: 6443
   ipam:
     mode: kubernetes                # use k3s's pod CIDRs (10.42.0.0/16)
   cni:
     confPath: /var/lib/rancher/k3s/agent/etc/cni/net.d   # conf_dir from above
     binPath: /var/lib/rancher/k3s/data/cni               # bin_dir from above
   operator:
     replicas: 1                     # raise with more servers
   hubble:
     tls:
       auto:
         # the default (helm) generates new certificates on every render,
         # which Argo CD shows as a permanent diff
         method: cronJob
   ```

   Wait until the nodes become `Ready` (`kubectl get nodes`).

2. **Install Argo CD.** Its pods need a working CNI, so this has to happen after step 1.

3. **Let Argo CD adopt Cilium** with an `Application` that uses the **same chart version,
   release name, namespace and values**, so the first sync changes nothing:

   ```yaml
   apiVersion: argoproj.io/v1alpha1
   kind: Application
   metadata:
     name: cilium
     namespace: argocd
   spec:
     project: default
     sources:
       - repoURL: https://helm.cilium.io
         chart: cilium
         targetRevision: <version>
         helm:
           releaseName: cilium
           valueFiles:
             - $values/cilium/values.yaml
       - repoURL: <your gitops repo>
         targetRevision: main
         ref: values
     destination:
       server: https://kubernetes.default.svc
       namespace: kube-system
     syncPolicy:
       syncOptions:
         - ServerSideApply=true
   ```

   Check that the first sync shows no unexpected changes before turning on automated sync.

4. **Delete the Helm release record.** Argo CD renders the chart itself and does not use Helm
   releases, so this secret is only clutter (and `helm upgrade` must not be used any more):

   ```sh
   kubectl -n kube-system delete secret -l owner=helm,name=cilium
   ```

From then on, Cilium upgrades and value changes go through Git only.

### Updates and reboots

On k3s nodes, `bootc-fetch-apply-updates.timer` only **downloads and stages** new images
(`bootc upgrade`, without `--apply`); nodes never reboot by themselves. Rebooting into the
staged image is left to [kured](https://kured.dev), which takes a cluster-wide lock, so one
node at a time is cordoned, drained, rebooted and uncordoned.

The images ship `/usr/libexec/bootc-reboot-required`, which exits 0 while an update is staged.
kured runs it on the host as its reboot sentinel. Install kured with the k3s Helm controller by
placing this on a server in `/var/lib/rancher/k3s/server/manifests/kured.yaml`:

```yaml
apiVersion: helm.cattle.io/v1
kind: HelmChart
metadata:
  name: kured
  namespace: kube-system
spec:
  repo: https://kubereboot.github.io/charts
  chart: kured
  targetNamespace: kube-system
  valuesContent: |-
    configuration:
      rebootSentinelCommand: /usr/libexec/bootc-reboot-required
      period: 1h
      # optional maintenance window
      # startTime: "02:00"
      # endTime: "05:00"
      # timeZone: Europe/Stockholm
```

kured reboots nodes in any order. That is fine for Fedora and k3s patch updates, but roll out
k3s **minor** version bumps (e.g. 1.37 → 1.38) servers first: the kubelet on an agent must
never be newer than the API server.
