# Troubleshooting

Most of this was worked out on one AORUS 16X ASG, so the specifics are from a
real machine rather than from the datasheets.

## Start with the probe

```sh
sudo ./probe.sh          # writes aorus-probe-report.txt next to the script
```

It only reads. The report covers DMI strings, which WMI GUIDs your firmware
exposes, the hwmon tree, RAPL domains, `intel_pstate`, `nvidia-smi`
capabilities, whether the DSDT contains `WMBC` and `WMBD`, and what fan software
is already installed.

It describes the machine rather than you: your username and hostname are
replaced with placeholders before the file is written, and it does not collect
your running services, the processes using the GPU, or any serial numbers. Read
it before attaching it to an issue if you would rather not share any of it.

## The installer says the kernel module was NOT installed

`install.sh` still installs `aorusctl` when the module cannot be built, then
ends with a block naming what failed, why, and what to run next, and exits 1.
CPU power limits, the governor, EPP, the platform profile and GPU control work
without the module. Fan modes, fan curves and the charge limit do not.

### No kernel headers for the running kernel

DKMS compiles the module against `/lib/modules/$(uname -r)/build`, which comes
from the headers package for exactly the kernel you are running. The installer
asks for it by name:

| Package manager | Headers package it installs |
|---|---|
| `apt-get` (Ubuntu, Debian, Mint, Pop!_OS) | `linux-headers-$(uname -r)` |
| `dnf` (Fedora, Nobara) | `kernel-devel-uname-r == $(uname -r)` |
| `pacman` (Arch, CachyOS, EndeavourOS) | the kernel's own package plus `-headers`, for example `linux-lts-headers` |

Plain `kernel-devel` on Fedora installs headers for the newest kernel in the
repository, which is no use if you are running an older one or a different
build. Two common ways to end up without matching headers: a kernel update was
installed but the machine has not rebooted into it yet, or the running kernel
came from somewhere other than the distro's repository and has no devel package
there.

```sh
uname -r                         # what you are running
ls /lib/modules/*/build -d       # which kernels have headers
```

Either reboot into a kernel listed by the second command, or install headers
for the one you are running, then run `sudo ./install.sh` again. On distros
with none of the three package managers, install the headers, `dkms`, `make`
and a C compiler by hand.

### DKMS stopped with an error

Every DKMS step writes to `/tmp/aorus-dkms-build.log`, with the command that ran
before its output. The installer names the step that failed. For a compile
error the full compiler output is in
`/var/lib/dkms/aorus-laptop/<version>/build/make.log`.

A new kernel can change an interface the driver uses, which shows up as a
compile error in `make.log`. That needs a driver update, so open an issue and
attach both logs.

If an earlier install was interrupted, `dkms status` may list `aorus-laptop` as
`added` without ever having built it. The installer removes every version it
finds before adding its own, so running it again is enough.

## The FANS section says unavailable

Either the `aorus-laptop` module is not loaded, which usually means Secure Boot,
or your firmware does not expose the Gigabyte WMI GUIDs at all. The probe report
distinguishes the two: look for the GUID list under WMI DEVICES.

The driver needs two of them, WMBC (`ABBC0F6F-...`) and WMBD (`ABBC0F75-...`).
Depending on the kernel, they show up in `/sys/bus/wmi/devices` under the bare
GUID or with an instance number on the end, such as `ABBC0F6F-...-0`. Both
forms count.

If either GUID is missing, this driver cannot work on your machine and no
amount of installing will change that. The CPU and GPU halves still work.

## Secure Boot

With Secure Boot on, the kernel refuses any module it cannot verify. The
installer signs the module with the key DKMS signs with, creating that key if
it does not exist yet, then checks whether the kernel will accept it. If the
key is not enrolled, it runs `mokutil --import` for it. It never changes which
key DKMS uses on its own.

Enrolling needs one reboot. Before the OS starts you get a blue MOK management
screen: Enroll MOK, Continue, Yes, type the one-time password the installer
asked you to choose, Reboot. If you miss the prompt it times out and boots
normally; run `sudo /usr/local/share/aorusctl/secureboot.sh enroll` and reboot
again.

```sh
sudo /usr/local/share/aorusctl/secureboot.sh status
```

prints everything below in one report, which is the thing to paste into an
issue: the Secure Boot and lockdown state, which key DKMS signs with and where
that was set, every enrolled key, every key pair it can find on the machine,
other signed modules that are loaded, who signed `aorus-laptop`, and what
`modprobe` says. `diagnose` prints just the verdict for this module. `sign`,
`enroll`, `key`, `setup` and `use-key` are the other subcommands.

Turning Secure Boot off in the BIOS also works, but avoid it on a dual-boot
machine: Windows treats the change as tampering and BitLocker will ask for your
recovery key at the next boot.

Signing does not weaken Secure Boot. The key is generated on your machine, never
leaves it, is readable only by root, and you approve it by hand at the firmware
prompt. It signs modules built on this machine and nothing else.

