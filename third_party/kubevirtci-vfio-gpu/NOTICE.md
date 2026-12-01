# kubevirtci `fake-pci` and `fake-iommu`

Copies of the two kernel modules added by
[kubevirt/kubevirtci#1726](https://github.com/kubevirt/kubevirtci/pull/1726)
("Add k8s-vfio-gpu provider with fake PCI and install example dra driver",
author Sreeja1725), merged as commit
`c3d11ec0d3b50f8faef24e6df830f236ad5ab554`, from
`cluster-up/cluster/vfio-gpu/{fake-pci,fake-iommu}/`.
License: GPL-2.0 (`MODULE_LICENSE("GPL v2")`), compatible with this repository.

## Local modifications

Every file is byte-identical to upstream **except**:

- `fake-pci/fake-pci.c`: opt-in Ethernet class and SR-IOV mode (below).
- `fake-iommu/compat.h`: build fix for non-RHEL kernels. Upstream guarded
  `RHEL_RELEASE_VERSION(9, 0)` only with `defined(...) &&`, but the preprocessor
  still parses the call, so Ubuntu (e.g. 6.8) failed with "missing binary operator
  before token (". It now goes through a helper that is `0` when the RHEL macros
  are absent. RHEL 9/10 and non-RHEL kernels select the same branches as before.

`SHA256SUMS.upstream` pins the upstream bytes; `SHA256SUMS` pins the current
tree. To see the local changes: compare against the upstream revision above.

### `fake-pci` SR-IOV mode

The change is opt-in; with no new parameters the module behaves as upstream
(class `0x0302`, single-function, no SR-IOV):

| Module parameter | Default | Purpose |
|---|---|---|
| `class_code` | `0x0302` | 16-bit base/sub class; `0x0200` = Ethernet controller |
| `sriov_vfs` | `0` | TotalVFs of an SR-IOV extended capability added to every PF |
| `vf_device_id` | `0x10ca` | VF device ID in the SR-IOV capability |

Existing `vendor_id`, `device_id` and `subsys_id` select the PF IDs. With
`sriov_vfs` set, config space is 4096 bytes, VFs live on bus 0 right above the
PF slots (`devfn = num_devices*8 + pf*sriov_vfs + vf`, `VF_STRIDE=1`), and a VF
config space is visible only while its PF has VF Enable set and the index is
below `NumVFs`. VFs are BAR-less like the PFs. `num_devices*8 + num_devices*sriov_vfs`
must be at most 256.

Target for `mock_smartnic.ko` (PF `8086:10c9`, VF `8086:10ca`):

```sh
insmod fake-pci.ko num_devices=1 vendor_id=0x8086 device_id=0x10c9 \
       subsys_id=0x10c9 class_code=0x0200 sriov_vfs=7 vf_device_id=0x10ca
```

## Coexisting with the GPU / DRA fake devices

The GPU/DRA e2e tests use these modules as upstream does: `fake-iommu`, then
`fake-pci` with default parameters on domain `0xfaca`, then `vfio-pci`. That path
is unchanged: defaults keep class `0x0302`, no SR-IOV and a 256-byte config space.

`fake-iommu` claims only its `target_domain` (default `0xfaca`) and ignores every
other PCI domain. The SR-IOV NIC carrier therefore runs on a **different** domain
(`scripts/fake-pci-carrier.sh` defaults to `facb`), with no IOMMU group and no
VFIO. Because a module can be loaded once, the script builds the same
`fake-pci.c` as a second module named `fake-pci-nic` (`/sys/module/fake_pci_nic`)
and refuses the GPU domain. Both can be loaded on one node at the same time.

The NIC PF appears as `facb:00:00.0` (domain `pci_domain`), so `target_pf` must be
set to that BDF.

Status: implemented; **not yet built or run**. Build and runtime results belong
in `IMPLEMENTATION-STATUS.md` once tested on the lab VM.

## Scope in this repository

- `fake-pci` is not yet built or loaded by any script in this repository.
- `fake-iommu` exists to let `vfio-pci` bind such devices. The mock driver is a
  kernel-netdev test target; VFIO/DPDK must not substitute for it (AGENTS.md), so
  `fake-iommu` serves only the GPU/DRA domain (see coexistence above); its sole
  local change is the `compat.h` build fix.
- The kubevirtci cluster provider, DRA example-driver installer and node vfio
  scripts from the PR are not included.
