#!/usr/bin/env bash
# Read-only. Mirrors the conditions sriov-network-operator's DiscoverSriovDevices()
# applies to one PF (pkg/host/internal/sriov/sriov.go) and reports which hold.
# It does NOT run the operator; it predicts whether discovery would list this PF.
# Usage: operator-discovery-check.sh --pf DDDD:BB:DD.F [--supported "8086 10c9 10ca"]
set -Eeuo pipefail
PF=''
SUPPORTED='8086 10c9 10ca'   # operator default (Intel_ixgbe_82576); set DEV_MODE to skip this check
while (($#)); do
  case $1 in
    --pf) PF=${2:-}; shift 2 ;;
    --supported) SUPPORTED=${2:-}; shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done
[[ $PF =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]] || { echo 'Exact --pf DDDD:BB:DD.F is required.' >&2; exit 2; }
P=/sys/bus/pci/devices/$PF
[[ -d $P ]] || { echo "No such PCI device: $PF" >&2; exit 1; }

bad=0
check() { # description, command...
  local d=$1; shift
  if "$@" >/dev/null 2>&1; then printf 'PASS  %s\n' "$d"; else printf 'FAIL  %s\n' "$d"; bad=1; fi
}
vendor=$(<"$P/vendor"); device=$(<"$P/device"); class=$(<"$P/class")
printf 'INFO  %s vendor=%s device=%s class=%s\n' "$PF" "$vendor" "$device" "$class"

check 'PCI class is network (0x02xxxx)' [ "$((class >> 16))" -eq 2 ]
check 'not a VF (no physfn)'            [ ! -e "$P/physfn" ]
check "vendor/device in supported list ($SUPPORTED)" \
  grep -qiF -- "${vendor#0x} ${device#0x}" <<<"$SUPPORTED"
check 'driver bound'                    test -L "$P/driver"
printf 'INFO  driver=%s\n' "$(basename "$(readlink -f "$P/driver" 2>/dev/null)" 2>/dev/null)"
nets=("$P"/net/*)
check 'netdev exists under the PCI address' [ -e "${nets[0]}" ]
name=$(basename "${nets[0]}")
check "netdev $name visible to netlink"     ip link show dev "$name"
check 'sriov_totalvfs > 0 (IsSriovPF)'      [ "$(cat "$P/sriov_totalvfs" 2>/dev/null || echo 0)" -gt 0 ]
printf 'INFO  sriov_numvfs=%s\n' "$(cat "$P/sriov_numvfs" 2>/dev/null || echo ?)"
if command -v devlink >/dev/null; then
  printf 'INFO  devlink eswitch: %s\n' "$(devlink dev eswitch show "pci/$PF" 2>&1 || true)"
fi
# Every VF the operator lists must expose a driver and a virtfn index.
for l in "$P"/virtfn*; do
  [[ -e $l ]] || continue
  vf=$(basename "$(readlink -f "$l")")
  check "VF $vf: physfn link back to PF"   [ "$(basename "$(readlink -f "/sys/bus/pci/devices/$vf/physfn")")" = "$PF" ]
  printf 'INFO  %s driver=%s\n' "$vf" "$(basename "$(readlink -f "/sys/bus/pci/devices/$vf/driver" 2>/dev/null)" 2>/dev/null || echo none)"
done
if ((bad)); then echo 'RESULT: operator discovery would NOT list this PF as-is.'; exit 1; fi
echo 'RESULT: every checked discovery condition holds (prediction only; not an operator run).'
