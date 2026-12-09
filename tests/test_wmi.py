"""Finding the Gigabyte WMI GUIDs, in aorusctl and in the shell scripts.

The kernel names a WMI device after its GUID and adds -<instance> when the GUID
appears more than once. The AORUS 16X on Ubuntu showed the bare name for the
first instance; the GAMING A16 in issue #9 showed every one suffixed. Checking
for the bare name made install.sh report the GUIDs missing when they were not.
"""

import subprocess
import tempfile
import unittest
from pathlib import Path

from harness import REPO, Rig

WMBC = "ABBC0F6F-8EA1-11D1-00A0-C90629100000"
WMBD = "ABBC0F75-8EA1-11D1-00A0-C90629100000"
EVENT = "ABBC0F72-8EA1-11D1-00A0-C90629100000"

# What each machine's /sys/bus/wmi/devices held.
AORUS_16X = ["05901221-D566-11D1-B2F0-00A0C9062910",
             "05901221-D566-11D1-B2F0-00A0C9062910-1",
             "ABBC0F6C-8EA1-11D1-00A0-C90629100000", WMBC, EVENT, WMBD]
GAMING_A16 = [f"{g}-{n}" for n in range(4) for g in
              ("ABBC0F6C-8EA1-11D1-00A0-C90629100000", WMBC, EVENT, WMBD)]


def make_bus(root, names):
    bus = Path(root) / "sys/bus/wmi/devices"
    bus.mkdir(parents=True, exist_ok=True)
    for n in names:
        (bus / n).mkdir()
    return bus


class TestAorusctl(unittest.TestCase):

    def rig_with(self, names):
        rig = Rig(fans=False)
        self.addCleanup(rig.close)
        make_bus(rig.root, names)
        return rig

    def test_bare_names_are_found(self):
        rig = self.rig_with(AORUS_16X)
        self.assertTrue(rig.ac.wmi_guid_present(WMBC))
        self.assertTrue(rig.ac.wmi_guid_present(WMBD))

    def test_suffixed_names_are_found(self):
        rig = self.rig_with(GAMING_A16)
        self.assertTrue(rig.ac.wmi_guid_present(WMBC))
        self.assertTrue(rig.ac.wmi_guid_present(WMBD))

    def test_case_is_ignored(self):
        rig = self.rig_with([WMBC.lower() + "-0"])
        self.assertTrue(rig.ac.wmi_guid_present(WMBC))

    def test_a_longer_guid_with_the_same_prefix_does_not_count(self):
        rig = self.rig_with([WMBC + "0"])
        self.assertFalse(rig.ac.wmi_guid_present(WMBC))

    def test_with_the_guids_present_the_module_is_what_is_missing(self):
        rig = self.rig_with(GAMING_A16)
        self.assertIn("module is not loaded", rig.fans.why_unavailable())

    def test_a_missing_wmbd_is_named(self):
        # The driver checks for both method GUIDs and refuses to load without
        # either, so WMBC alone is not enough.
        rig = self.rig_with([WMBC + "-0", EVENT + "-0"])
        why = rig.fans.why_unavailable()
        self.assertIn("WMBD", why)
        self.assertNotIn("WMBC", why)

    def test_no_wmi_bus_at_all(self):
        rig = Rig(fans=False)
        self.addCleanup(rig.close)
        self.assertIn("no WMI bus", rig.fans.why_unavailable())


def shell_function(script, name):
    """The text of one function from a shell script, pointed at `bus`."""
    text = (REPO / script).read_text()
    start = text.index(f"{name}() {{")
    return text[start:text.index("\n}\n", start) + 3]


class TestShellScripts(unittest.TestCase):

    def run_fn(self, script, name, names, guid):
        with tempfile.TemporaryDirectory() as d:
            bus = make_bus(d, names)
            fn = shell_function(script, name).replace("/sys/bus/wmi/devices", str(bus))
            r = subprocess.run(["bash", "-c", f"{fn}\n{name} {guid}"],
                               capture_output=True, text=True, timeout=10)
        return r

    def test_install_finds_suffixed_guids(self):
        for guid in (WMBC, WMBD, EVENT):
            with self.subTest(guid=guid):
                r = self.run_fn("install.sh", "wmi_has", GAMING_A16, guid)
                self.assertEqual(r.returncode, 0, r.stderr)

    def test_install_finds_bare_guids(self):
        r = self.run_fn("install.sh", "wmi_has", AORUS_16X, WMBD)
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_install_ignores_case(self):
        r = self.run_fn("install.sh", "wmi_has", [WMBD.lower()], WMBD)
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_install_reports_an_absent_guid(self):
        r = self.run_fn("install.sh", "wmi_has", [WMBC], WMBD)
        self.assertEqual(r.returncode, 1)

    def test_install_on_an_empty_bus(self):
        r = self.run_fn("install.sh", "wmi_has", [], WMBC)
        self.assertEqual(r.returncode, 1)

    def test_probe_lists_every_instance(self):
        r = self.run_fn("probe.sh", "wmi_names", GAMING_A16, WMBC)
        self.assertEqual(r.stdout.split(), [f"{WMBC}-{n}" for n in range(4)])

    def test_probe_prints_nothing_for_an_absent_guid(self):
        r = self.run_fn("probe.sh", "wmi_names", AORUS_16X, "ABBC0F00-8EA1-11D1-00A0-C90629100000")
        self.assertEqual(r.stdout, "")

    def test_neither_script_tests_for_the_bare_path_any_more(self):
        for script in ("install.sh", "probe.sh"):
            with self.subTest(script=script):
                self.assertNotIn('-e "/sys/bus/wmi/devices/$', (REPO / script).read_text())


if __name__ == "__main__":
    unittest.main()
