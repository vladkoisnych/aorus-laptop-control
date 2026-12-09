"""secureboot.sh: which key DKMS signs with, which keys are enrolled, who
signed the module, and what to tell the user when those do not line up.

Issue #9: a Nobara machine with enrolled MOK keys got "Key was rejected by
service" for aorus-laptop while install.sh had said the key was enrolled. The
installer only asked whether some key on disk was enrolled, never whether the
module was signed with it.

Everything runs against a fake root with fake mokutil, modinfo and dkms. The
certificates are real, made with openssl, so serial numbers and key
identifiers go through the same parsing as on a real machine.
"""

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

from harness import REPO

KVER = "7.3.7-201.eac.nobara.fc44.x86_64"
HAVE_OPENSSL = shutil.which("openssl") is not None

FAKE_MOKUTIL = r"""#!/bin/bash
serial() { openssl x509 -inform DER -in "$1" -noout -serial 2>/dev/null ||
           openssl x509 -in "$1" -noout -serial; }
case "$1" in
  --sb-state) cat "$FAKE/sb_state" ;;
  --list-enrolled)
    n=0
    while read -r c; do
      [ -n "$c" ] || continue
      n=$((n + 1)); echo "[key $n]"; echo "SHA1 Fingerprint: 00:11:22"
      openssl x509 -inform DER -in "$c" -noout -text; echo
    done < "$FAKE/enrolled" ;;
  --test-key)
    s=$(serial "$2")
    while read -r c; do
      [ -n "$c" ] && [ "$(serial "$c")" = "$s" ] && { echo "$2 is already enrolled"; exit 0; }
    done < "$FAKE/enrolled"
    echo "$2 is not enrolled"; exit 1 ;;
  --import) echo "$2" >> "$FAKE/imported" ;;
esac
"""

FAKE_MODINFO = r"""#!/bin/bash
[ "$1" = -k ] && shift 2
case "$1" in
  -n) cat "$FAKE/modpath" 2>/dev/null ;;
  -F) t=$(basename "$3"); t=${t%%.*}; cat "$FAKE/modinfo/$t.$2" 2>/dev/null ;;
esac
exit 0
"""

FAKE_DKMS = r"""#!/bin/bash
# stands in for the dkms script; dkms_default() reads this file for defaults
case "$1" in
  status) echo "aorus-laptop/0.2.0, $AORUS_KVER, x86_64: installed" ;;
esac
"""


