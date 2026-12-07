#!/usr/bin/env bash
# =============================================================================
# 01-build-offline-bundle.sh
# Build an offline bundle for Kubernetes 1.36 + containerd + Calico.
# Run on an INTERNET-CONNECTED machine that has Docker and curl.
# The .deb packages are resolved inside an Ubuntu container that matches the
# target nodes, so this machine can run any Linux distro.
# Output (in the current folder):
#   master.tar.gz  -> copy to the master node  (bundle + 02 + 03)
#   worker.tar.gz  -> copy to each worker node (bundle + 02 + 04)
#   SHA256SUMS     -> checksums to verify the copies
# =============================================================================
set -Eeuo pipefail
trap 'echo "ERROR (exit $?) at line $LINENO: $BASH_COMMAND" >&2' ERR

KUBE_MINOR="1.36"          # Kubernetes minor version (latest 1.36.x patch is picked)
UBUNTU_VERSION="24.04"     # MUST match the target nodes (22.04 or 24.04)
ARCH="amd64"               # amd64 or arm64 (must match the target nodes)
CALICO_VERSION="v3.33.1"   # Calico release whose calico.yaml + images are bundled
CONTAINERD_SERIES="v2.3"   # containerd line recommended for Kubernetes 1.36
CONTAINERD_VERSION=""      # e.g. v2.3.4 ; empty = latest patch of CONTAINERD_SERIES
RUNC_VERSION=""            # e.g. v1.4.3 ; empty = latest stable from GitHub
CNI_PLUGINS_VERSION=""     # e.g. v1.8.0 ; empty = latest stable from GitHub
CRICTL_VERSION=""          # e.g. v1.36.0 ; empty = latest v1.36.x (optional debug tool, kubeadm does not need it)
EXTRA_IMAGES=("docker.io/library/busybox:1.37")   # extra images to bundle (used for testing)

BASE_DIR="k8s-${KUBE_MINOR}-offline"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The node scripts must sit next to this script; they go into the tar files
for s in 02-prepare-node.sh 03-init-control-plane.sh 04-join-worker.sh; do
  [[ -f "$SCRIPT_DIR/$s" ]] || { echo "Error: $s not found in $SCRIPT_DIR - keep all four scripts together."; exit 1; }
done

for cmd in docker curl tar; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Error: $cmd is not installed. Please install $cmd first."
    exit 1
  fi
done
echo "docker and curl are installed. Continuing..."

# Newest stable vX.Y.Z tag of a GitHub repo (skips rc/beta and api/ tags).
# Optional 2nd argument limits it to one release line, e.g. "v2.3".
latest_tag() {
  curl -fsSL "https://api.github.com/repos/$1/releases?per_page=100" \
    | grep '"tag_name"' | cut -d'"' -f4 \
    | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | grep -F "${2:-v}" | sort -V | tail -n1 || true
}

CONTAINERD_VERSION=${CONTAINERD_VERSION:-$(latest_tag containerd/containerd "${CONTAINERD_SERIES}.")}
RUNC_VERSION=${RUNC_VERSION:-$(latest_tag opencontainers/runc)}
CNI_PLUGINS_VERSION=${CNI_PLUGINS_VERSION:-$(latest_tag containernetworking/plugins)}
CRICTL_VERSION=${CRICTL_VERSION:-$(latest_tag kubernetes-sigs/cri-tools "v${KUBE_MINOR}.")}
for v in CONTAINERD_VERSION RUNC_VERSION CNI_PLUGINS_VERSION; do
  [[ -n "${!v}" ]] || { echo "Error: could not look up $v on GitHub (rate limit?). Set it at the top of the script."; exit 1; }
done

echo ""
echo "Kubernetes : ${KUBE_MINOR}.x (Ubuntu ${UBUNTU_VERSION}, ${ARCH})"
echo "containerd : ${CONTAINERD_VERSION}"
echo "runc       : ${RUNC_VERSION}"
echo "CNI plugins: ${CNI_PLUGINS_VERSION}"
echo "crictl     : ${CRICTL_VERSION:-not found (optional, skipped)}"
echo "Calico     : ${CALICO_VERSION}"
echo "Location   : ${BASE_DIR}"
echo ""

