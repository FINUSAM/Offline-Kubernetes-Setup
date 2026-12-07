#!/usr/bin/env bash
# =============================================================================
# 03-init-control-plane.sh
# Run ONCE on the control-plane node, after 02-prepare-node.sh, as root.
# Usage: sudo ./03-init-control-plane.sh [ADVERTISE_IP] [POD_CIDR]
# =============================================================================
set -Eeuo pipefail
trap 'echo "ERROR (exit $?) at line $LINENO: $BASH_COMMAND" >&2' ERR

KUBE_MINOR="1.36"
BUNDLE="k8s-${KUBE_MINOR}-offline"
ADVERTISE_IP="${1:-$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' || true)}"
POD_CIDR="${2:-10.10.0.0/16}"    # must NOT overlap your LAN or service CIDR (10.96.0.0/12)

[[ $EUID -eq 0 ]] || { echo "Error: run as root (sudo $0)"; exit 1; }
[[ -n "$ADVERTISE_IP" ]] || { echo "Error: could not detect node IP; pass it: $0 <ip>"; exit 1; }
# Find the bundle: run from inside the extracted folder, or next to it
if [[ -f ./versions.env ]]; then
  BUNDLE_DIR="$PWD"
elif [[ -d "$BUNDLE" ]]; then
  BUNDLE_DIR="$PWD/$BUNDLE"
else
  echo "Error: $BUNDLE/ not found - run 02-prepare-node.sh first"; exit 1
fi
command -v kubeadm >/dev/null 2>&1 || { echo "Error: kubeadm not installed - run 02-prepare-node.sh first"; exit 1; }
# shellcheck disable=SC1091
source "$BUNDLE_DIR/versions.env"

echo "Initialising Kubernetes v${K8S_VERSION} on ${ADVERTISE_IP} (pod CIDR ${POD_CIDR})"
echo ""

# --- 1. kubeadm init ---
# Explicit version: without it kubeadm first tries dl.k8s.io, times out offline,
# then falls back to its own version.
kubeadm init \
  --kubernetes-version "v${K8S_VERSION}" \
  --apiserver-advertise-address "${ADVERTISE_IP}" \
  --pod-network-cidr "${POD_CIDR}" \
  --cri-socket unix:///run/containerd/containerd.sock \
  --upload-certs

# --- 2. kubeconfig for root and for the sudo user -------------------------------
export KUBECONFIG=/etc/kubernetes/admin.conf
if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
  USER_HOME=$(getent passwd "$SUDO_USER" | cut -d: -f6)
  mkdir -p "$USER_HOME/.kube"
  cp -f /etc/kubernetes/admin.conf "$USER_HOME/.kube/config"
  chown "$(id -u "$SUDO_USER"):$(id -g "$SUDO_USER")" "$USER_HOME/.kube/config"
fi
mkdir -p /root/.kube && cp -f /etc/kubernetes/admin.conf /root/.kube/config

# --- 3. Calico (manifest install, images already in containerd) -----------------
echo ""
echo "Installing Calico ${CALICO_VERSION}..."
cp "$BUNDLE_DIR/manifests/calico.yaml" ./calico.yaml
# Set the IP pool to the kubeadm pod CIDR (uncomments CALICO_IPV4POOL_CIDR)
sed -i -E \
  -e 's|^([[:space:]]*)# - name: CALICO_IPV4POOL_CIDR|\1- name: CALICO_IPV4POOL_CIDR|' \
  -e "s|^([[:space:]]*)#   value: \"192.168.0.0/16\"|\1  value: \"${POD_CIDR}\"|" \
  calico.yaml
# Never pull from the internet
sed -i -E 's/imagePullPolicy: (Always|IfNotPresent)/imagePullPolicy: IfNotPresent/' calico.yaml

kubectl apply --server-side --force-conflicts -f calico.yaml

CALICO_NS=$(kubectl get ds -A -l k8s-app=calico-node -o jsonpath='{.items[0].metadata.namespace}')
# Pick the NIC that routes to the control plane (avoids wrong-NIC detection on multi-NIC servers)
kubectl -n "$CALICO_NS" set env daemonset/calico-node IP_AUTODETECTION_METHOD="can-reach=${ADVERTISE_IP}"

echo "Waiting for Calico to become ready (up to 5 min)..."
kubectl -n "$CALICO_NS" rollout status daemonset/calico-node --timeout=300s
kubectl -n "$CALICO_NS" rollout status deployment/calico-kube-controllers --timeout=300s
kubectl wait --for=condition=Ready "node/$(hostname | tr '[:upper:]' '[:lower:]')" --timeout=180s || true

echo ""
kubectl get nodes -o wide
kubectl get pods -A
echo ""
JOIN_CMD=$(kubeadm token create --print-join-command)
echo "=========================================================================="
echo "MASTER NODE SETUP COMPLETE - $(hostname) (${ADVERTISE_IP})"
echo ""
echo "On each WORKER (after: tar -xvf worker.tar.gz), run:"
echo "  sudo ./04-join-worker.sh ${JOIN_CMD}"
echo ""
echo "Get a fresh join command later with: kubeadm token create --print-join-command"
echo "=========================================================================="