@unittest.skipUnless(HAVE_OPENSSL, "openssl is needed to make test certificates")
class SecureBootRig(unittest.TestCase):

    def setUp(self):
        self.d = Path(tempfile.mkdtemp(prefix="aorus-sb-test-"))
        self.addCleanup(shutil.rmtree, self.d, True)
        self.root = self.d / "root"
        self.fake = self.d / "fake"
        self.bin = self.d / "bin"
        for p in (self.root, self.fake / "modinfo", self.bin,
                  self.root / "proc", self.root / "etc/dkms/framework.conf.d"):
            p.mkdir(parents=True, exist_ok=True)
        for name, body in (("mokutil", FAKE_MOKUTIL), ("modinfo", FAKE_MODINFO),
                           ("dkms", FAKE_DKMS), ("keyctl", "#!/bin/sh\nexit 1\n")):
            f = self.bin / name
            f.write_text(body)
            f.chmod(0o755)
        (self.fake / "sb_state").write_text("SecureBoot enabled\n")
        (self.fake / "enrolled").write_text("")
        (self.root / "proc/keys").write_text("")
        (self.root / "proc/modules").write_text("")
        self.mod = self.root / f"lib/modules/{KVER}/extra/aorus-laptop.ko.xz"
        self.mod.parent.mkdir(parents=True)
        self.mod.write_text("")
        (self.fake / "modpath").write_text(f"/lib/modules/{KVER}/extra/aorus-laptop.ko.xz\n")

    # ---- building the fake machine

    def keypair(self, rel_key, rel_crt, cn):
        """A real key pair under the fake root. Returns the cert path."""
        k, c = self.root / rel_key, self.root / rel_crt
        k.parent.mkdir(parents=True, exist_ok=True)
        c.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt",
                        "ec_paramgen_curve:prime256v1", "-nodes", "-days", "1",
                        "-subj", f"/CN={cn}", "-outform", "DER",
                        "-keyout", str(k), "-out", str(c)],
                       check=True, capture_output=True)
        return c

    def cert(self, c, what):
        out = subprocess.run(["openssl", "x509", "-inform", "DER", "-in", str(c),
                              "-noout", "-serial", "-text"],
                             capture_output=True, text=True, check=True).stdout
        if what == "serial":
            return out.splitlines()[0].split("=", 1)[1]
        lines = out.splitlines()
        i = next(n for n, l in enumerate(lines) if "Subject Key Identifier" in l)
        return lines[i + 1].strip()

    def enroll(self, *certs):
        with open(self.fake / "enrolled", "a") as f:
            for c in certs:
                f.write(f"{c}\n")

    def sign_module(self, c, cn):
        """What modinfo reports for a module signed with cert `c`: the serial
        number in colon-separated upper-case hex, as kmod prints it."""
        s = self.cert(c, "serial")
        pairs = ":".join(s[i:i + 2] for i in range(0, len(s), 2))
        (self.fake / "modinfo/aorus-laptop.signer").write_text(cn + "\n")
        (self.fake / "modinfo/aorus-laptop.sig_key").write_text(pairs + "\n")
        (self.fake / "modinfo/aorus-laptop.sig_hashalgo").write_text("sha256\n")

    def kernel_loads(self, c, cn):
        skid = self.cert(c, "skid").replace(":", "").lower()
        with open(self.root / "proc/keys", "a") as f:
            f.write(f"0b1c2d3e I------ 1 perm 1f030000 0 0 asymmetri {cn}: {skid}: X509.rsa []\n")

    def conf(self, rel, text):
        p = self.root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)

    # ---- running secureboot.sh

    def sb(self, *shell, check=False):
        script = (f'source "{REPO / "secureboot.sh"}"\n' + "\n".join(shell) +
                  '\nrc=$?; echo "rc=$rc"\n')
        env = dict(os.environ, AORUS_ROOT=str(self.root), AORUS_KVER=KVER,
                   FAKE=str(self.fake), SB_SELF="secureboot.sh",
                   PATH=f"{self.bin}:/usr/bin:/bin")
        r = subprocess.run(["bash", "-c", script], capture_output=True, text=True,
                           env=env, timeout=60)
        out = r.stdout + r.stderr
        return out

    def rc(self, out):
        return int(out.strip().splitlines()[-1].split("=", 1)[1])


