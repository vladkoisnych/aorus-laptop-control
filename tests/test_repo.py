"""Repository hygiene: the things that break for someone cloning it fresh.

The exec bit is the interesting one. git stores it, so a script committed as
644 reaches everyone as `sudo: ./install.sh: command not found`, which reads
like a missing file rather than a missing permission.
"""

import os
import re
import subprocess
import unittest
from pathlib import Path

from harness import REPO

SCRIPTS = sorted(REPO.glob("*.sh")) + sorted(REPO.glob("*/*.sh"))
EXECUTABLES = SCRIPTS + [REPO / "aorusctl"]


class TestFileModes(unittest.TestCase):

    def test_every_script_is_executable(self):
        for f in EXECUTABLES:
            with self.subTest(file=f.relative_to(REPO)):
                self.assertTrue(os.access(f, os.X_OK),
                                f"{f.name} is not executable; sudo reports that as "
                                f"'command not found'. Fix with: "
                                f"git update-index --chmod=+x {f.relative_to(REPO)}")

    def test_git_records_the_executable_bit(self):
        try:
            out = subprocess.run(["git", "ls-files", "-s"], cwd=REPO,
                                 capture_output=True, text=True, timeout=20)
        except (FileNotFoundError, subprocess.TimeoutExpired):
            self.skipTest("git not available")
        if out.returncode != 0:
            self.skipTest("not a git checkout")
        modes = {}
        for line in out.stdout.splitlines():
            mode, _, rest = line.partition(" ")
            modes[rest.split("\t", 1)[-1]] = mode
        for f in EXECUTABLES:
            rel = str(f.relative_to(REPO))
            if rel not in modes:
                continue
            with self.subTest(file=rel):
                self.assertEqual(modes[rel], "100755",
                                 f"{rel} is committed as {modes[rel]}, not 100755")


class TestScripts(unittest.TestCase):

    def test_every_script_has_a_bash_shebang(self):
        for f in SCRIPTS:
            with self.subTest(file=f.relative_to(REPO)):
                first = f.read_bytes().split(b"\n", 1)[0]
                self.assertTrue(first.startswith(b"#!"), "missing shebang")
                self.assertIn(b"bash", first, "these use bash features")

    def test_no_file_has_windows_line_endings(self):
        for f in EXECUTABLES + [REPO / "config.toml"]:
            with self.subTest(file=f.relative_to(REPO)):
                self.assertNotIn(b"\r\n", f.read_bytes(),
                                 "CRLF breaks the shebang on Linux")

    def test_no_tracked_text_file_has_windows_line_endings(self):
        # Same check across everything git tracks. Binary files contain \r\n by
        # coincidence, so skip them the way git does: a NUL byte in the first
        # 8000 means binary.
        try:
            out = subprocess.run(["git", "ls-files", "-z"], cwd=REPO,
                                 capture_output=True, timeout=20)
        except (FileNotFoundError, subprocess.TimeoutExpired):
            self.skipTest("git not available")
        if out.returncode != 0:
            self.skipTest("not a git checkout")
        for name in filter(None, out.stdout.decode().split("\0")):
            path = REPO / name
            try:
                data = path.read_bytes()
            except OSError:
                continue
            if b"\0" in data[:8000]:
                continue
            with self.subTest(file=name):
                self.assertNotIn(b"\r\n", data, "CRLF breaks the shebang on Linux")

    def test_every_script_parses(self):
        for f in SCRIPTS:
            with self.subTest(file=f.relative_to(REPO)):
                r = subprocess.run(["bash", "-n", str(f)], capture_output=True, text=True)
                self.assertEqual(r.returncode, 0, r.stderr)

    def test_version_is_semver(self):
        from harness import load_module
        v = load_module().VERSION
        self.assertRegex(v, r"^\d+\.\d+\.\d+$", f"VERSION is {v!r}")

    def test_the_changelog_documents_the_current_version(self):
        from harness import load_module
        v = load_module().VERSION
        changelog = REPO / "CHANGELOG.md"
        if not changelog.exists():
            self.skipTest("no changelog")
        headings = re.findall(r"^## \[([^\]]+)\]", changelog.read_text(), re.M)
        self.assertTrue(headings, "no version headings in the changelog")
        self.assertEqual(headings[0], v,
                         f"VERSION is {v} but the newest changelog entry is "
                         f"{headings[0]}; releasing would tag the wrong notes")

    def test_the_tool_is_valid_python(self):
        import ast
        ast.parse((REPO / "aorusctl").read_text())

    def test_the_tool_imports_nothing_outside_the_standard_library(self):
        import ast
        tree = ast.parse((REPO / "aorusctl").read_text())
        stdlib = set(getattr(__import__("sys"), "stdlib_module_names", ()))
        if not stdlib:
            self.skipTest("needs Python 3.10+")
        for node in ast.walk(tree):
            names = []
            if isinstance(node, ast.Import):
                names = [a.name.split(".")[0] for a in node.names]
            elif isinstance(node, ast.ImportFrom) and node.module and node.level == 0:
                names = [node.module.split(".")[0]]
            for n in names:
                with self.subTest(module=n):
                    self.assertIn(n, stdlib,
                                  f"{n} is a third-party dependency; the tool is "
                                  f"meant to run on a stock Python")


