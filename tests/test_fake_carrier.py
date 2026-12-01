"""Static safety checks for the fake PCI carrier; these are not runtime evidence."""
import hashlib
from pathlib import Path
import re
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[1]
TP = ROOT / 'third_party/kubevirtci-vfio-gpu'
SCRIPT = ROOT / 'scripts/fake-pci-carrier.sh'


class FakeCarrierTests(unittest.TestCase):
    def test_checksums_pin_current_tree(self):
        for line in (TP / 'SHA256SUMS').read_text().splitlines():
            digest, name = line.split(None, 1)
            self.assertEqual(digest, hashlib.sha256((TP / name).read_bytes()).hexdigest(), name)

    def test_only_documented_files_differ_from_upstream(self):
        cur = dict(l.split()[::-1] for l in (TP / 'SHA256SUMS').read_text().splitlines())
        up = dict(l.split()[::-1] for l in (TP / 'SHA256SUMS.upstream').read_text().splitlines())
        self.assertEqual(cur.keys(), up.keys())
        self.assertEqual({'fake-pci/fake-pci.c', 'fake-iommu/compat.h'},
                         {k for k in cur if cur[k] != up[k]})

    def test_fake_iommu_compat_has_no_unguarded_rhel_call(self):
        # RHEL_RELEASE_VERSION(...) must only appear inside the helper macro, which is
        # compiled only when the RHEL macros exist; a bare use breaks Ubuntu kernels.
        lines = [l for l in (TP / 'fake-iommu/compat.h').read_text().splitlines()
                 if 'RHEL_RELEASE_VERSION(' in l and not l.lstrip().startswith(('*', '/*'))]
        self.assertEqual(1, len(lines), lines)
        self.assertIn('FAKE_IOMMU_RHEL_AT_LEAST(a, b)', lines[0])

    def test_fake_pci_ids_match_mock_driver(self):
        pf = (ROOT / 'driver/pci_pf.c').read_text()
        vf = (ROOT / 'driver/pci_vf.c').read_text()
        self.assertIn('0x10c9', pf)
        self.assertIn('0x10ca', vf)
        script = SCRIPT.read_text()
        self.assertIn('PF_DEVICE=0x10c9', script)
        self.assertIn('VF_DEVICE=0x10ca', script)
        self.assertIn('PF_VENDOR=0x8086', script)
        c = (TP / 'fake-pci/fake-pci.c').read_text()
        for param in ('class_code', 'sriov_vfs', 'vf_device_id'):
            self.assertIn(f'module_param({param}, uint, 0444)', c)
        self.assertIn('PCI_EXT_CAP_ID_SRIOV', c)

    def test_max_vfs_matches_driver(self):
        header = (ROOT / 'driver/mock_smartnic.h').read_text()
        driver = int(re.search(r'#define MSNIC_MAX_VFS (\d+)', header).group(1))
        script = int(re.search(r'^MAX_VFS=(\d+)', SCRIPT.read_text(), re.M).group(1))
        self.assertEqual(driver, script)

    def test_script_refuses_before_mutation(self):
        for args in ([], ['up'], ['up', '--pf', '0000:00:00.0', '--ack', 'x'],
                     ['up', '--pf', 'facb:00:01.0', '--ack', 'x'],
                     ['up', '--pf', 'FACB:00:00.0', '--ack', 'x'],
                     ['up', '--pf', 'facb:00:00.0', '--ack', 'x', '--vfs', '8'],
                     ['bogus', '--pf', 'facb:00:00.0']):
            with self.subTest(args=args):
                result = subprocess.run([str(SCRIPT), *args], text=True, capture_output=True)
                self.assertNotEqual(0, result.returncode)
                self.assertNotIn('OK', result.stdout)

    def test_gpu_domain_reserved_for_fake_iommu(self):
        # 0xfaca is the fake-iommu/GPU DRA domain; the NIC carrier must refuse it.
        result = subprocess.run([str(SCRIPT), 'up', '--pf', 'faca:00:00.0', '--ack', 'x'],
                                text=True, capture_output=True)
        self.assertNotEqual(0, result.returncode)
        self.assertIn('reserved for the GPU/DRA', result.stderr)

    def test_nic_carrier_is_a_separate_module_from_gpu(self):
        s = SCRIPT.read_text()
        self.assertIn('NIC_MODULE=fake_pci_nic', s)
        self.assertIn('fake-pci-nic.ko', s)
        # Never touches the upstream GPU/DRA fake_pci module.
        self.assertNotIn('rmmod fake_pci ', s)
        # fake_iommu is only ours in --passthrough mode: refuse when it is already loaded
        # (it serves one domain), and unload it only for state this script recorded.
        self.assertIn("/sys/module/fake_iommu ]] || fail 'fake_iommu is already loaded", s)
        self.assertEqual(1, s.count('timeout 60 rmmod fake_iommu'))
        down = s[s.index('  down)'):]
        self.assertLess(down.index('PASSTHROUGH:-0} == 1'), down.index('timeout 60 rmmod fake_iommu'))

    def test_passthrough_is_exact_bdf_and_never_vendor_wide(self):
        s = SCRIPT.read_text()
        code = '\n'.join(l for l in s.splitlines() if not l.lstrip().startswith('#'))
        self.assertNotIn('new_id', code)       # would claim every 8086:10c9 on the node
        self.assertNotIn('chmod 666', code)    # no loosening of /dev/vfio permissions
        # The bare-metal opt-in must not apply to the mode that relaxes a VFIO safety knob.
        self.assertIn('FAKE_PCI_ALLOW_BARE_METAL:-} == YES ]] && ((! PASSTHROUGH))', s)
        # The previous allow_unsafe_interrupts value is recorded and restored by `down`.
        self.assertIn('PREV_UNSAFE_INTERRUPTS', s)
        # `down` takes what to undo from the recorded state, not from the command line.
        self.assertIn('PASSTHROUGH=0; PREV_UNSAFE_INTERRUPTS=', s)

    def test_passthrough_flag_misuse_refused(self):
        for args, msg in ((['up', '--pf', 'facb:00:00.0', '--ack', 'x', '--passthrough', '--vfs', '2'], 'no VFs'),
                          (['up', '--pf', 'facb:00:00.0', '--ack', 'x', '--allow-unsafe-interrupts'],
                           'only applies to --passthrough'),
                          (['up', '--pf', 'faca:00:00.0', '--ack', 'x', '--passthrough',
                            '--allow-unsafe-interrupts'], 'reserved for the GPU/DRA')):
            with self.subTest(args=args):
                result = subprocess.run([str(SCRIPT), *args], text=True, capture_output=True)
                self.assertNotEqual(0, result.returncode)
                self.assertIn(msg, result.stderr)

    def test_default_mode_keeps_upstream_config_size(self):
        c = (TP / 'fake-pci/fake-pci.c').read_text()
        self.assertIn('return sriov_vfs ? FAKE_PCI_CONFIG_SIZE : 256;', c)
        self.assertIn('static unsigned int sriov_vfs;', c)  # default 0 = no SR-IOV
        self.assertIn('FAKE_PCI_DEFAULT_CLASS        0x0302', c)

    def test_script_guards_present(self):
        s = SCRIPT.read_text()
        for needle in ('systemd-detect-virt', 'FAKE_PCI_ALLOW_BARE_METAL', 'check_sums', 'vermagic', 'wait_for', 'owned.env',
                       'Domain 0000 is the real PCI hierarchy', "Pass a nonempty --ack"):
            self.assertIn(needle, s)
        # Never a bare insmod/rmmod outside the owned module names.
        self.assertNotIn('rmmod -f', s)