class TestKeyResolution(SecureBootRig):
    """Which key DKMS will sign with, read the way DKMS reads its config."""

    def key(self):
        out = self.sb('dkms_key_config; echo "KEY=$KEY"; echo "CRT=$CRT"; echo "FROM=$KEY_FROM"')
        return dict(l.split("=", 1) for l in out.splitlines() if "=" in l and l[:3] in ("KEY", "CRT", "FRO"))

    def test_the_dkms_default_when_nothing_is_configured(self):
        k = self.key()
        self.assertEqual(k["KEY"], f"{self.root}/var/lib/dkms/mok.key")
        self.assertEqual(k["CRT"], f"{self.root}/var/lib/dkms/mok.pub")
        self.assertEqual(k["FROM"], "the DKMS default")

    def test_a_default_patched_into_the_dkms_script(self):
        (self.bin / "dkms").write_text(FAKE_DKMS +
            'mok_signing_key="${mok_signing_key:-/var/lib/shim-signed/mok/MOK.priv}"\n'
            'mok_certificate="${mok_certificate:-/var/lib/shim-signed/mok/MOK.der}"\n')
        k = self.key()
        self.assertEqual(k["KEY"], f"{self.root}/var/lib/shim-signed/mok/MOK.priv")
        self.assertEqual(k["CRT"], f"{self.root}/var/lib/shim-signed/mok/MOK.der")

    def test_framework_conf(self):
        self.conf("etc/dkms/framework.conf",
                  '# mok_signing_key=/commented/out\n'
                  'mok_signing_key="/root/keys/a.priv"\n'
                  "mok_certificate='/root/keys/a.der'   # trailing comment\n")
        k = self.key()
        self.assertEqual(k["KEY"], "/root/keys/a.priv")
        self.assertEqual(k["CRT"], "/root/keys/a.der")
        self.assertTrue(k["FROM"].endswith("/etc/dkms/framework.conf"))

    def test_drop_ins_override_framework_conf_in_order(self):
        self.conf("etc/dkms/framework.conf", 'mok_signing_key=/a.priv\nmok_certificate=/a.der\n')
        self.conf("etc/dkms/framework.conf.d/10-b.conf", 'mok_signing_key=/b.priv\nmok_certificate=/b.der\n')
        self.conf("etc/dkms/framework.conf.d/20-c.conf", 'export mok_signing_key="/c.priv"\nexport mok_certificate="/c.der"\n')
        k = self.key()
        self.assertEqual((k["KEY"], k["CRT"]), ("/c.priv", "/c.der"))
        self.assertTrue(k["FROM"].endswith("20-c.conf"))

    def test_kernelver_is_expanded(self):
        self.conf("etc/dkms/framework.conf",
                  'mok_signing_key=/keys/${kernelver}/k\nmok_certificate=/keys/$kernelver/c\n')
        k = self.key()
        self.assertEqual(k["KEY"], f"/keys/{KVER}/k")
        self.assertEqual(k["CRT"], f"/keys/{KVER}/c")

    def test_another_modules_config_does_not_change_ours(self):
        # /etc/dkms/nvidia.conf only applies to nvidia.
        self.conf("etc/dkms/nvidia.conf", 'mok_signing_key=/n.priv\nmok_certificate=/n.der\n')
        self.assertEqual(self.key()["FROM"], "the DKMS default")


class TestParsing(SecureBootRig):

    def test_certificate_serial_cn_and_skid(self):
        c = self.keypair("k/a.key", "k/a.der", "Some Signing Key")
        out = self.sb(f'cert_field {c} serial', f'cert_field {c} cn', f'cert_field {c} skid')
        lines = out.splitlines()
        want_serial = self.cert(c, "serial").lstrip("0").upper()
        self.assertEqual(lines[0], want_serial)
        self.assertEqual(lines[1], "Some Signing Key")
        self.assertEqual(lines[2], self.cert(c, "skid").replace(":", "").upper())

    def test_a_pem_certificate_reads_the_same(self):
        c = self.keypair("k/a.key", "k/a.der", "PEM key")
        pem = self.root / "k/a.pem"
        subprocess.run(["openssl", "x509", "-inform", "DER", "-in", str(c), "-out", str(pem)], check=True)
        out = self.sb(f'cert_field {c} serial', f'cert_field {pem} serial')
        a, b = out.splitlines()[:2]
        self.assertEqual(a, b)

    def test_enrolled_list_from_mokutil(self):
        a = self.keypair("k/a.key", "k/a.der", "DKMS module signing key")
        b = self.keypair("k/b.key", "k/b.der", "nvidia signing key")
        self.enroll(a, b)
        out = self.sb("mokutil --list-enrolled | parse_enrolled")
        rows = [l.split("\t") for l in out.splitlines() if "\t" in l]
        self.assertEqual(len(rows), 2)
        self.assertEqual(rows[0][0], self.cert(a, "serial").lstrip("0").upper())
        self.assertEqual(rows[0][1], self.cert(a, "skid").replace(":", ""))
        self.assertEqual(rows[0][2], "DKMS module signing key")
        self.assertEqual(rows[1][2], "nvidia signing key")

    def test_short_serials_and_older_subject_format(self):
        text = ("[key 1]\nSHA1 Fingerprint: aa\nCertificate:\n    Data:\n"
                "        Serial Number: 4660 (0x1234)\n"
                "        Subject: O=Vendor, CN=Old Style Key, emailAddress=x@y\n"
                "            X509v3 Subject Key Identifier: \n"
                "                AB:CD:EF\n")
        out = self.sb(f"printf '%s' {self.shq(text)} | parse_enrolled")
        self.assertIn("1234\tABCDEF\tOld Style Key", out)

    @staticmethod
    def shq(s):
        return "'" + s.replace("'", "'\\''") + "'"

    def test_leading_zeros_do_not_break_a_match(self):
        out = self.sb("printf '00:0C:8B\\n' | norm_hex", "printf 'c8b\\n' | norm_hex")
        a, b = out.splitlines()[:2]
        self.assertEqual(a, b)

    def test_the_module_is_found_where_fedora_installs_it(self):
        (self.fake / "modpath").unlink()
        out = self.sb("find_module")
        self.assertIn(f"/lib/modules/{KVER}/extra/aorus-laptop.ko.xz", out)