class TestSystemdUnits(unittest.TestCase):

    UNITS = sorted((REPO / "systemd").glob("*.service"))

    def test_units_exist(self):
        self.assertTrue(self.UNITS)

    def test_units_have_the_required_sections(self):
        for u in self.UNITS:
            with self.subTest(unit=u.name):
                text = u.read_text()
                for section in ("[Unit]", "[Service]", "[Install]"):
                    self.assertIn(section, text)

    def test_units_only_run_the_installed_binary(self):
        for u in self.UNITS:
            with self.subTest(unit=u.name):
                for line in u.read_text().splitlines():
                    if line.startswith(("ExecStart", "ExecStop")):
                        _, _, cmd = line.partition("=")
                        self.assertTrue(cmd.strip().startswith("/usr/local/bin/aorusctl"),
                                        f"{line} does not point at the installed tool")

    def test_every_unit_subcommand_exists(self):
        from harness import load_module
        ac = load_module()
        parser = ac.build_parser()
        known = set()
        for action in parser._actions:
            if hasattr(action, "choices") and action.choices:
                known |= set(action.choices)
        for u in self.UNITS:
            for line in u.read_text().splitlines():
                if not line.startswith(("ExecStart", "ExecStop")):
                    continue
                parts = line.partition("=")[2].split()
                if len(parts) < 2:
                    continue
                with self.subTest(unit=u.name, cmd=parts[1]):
                    self.assertIn(parts[1], known,
                                  f"{u.name} runs `aorusctl {parts[1]}`, which is not "
                                  f"a subcommand")

    def test_the_web_unit_binds_to_loopback(self):
        web = REPO / "systemd/aorusctl-web.service"
        self.assertIn("--bind 127.0.0.1", web.read_text(),
                      "the dashboard must not be exposed to the network by default")

    def test_the_profile_unit_restores_rather_than_applying_a_fixed_name(self):
        text = (REPO / "systemd" / "aorusctl-profile.service").read_text()
        execs = [l for l in text.splitlines() if l.startswith("ExecStart=")]
        self.assertEqual(len(execs), 1)
        self.assertIn(" profile restore ", execs[0])

    def test_the_profile_unit_does_not_reset_on_stop(self):
        # A reset at shutdown would erase the record the next boot restores.
        text = (REPO / "systemd" / "aorusctl-profile.service").read_text()
        self.assertFalse(any(l.startswith("ExecStop") for l in text.splitlines()))

    def test_install_keeps_the_fallback_name_it_rewrites(self):
        # install.sh carries a 0.1.0 boot profile over by replacing this exact
        # text, so the unit and the installer have to agree on it.
        unit = (REPO / "systemd" / "aorusctl-profile.service").read_text()
        install = (REPO / "install.sh").read_text()
        self.assertIn("profile restore balanced", unit)
        self.assertIn("s/profile restore balanced/", install)