KUBEVIRTCI = ROOT / 'scripts/fake-pci-kubevirtci.sh'


class KubevirtciWrapperTests(unittest.TestCase):
    def run_wrapper(self, *args, provider='k8s-1.36'):
        env = {'PATH': '/usr/bin:/bin', 'KUBEVIRT_PROVIDER': provider}
        return subprocess.run([str(KUBEVIRTCI), *args], text=True, capture_output=True, env=env)

    def test_refuses_before_reaching_a_node(self):
        good = ['--kubevirtci', '/nonexistent', '--node', 'node01', '--pf', 'facb:00:00.0', '--ack', 'x']
        cases = (
            (['up', *good], 'k8s-1.36', 'cluster-up/ssh.sh'),                     # not a kubevirtci checkout
            (['up', *good], 'kind-1.30', 'virtualized k8s-X.Y'),                  # shares the host kernel
            (['up', *good], '', 'virtualized k8s-X.Y'),
            (['up', '--kubevirtci', '/x', '--node', 'node01;rm', '--pf', 'facb:00:00.0', '--ack', 'x'],
             'k8s-1.36', 'plain node name'),
            (['up', '--kubevirtci', '/x', '--node', 'node01', '--pf', 'facb:00:00.0'], 'k8s-1.36', 'nonempty --ack'),
            (['up', '--kubevirtci', '/x', '--node', 'node01', '--pf', 'facb:00:00.0', '--ack', "x'; id #"],
             'k8s-1.36', 'letters, digits'),
            (['up', '--kubevirtci', '/x', '--node', 'node01', '--pf', '0000:00:00.0', '--ack', 'x'],
             'k8s-1.36', 'cluster-up/ssh.sh'),   # domain rules are enforced on the node script
            (['bogus'], 'k8s-1.36', 'Usage'),
            (['up', *good, '--mode', 'both'], 'k8s-1.36', 'passthrough or mock'),
            (['up', *good, '--vfs', '2'], 'k8s-1.36', 'mock only'),
            (['up', *good, '--mode', 'mock', '--vfs', '12'], 'k8s-1.36', 'single digit'),
        )
        for args, provider, msg in cases:
            with self.subTest(args=args, provider=provider):
                result = self.run_wrapper(*args, provider=provider)
                self.assertNotEqual(0, result.returncode)
                self.assertIn(msg, result.stderr)
                self.assertNotIn('Staging', result.stdout)

    def test_wrapper_only_goes_through_kubevirtci_ssh_and_exact_bdf(self):
        s = KUBEVIRTCI.read_text()
        code = '\n'.join(l for l in s.splitlines() if not l.lstrip().startswith('#'))
        self.assertIn('cluster-up/ssh.sh', code)
        self.assertNotIn('kubectl', code)       # creates no KubeVirt objects
        self.assertNotIn('new_id', code)
        self.assertIn('--passthrough --allow-unsafe-interrupts', s)
        self.assertIn('operator-discovery-check.sh', s)   # `check` is read-only, no ack needed
        # Mock mode never carries the VFIO safety override.
        self.assertIn('FLAGS="--vfs $VFS"', s)

    def test_only_up_clears_state_from_an_earlier_boot(self):
        s = SCRIPT.read_text()
        self.assertIn("printf 'BOOT_ID=%q\\n'", s)
        self.assertIn('STATE_CHECK_ONLY=0\n    preflight', s)
        # Cleared only when none of our modules are loaded and the PF is gone.
        self.assertIn('! -e /sys/module/$NIC_MODULE && ! -e /sys/module/mock_smartnic && ! -e $P', s)

    def test_uplink_is_brought_up_for_the_selected_pf_only(self):
        s = SCRIPT.read_text()
        self.assertIn('uplink_up()', s)
        self.assertIn('for n in "$P"/net/*', s)


CHECKER = ROOT / 'scripts/operator-discovery-check.sh'


class OperatorDiscoveryCheckTests(unittest.TestCase):
    def test_requires_exact_bdf(self):
        for args in ([], ['--pf', ''], ['--pf', 'facb'], ['--pf', '*'], ['--bogus']):
            with self.subTest(args=args):
                r = subprocess.run([str(CHECKER), *args], text=True, capture_output=True)
                self.assertEqual(2, r.returncode)

    def test_is_read_only(self):
        code = '\n'.join(l for l in CHECKER.read_text().splitlines() if not l.lstrip().startswith('#'))
        for forbidden in ('modprobe', 'insmod', 'rmmod', 'driver_override', '/bind', '> "$P',
                          'ip link set', 'devlink dev eswitch set', 'tee ', ' > /sys'):
            self.assertNotIn(forbidden, code.replace('>/dev/null', ''))


if __name__ == '__main__':
    unittest.main()
