#!/usr/bin/env bash
# =============================================================================
# 02-prepare-node.sh
# Run on EVERY node (control plane and workers), fully offline, as root.
# Run it from the folder where master.tar.gz / worker.tar.gz was extracted.
# Installs containerd/runc/CNI, kubeadm/kubelet/kubectl and loads all images.
# =============================================================================
set -Eeuo pipefail
trap 'echo "ERROR (exit $?) at line $LINENO: $BASH_COMMAND" >&2' ERR

KUBE_MINOR="1.36"
BUNDLE="k8s-${KUBE_MINOR}-offline"

[[ $EUID -eq 0 ]] || { echo "Error: run as root (sudo $0)"; exit 1; }

# --- Pre-flight checks --------------------------------------------------------
# Hostname: must be unique, not a default name, and a valid lowercase node name
NODE_NAME=$(hostname)
if [[ "$NODE_NAME" == "ubuntu" || "$NODE_NAME" == "localhost" ]]; then
  echo "Error: hostname '$NODE_NAME' is a default name. Set a unique one first, e.g.:"
  echo "       sudo hostnamectl set-hostname master     (or worker-1, worker-2, ...)"
  exit 1
fi
if [[ ! "$NODE_NAME" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$ ]]; then
  echo "Error: hostname '$NODE_NAME' is not a valid node name (lowercase letters, digits, '-' and '.' only)."
  echo "       sudo hostnamectl set-hostname <new-name>"
  exit 1
fi
if ! getent hosts "$NODE_NAME" >/dev/null; then
  echo "Warning: hostname '$NODE_NAME' does not resolve. Add it to /etc/hosts:  <node-ip> $NODE_NAME"
fi
echo "Hostname: $NODE_NAME"

# Leftovers from an earlier (online) install: a packaged containerd/Docker
# conflicts with the containerd this script installs in /usr/local.
LEFTOVER=()
for pkg in containerd.io containerd docker-ce docker.io; do
  if dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep "install ok installed" >/dev/null; then
    LEFTOVER+=("$pkg")
  fi