class TestInstallerPackages(unittest.TestCase):
    """install.sh maps what it needs to each package manager's names. The
    function is run on its own, since the installer itself needs root."""

    def pkg(self, pm, what, krel="7.3.7-201.eac.nobara.fc44.x86_64", modules=None):
        text = (REPO / "install.sh").read_text()
        start = text.index("pkg_name() {")
        body = text[start:text.index("\n}\n", start) + 3]
        script = f'PM={pm}; KREL={krel}\n{body}\npkg_name {what}\n'
        if modules:
            script = script.replace("/usr/lib/modules", modules)
        r = subprocess.run(["bash", "-c", script], capture_output=True, text=True,
                           timeout=10)
        self.assertEqual(r.returncode, 0, r.stderr)
        return r.stdout.strip()

    def test_dnf_asks_for_headers_matching_the_running_kernel_exactly(self):
        self.assertEqual(self.pkg("dnf", "headers"),
                         "kernel-devel-uname-r == 7.3.7-201.eac.nobara.fc44.x86_64")

    def test_apt_keeps_the_debian_header_name(self):
        self.assertEqual(self.pkg("apt-get", "headers", krel="6.8.0-49-generic"),
                         "linux-headers-6.8.0-49-generic")

    def test_pacman_derives_headers_from_the_kernel_package(self):
        import tempfile
        with tempfile.TemporaryDirectory() as d:
            mod = Path(d) / "6.12.1-lts"
            mod.mkdir()
            (mod / "pkgbase").write_text("linux-lts\n")
            self.assertEqual(self.pkg("pacman", "headers", krel="6.12.1-lts",
                                      modules=d), "linux-lts-headers")

    def test_distro_specific_names(self):
        cases = {
            ("apt-get", "build"): "build-essential",
            ("dnf", "build"): "make gcc",
            ("pacman", "build"): "base-devel",
            ("apt-get", "sensors"): "lm-sensors",
            ("dnf", "sensors"): "lm_sensors",
            ("pacman", "iasl"): "acpica",
            ("dnf", "iasl"): "acpica-tools",
            ("pacman", "python3"): "python",
            ("dnf", "dkms"): "dkms",
        }
        for (pm, what), want in cases.items():
            with self.subTest(pm=pm, what=what):
                self.assertEqual(self.pkg(pm, what), want)

    def test_apt_is_only_called_through_the_package_manager_helpers(self):
        # A bare apt-get is what printed "command not found" twice on Fedora.
        for n, line in enumerate((REPO / "install.sh").read_text().splitlines(), 1):
            # Quoted text is advice the installer prints, not a command it runs.
            code = re.sub(r'"[^"]*"', '""', line.split("#", 1)[0])
            if "apt-get install" in code:
                with self.subTest(line=n):
                    self.assertIn("apt-get) do_ apt-get install", code)