rm -rf "$BASE_DIR" "$BASE_DIR.tar.gz" master.tar.gz worker.tar.gz SHA256SUMS
mkdir -p "$BASE_DIR"/{deb_files/partial,image_files,bin_files,manifests}

# -----------------------------------------------------------------------------
# 1. Debian packages (kubeadm, kubelet, kubectl + every dependency)
#    Resolved in a clean ubuntu:${UBUNTU_VERSION} container, so the bundle holds
#    everything a minimal node is missing.
# -----------------------------------------------------------------------------
echo "Downloading Kubernetes packages inside ubuntu:${UBUNTU_VERSION}..."
docker run --rm --platform "linux/${ARCH}" \
  -v "$PWD/$BASE_DIR:/out" \
  -e KUBE_MINOR="$KUBE_MINOR" -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
  "ubuntu:${UBUNTU_VERSION}" bash -Eeuo pipefail -c '
    trap "echo \"ERROR inside container (exit \$?) at line \$LINENO: \$BASH_COMMAND\" >&2" ERR
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq curl gpg ca-certificates >/dev/null
    mkdir -p /etc/apt/keyrings
    curl -fsSL "https://pkgs.k8s.io/core:/stable:/v${KUBE_MINOR}/deb/Release.key" \
      | gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
    echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v${KUBE_MINOR}/deb/ /" \
      > /etc/apt/sources.list.d/kubernetes.list
    apt-get update -qq

    VER=$(apt-cache madison kubeadm | awk "NR==1 {print \$3}")
    [[ -n "$VER" ]] || { echo "ERROR: kubeadm not found in the pkgs.k8s.io v${KUBE_MINOR} repo" >&2; exit 1; }
    echo "Latest kubeadm package: $VER"
    echo "$VER" > /out/K8S_DEB_VERSION

    apt-get install -y -qq --download-only -o Dir::Cache::archives=/out/deb_files \
      "kubeadm=$VER" "kubelet=$VER" "kubectl=$VER" \
      conntrack socat ebtables ethtool ipset iptables iproute2 kmod >/dev/null
    rm -rf /out/deb_files/partial /out/deb_files/lock

    # Use the downloaded kubeadm to list the exact images for this version
    mkdir -p /tmp/kubeadm
    dpkg-deb -x /out/deb_files/kubeadm_*.deb /tmp/kubeadm
    /tmp/kubeadm/usr/bin/kubeadm config images list --kubernetes-version "v${VER%%-*}" \
      > /out/images-k8s.txt

    chown -R "$HOST_UID:$HOST_GID" /out
  '
K8S_DEB_VERSION=$(cat "$BASE_DIR/K8S_DEB_VERSION")
K8S_VERSION=${K8S_DEB_VERSION%%-*}
echo "Packages saved to $BASE_DIR/deb_files ($(ls "$BASE_DIR/deb_files" | wc -l) files)"
echo ""

# -----------------------------------------------------------------------------
# 2. containerd, runc and CNI plugin binaries
# -----------------------------------------------------------------------------
echo "Downloading containerd, runc and CNI plugins..."
cd "$BASE_DIR/bin_files"
curl -fsSLO "https://github.com/containerd/containerd/releases/download/${CONTAINERD_VERSION}/containerd-${CONTAINERD_VERSION#v}-linux-${ARCH}.tar.gz"
curl -fsSLo containerd.service "https://raw.githubusercontent.com/containerd/containerd/${CONTAINERD_VERSION}/containerd.service"
curl -fsSLo "runc.${ARCH}" "https://github.com/opencontainers/runc/releases/download/${RUNC_VERSION}/runc.${ARCH}"
curl -fsSLO "https://github.com/containernetworking/plugins/releases/download/${CNI_PLUGINS_VERSION}/cni-plugins-linux-${ARCH}-${CNI_PLUGINS_VERSION}.tgz"
if [[ -n "$CRICTL_VERSION" ]]; then
  curl -fsSLO "https://github.com/kubernetes-sigs/cri-tools/releases/download/${CRICTL_VERSION}/crictl-${CRICTL_VERSION}-linux-${ARCH}.tar.gz"
fi
ls -lh
cd ../..
echo ""

