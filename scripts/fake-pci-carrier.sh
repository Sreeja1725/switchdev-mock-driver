#!/usr/bin/env bash
# Mock the SR-IOV network card on a *fake* PCI carrier instead of a QEMU igb PF.
#
#   fake-pci-nic.ko (third_party/kubevirtci-vfio-gpu/fake-pci source, SR-IOV mode)
#       -> synthetic PCI domain with PF 8086:10c9 (Ethernet class, SR-IOV cap)
#   mock_smartnic.ko
#       -> binds mock_smartnic_pf/_vf to that PF and its real PCI VFs
#
# Run as root INSIDE the disposable QEMU/KVM guest (or, as an explicit host-owner
# opt-in, on bare metal with FAKE_PCI_ALLOW_BARE_METAL=YES), from a checkout of this
# repository. It never touches a real PCI function: the PF must live in a
# non-zero PCI domain that only the NIC carrier creates, and `down` only unloads
# modules that `up` recorded in its own state file.
#
# Coexistence with the kubevirtci GPU/DRA fake devices: those use the upstream
# fake-iommu + fake-pci modules on domain 0xfaca (GPU_DOMAIN). This script builds
# the same fake-pci source as a SEPARATE module, fake_pci_nic, on another domain
# (default facb), which fake-iommu does not claim, so both can be loaded at once.
# It never loads, unloads or modifies fake_pci. Without --passthrough it also never
# touches fake_iommu.
#
# --passthrough (kubevirtci worker node / KubeVirt hostdev tests): instead of the mock
# driver, load the pinned fake-iommu for THIS domain (it serves exactly one domain, so
# it must not already be loaded), create the fake NIC PF and bind exactly that BDF to
# vfio-pci. No VFs, no mock_smartnic. The fake device has no interrupt remapping, so
# vfio_iommu_type1 allow_unsafe_interrupts must be on: that is a VFIO safety setting, so
# it needs --allow-unsafe-interrupts, only a QEMU/KVM guest is accepted (the bare-metal
# opt-in does not apply), and `down` restores the previous value.
#
# Usage:
#   fake-pci-carrier.sh preflight --pf facb:00:00.0
#   fake-pci-carrier.sh up        --pf facb:00:00.0 --ack TEXT [--vfs N]
#   fake-pci-carrier.sh up        --pf facb:00:00.0 --ack TEXT --passthrough --allow-unsafe-interrupts
#   fake-pci-carrier.sh status    --pf facb:00:00.0
#   fake-pci-carrier.sh down      --pf facb:00:00.0 --ack TEXT
set -Eeuo pipefail