# A dkms stand-in that keeps its tree in $FAKE_DKMS. `status` prints in the
# format chosen by $FAKE_DKMS_STYLE, `build` fails when $FAKE_DKMS_FAIL names it.
FAKE_DKMS = r"""#!/bin/bash
tree="$FAKE_DKMS/tree"; touch "$tree"
echo "$*" >> "$FAKE_DKMS/calls"
case "$1" in
  --version) echo "dkms-3.0.11" ;;
  status)
    while read -r v st; do
      [ -n "$v" ] || continue
      if [ "$FAKE_DKMS_STYLE" = 2 ]; then
        [ "$st" = added ] && echo "aorus-laptop, $v: added" ||
          echo "aorus-laptop, $v, 6.8.0-49-generic, x86_64: installed"
      else
        [ "$st" = added ] && echo "aorus-laptop/$v: added" ||
          echo "aorus-laptop/$v, 6.8.0-49-generic, x86_64: installed"
      fi
    done < "$tree" ;;
  remove)
    v="${2#aorus-laptop/}"; grep -v "^$v " "$tree" > "$tree.new"; mv "$tree.new" "$tree" ;;
  add)
    v="$5"
    if grep -q "^$v " "$tree"; then echo "Error! DKMS tree already contains: aorus-laptop-$v"; exit 3; fi
    echo "$v added" >> "$tree" ;;
  build|install)
    if [ "$FAKE_DKMS_FAIL" = "$1" ]; then
      echo "Error! Bad return status for module build on kernel: 7.3.7"; exit 10; fi
    [ "$1" = install ] && sed -i "s/^$5 added/$5 installed/" "$tree" ;;
esac
exit 0
"""


def install_function(text, name):
    """One shell function from install.sh, by name."""
    start = text.index(f"{name}() {{")
    if text[start:].split("\n", 1)[0].rstrip().endswith("}"):
        return text[start:text.index("\n", start) + 1]
    return text[start:text.index("\n}\n", start) + 3]


class DkmsRig(unittest.TestCase):
    """Runs step 6 of install.sh against the fake dkms above."""

    def setUp(self):
        import tempfile
        self.d = Path(tempfile.mkdtemp(prefix="aorus-dkms-test-"))
        self.addCleanup(__import__("shutil").rmtree, self.d, True)
        (self.d / "bin").mkdir()
        dk = self.d / "bin" / "dkms"
        dk.write_text(FAKE_DKMS)
        dk.chmod(0o755)
        src = self.d / "src"
        src.mkdir()
        for f in ("aorus-laptop.c", "Makefile"):
            (src / f).write_text("")
        (src / "dkms.conf").write_text('PACKAGE_VERSION="@PKGVER@"\n')
        self.src = src

    def tree(self, *lines):
        (self.d / "tree").write_text("".join(f"{l}\n" for l in lines))

    def calls(self):
        p = self.d / "calls"
        return p.read_text().splitlines() if p.exists() else []

    KREL = "7.3.7-201.eac.nobara.fc44.x86_64"

    def modules(self, *krels):
        """Kernels that have headers, i.e. a /lib/modules/<k>/build dir."""
        for k in krels:
            (self.d / "lib-modules" / k / "build").mkdir(parents=True, exist_ok=True)

    def step6(self, style="3", fail="", check="0", headers=True, upto='step "7.',
              pm="dnf", extra="", path=None):
        if headers:
            self.modules(self.KREL)
        (self.d / "lib-modules").mkdir(exist_ok=True)
        text = (REPO / "install.sh").read_text()
        helpers = "".join(install_function(text, n) for n in
                          ("module_failed", "module_summary", "kernels_with_headers",
                           "pkg_name"))
        block = text[text.index('step "6.'):text.index(upto)]
        script = ("set -uo pipefail\n"
                  f'CHECK={check}; SRC="{self.src}"; DRV_VER=0.2.0; KREL={self.KREL}\n'
                  f'PM={pm}; SB_ON=0; HERE=/nonexistent\n'
                  'R=; B=; N=; MOD_FAIL=""; MOD_WHY=""; MOD_NEXT=()\n'
                  'ok(){ echo "ok $*"; }; warn(){ echo "warn $*"; }; step(){ :; }\n'
                  'do_(){ if [ "$CHECK" = 1 ]; then echo "  would run: $*"; else "$@"; fi; }\n'
                  + helpers + block + extra +
                  '\necho "DRIVER_OK=$DRIVER_OK"\nmodule_summary\n')
        for real, fake in (("/tmp/aorus-dkms-build.log", self.d / "build.log"),
                           ("/usr/src/", f"{self.d}/usr-src/"),
                           ("/var/lib/dkms/", f"{self.d}/var-lib-dkms/"),
                           ("/lib/modules/", f"{self.d}/lib-modules/")):
            script = script.replace(real, str(fake))
        env = dict(os.environ, PATH=path or f"{self.d}/bin:{os.environ['PATH']}",
                   FAKE_DKMS=str(self.d), FAKE_DKMS_STYLE=style, FAKE_DKMS_FAIL=fail)
        r = subprocess.run(["bash", "-c", script], capture_output=True, text=True,
                           env=env, timeout=20)
        return r.stdout + r.stderr