# -----------------------------------------------------------------------------
# 3. Calico manifest
# -----------------------------------------------------------------------------
echo "Downloading Calico ${CALICO_VERSION} manifest..."
curl -fsSLo "$BASE_DIR/manifests/calico.yaml" \
  "https://raw.githubusercontent.com/projectcalico/calico/${CALICO_VERSION}/manifests/calico.yaml"
grep -E '^[[:space:]]*image:' "$BASE_DIR/manifests/calico.yaml" \
  | awk '{print $2}' | tr -d '"' | sort -u > "$BASE_DIR/images-calico.txt"
echo "Calico images:"; cat "$BASE_DIR/images-calico.txt"
echo ""

# -----------------------------------------------------------------------------
# 4. Container images (Kubernetes + Calico) saved as tarballs
# -----------------------------------------------------------------------------
{ cat "$BASE_DIR/images-k8s.txt" "$BASE_DIR/images-calico.txt"; printf '%s\n' "${EXTRA_IMAGES[@]}"; } \
  | sort -u > "$BASE_DIR/images.txt"
cd "$BASE_DIR/image_files"
while read -r IMAGE; do
  [[ -z "$IMAGE" ]] && continue
  echo "Pulling image: $IMAGE"
  docker pull -q --platform "linux/${ARCH}" "$IMAGE" >/dev/null
  FILE_NAME="$(echo "$IMAGE" | sed -E 's#^[^/]+/##; s#[/:@]#_#g').tar"
  echo "Saving image to ${FILE_NAME}"
  # --platform on save needs Docker 28+; fall back for older Docker
  docker save --platform "linux/${ARCH}" -o "$FILE_NAME" "$IMAGE" 2>/dev/null \
    || docker save -o "$FILE_NAME" "$IMAGE"
done < ../images.txt
ls -lh
cd ../..
echo ""

# -----------------------------------------------------------------------------
# 5. Record versions and build master.tar.gz / worker.tar.gz
# -----------------------------------------------------------------------------
cat > "$BASE_DIR/versions.env" <<EOF
K8S_VERSION=${K8S_VERSION}
K8S_DEB_VERSION=${K8S_DEB_VERSION}
UBUNTU_VERSION=${UBUNTU_VERSION}
ARCH=${ARCH}
CONTAINERD_VERSION=${CONTAINERD_VERSION}
RUNC_VERSION=${RUNC_VERSION}
CNI_PLUGINS_VERSION=${CNI_PLUGINS_VERSION}
CRICTL_VERSION=${CRICTL_VERSION}
CALICO_VERSION=${CALICO_VERSION}
EOF

# Each tar extracts to: the node scripts + the k8s-<ver>-offline/ folder.
STAGE="$(mktemp -d)"
mkdir -p "$STAGE/master" "$STAGE/worker"
install -m 755 "$SCRIPT_DIR/02-prepare-node.sh" "$SCRIPT_DIR/03-init-control-plane.sh" "$STAGE/master/"
install -m 755 "$SCRIPT_DIR/02-prepare-node.sh" "$SCRIPT_DIR/04-join-worker.sh" "$STAGE/worker/"

echo "Creating master.tar.gz (all images)..."
tar -czf master.tar.gz -C "$STAGE/master" 02-prepare-node.sh 03-init-control-plane.sh \
  -C "$PWD" "$BASE_DIR"

# Workers never run the control-plane components, so leave those images out
echo "Creating worker.tar.gz (no control-plane images)..."
tar -czf worker.tar.gz \
  --exclude="$BASE_DIR/image_files/kube-apiserver_*" \
  --exclude="$BASE_DIR/image_files/kube-controller-manager_*" \
  --exclude="$BASE_DIR/image_files/kube-scheduler_*" \
  --exclude="$BASE_DIR/image_files/etcd_*" \
  -C "$STAGE/worker" 02-prepare-node.sh 04-join-worker.sh \
  -C "$PWD" "$BASE_DIR"
rm -rf "$STAGE"

sha256sum master.tar.gz worker.tar.gz > SHA256SUMS

echo ""
echo "=========================================================================="
echo "Done. Files in $(pwd):"
ls -lh master.tar.gz worker.tar.gz SHA256SUMS
echo ""
cat "$BASE_DIR/versions.env"
echo ""
echo "Copy master.tar.gz + SHA256SUMS to the master node,"
echo "     worker.tar.gz + SHA256SUMS to each worker node."
echo "=========================================================================="
