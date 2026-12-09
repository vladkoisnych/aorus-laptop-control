# Changelog

Notable changes per release. Versions follow [semver](https://semver.org):
while the major version is 0, the command line and `config.toml` may still
change between minor releases.

## [0.2.0] - 2026-09-14

### Fixed

- A module left in DKMS in the `added` state by an earlier failed install
  broke every later one. `install.sh` read its version out of `dkms status` as
  `0.2.0: added`, so it removed nothing, the next `dkms add` failed with its
  output thrown away, and the build never ran. The warning still said "build
  failed" and pointed at a log that did not exist. Both `dkms status` formats
  now parse, and every DKMS step writes to `/tmp/aorus-dkms-build.log` with the
  command that ran it. A failure names the step that failed and, when DKMS got
  as far as compiling, points to its `make.log`. `uninstall.sh` had the same
  parsing bug and now uses the same pattern.
- The dashboard read CPU power limits from whichever RAPL domain happened to
  sort last rather than the one that binds. On a machine where the MSR domain
  reports 200 W and the MMIO domain caps at 55 W, the slider was handed 200 and
  clamped it to its own maximum, so the handle sat pinned at the top whatever
  the real limit was. Both the sliders and the readout now use the effective
  limit, the lower of the two, which is what `status` already reported. So
  does `mon`. A domain whose limit cannot be read no longer shows up as 0 W.
- The GPU power slider showed the vBIOS default rather than the limit actually
  in force, on the many laptops where `power.limit` reads N/A. It now prefers
  the value read back from `nvidia-smi -q -d POWER`, reusing a reading for up
  to 10 seconds, so a dashboard refresh runs one `nvidia-smi` instead of three.
- `install.sh` only knew `apt-get`, so on Fedora and Nobara it printed
  "command not found" and carried on without kernel headers. It now uses
  `apt-get`, `dnf` or `pacman`, whichever is present, with each distro's
  package names. Headers are requested for the running kernel exactly
  (`kernel-devel-uname-r == $(uname -r)` on dnf, the kernel's own `-headers`
  package on Arch). When none exist for that kernel, the installer says so and
  lists the kernels that do have headers.
- `install.sh` and the probe report looked for the WMI GUIDs under their bare
  names, but some kernels name every WMI device `<GUID>-<instance>`, so the
  GUIDs were reported missing on machines that had them. Both now match
  either form in any case, and say which GUIDs are present. They also check
  for WMBD, which the driver needs alongside WMBC, as does `aorusctl` when
  explaining why fan control is unavailable.
- When the kernel module could not be built, `install.sh` printed a warning
  mid-way, left step 7 blank and finished with "Done." as if everything had
  worked. It now skips the build with a reason when headers or `dkms` are
  missing, says in step 7 why it did nothing, ends with a block naming what
  failed, why, and the command to run next, and exits 1. It no longer queues
  the Secure Boot key for enrollment, and the reboot that needs, when there is
  no module to sign. TROUBLESHOOTING covers distros other than Ubuntu and
  kernels without headers.
- With Secure Boot on, `install.sh` reported "signing key already enrolled"
  when any of two fixed key files was enrolled, without checking that the
  module was signed with that key. On a machine with several machine owner
  keys the module could be signed with an unenrolled one and rejected. The
  installer now checks whether the module loaded, and when it did not, compares
  the module's signer with the enrolled keys by certificate serial and says
  which case it is: not signed, signed with an unenrolled key, signed with an
  enrolled key the kernel did not load, or rejected despite a trusted key. When
  another key is enrolled it offers both ways out instead of enrolling one.
- `secureboot.sh` signed with the first key pair it found on disk and pointed
  DKMS at it, which on Fedora and Nobara could be a different key from the one
  DKMS was using. It now reads the key DKMS signs with from DKMS's own config,
  creates it there if missing, and only changes DKMS's key when asked with the
  new `use-key` command. `status` reports every enrolled key, every key pair
  it finds, and the signers of other loaded modules; `diagnose` gives the
  verdict for this module. It also finds modules installed under
  `/lib/modules/<kernel>/extra`, where Fedora's DKMS puts them, finds
  `sign-file` in Fedora's kernel-devel location, and names the right headers
  package for the distro.

### Changed

- The profile you last applied is recorded in `/var/lib/aorusctl/active-profile`
  and restored at boot, so switching profiles in the dashboard decides what the
  next boot uses. Previously `aorusctl-profile.service` applied a fixed name
  baked into the unit, so any profile chosen afterwards was lost on reboot.
- New `aorusctl profile restore [fallback]`, which the boot unit now runs. The
  fallback only applies on the first boot, before anything has been chosen.
- `aorusctl-profile.service` no longer runs `reset` when it stops. At shutdown
  that undid nothing, since fan mode and power limits do not survive a power
  cycle, and it erased the record of which profile to restore.
- The dashboard shows the active profile in the CPU readout.
- `install.sh` keeps a boot profile that was edited into the 0.1.0 unit as the
  new unit's fallback.
- The probe report checks for `tuned`, `tuned-ppd` and `nbfc_service` as well,
  and no longer scrubs the distro's own name when the hostname matches it.

## [0.1.0] - 2026-09-05

First release. Everything below has run daily on one AORUS 16X ASG
(i7-14650HX, RTX 4070 Laptop) on Ubuntu 24.04, kernel 6.8. No other machine has
reported in yet.

### Fans

- Firmware fan modes: normal, silent, gaming, custom, auto, fixed.
- Fixed duty, and the firmware's own 15-point curve.
- RPM and duty readout for both fans, plus the EC's own temperature sensors.
- `aorusctld`, an optional software curve with hysteresis and a thermal guard
  that forces full speed at or above `guard_temp`.
- A fan mode you pick by hand always wins: setting one stops the daemon.

### CPU

- Sustained and burst package power limits through `intel-rapl`, reporting the
  effective limit when the MSR and MMIO domains disagree.
- Ceiling on the `intel_pstate` performance window, turbo, governor and energy
  performance preference.

### GPU

- Power limit and hard clock lock through `nvidia-smi`, read back after every
  write so a change that did not stick is reported as a failure.
- Detects whether `nvidia-powerd` is running, since Dynamic Boost is what
  actually lifts a laptop GPU above its base TGP.

### Interfaces

- `aorusctl status`, `mon` for a terminal dashboard, `web` for a browser
  dashboard on loopback.
- Named profiles in one TOML file: silent, balanced, gaming, battery, cool.
- A GNOME Shell extension for the top bar, reading from the web service so it
  needs no privileges of its own.

### Safety

- Every write is clamped to what the kernel or firmware reports.
- The original value of anything changed is recorded, and `aorusctl reset`
  puts all of it back.
- Nothing writes the embedded controller directly. Fan control goes through the
  `aorus-laptop` WMI kernel driver, which `install.sh` fetches from upstream at
  a pinned commit and verifies by SHA-256.

### Known limitations

- Tested on one machine. The fan half depends on your firmware exposing the
  Gigabyte WMI GUIDs; `./probe.sh` says whether yours does.
- Raising a laptop GPU's power limit rarely works, because the vBIOS owns it.
  Lowering it, and locking clocks, do work.
- `gpu boost` needs a `GPU_QBOOST` WMI method that the 16X ASG does not
  implement. It fails cleanly where it is missing.
- Undervolting is locked on 13th and 14th gen HX by Intel microcode.