class TestInstallerDkms(DkmsRig):

    def test_a_module_left_in_the_added_state_is_removed_first(self):
        # Issue #9: "aorus-laptop/0.2.0: added" was parsed as "0.2.0: added",
        # so nothing was removed and the next `dkms add` failed silently.
        self.tree("0.2.0 added")
        out = self.step6()
        self.assertIn("remove aorus-laptop/0.2.0 --all", self.calls())
        self.assertIn("ok module built and installed", out)
        self.assertIn("DRIVER_OK=1", out)

    def test_both_status_formats_are_parsed(self):
        for style in ("2", "3"):
            for state in ("added", "installed"):
                with self.subTest(style=style, state=state):
                    (self.d / "calls").unlink(missing_ok=True)
                    self.tree(f"0.1.0 {state}")
                    self.step6(style=style)
                    self.assertIn("remove aorus-laptop/0.1.0 --all", self.calls())

    def test_every_old_version_is_removed(self):
        self.tree("0.1.0 installed", "0.2.0 added")
        self.step6()
        removed = [c for c in self.calls() if c.startswith("remove")]
        self.assertEqual(removed, ["remove aorus-laptop/0.1.0 --all",
                                   "remove aorus-laptop/0.2.0 --all"])

    def test_a_failed_build_leaves_a_log_that_names_the_step(self):
        out = self.step6(fail="build")
        log = (self.d / "build.log").read_text()
        self.assertIn("$ dkms add -m aorus-laptop -v 0.2.0", log)
        self.assertIn("$ dkms build -m aorus-laptop -v 0.2.0", log)
        self.assertIn("Bad return status", log)
        self.assertIn("warn dkms build failed", out)
        self.assertNotIn("cannot open", out)
        self.assertIn("DRIVER_OK=0", out)

    def test_a_failed_add_is_reported_as_add_not_build(self):
        # Simulate a tree the parser cannot clean up: add then fails, and the
        # message has to say so instead of blaming the build.
        self.tree("0.2.0 added")
        (self.d / "bin" / "dkms").write_text(
            FAKE_DKMS.replace('remove)\n', 'remove)\n    exit 1 ;;\n  noop)\n'))
        out = self.step6()
        self.assertIn("warn dkms add failed", out)
        self.assertIn("already contains", (self.d / "build.log").read_text())

    def test_the_make_log_is_pointed_to_when_dkms_wrote_one(self):
        mk = self.d / "var-lib-dkms/aorus-laptop/0.2.0/build/make.log"
        mk.parent.mkdir(parents=True)
        mk.write_text("error: implicit declaration\n")
        out = self.step6(fail="build")
        self.assertIn(f"compiler output: {mk}", out)

    def test_check_mode_changes_nothing(self):
        self.tree("0.2.0 added")
        out = self.step6(check="1")
        self.assertIn("would run: dkms remove aorus-laptop/0.2.0 --all", out)
        self.assertEqual([c for c in self.calls() if not c.startswith("status")], [])
        self.assertFalse((self.d / "build.log").exists())


