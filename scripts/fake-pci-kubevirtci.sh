#!/usr/bin/env bash
# Load the fake NIC carrier onto an EXISTING kubevirtci k8s-* worker node (a disposable
# QEMU/KVM VM) for KubeVirt hostdev / VMI tests. Run from the machine that owns the
# provider; it reaches the node only through kubevirtci's own cluster-up/ssh.sh.
#
# It copies scripts/fake-pci-carrier.sh and the pinned third_party sources to
# /tmp/fake-nic on the node (the same way kubevirtci's vfio-gpu/config_vfio_cluster.sh
# stages its payload) and runs it there with --passthrough: fake-iommu for the NIC
# domain, the fake SR-IOV NIC PF, and an exact-BDF vfio-pci bind. It does not create
# KubeVirt objects, labels or VMIs; permittedHostDevices and the VMI are yours.
#
# --mode mock instead loads fake_pci_nic + mock_smartnic on the node (VFs optional), so
# the node itself has a mock SmartNIC for the SR-IOV operator / ovs-cni / TC tests. A PF
# is either handed to vfio-pci (passthrough) or owned by the mock driver, never both:
# run `down` for one mode before `up` for the other.
#
# Usage:
#   KUBEVIRT_PROVIDER=k8s-1.36 fake-pci-kubevirtci.sh preflight \
#       --kubevirtci DIR --node node01 --pf facb:00:00.0 [--mode passthrough|mock] [--vfs N]
#   KUBEVIRT_PROVIDER=k8s-1.36 fake-pci-kubevirtci.sh up|status|down \
#       --kubevirtci DIR --node node01 --pf facb:00:00.0 --ack TEXT [--mode ...] [--vfs N]
#   KUBEVIRT_PROVIDER=k8s-1.36 fake-pci-kubevirtci.sh check \
#       --kubevirtci DIR --node node01 --pf facb:00:00.0      # read-only, needs --mode mock state
#
# Refused: kind/k3d providers (their nodes share this host's kernel), a node name or
# acknowledgement with unusual characters, and any domain the node script refuses
# (0000 and the GPU/DRA domain faca). `up` needs the node to be a QEMU/KVM guest and,
# because fake devices have no interrupt remapping, sets vfio_iommu_type1
# allow_unsafe_interrupts for the test; `down` restores the previous value.
set -Eeuo pipefail

HERE=$(cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(cd -- "$HERE/.." && pwd)
REMOTE_DIR=/tmp/fake-nic
MAX_PAYLOAD=100000   # base64 chars passed as ONE argument; Linux caps one at 131072

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
usage() { sed -n '/^# Usage:/,/^# Refused:/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }

ACTION=${1:-}; shift || true
KCI=; NODE=; PF=; ACK=; MODE=passthrough; VFS=0
while (($#)); do
  case $1 in
    --kubevirtci) [[ $# -ge 2 ]] || usage; KCI=$2; shift 2 ;;
    --node)       [[ $# -ge 2 ]] || usage; NODE=$2; shift 2 ;;
    --pf)         [[ $# -ge 2 ]] || usage; PF=$2; shift 2 ;;
    --ack)        [[ $# -ge 2 ]] || usage; ACK=$2; shift 2 ;;
    --mode)       [[ $# -ge 2 ]] || usage; MODE=$2; shift 2 ;;
    --vfs)        [[ $# -ge 2 ]] || usage; VFS=$2; shift 2 ;;
    *) usage ;;
  esac
done
case $ACTION in preflight|up|status|down|check) ;; *) usage ;; esac
case $MODE in passthrough|mock) ;; *) fail '--mode must be passthrough or mock.' ;; esac
[[ $VFS =~ ^[0-9]$ ]] || fail '--vfs must be a single digit 0..7 (the node script enforces the maximum).'
[[ $MODE == mock || $VFS == 0 ]] || fail '--vfs applies to --mode mock only.'

PROVIDER=${KUBEVIRT_PROVIDER:-}
[[ $PROVIDER =~ ^k8s-[0-9]+\.[0-9]+$ ]] || fail 'KUBEVIRT_PROVIDER must be a virtualized k8s-X.Y provider (kind/k3d share the host kernel).'
[[ $NODE =~ ^[a-z0-9][a-z0-9-]*$ ]] || fail '--node must be a plain node name such as node01.'
[[ $PF =~ ^[0-9a-f]{4}:00:00\.0$ ]] || fail '--pf must be a lower-case DDDD:00:00.0 BDF (the node script applies the domain rules).'
if [[ $ACTION == up || $ACTION == down ]]; then
  [[ -n $ACK ]] || fail 'Pass a nonempty --ack.'
fi
[[ -z $ACK || $ACK =~ ^[A-Za-z0-9._\ -]+$ ]] || fail '--ack may only contain letters, digits, space, dot, underscore and dash.'
[[ -x $KCI/cluster-up/ssh.sh ]] || fail '--kubevirtci must be a kubevirtci checkout containing cluster-up/ssh.sh.'
[[ -d $KCI/cluster-up/cluster/$PROVIDER ]] || fail "Unknown provider $PROVIDER in $KCI."
for c in tar base64 tr; do command -v "$c" >/dev/null || fail "Missing command: $c"; done

node_ssh() { KUBEVIRT_PROVIDER=$PROVIDER "$KCI/cluster-up/ssh.sh" "$NODE" "$@"; }

stage() {
  local payload extra=()
  [[ $MODE != mock ]] || extra=(driver)   # the mock driver sources, built on the node
  payload=$(cd "$ROOT" && COPYFILE_DISABLE=1 tar -cz \
    --exclude='*.ko' --exclude='*.o' --exclude='__pycache__' --exclude='.git' \
    scripts/fake-pci-carrier.sh scripts/operator-discovery-check.sh scripts/lib/pf-guard.sh third_party/kubevirtci-vfio-gpu \
    "${extra[@]}" \
    | base64 | tr -d '\n')
  ((${#payload} <= MAX_PAYLOAD)) || fail "Payload is ${#payload} chars; exceeds $MAX_PAYLOAD."
  printf 'Staging %s chars to %s:%s\n' "${#payload}" "$NODE" "$REMOTE_DIR"
  node_ssh "rm -rf '$REMOTE_DIR' && mkdir -p '$REMOTE_DIR' && printf '%s' '$payload' | base64 -d | tar -xz -C '$REMOTE_DIR' && chmod +x '$REMOTE_DIR/scripts/fake-pci-carrier.sh' '$REMOTE_DIR/scripts/operator-discovery-check.sh'"
}

remote() { # action [extra args...]
  local act=$1; shift
  node_ssh "sudo '$REMOTE_DIR/scripts/fake-pci-carrier.sh' $act --pf '$PF' $*"
}

stage
if [[ $MODE == passthrough ]]; then
  FLAGS='--passthrough --allow-unsafe-interrupts'
else
  FLAGS="--vfs $VFS"
fi
case $ACTION in
  preflight) remote preflight "$FLAGS" ;;
  up)        remote up --ack "'$ACK'" "$FLAGS" ;;
  status)    remote status ;;
  check)     node_ssh "sudo '$REMOTE_DIR/scripts/operator-discovery-check.sh' --pf '$PF'" ;;
  down)      remote down --ack "'$ACK'" ;;
esac