class TestDiagnosis(SecureBootRig):
    """Every outcome the issue #9 follow-up could turn out to be."""

    def dkms_key(self, cn="DKMS module signing key"):
        return self.keypair("var/lib/dkms/mok.key", "var/lib/dkms/mok.pub", cn)

    def test_secure_boot_off(self):
        (self.fake / "sb_state").write_text("SecureBoot disabled\n")
        out = self.sb("cmd_diagnose")
        self.assertEqual(self.rc(out), 0)
        self.assertIn("Secure Boot is off", out)

    def test_module_not_installed(self):
        (self.fake / "modpath").unlink()
        self.mod.unlink()
        out = self.sb("cmd_diagnose")
        self.assertEqual(self.rc(out), 20)

    def test_unsigned_module(self):
        self.dkms_key()
        out = self.sb("cmd_diagnose")
        self.assertEqual(self.rc(out), 12)
        self.assertIn("not signed", out)
        self.assertIn("secureboot.sh sign", out)
        self.assertIn("secureboot.sh enroll", out)

    def test_signed_with_the_dkms_key_which_is_not_enrolled(self):
        c = self.dkms_key()
        self.sign_module(c, "DKMS module signing key")
        out = self.sb("cmd_diagnose --rejected")
        self.assertEqual(self.rc(out), 10)
        self.assertIn("not enrolled", out)
        self.assertIn("the key DKMS is set up to use", out)
        self.assertIn("secureboot.sh enroll", out)
        self.assertNotIn("Option 2", out)

    def test_the_issue_9_shape_offers_both_ways_out(self):
        # The module is signed with DKMS's own key, which is not enrolled,
        # while NVIDIA's key (set in /etc/dkms/nvidia.conf) is.
        c = self.dkms_key()
        nv = self.keypair("root/nvidia/MOK.priv", "root/nvidia/MOK.der", "nvidia MOK")
        self.conf("etc/dkms/nvidia.conf",
                  f'mok_signing_key="{self.root}/root/nvidia/MOK.priv"\n'
                  f'mok_certificate="{self.root}/root/nvidia/MOK.der"\n')
        self.enroll(nv)
        self.sign_module(c, "DKMS module signing key")
        out = self.sb("cmd_diagnose --rejected")
        self.assertEqual(self.rc(out), 11)
        self.assertIn("Option 1: enroll the key", out)
        self.assertIn("secureboot.sh enroll", out)
        self.assertIn(f"Option 2: sign with {nv} instead, which is already enrolled (nvidia MOK)", out)
        self.assertIn(f"secureboot.sh use-key {self.root}/root/nvidia/MOK.priv {nv}", out)
        self.assertIn(f"sudo dkms install aorus-laptop/0.2.0 -k {KVER} --force", out)
        self.assertIn("every module", out)

    def test_signed_with_an_old_key_that_dkms_no_longer_uses(self):
        old = self.keypair("var/lib/shim-signed/mok.priv", "var/lib/shim-signed/mok.der", "aorusctl local module signing key")
        self.dkms_key()
        self.sign_module(old, "aorusctl local module signing key")
        out = self.sb("cmd_diagnose --rejected")
        self.assertEqual(self.rc(out), 11)
        self.assertIn(f"signed with {old}, which is not the key DKMS uses now", out)
        self.assertIn(f"sudo mokutil --import {old}", out)

    def test_signed_with_a_key_that_is_gone(self):
        gone = self.keypair("tmp/gone.key", "tmp/gone.der", "DKMS module signing key")
        self.dkms_key()
        self.sign_module(gone, "DKMS module signing key")
        out = self.sb("cmd_diagnose --rejected")
        self.assertEqual(self.rc(out), 11)
        self.assertIn("None of the keys on this machine match", out)
        self.assertIn("--force", out)

    def test_same_name_different_key_is_not_a_match(self):
        # Every key DKMS generates is called "DKMS module signing key", so the
        # name proves nothing; only the serial does.
        enrolled = self.keypair("tmp/e.key", "tmp/e.der", "DKMS module signing key")
        c = self.dkms_key("DKMS module signing key")
        self.enroll(enrolled)
        self.sign_module(c, "DKMS module signing key")
        out = self.sb("cmd_diagnose --rejected")
        self.assertIn(self.rc(out), (10, 11))
        self.assertIn("not enrolled", out)

    def test_enrolled_key_the_kernel_did_not_load(self):
        c = self.dkms_key()
        self.enroll(c)
        self.sign_module(c, "DKMS module signing key")
        (self.root / "proc/keys").write_text("0b1c I-- 1 perm 1f0 0 0 asymmetri Fedora kernel signing key: 1122aabb []\n")
        out = self.sb("cmd_diagnose --rejected")
        self.assertEqual(self.rc(out), 13)
        self.assertIn("this kernel did not load it", out)
        self.assertIn("distro's own kernel", out)

    def test_enrolled_and_loaded_but_rejected_means_the_file_changed(self):
        c = self.dkms_key()
        self.enroll(c)
        self.kernel_loads(c, "DKMS module signing key")
        self.sign_module(c, "DKMS module signing key")
        out = self.sb("cmd_diagnose --rejected")
        self.assertEqual(self.rc(out), 14)
        self.assertIn("does not match the file", out)

    def test_enrolled_and_loaded_and_not_rejected_is_fine(self):
        c = self.dkms_key()
        self.enroll(c)
        self.kernel_loads(c, "DKMS module signing key")
        self.sign_module(c, "DKMS module signing key")
        out = self.sb("cmd_diagnose")
        self.assertEqual(self.rc(out), 0)
        self.assertIn("that key is enrolled", out)

    def test_rejected_when_the_keyrings_cannot_be_read(self):
        c = self.dkms_key()
        self.enroll(c)
        (self.root / "proc/keys").unlink()
        self.sign_module(c, "DKMS module signing key")
        out = self.sb("cmd_diagnose --rejected")
        self.assertEqual(self.rc(out), 14)
        self.assertIn("could not be read", out)

    def test_a_missing_dkms_key_is_called_out(self):
        other = self.keypair("tmp/o.key", "tmp/o.der", "Other")
        self.sign_module(other, "Other")
        out = self.sb("cmd_diagnose --rejected")
        self.assertIn("that key does not exist", out)
        self.assertIn("never enrolled", out)