### "Key was rejected by service" with keys enrolled

Having some key enrolled is not enough. The module has to be signed with an
enrolled key, and the running kernel has to have loaded that key. Each module
is signed with whatever key DKMS was configured with when it was built, so one
module can load while another is rejected. `secureboot.sh diagnose` names the
case and what to run:

- **Signed with a key that is not enrolled.** Either enroll that key, or point
  DKMS at a key that is enrolled and rebuild:

  ```sh
  sudo /usr/local/share/aorusctl/secureboot.sh use-key <private key> <certificate>
  sudo dkms install aorus-laptop/<version> -k $(uname -r) --force
  ```

  `use-key` writes `/etc/dkms/framework.conf.d/zz-aorusctl-signing.conf`, so it
  changes the key for every module DKMS builds afterwards. Delete that file to
  undo it.
- **Not signed at all.** DKMS had no key or no `sign-file` when it built the
  module. `secureboot.sh sign` signs it with the DKMS key.
- **Signed with an enrolled key the kernel did not load.** Enrolled keys reach
  the kernel at boot. Distro kernels let them verify modules; upstream kernels
  put them on a keyring that is not used for that, so a kernel built outside
  your distro may reject every module signed with a machine owner key. Boot the
  distro's own kernel to confirm.
- **Signed with a key the kernel has, and rejected anyway.** The file changed
  after it was signed. Rebuild with `--force` and run `secureboot.sh sign`.

### Several machine owner keys

`mokutil --list-enrolled` can list more than one key, and every key DKMS
generates is called "DKMS module signing key", so two different keys can have
the same name. The scripts tell keys apart by certificate serial number, which
is what `modinfo -F sig_key` shows for a module.

### Where the keys are

DKMS reads `mok_signing_key` and `mok_certificate` from
`/etc/dkms/framework.conf`, then from `/etc/dkms/framework.conf.d/*.conf`, the
last one winning. Without either, it uses its built-in default, which is
`/var/lib/dkms/mok.key` and `mok.pub` upstream. If the configured files do not
exist, DKMS creates a new key there on its next build, and that new key is not
enrolled.

| Where | What puts it there |
|---|---|
| `/var/lib/dkms/mok.key`, `mok.pub` | DKMS itself (Fedora, Nobara, Arch, Debian) |
| `/var/lib/shim-signed/mok/MOK.priv`, `MOK.der` | Ubuntu's `update-secureboot-policy` |
| `/var/lib/shim-signed/mok.priv`, `mok.der` | `secureboot.sh` from aorusctl 0.1.0 |
| `/etc/pki/akmods/private/private_key.priv`, `certs/public_key.der` | akmods on Fedora, which signs RPM Fusion's NVIDIA module |
| whatever `/etc/dkms/<module>.conf` names | a guide that set a key for one module only, often `nvidia.conf` |

### Building by hand with dkms

`dkms install` signs with the configured key and nothing checks the result.
After a manual build, run `secureboot.sh diagnose` before `modprobe`, or read
it afterwards if `modprobe` says the key was rejected.

## The fans stop instead of speeding up at high duty

The EC's duty scale tops out at 229 (0xE5), not 255, and the kernel driver
passes the value through to the firmware without clamping. Writing 230 or more
lands outside the range and the fans stop rather than speed up.

100 percent maps to `fans.duty_max` in `/etc/aorusctl/config.toml`, which
defaults to 229. Lower it if your model still stops short of full speed, raise it
toward 255 if full speed feels weak on yours.

## Fan mode changes on its own

If the mode flips to `fixed` and the duty moves around, `aorusctld` is running
and driving the fans from its own curve. Picking a mode by hand stops the daemon,
so this should not happen any more; if it does, check `systemctl status
aorusctld`.

Duty moving on its own while the mode stays `normal` is just the firmware's own
curve reacting to temperature. That is expected.

## A write fails with EPERM even under sudo

`aorus-laptop` returns `-1` when the firmware's WMI method fails, and the kernel
reports `-1` as `-EPERM`, so an unimplemented method looks exactly like a
permissions error. `gpu boost` does this on the 16X ASG, which simply has no
`GPU_QBOOST` method. The tool says as much rather than telling you to use sudo.

## The GPU is stuck at its base TGP

Raising a laptop GPU's power limit with `nvidia-smi -pl` almost never works. The
limit belongs to the vBIOS and platform firmware, not the driver, so `-pl`
reports success and the enforced value never moves. A `power.limit` of N/A in
`aorusctl gpu show` is the tell.

What actually lifts a laptop GPU above base TGP is Dynamic Boost, and that is
`nvidia-powerd`. On Ubuntu the package ships with the driver but the service is
often left disabled:

```sh
systemctl status nvidia-powerd
sudo systemctl enable --now nvidia-powerd
```

`aorusctl gpu show` and `status` both report which of the three states it is in.
With it running, the enforced limit moves on its own: on the 16X ASG it went from
a fixed 95 W to 120 W within the hour.

