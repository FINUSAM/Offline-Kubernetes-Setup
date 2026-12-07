#!/usr/bin/env bash
# =============================================================================
# 04-join-worker.sh
# Run on each WORKER node, fully offline, as root.
# Prepares the node (runs 02-prepare-node.sh if it has not run yet), then joins
# the cluster with the join command from the control plane.
# Usage: sudo ./04-join-worker.sh                      (asks for the join command)
#        sudo ./04-join-worker.sh kubeadm join <master-ip>:6443 --token <t> --discovery-token-ca-cert-hash sha256:<h>
# =============================================================================
set -Eeuo pipefail
trap 'echo "ERROR (exit $?) at line $LINENO: $BASH_COMMAND" >&2' ERR

CRI_SOCKET="unix:///run/containerd/containerd.sock"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

[[ $EUID -eq 0 ]] || { echo "Error: run as root (sudo $0)"; exit 1; }

# --- 1. Prepare the node if needed ----------------------------------------------
if command -v kubeadm >/dev/null 2>&1 && systemctl is-active --quiet containerd \
   && ctr -n k8s.io images ls -q 2>/dev/null | grep kube-proxy >/dev/null; then
  echo "Node already prepared (kubeadm, containerd and images present)."
else
  echo "Node not prepared yet - running 02-prepare-node.sh..."
  [[ -f "$SCRIPT_DIR/02-prepare-node.sh" ]] || { echo "Error: 02-prepare-node.sh not found next to this script"; exit 1; }
  bash "$SCRIPT_DIR/02-prepare-node.sh"
fi
if [[ -f /etc/kubernetes/kubelet.conf ]]; then
  echo "Error: this node has already joined a cluster. Reset it first: sudo kubeadm reset -f"
  exit 1
fi
echo ""

# --- 2. Get the join command ------------------------------------------------------
if (( $# > 0 )); then
  JOIN_COMMAND="$*"
else
  echo "=========================================================================="
  echo "WORKER NODE READY TO JOIN THE CLUSTER ($(hostname))"
  echo ""
  echo "On the MASTER node, run:  kubeadm token create --print-join-command"
  echo "It looks like:  kubeadm join <master-ip>:6443 --token <token> --discovery-token-ca-cert-hash sha256:<hash>"
  echo "=========================================================================="
  read -r -p "Paste the join command from the master and press Enter: " JOIN_COMMAND
fi

read -r -a JOIN_ARGS <<< "$JOIN_COMMAND"
[[ "${JOIN_ARGS[0]:-}" == "sudo" ]] && JOIN_ARGS=("${JOIN_ARGS[@]:1}")
if [[ "${JOIN_ARGS[0]:-}" != "kubeadm" || "${JOIN_ARGS[1]:-}" != "join" ]]; then
  echo "Error: invalid join command - it must start with 'kubeadm join'"
  exit 1
fi
if [[ " ${JOIN_ARGS[*]} " != *" --cri-socket"* ]]; then
  JOIN_ARGS+=(--cri-socket "$CRI_SOCKET")
fi

# --- 3. Check the API server is reachable -------------------------------------------
API_ENDPOINT="${JOIN_ARGS[2]:-}"
if [[ "$API_ENDPOINT" == *:* ]]; then
  API_HOST="${API_ENDPOINT%:*}"
  API_PORT="${API_ENDPOINT##*:}"
  if ! timeout 5 bash -c "exec 3<>/dev/tcp/${API_HOST}/${API_PORT}" 2>/dev/null; then
    echo "Warning: cannot reach ${API_ENDPOINT}. Check routing and that TCP ${API_PORT} is open on the master."
  fi
fi

# --- 4. Join ------------------------------------------------------------------------
echo "Joining the cluster as $(hostname)..."
if "${JOIN_ARGS[@]}"; then
  echo "Successfully joined the cluster!"
else
  echo "Error: failed to join the cluster. Common causes:"
  echo "  - Token expired (24 h): on the master run 'kubeadm token create --print-join-command'"
  echo "  - TCP 6443 blocked between this node and the master"
  echo "  - Clocks out of sync (certificate errors): point all nodes at a local NTP server"
  echo "  - Same hostname as another node: change it with hostnamectl, then 'kubeadm reset -f'"
  exit 1
fi

echo ""
echo "Next steps (on the MASTER node):"
echo "  1. kubectl get nodes                  # this worker turns Ready in 1-2 minutes"
echo "  2. kubectl get pods -n kube-system    # calico-node starts on the new worker"
echo "  3. Optional: kubectl label node $(hostname) node-role.kubernetes.io/worker="