class TestUninstallerDkms(unittest.TestCase):

    def test_versions_in_both_status_formats(self):
        text = (REPO / "uninstall.sh").read_text()
        line = next(l for l in text.splitlines() if "sed -nE" in l)
        expr = line.split("sed -nE ", 1)[1].split(" | sort", 1)[0].strip().strip("'")
        samples = {
            "aorus-laptop/0.2.0: added": "0.2.0",
            "aorus-laptop/0.2.0, 6.8.0-49-generic, x86_64: installed": "0.2.0",
            "aorus-laptop, 0.1.0, 5.15.0-91-generic, x86_64: installed": "0.1.0",
            "aorus-laptop, 0.1.0: added": "0.1.0",
        }
        for status, want in samples.items():
            with self.subTest(status=status):
                r = subprocess.run(["sed", "-nE", expr], input=status + "\n",
                                   capture_output=True, text=True)
                self.assertEqual(r.stdout.strip(), want)



class TestInstallerFailsLoudly(DkmsRig):
    """When the module cannot be built, say what failed, why, and what to run,
    and make sure the end of the install says it too. Issue #9 got a DKMS
    warning, an empty step 7 and a 'Done.' that read like success."""

    def test_missing_headers_skip_the_build_and_name_the_way_out(self):
        self.modules("7.3.6-200.nobara.fc44.x86_64", "7.3.7-201.nobara.fc44.x86_64")
        out = self.step6(headers=False)
        self.assertIn(f"warn skipped: no kernel headers for {self.KREL}", out)
        self.assertEqual([c for c in self.calls() if not c.startswith("status")], [])
        self.assertIn("DRIVER_OK=0", out)
        self.assertIn("Kernel module: NOT installed", out)
        self.assertIn("what failed: kernel headers", out)
        self.assertIn("reboot into a kernel that has headers "
                      "(7.3.6-200.nobara.fc44.x86_64 7.3.7-201.nobara.fc44.x86_64)", out)
        self.assertIn(f'or sudo dnf install "kernel-devel-uname-r == {self.KREL}"', out)
        self.assertIn("CPU power limits", out)

    def test_missing_headers_with_no_other_kernel_to_boot(self):
        out = self.step6(headers=False, pm="apt-get")
        self.assertNotIn("reboot into", out)
        self.assertIn(f"sudo apt-get install linux-headers-{self.KREL} && sudo ./install.sh", out)

    def test_missing_dkms_is_named(self):
        out = self.step6(path="/usr/bin:/bin")
        if "warn skipped: dkms is not installed" not in out:
            self.skipTest("a real dkms is installed on this machine")
        self.assertIn("what failed: dkms", out)

    def test_a_failed_build_names_the_log_to_read(self):
        mk = self.d / "var-lib-dkms/aorus-laptop/0.2.0/build/make.log"
        mk.parent.mkdir(parents=True)
        mk.write_text("error\n")
        out = self.step6(fail="build")
        self.assertIn("what failed: dkms build", out)
        self.assertIn(f"less {mk}", out)
        self.assertIn(str(self.d / "build.log"), out)

    def test_a_successful_build_prints_no_summary(self):
        out = self.step6()
        self.assertNotIn("NOT installed", out)

    def test_step_7_says_why_it_did_nothing(self):
        out = self.step6(headers=False, upto='else\n  step "4-7')
        self.assertIn("warn skipped: the module was not built (step 6)", out)

    def test_the_installer_exits_non_zero_after_the_summary(self):
        lines = [l for l in (REPO / "install.sh").read_text().splitlines() if l.strip()]
        self.assertEqual(lines[-2:], ["module_summary", '[ -z "$MOD_FAIL" ] || exit 1'])

    def test_secure_boot_enrollment_waits_for_a_module(self):
        text = (REPO / "install.sh").read_text()
        i = text.index('step "10.')
        first = text[i:text.index('step "11.', i)]
        self.assertIn('[ "${DRIVER_OK:-0}" != 1 ]', first)
        self.assertIn("no module to sign yet", first)


if __name__ == "__main__":
    unittest.main()