Capping the GPU lower does work, through clocks rather than power:

```sh
sudo aorusctl gpu clocks 210,1800
sudo aorusctl gpu reset            # release the lock
```

The `silent`, `battery` and `cool` profiles use clock locks for this reason.

## Checking that Dynamic Boost works

Dynamic Boost moves power budget from the CPU to the GPU, so it only engages
under a load that is heavy on the GPU and light on the CPU. A light load proves
nothing, and a CPU-heavy one like a game engine or a compile is the worst case
for testing it.

```sh
sudo apt install -y vkmark          # Vulkan, so GPU-bound with almost no CPU load
sudo aorusctl mon                   # in a second terminal
vkmark
```

If it is working, GPU watts climbs past `power.default_limit` toward
`power.max_limit`. If it pins at the default under sustained GPU load, Dynamic
Boost is not engaging.

## A power limit takes and then reverts seconds later

Persistence mode was off, so the driver tore down GPU state when the last client
exited and the limit went with it. The tool turns persistence on before setting a
limit. That keeps the dGPU initialised and costs battery, and `aorusctl reset`
puts it back.

## PL1 will not go above some value

The MMIO RAPL domain often carries a firmware cap, and the lower of the MSR and
MMIO limits is the one that binds. On the 16X ASG the MMIO domain caps PL1 at
55 W while the MSR domain reads 200 W, so 55 W is the real ceiling and no amount
of writing will raise it.

`aorusctl cpu show` prints every domain, and `status` prints the effective PL1.

## CPU watts shows `--`

Since the RAPL side-channel mitigation, `energy_uj` is readable only by root.
Run with `sudo`.

Note also that the MMIO domain usually has no energy counter at all, only the MSR
one does, which is why the tool picks its source rather than taking the first
domain it finds.

## The dashboard shows stale values or an old error

The web server holds the Python in memory, so it keeps serving the old code after
you replace the binary:

```sh
sudo systemctl restart aorusctl-web.service
```

## The top bar extension shows nothing, or no GPU

It reads from `aorusctl-web.service` over loopback. Without that running it falls
back to sysfs, which covers temperatures and fan readings but not the GPU, and
the fan mode buttons are disabled. The popup says which mode it is in.

```sh
sudo systemctl enable --now aorusctl-web.service
gnome-extensions info aorusctl@vladkoisnych.github.io
journalctl -f -o cat /usr/bin/gnome-shell        # extension errors land here
```

If the address is not the default, set it in
`gnome-extensions prefs aorusctl@vladkoisnych.github.io`.

After editing extension files, GNOME has to reload them: log out and back in on
Wayland, or press Alt+F2 and type `r` on X11. Disabling and re-enabling the
extension is not enough.

Updating means re-running the installer, not copying one file. `./install.sh`
in `gnome-extension/` copies everything and recompiles the schema.

## Settings revert on their own after a while

Something else on the system is writing the same knobs. Which one depends on
the distro:

- `thermald` rewrites RAPL limits when it decides the package is too hot, so
  `aorusctl cpu pl1` can be undone within seconds. Ubuntu enables it by
  default. It only acts on Intel CPUs.
- `power-profiles-daemon` owns the energy performance preference and the
  platform profile, so `aorusctl cpu epp` will not hold while it runs. Ubuntu
  and most GNOME and KDE desktops enable it by default.
- `tuned` with `tuned-ppd` takes that role on Fedora 41 and later and the
  distros built on it. Its profiles also set the governor and EPP.
- `tlp` does the same on systems where someone installed it.
- `fancontrol` and `nbfc_service` drive fans directly and will fight
  `aorusctld`. Neither is installed by default.

The probe report lists which of these are installed and which are running. To
hand a knob to `aorusctl`, stop the daemon that owns it:

```sh
systemctl is-active thermald power-profiles-daemon tuned tuned-ppd tlp fancontrol nbfc_service
sudo systemctl disable --now thermald                 # frees RAPL limits
sudo systemctl disable --now power-profiles-daemon    # frees EPP and platform profile
sudo systemctl disable --now tuned tuned-ppd          # the same, on Fedora
sudo systemctl disable --now fancontrol nbfc_service  # frees the fans
```

Disabling `power-profiles-daemon` or `tuned-ppd` also removes the power mode
switch from the desktop's battery menu.

Think before disabling `thermald`. It exists to keep the package inside its
thermal envelope, and hardware throttling is a cruder backstop. If you only want
a fan curve and not power limits, leave it running.

## Reverting everything

```sh
sudo aorusctl reset      # every setting back to what it was
sudo aorusctl fan auto   # fans back under firmware control, immediately
sudo ./uninstall.sh      # remove the tool, the units and the kernel module
```

`uninstall.sh` leaves `/etc/aorusctl` and the Secure Boot key alone on purpose.
Other DKMS modules on the machine may be signed with that key.