done
if (( ${#LEFTOVER[@]} > 0 )); then
  echo "Error: found container runtime package(s) from an earlier install: ${LEFTOVER[*]}"
  echo "       Two containerd installs conflict. Remove them first (works offline; this also removes Docker):"
  echo "       sudo systemctl stop kubelet containerd 2>/dev/null; sudo apt-get purge -y ${LEFTOVER[*]}"
  exit 1
fi
if [[ -f /etc/kubernetes/kubelet.conf || -f /etc/kubernetes/admin.conf ]]; then
  echo "Error: this node already belongs to a cluster (/etc/kubernetes holds its configs)."
  echo "       Reset it first:  sudo kubeadm reset -f && sudo rm -rf /etc/cni/net.d"
  exit 1
fi

if [[ "$(stat -fc %T /sys/fs/cgroup)" != "cgroup2fs" ]]; then
  echo "Error: this node uses cgroup v1. Kubernetes 1.35+ kubelet refuses to start on cgroup v1."
  echo "Use Ubuntu 22.04/24.04 defaults (cgroup v2) and reboot."
  exit 1
fi
if command -v kubeadm >/dev/null 2>&1; then
  echo "Warning: kubeadm already installed ($(kubeadm version -o short)). Continuing will overwrite."
fi
if [[ -z "$(ip route show default)" ]]; then
  echo "Warning: no default route. kubelet/kubeadm need one to pick the node IP."
  echo "         Add one (it does not need to reach the internet), e.g.:"
  echo "         ip route add default via <your-gateway-or-own-ip> dev <nic>"
fi

# Find the bundle: run from inside the extracted folder, or next to it / the .tar.gz
if [[ -f ./versions.env ]]; then
  BUNDLE_DIR="$PWD"
else
  if [[ ! -d "$BUNDLE" ]]; then
    [[ -f "$BUNDLE.tar.gz" ]] || { echo "Error: $BUNDLE.tar.gz not found in $(pwd)"; exit 1; }
    echo "Extracting $BUNDLE.tar.gz..."
    tar -xzf "$BUNDLE.tar.gz"
  fi
  BUNDLE_DIR="$PWD/$BUNDLE"
fi
cd "$BUNDLE_DIR"
# shellcheck disable=SC1091
source ./versions.env
echo "Installing Kubernetes ${K8S_VERSION} | containerd ${CONTAINERD_VERSION} | Calico ${CALICO_VERSION}"
echo ""

# --- 1. Swap off --------------------------------------------------------------
echo "Disabling swap..."
swapoff -a
sed -ri '/^[^#].*[[:space:]]swap[[:space:]]/s/^/#/' /etc/fstab

# --- 2. Kernel modules and sysctl ----------------------------------------------
echo "Loading kernel modules and sysctl settings..."
cat > /etc/modules-load.d/k8s.conf <<EOF
overlay
br_netfilter
EOF
modprobe overlay
modprobe br_netfilter
cat > /etc/sysctl.d/99-kubernetes.conf <<EOF
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
sysctl --system >/dev/null

# --- 3. containerd, runc, CNI plugins -------------------------------------------
echo "Installing containerd, runc and CNI plugins..."
tar -C /usr/local -xzf bin_files/containerd-*-linux-"${ARCH}".tar.gz
install -m 755 "bin_files/runc.${ARCH}" /usr/local/sbin/runc
mkdir -p /opt/cni/bin
tar -C /opt/cni/bin -xzf bin_files/cni-plugins-linux-"${ARCH}"-*.tgz
install -D -m 644 bin_files/containerd.service /usr/local/lib/systemd/system/containerd.service
# crictl is optional (kubeadm does not need it); install it if the bundle has it
if compgen -G "bin_files/crictl-*-linux-${ARCH}.tar.gz" >/dev/null; then
  tar -C /usr/local/bin -xzf bin_files/crictl-*-linux-"${ARCH}".tar.gz
fi

PAUSE_IMAGE=$(grep '/pause:' images-k8s.txt)
mkdir -p /etc/containerd
containerd config default > /etc/containerd/config.toml
# systemd cgroup driver for runc
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
# pin the sandbox (pause) image to the one we imported, so containerd never pulls it
sed -i -E "s#^([[:space:]]*)sandbox = .*#\1sandbox = '${PAUSE_IMAGE}'#" /etc/containerd/config.toml
grep -q 'SystemdCgroup = true' /etc/containerd/config.toml \
  || echo "Warning: SystemdCgroup not set in config.toml - check the runc options section."
grep -q "sandbox = '${PAUSE_IMAGE}'" /etc/containerd/config.toml \
  || echo "Warning: sandbox image not pinned in config.toml - set it to ${PAUSE_IMAGE}."

cat > /etc/crictl.yaml <<EOF
runtime-endpoint: unix:///run/containerd/containerd.sock
image-endpoint: unix:///run/containerd/containerd.sock
timeout: 10
EOF

systemctl daemon-reload
systemctl enable --now containerd
systemctl restart containerd
echo "containerd: $(containerd --version)"
echo ""

# --- 4. Debian packages ---------------------------------------------------------
# Install only packages that are missing or older than the bundled version,
# so dpkg never downgrades something already on the node.
echo "Installing deb packages..."
TO_INSTALL=()
for deb in deb_files/*.deb; do
  pkg=$(dpkg-deb -f "$deb" Package)
  ver=$(dpkg-deb -f "$deb" Version)
  cur=$(dpkg-query -W -f='${Status} ${Version}' "$pkg" 2>/dev/null | awk '/install ok installed/ {print $4}' || true)
  if [[ -z "$cur" ]] || dpkg --compare-versions "$cur" lt "$ver"; then
    TO_INSTALL+=("$deb")
  fi
done
if (( ${#TO_INSTALL[@]} > 0 )); then
  echo "Installing ${#TO_INSTALL[@]} package(s)"
  dpkg -i "${TO_INSTALL[@]}" >/dev/null
else
  echo "All packages already installed - nothing to do"
fi
apt-mark hold kubelet kubeadm kubectl >/dev/null
systemctl enable kubelet >/dev/null 2>&1
kubeadm version -o short
echo ""

# --- 5. Import images into containerd (k8s.io namespace) ------------------------
# NOTE: "docker load" does NOT make images visible to kubelet; they must go
#       into containerd's k8s.io namespace.
echo "Importing images into containerd..."
for img in image_files/*.tar; do
  echo "Importing $img"
  ctr -n k8s.io images import --platform "linux/${ARCH}" "$img" >/dev/null
done
echo ""
ctr -n k8s.io images ls -q
echo ""
echo "Node prepared. Next:"
echo "  control plane: sudo ./03-init-control-plane.sh <this-node-IP>"
echo "  worker       : sudo ./04-join-worker.sh   (paste the join command from the control plane)"
