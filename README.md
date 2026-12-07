# Offline Kubernetes 1.36 with Calico

Scripts to build a Kubernetes 1.36 cluster with Calico networking on Ubuntu nodes that have **no internet access**. Everything is downloaded once on an online machine and packed into two files, `master.tar.gz` and `worker.tar.gz`, which you copy to the nodes.

| Script | Runs on | What it does |
| --- | --- | --- |
| `01-build-offline-bundle.sh` | Online machine | Downloads packages, binaries and images; builds `master.tar.gz`, `worker.tar.gz` and `SHA256SUMS` |
| `02-prepare-node.sh` | Every node | Checks the node, installs containerd, runc, CNI plugins, kubeadm, kubelet, kubectl and imports all images |
| `03-init-control-plane.sh` | Master | Runs `kubeadm init`, installs Calico and prints the worker join command |
| `04-join-worker.sh` | Each worker | Runs `02-prepare-node.sh` if needed, then joins the cluster |

## Versions

| Component | Version |
| --- | --- |
| Kubernetes | 1.36.x (latest patch from pkgs.k8s.io at build time) |
| containerd | 2.3.x (latest 2.3 patch) |
| runc, CNI plugins | latest stable |
| Calico | v3.33.1 (manifest install) |
| crictl | latest 1.36.x, optional (kubeadm does not need it) |

The exact versions used are written to `k8s-1.36-offline/versions.env` inside each tar file. To change them, edit the variables at the top of `01-build-offline-bundle.sh`.

## Before you start

### Online machine

- Linux with **Docker** (running) and **curl**, internet access and about 3 GB free disk.
- Your user can run `docker` without sudo, or run script 01 with `sudo`.
- At the top of `01-build-offline-bundle.sh`, set `UBUNTU_VERSION` and `ARCH` to match the nodes (defaults: `24.04`, `amd64`).

### Every node

- **Ubuntu 24.04** (or whatever `UBUNTU_VERSION` you built for), amd64, cgroup v2 (the default).
- **Master: at least 2 vCPU and 2 GB RAM.** kubeadm refuses to start with less than 1.7 GB. On AWS, `t3.small` is the minimum and `t3.medium` is better. Workers: 2 GB or more recommended.
- **Unique lowercase hostname**, for example `master`, `worker-1`. Script 02 stops on `ubuntu`, `localhost`, capitals or underscores:
  ```bash
  sudo hostnamectl set-hostname master
  ```
  The hostname must resolve, so add every node to `/etc/hosts` if you have no internal DNS (AWS default hostnames already resolve).
- **A default route**, even if it does not reach the internet. kubelet needs it to pick the node IP.
- **Clocks in sync** (a local NTP server), or joins fail with certificate errors.
- **A clean node:** no `containerd.io`, `containerd` or Docker packages from an earlier install, and not part of another cluster. Script 02 checks both and prints the command to fix it.

### Network between the nodes

| Port / protocol | Direction | Used by |
| --- | --- | --- |
| TCP 6443 | workers → master | Kubernetes API |
| TCP 2379–2380 | master | etcd |
| TCP 10250 | all nodes | kubelet |
| TCP 10257, 10259 | master | controller-manager, scheduler |
| TCP 179 | all nodes | Calico BGP |
| IP protocol 4 (IP-in-IP) | all nodes | Calico pod traffic |
| TCP 30000–32767 | all nodes | NodePort services |

On **AWS**, the simplest setup is one security group for all nodes with an inbound rule that allows **all traffic from the same security group**. Otherwise add the rules above, using "Custom protocol 4" for IP-in-IP.

The pod network is `10.10.0.0/16` and the service network is `10.96.0.0/12`. Neither may overlap the network your nodes are on.

## Step 1: Build the bundles (online machine)

```bash
git clone <this-repo-url>
cd <this-repo>
chmod +x *.sh
./01-build-offline-bundle.sh
```

It produces three files in the current folder:

| File | Contents |
| --- | --- |
| `master.tar.gz` | `02-prepare-node.sh`, `03-init-control-plane.sh`, `k8s-1.36-offline/` with all images |
| `worker.tar.gz` | `02-prepare-node.sh`, `04-join-worker.sh`, `k8s-1.36-offline/` without the control-plane images |
| `SHA256SUMS` | Checksums of both tar files |

## Step 2: Copy the files to the nodes

Use USB or internal SCP:

```bash
scp master.tar.gz SHA256SUMS ubuntu@<master-ip>:~/
scp worker.tar.gz SHA256SUMS ubuntu@<worker-ip>:~/
```

On each node, check the copy is not corrupted:

```bash
sha256sum -c --ignore-missing SHA256SUMS
```

## Step 3: Master node

```bash
# unzip the tar file
tar -xvf master.tar.gz

# run the first script
sudo ./02-prepare-node.sh

# get private ip of the node
ip a

# run the master node final script
sudo ./03-init-control-plane.sh <node-private-ip>
```

Script 03 sets up the cluster, installs Calico, waits for it to be ready and ends by printing the exact line to run on each worker:

```text
sudo ./04-join-worker.sh kubeadm join <node-private-ip>:6443 --token XXXXXXXX --discovery-token-ca-cert-hash sha256:XXXXXXXX
```

To use a different pod network, pass it as a second argument: `sudo ./03-init-control-plane.sh <node-private-ip> 10.20.0.0/16`.

## Step 4: Worker node

```bash
# unzip the tar file
tar -xvf worker.tar.gz

# run the command printed from master
sudo ./04-join-worker.sh kubeadm join <node-private-ip>:6443 --token XXXXXXXX --discovery-token-ca-cert-hash sha256:XXXXXXXX
```

Script 04 runs `02-prepare-node.sh` itself, so keep both scripts and the `k8s-1.36-offline/` folder together. You can also run `sudo ./04-join-worker.sh` with no arguments and paste the join command when asked.

The token is valid for 24 hours. To get a new join command, run on the master:

```bash
kubeadm token create --print-join-command
```

## Step 5: Verify (on the master)

```bash
kubectl get nodes -o wide        # all nodes Ready within 1-2 minutes
kubectl get pods -A              # everything Running

# pod-to-pod across nodes + DNS, using the bundled busybox image
kubectl create deployment nettest --image=docker.io/library/busybox:1.37 --replicas=2 -- sleep 3600
kubectl rollout status deployment/nettest
kubectl get pods -l app=nettest -o wide
P1=$(kubectl get pods -l app=nettest -o jsonpath='{.items[0].metadata.name}')
IP2=$(kubectl get pods -l app=nettest -o jsonpath='{.items[1].status.podIP}')
kubectl exec "$P1" -- ping -c 3 "$IP2"
kubectl exec "$P1" -- nslookup kubernetes.default.svc.cluster.local
kubectl delete deployment nettest
```

## Troubleshooting

Every script prints `ERROR (exit N) at line X: <command>` when something fails.

| Symptom | Cause | Fix |
| --- | --- | --- |
| `[ERROR Mem]: the system RAM (908 MB) is less than the minimum 1700 MB` | Master too small | Stop the instance, change it to 2 GB+ (`t3.small`/`t3.medium`), start it and re-run script 03 |
| Script 02: "hostname ... is a default name" / "not a valid node name" | Hostname is `ubuntu`/`localhost` or has capitals/underscores | `sudo hostnamectl set-hostname <name>`, re-run |
| Script 02: "found container runtime package(s)" | containerd/Docker from an earlier online install | Run the `apt-get purge` command it prints (works offline, also removes Docker), re-run |
| Script 02 or 04: "already belongs to a cluster" | Node was set up before | `sudo kubeadm reset -f && sudo rm -rf /etc/cni/net.d`, re-run |
| kubelet: "unable to select an IP from default routes" | No default route | `ip route add default via <gateway or own IP> dev <nic>` and make it persistent in netplan |
| Pod stuck in `ErrImagePull` / `ImagePullBackOff` | Image missing from the bundle | `sudo ctr -n k8s.io images ls -q \| grep <name>`; add it to `EXTRA_IMAGES` in script 01 and rebuild |
| Node `NotReady`, `calico-node` not ready | TCP 179 or IP protocol 4 blocked | Open the ports above (on AWS, allow all traffic within the security group) |
| Join fails with token or certificate errors | Token expired or clocks out of sync | `kubeadm token create --print-join-command`; sync clocks |

### Start over on a node

```bash
sudo kubeadm reset -f
sudo rm -rf /etc/cni/net.d $HOME/.kube/config
sudo iptables -F && sudo iptables -t nat -F && sudo iptables -t mangle -F && sudo iptables -X
sudo systemctl restart containerd
```

## Notes

- Images must be imported into containerd's `k8s.io` namespace (`ctr -n k8s.io images import`). `docker load` does not make them visible to kubelet. Use the same method for later offline upgrades.
- `kubeadm init` gets the version explicitly (`--kubernetes-version`). Without it, kubeadm first tries the internet, waits for that to time out and then uses its own version.
- Calico runs from the `calico.yaml` manifest with `imagePullPolicy: IfNotPresent`, so it never pulls from the internet.