class TestCommands(SecureBootRig):

    def test_use_key_writes_a_drop_in_and_leaves_framework_conf_alone(self):
        self.conf("etc/dkms/framework.conf", "mok_signing_key=/orig.priv\nmok_certificate=/orig.der\n")
        c = self.keypair("root/nvidia/MOK.priv", "root/nvidia/MOK.der", "nvidia MOK")
        self.enroll(c)
        k = self.root / "root/nvidia/MOK.priv"
        out = self.sb(f"cmd_use_key {k} {c}", 'dkms_key_config; echo "NOW=$CRT"')
        drop = self.root / "etc/dkms/framework.conf.d/zz-aorusctl-signing.conf"
        self.assertTrue(drop.exists())
        self.assertIn(f'mok_certificate="{c}"', drop.read_text())
        self.assertEqual((self.root / "etc/dkms/framework.conf").read_text(),
                         "mok_signing_key=/orig.priv\nmok_certificate=/orig.der\n")
        self.assertIn(f"NOW={c}", out)
        self.assertIn("is enrolled", out)

    def test_use_key_refuses_missing_files(self):
        out = self.sb("cmd_use_key /nope.priv /nope.der")
        self.assertEqual(self.rc(out), 2)
        self.assertFalse((self.root / "etc/dkms/framework.conf.d/zz-aorusctl-signing.conf").exists())

    def test_makekey_creates_the_key_where_dkms_will_look(self):
        out = self.sb("cmd_makekey")
        self.assertTrue((self.root / "var/lib/dkms/mok.key").exists())
        self.assertTrue((self.root / "var/lib/dkms/mok.pub").exists())
        self.assertFalse((self.root / "etc/dkms/framework.conf").exists())
        self.assertIn("Creating it there", out)

    def test_makekey_reuses_an_existing_dkms_key(self):
        c = self.keypair("var/lib/dkms/mok.key", "var/lib/dkms/mok.pub", "DKMS module signing key")
        before = c.read_bytes()
        self.sb("cmd_makekey")
        self.assertEqual(c.read_bytes(), before)

    def test_enroll_queues_the_dkms_certificate(self):
        c = self.keypair("var/lib/dkms/mok.key", "var/lib/dkms/mok.pub", "DKMS module signing key")
        self.sb("cmd_enroll")
        self.assertEqual((self.fake / "imported").read_text().strip(), str(c))

    def test_sign_file_from_dkms_config_then_fedora_then_debian(self):
        fedora = self.root / f"usr/src/kernels/{KVER}/scripts/sign-file"
        fedora.parent.mkdir(parents=True)
        fedora.write_text("#!/bin/sh\n")
        fedora.chmod(0o755)
        out = self.sb("find_signfile")
        self.assertIn(str(fedora), out)
        mine = self.root / "opt/sign-file"
        mine.parent.mkdir(parents=True)
        mine.write_text("#!/bin/sh\n")
        mine.chmod(0o755)
        self.conf("etc/dkms/framework.conf", f"sign_file={mine}\n")
        self.assertIn(str(mine), self.sb("find_signfile"))

    def test_status_names_other_signed_modules(self):
        c = self.keypair("var/lib/dkms/mok.key", "var/lib/dkms/mok.pub", "DKMS module signing key")
        nv = self.keypair("root/nv.key", "root/nv.der", "nvidia MOK")
        self.enroll(nv)
        s = self.cert(nv, "serial")
        (self.root / "proc/modules").write_text("nvidia 1000 0 - Live 0x0\n")
        (self.fake / "modinfo/nvidia.signer").write_text("nvidia MOK\n")
        (self.fake / "modinfo/nvidia.sig_key").write_text(":".join(s[i:i + 2] for i in range(0, len(s), 2)) + "\n")
        self.sign_module(c, "DKMS module signing key")
        out = self.sb("cmd_status")
        self.assertIn("nvidia: nvidia MOK", out)
        self.assertIn("enrolled key", out)
        self.assertIn("NOT enrolled (mokutil --test-key)", out)
        self.assertIn("Option 2: nvidia is loaded and signed with an enrolled key (nvidia MOK", out)
        self.assertIn("does accept enrolled keys", out)
        self.assertIn("rc=11", out)


class TestInstallerUsesIt(unittest.TestCase):

    def setUp(self):
        self.text = (REPO / "install.sh").read_text()

    def test_the_installer_no_longer_rewrites_dkms_config(self):
        self.assertNotIn("secureboot.sh\" framework", self.text)

    def test_a_rejected_signature_is_diagnosed(self):
        i = self.text.index('step "7.')
        block = self.text[i:self.text.index('step "8.', i)]
        self.assertIn("diagnose --rejected", block)
        self.assertNotIn("The key is signed but not yet enrolled", block)

    def test_the_end_of_install_checks_the_module_not_just_some_key(self):
        i = self.text.index('step "10.')
        block = self.text[i:]
        self.assertNotIn("for c in /var/lib/shim-signed/mok.der /var/lib/dkms/mok.pub", block)
        self.assertIn("Secure Boot accepted its signature", block)
        self.assertIn('10)', block)


if __name__ == "__main__":
    unittest.main()