HERE=$(cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(cd -- "$HERE/.." && pwd)
THIRD_PARTY=$ROOT/third_party/kubevirtci-vfio-gpu
DRIVER_SRC=$ROOT/driver
STATE_ROOT=/var/lib/mock-smartnic-fake-pci
DEADLINE=${FAKE_PCI_DEADLINE:-60}
PF_DRIVER=mock_smartnic_pf
VF_DRIVER=mock_smartnic_vf
PF_VENDOR=0x8086
PF_DEVICE=0x10c9
VF_DEVICE=0x10ca
PF_CLASS_PREFIX=0x0200   # first 16 bits of the 24-bit class code
MAX_VFS=7                # == MSNIC_MAX_VFS in driver/mock_smartnic.h
NIC_MODULE=fake_pci_nic  # separate from the GPU/DRA module fake_pci
GPU_DOMAIN=${FAKE_GPU_DOMAIN:-faca}  # claimed by fake-iommu for the GPU/DRA tests

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null || fail "Missing command: $1"; }
usage() { sed -n '/^# Usage:/,/^set -E/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }

wait_for() { # seconds command...
  local end=$((SECONDS + $1)); shift
  until "$@"; do ((SECONDS < end)) || return 1; sleep 0.5; done
}
current_driver() { [[ ! -L "$1/driver" ]] || basename "$(readlink -f "$1/driver")"; }

ACTION=${1:-}; shift || true
PF_BDF=; ACK=; NUM_VFS=0; PASSTHROUGH=0; ALLOW_UNSAFE=0
STATE_CHECK_ONLY=1   # only `up` may clear state left by an earlier boot
while (($#)); do
  case $1 in
    --pf)  [[ $# -ge 2 ]] || usage; PF_BDF=$2; shift 2 ;;
    --ack) [[ $# -ge 2 ]] || usage; ACK=$2; shift 2 ;;
    --vfs) [[ $# -ge 2 ]] || usage; NUM_VFS=$2; shift 2 ;;
    --passthrough) PASSTHROUGH=1; shift ;;
    --allow-unsafe-interrupts) ALLOW_UNSAFE=1; shift ;;
    *) usage ;;
  esac
done
case $ACTION in preflight|up|status|down) ;; *) usage ;; esac

# The fake bus has exactly one PF, at slot 0 function 0, in a private domain.
[[ $PF_BDF =~ ^([0-9a-f]{4}):00:00\.0$ ]] || fail '--pf must be a lower-case DDDD:00:00.0 BDF.'
DOMAIN_HEX=${BASH_REMATCH[1]}
[[ $DOMAIN_HEX != 0000 ]] || fail 'Domain 0000 is the real PCI hierarchy; use a private domain such as facb.'
[[ $DOMAIN_HEX != "$GPU_DOMAIN" ]] || fail "Domain $GPU_DOMAIN is reserved for the GPU/DRA fake devices claimed by fake-iommu."
[[ $NUM_VFS =~ ^[0-9]+$ ]] && ((10#$NUM_VFS <= MAX_VFS)) || fail "--vfs must be 0..$MAX_VFS."
NUM_VFS=$((10#$NUM_VFS))
((! PASSTHROUGH || NUM_VFS == 0)) || fail '--passthrough has no VFs (the PF is handed to vfio-pci); drop --vfs.'
((! ALLOW_UNSAFE || PASSTHROUGH)) || fail '--allow-unsafe-interrupts only applies to --passthrough.'
P=/sys/bus/pci/devices/$PF_BDF
STATE=$STATE_ROOT/$PF_BDF

kernel_dir=/lib/modules/$(uname -r)/build
build_dir=

check_sums() {
  need sha256sum
  (cd "$THIRD_PARTY" && sha256sum --quiet -c SHA256SUMS) || fail 'third_party checksum mismatch; update SHA256SUMS deliberately.'
}

vm_guard() {
  need systemd-detect-virt
  case "$(systemd-detect-virt --vm || true)" in
    qemu|kvm) return 0 ;;
  esac
  # Explicit opt-in for a host you own (bare metal or another hypervisor). Never for
  # --passthrough: that mode relaxes a VFIO safety setting and needs a disposable guest.
  if [[ ${FAKE_PCI_ALLOW_BARE_METAL:-} == YES ]] && ((! PASSTHROUGH)); then
    printf 'WARNING: not a QEMU/KVM guest (%s); loading out-of-tree modules into this host kernel.\n' \
      "$(systemd-detect-virt || true)" >&2
    return 0
  fi
  fail 'Only a disposable QEMU/KVM guest may load the fake PCI carrier (host-owner opt-in: FAKE_PCI_ALLOW_BARE_METAL=YES).'
}

# Read-only checks shared by preflight and up.
preflight() {
  need make; need gcc; need uname
  [[ -d $kernel_dir ]] || fail 'Install headers/devel for the RUNNING kernel.'
  check_sums
  [[ -d /sys/bus/pci ]] || fail 'No PCI bus in this kernel.'
  # The GPU/DRA modules (fake_pci, fake_iommu) may already be loaded; they are not ours.
  [[ ! -e /sys/module/$NIC_MODULE ]] || fail "$NIC_MODULE is already loaded."
  [[ ! -e /sys/module/mock_smartnic ]] || fail 'mock_smartnic is already loaded.'
  if ((PASSTHROUGH)); then
    # fake-iommu serves ONE target domain; a GPU/DRA setup already owns it.
    [[ ! -e /sys/module/fake_iommu ]] || fail 'fake_iommu is already loaded (it serves one domain; unload the GPU/DRA fakes on this node first).'
    ((ALLOW_UNSAFE)) || fail '--passthrough needs --allow-unsafe-interrupts (fake devices have no interrupt remapping).'
    modinfo -F parm vfio_iommu_type1 2>/dev/null | grep -q '^allow_unsafe_interrupts:' \
      || fail 'vfio_iommu_type1 is unavailable or lacks allow_unsafe_interrupts.'
    modinfo vfio-pci >/dev/null 2>&1 || fail 'vfio-pci is unavailable.'
  fi
  [[ ! -e $P ]] || fail "$PF_BDF already exists; refusing to reuse it."
  [[ ! -e /sys/devices/pci$DOMAIN_HEX:00 ]] || fail "PCI domain $DOMAIN_HEX is already in use."
  if [[ -e $STATE ]]; then
    # Modules do not persist: state from an earlier boot with none of our modules
    # loaded and no PF only records a carrier the reboot already removed.
    local boot
    boot=$(sed -n 's/^BOOT_ID=//p' "$STATE/owned.env" 2>/dev/null)
    if [[ -n $boot && $boot != "$(cat /proc/sys/kernel/random/boot_id)" ]] && ((! STATE_CHECK_ONLY)) &&
       [[ ! -e /sys/module/$NIC_MODULE && ! -e /sys/module/mock_smartnic && ! -e $P ]]; then
      printf 'Removing state from boot %s (carrier did not survive the reboot): %s\n' "$boot" "$STATE"
      rm -rf "$STATE"
    else
      fail "Stale state in $STATE; run down first or remove it after review."
    fi
  fi
  printf 'preflight OK: kernel=%s headers=%s pf=%s vfs=%s\n' "$(uname -r)" "$kernel_dir" "$PF_BDF" "$NUM_VFS"
}

build_modules() {
  build_dir=$(mktemp -d /var/tmp/mock-smartnic-fake-pci.XXXXXX)
  trap 'rm -rf "$build_dir"' EXIT
  mkdir "$build_dir/fake-pci"
  cp -a "$THIRD_PARTY/fake-pci/." "$build_dir/fake-pci/"
  # Same source, different module name, so it can coexist with the upstream fake_pci.
  printf 'obj-m := fake-pci-nic.o\nfake-pci-nic-y := fake-pci.o\n' > "$build_dir/fake-pci/Kbuild"
  timeout --kill-after=10 600 make -C "$kernel_dir" M="$build_dir/fake-pci" modules >&2 || fail 'fake-pci build failed.'
  local m mods=("$build_dir/fake-pci/fake-pci-nic.ko")
  if ((PASSTHROUGH)); then
    mkdir "$build_dir/fake-iommu"
    cp -a "$THIRD_PARTY/fake-iommu/." "$build_dir/fake-iommu/"
    timeout --kill-after=10 600 make -C "$kernel_dir" M="$build_dir/fake-iommu" modules >&2 || fail 'fake-iommu build failed.'
    mods+=("$build_dir/fake-iommu/fake-iommu.ko")
  else
    mkdir "$build_dir/driver"
    cp -a "$DRIVER_SRC/." "$build_dir/driver/"
    timeout --kill-after=10 600 make -C "$kernel_dir" M="$build_dir/driver" modules >&2 || fail 'mock_smartnic build failed.'
    mods+=("$build_dir/driver/mock_smartnic.ko")
  fi
  for m in "${mods[@]}"; do
    [[ -f $m ]] || fail "Missing $m"
    [[ $(modinfo -F vermagic "$m") == "$(uname -r) "* ]] || fail "$m vermagic differs from the running kernel."
  done
}

assert_identity() {
  [[ -d $P && ! -e $P/physfn ]] || fail "$PF_BDF is missing or is a VF."
  [[ $(cat "$P/vendor") == "$PF_VENDOR" && $(cat "$P/device") == "$PF_DEVICE" ]] || fail 'Unexpected PF vendor/device.'
  [[ $(cat "$P/class") == ${PF_CLASS_PREFIX}* ]] || fail 'PF is not an Ethernet-class device.'
  [[ -r $P/sriov_totalvfs ]] || fail 'PF has no SR-IOV capability.'
  (($(cat "$P/sriov_totalvfs") >= NUM_VFS)) || fail 'PF exposes fewer VFs than requested.'
}

bind_exact() { # <sysfs device dir> <bdf> <driver>
  local dev=$1 bdf=$2 drv=$3 cur
  cur=$(current_driver "$dev")
  [[ $cur != "$drv" ]] || return 0
  # A native igb/igbvf can auto-bind the fake IDs first (it will fail on the BAR-less
  # device, but unbind defensively). Only this exact device is touched.
  [[ -z $cur ]] || printf '%s\n' "$bdf" > "$dev/driver/unbind"
  printf '%s\n' "$drv" > "$dev/driver_override"
  printf '%s\n' "$bdf" > "/sys/bus/pci/drivers/$drv/bind"
}

case $ACTION in
  preflight)
    preflight
    ;;
  status)
    [[ -d $P ]] || { printf 'absent: %s\n' "$PF_BDF"; exit 0; }
    printf 'pf=%s id=%s:%s class=%s driver=%s totalvfs=%s numvfs=%s\n' "$PF_BDF" \
      "$(cat "$P/vendor")" "$(cat "$P/device")" "$(cat "$P/class")" \
      "$(current_driver "$P")" "$(cat "$P/sriov_totalvfs" 2>/dev/null || echo -)" \
      "$(cat "$P/sriov_numvfs" 2>/dev/null || echo -)"
    ls "$P"/virtfn* 2>/dev/null | sed 's/^/  /' || true
    ;;
  up)
    [[ $EUID == 0 ]] || fail 'up needs root.'
    [[ -n $ACK ]] || fail 'Pass a nonempty --ack.'
    vm_guard
    STATE_CHECK_ONLY=0
    preflight
    build_modules
    install -d -m 700 "$STATE"
    {
      printf 'KERNEL=%q\n' "$(uname -r)"
      printf 'BOOT_ID=%q\n' "$(cat /proc/sys/kernel/random/boot_id)"
      printf 'PF_BDF=%q\n' "$PF_BDF"
      printf 'ACK=%q\n' "$ACK"
    } > "$STATE/owned.env"
    if ((PASSTHROUGH)); then
      printf 'PASSTHROUGH=1\n' >> "$STATE/owned.env"
      modprobe vfio_iommu_type1
      UNSAFE=/sys/module/vfio_iommu_type1/parameters/allow_unsafe_interrupts
      [[ -w $UNSAFE ]] || fail "$UNSAFE is not writable."
      printf 'PREV_UNSAFE_INTERRUPTS=%q\n' "$(cat "$UNSAFE")" >> "$STATE/owned.env"
      # fake-iommu first, so the device gets an IOMMU group when it appears.
      insmod "$build_dir/fake-iommu/fake-iommu.ko" "target_domain=$((16#$DOMAIN_HEX))"
      wait_for "$DEADLINE" test -e /sys/module/fake_iommu || fail 'fake_iommu did not load.'
    else
      modprobe sch_ingress; modprobe cls_flower; modprobe act_mirred
    fi
    # Single fake PF; VFs sit on the same private bus (see third_party NOTICE.md).
    insmod "$build_dir/fake-pci/fake-pci-nic.ko" num_devices=1 "pci_domain=$((16#$DOMAIN_HEX))" \
      vendor_id=$PF_VENDOR device_id=$PF_DEVICE subsys_id=$PF_DEVICE \
      class_code=${PF_CLASS_PREFIX} sriov_vfs=$MAX_VFS vf_device_id=$VF_DEVICE
    wait_for "$DEADLINE" test -d "$P" || fail "$PF_BDF did not appear within ${DEADLINE}s."
    assert_identity
    if ((PASSTHROUGH)); then
      wait_for "$DEADLINE" test -e "$P/iommu_group" || fail "$PF_BDF has no IOMMU group; is fake-iommu serving domain $DOMAIN_HEX?"
      printf 'Y\n' > "$UNSAFE"
      modprobe vfio-pci
      # Exact BDF only: never vfio-pci new_id, which would claim every 8086:10c9 on the node.
      bind_exact "$P" "$PF_BDF" vfio-pci || fail 'vfio-pci bind failed; see dmesg.'
      [[ $(current_driver "$P") == vfio-pci ]] || fail "$PF_BDF is not bound to vfio-pci."
      grp=$(basename "$(readlink -f "$P/iommu_group")")
      wait_for "$DEADLINE" test -c "/dev/vfio/$grp" || fail "/dev/vfio/$grp did not appear."
      trap - EXIT; rm -rf "$build_dir"
      printf 'passthrough OK: %s on vfio-pci, iommu_group=%s, domain=%s\n' "$PF_BDF" "$grp" "$DOMAIN_HEX"
      "$0" status --pf "$PF_BDF"
      exit 0
    fi
    insmod "$build_dir/driver/mock_smartnic.ko" "target_pf=$PF_BDF" allow_igb_emulation=1
    wait_for "$DEADLINE" test -d /sys/bus/pci/drivers/$PF_DRIVER || fail 'PF driver not registered.'
    bind_exact "$P" "$PF_BDF" "$PF_DRIVER" || fail 'Mock PF bind failed; see dmesg.'
    [[ $(current_driver "$P") == "$PF_DRIVER" ]] || fail 'PF is not bound to the mock driver.'
    wait_for "$DEADLINE" bash -c "compgen -G '$P/net/*' >/dev/null" || fail 'PF uplink netdev did not appear.'
    # The operator's carrier-based discovery needs the uplink up. Only this PF's netdev.
    uplink_up() {
      local n
      for n in "$P"/net/*; do
        [[ -e $n ]] || continue
        ip link set dev "$(basename "$n")" up 2>/dev/null && return 0
      done
      return 1
    }
    wait_for "$DEADLINE" uplink_up || fail 'Could not bring the PF uplink up.'
    if ((NUM_VFS > 0)); then
      # Keep native igbvf out: bind each VF explicitly after creation.
      printf '0\n' > "$P/sriov_drivers_autoprobe"
      printf '%s\n' "$NUM_VFS" > "$P/sriov_numvfs"
      wait_for "$DEADLINE" bash -c "(( \$(compgen -G '$P/virtfn*' | wc -l) == $NUM_VFS ))" || fail 'VFs did not appear.'
      for link in "$P"/virtfn*; do
        vf=$(readlink -f "$link"); bdf=$(basename "$vf")
        [[ $(cat "$vf/vendor") == "$PF_VENDOR" && $(cat "$vf/device") == "$VF_DEVICE" ]] || fail "Unexpected VF identity at $bdf."
        bind_exact "$vf" "$bdf" "$VF_DRIVER" || fail "Mock VF bind failed for $bdf."
      done
    fi
    trap - EXIT; rm -rf "$build_dir"
    "$0" status --pf "$PF_BDF"
    ;;
  down)
    [[ $EUID == 0 ]] || fail 'down needs root.'
    [[ -n $ACK ]] || fail 'Pass a nonempty --ack.'
    [[ -f $STATE/owned.env ]] || fail "No state in $STATE: this script did not create $PF_BDF."
    # What to undo comes from the state this script wrote, never from the CLI.
    PASSTHROUGH=0; PREV_UNSAFE_INTERRUPTS=
    # shellcheck disable=SC1090
    source "$STATE/owned.env"
    [[ $PF_BDF == "$(basename "$STATE")" ]] || fail 'State does not match --pf.'
    if [[ -d $P ]]; then
      assert_identity
      source "$HERE/lib/pf-guard.sh"
      # Refuse while any host-namespace netdev of ours is still owned by something else.
      for d in "$P"/net/* "$P"/virtfn*/net/*; do
        [[ -e $d ]] || continue
        not_used "$(basename "$d")"
      done
      if [[ $(cat "$P/sriov_numvfs") != 0 ]]; then
        printf '0\n' > "$P/sriov_numvfs"
        wait_for "$DEADLINE" bash -c "! compgen -G '$P/virtfn*' >/dev/null" || fail 'VFs did not go away.'
      fi
    fi
    if [[ -e /sys/module/mock_smartnic ]]; then timeout 60 rmmod mock_smartnic || fail 'rmmod mock_smartnic failed.'; fi
    if [[ ${PASSTHROUGH:-0} == 1 && -d $P && $(current_driver "$P") == vfio-pci ]]; then
      printf '%s\n' "$PF_BDF" > "$P/driver/unbind" || fail "vfio-pci unbind failed for $PF_BDF."
      printf '\n' > "$P/driver_override" || true
    fi
    if [[ -e /sys/module/$NIC_MODULE ]]; then timeout 60 rmmod "$NIC_MODULE" || fail "rmmod $NIC_MODULE failed."; fi
    wait_for "$DEADLINE" bash -c "[[ ! -e '$P' ]]" || fail "$PF_BDF still present after unload."
    if [[ ${PASSTHROUGH:-0} == 1 ]]; then
      if [[ -e /sys/module/fake_iommu ]]; then timeout 60 rmmod fake_iommu || fail 'rmmod fake_iommu failed.'; fi
      U=/sys/module/vfio_iommu_type1/parameters/allow_unsafe_interrupts
      [[ -z ${PREV_UNSAFE_INTERRUPTS:-} || ! -w $U ]] || printf '%s\n' "$PREV_UNSAFE_INTERRUPTS" > "$U"
    fi
    rm -rf "$STATE"
    printf 'down OK: %s removed\n' "$PF_BDF"
    ;;
esac
