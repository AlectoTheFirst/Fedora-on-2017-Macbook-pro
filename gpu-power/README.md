# Intel GPU for the panel, Radeon switched off

For the 2017 15" MacBookPro14,3 (Intel HD 630 + Radeon Pro 560). Tried on one
machine: with the Radeon off, idle draw on battery dropped from about 18.0 W to
about 12.7 W (screen at 28%, `balanced-battery` tuned profile, nothing running).
Sleep/resume with the Radeon off has not been tested.

What we found on this machine:

- The firmware picks which GPU drives the panel at power-on, from the EFI
  variable `gpu-power-prefs-fa4ce28d-b62f-4c99-9cc3-6815686e30f9`. Writing
  `07 00 00 00 01 00 00 00` (Intel) or `... 00 ...` (Radeon), which `gpu-select`
  in this folder does (same method as the
  [`gpuswitch`](https://codeberg.org/barise/mbp2016linux/src/branch/main/2-gpu/gpuswitch)
  script), takes effect after a full power-off. Verified: Intel then drives `eDP-1`.
- The Radeon then stays powered. `amdgpu` logs `Runtime PM not available`, so
  `power/control=auto` does nothing.
- `vga_switcheroo` is present and can switch the Radeon off, but doing that
  while a desktop is running can kill the session. So it is done at boot,
  before the display manager (this is the approach in the repo above).

## Install

```sh
sudo install -m 755 gpu-power/amd-dgpu-off /usr/local/libexec/amd-dgpu-off
sudo restorecon -v /usr/local/libexec/amd-dgpu-off
sudo install -m 644 gpu-power/amd-dgpu-off.service /etc/systemd/system/amd-dgpu-off.service
sudo systemctl daemon-reload
sudo systemctl enable amd-dgpu-off.service
```

Install the switch script too, then choose Intel and power off completely (not a reboot):

```sh
sudo install -m 755 gpu-power/gpu-select /usr/local/bin/gpu-select
sudo gpu-select intel
sudo poweroff
```

Start it again and check:

```sh
sudo gpu-select status                                # Intel is the boot GPU, DIS is Off
journalctl -b -u amd-dgpu-off.service
```

## Switching between the two GPUs

`gpu-select` has these commands:

| Command | What it does |
|---|---|
| `gpu-select status` | Shows the stored choice, which GPU is the boot GPU, and the Radeon's power state (the last part needs root). |
| `sudo gpu-select intel` | Intel drives the panel from the next **full power-off** and start. Normal use; the service then switches the Radeon off. |
| `sudo gpu-select amd` | The Radeon drives the panel from the next full power-off and start. The service sees that Intel is not active and leaves the Radeon on. |
| `sudo gpu-select radeon-on` | Powers the Radeon on now, with Intel still driving the panel, so `switcherooctl launch` or `DRI_PRIME=1` can use it. The next boot switches it off again. |
| `sudo gpu-select radeon-off` | Powers it off again now. With a desktop running this has been reported to end the session, so prefer a reboot. |

The choice is stored in the firmware, so it persists across reboots until you change it. The firmware reads it only
at power-on, so shut down completely rather than rebooting. `radeon-on` was tried and the desktop stayed up;
rendering on the Radeon after `radeon-on` has not been tried.

## Automatic Radeon power

Tested on one MacBookPro14,3 (Fedora 45, kernel 7.3.11): the Radeon suspends to `DynOff` at idle, wakes on
`DRI_PRIME=1`, returns to `suspended` ~5 seconds after the program exits (5/5 cycles tested), and survives
`systemctl suspend`/wake.

[automatic-radeon-power.md](automatic-radeon-power.md) has the full steps, the tests and the way back.

The script builds the kernel's own `amdgpu` driver with two changes:

1. In `amdgpu_device.c`, sets `AMD_IS_PX` when `apple_gmux` is present and the Radeon is not the boot GPU:

```c
	/* Apple gmux has no ATPX. vga_switcheroo cuts the power of this GPU through gmux. */
	if (apple_gmux_detect(NULL, NULL) &&
	    !(adev->flags & (AMD_IS_APU | AMD_IS_PX)) &&
	    !dev_is_removable(&adev->pdev->dev) &&
	    adev->pdev != vga_default_device()) {
		adev->flags |= AMD_IS_PX;
		dev_info(adev->dev, "gmux controls the power of this GPU\n");
	}
```

2. In `amdgpu_drv.c` (`amdgpu_pmops_runtime_resume`), waits up to 1 s for `pci_device_is_present()` after gmux
   restores power (on MacBookPro14,3, the Radeon takes ~100 ms to reappear on PCIe after gmux switches power on).

`install` also adds two kernel parameters for the patched kernel via `grubby` (and `remove` removes them):

- `video=eDP-2:d`: disables the Radeon's phantom `eDP-2` connector while Intel drives `eDP-1`, so GNOME picks Intel as
  the primary GPU and `amdgpu` is allowed to runtime-suspend.
- `amdgpu.ip_block_mask=0xffffff7f`: disables `uvd_v6_0` (hardware video decode on the Radeon, which hangs on D3cold
  resume; Intel HD 630 handles video decode).

The stock driver sets `AMD_IS_PX` only on laptops with the ACPI method `ATPX`. With the flag set, the driver
registers with `vga_switcheroo` for driver power control. The kernel then calls gmux to cut the Radeon's power 5
seconds after the driver goes idle. It gives the power back when a program opens the Radeon. A Radeon that is the
boot GPU keeps the stock behaviour.

Intel must be the boot GPU. To set it, run `sudo gpu-select intel` and then do a full power-off.

```sh
bash gpu-power/amdgpu-auto-power.sh build           # test the build only; installs nothing
sudo bash gpu-power/amdgpu-auto-power.sh install
```

`install` puts the driver in `/lib/modules/<kernel>/updates/`. It also makes again each start image of the kernel
that holds `amdgpu`. `dracut` makes the normal image, and `t1stack-ctl` makes the Touch Bar image. After the reboot,
do these checks:

```sh
bash gpu-power/amdgpu-auto-power.sh status          # patched driver running, Radeon power "suspended"
DRI_PRIME=1 glxinfo -B                              # the renderer is the Radeon
bash gpu-power/amdgpu-auto-power.sh status          # "suspended" again 5 seconds after the program stops
```

A program runs on the Radeon when it starts with `DRI_PRIME=1`, or when its `.desktop` file has
`PrefersNonDefaultGPU=true`.

With this driver the `ON` and `OFF` commands of `vga_switcheroo` do nothing for the Radeon. `amd-dgpu-off.service`,
`gpu-select radeon-on` and `gpu-select radeon-off` then have no effect.

Not known / limits:

- A display that is plugged in while the Radeon is suspended is not detected. gmux gets the hotplug signal, and
  `apple-gmux` does not wake the Radeon for it.
- Hardware video decode on the Radeon (`uvd_v6_0`) is disabled via `amdgpu.ip_block_mask=0xffffff7f` because it fails
  to resume from D3cold. Intel HD 630 still provides hardware video decode.
- The Radeon's HDMI sound device can hold the Radeon awake if opened.

`amdgpu.runpm=0` on the kernel command line turns the automatic power off for one boot.
`sudo bash gpu-power/amdgpu-auto-power.sh remove` puts Fedora's driver back. Each kernel update needs a new
`install`. Until then the new kernel uses Fedora's driver.

## Not tried: deeper CPU sleep with `pcie_aspm=force`

After the Radeon is off, idle draw on battery was about 12 W (28% brightness). `powertop` showed why it is not
lower: the cores idle fine (C7/C10 about 80% of the time), but the CPU **package never leaves PC2/PC3**
(PC2 18%, PC3 49%, PC6 and deeper 0%). Deep package sleep is usually worth several watts on this class of laptop.

The kernel log explains the likely cause:

```
ACPI FADT declares the system doesn't support PCIe ASPM, so disable it
```

Apple's firmware tells Linux that ASPM is not supported, so the kernel switches it off entirely. Because of that:

- `echo powersupersave | sudo tee /sys/module/pcie_aspm/parameters/policy` has no effect (the policy stays
  `[default]`).
- Runtime PM `auto` on the NVMe drive (Samsung PM961) changes nothing. It stays `active`, and the draw did not move.
  The BCM43602 WiFi card was not tried, because an ssh session over WiFi would drop if it misbehaved.

What nobody has tried here is overriding the firmware's flag with the kernel parameter `pcie_aspm=force`. It may
get the package into PC6 or deeper, or it may not: the T1's USB controller, the Thunderbolt controllers and other
devices can still hold the package up. These PCI devices had `power/control` set to `on` while idle: the xHCI USB
controller, the NVMe drive, the WiFi card, and the two Thunderbolt USB controllers (the last two come from a local
udev rule on the test machine, not from this repo). The xHCI controller carries the T1 and Touch Bar, so leave it alone
first.

Risks: PCIe link errors or a hang with the NVMe drive, WiFi or Thunderbolt. A hang with the root disk is the one to
worry about, so try it as a **one-time** boot first, not with `grubby`:

1. At the GRUB menu press `e` on the Fedora entry, add `pcie_aspm=force` to the end of the line that starts with
   `linux`, and press Ctrl+X. Nothing is saved; the next normal boot is unchanged.
2. `cat /sys/module/pcie_aspm/parameters/policy` should now show a policy you can change, and `sudo lspci -vv`
   should show `ASPM L1 Enabled` on some links. Then try `echo powersave | sudo tee` or `powersupersave` into the
   policy file.
3. Check `journalctl -k -b | grep -Ei "aer|pcie|nvme"` for errors, and use the machine normally for a while
   (suspend, WiFi load, disk load).
4. Measure: `sudo powertop --time=30 --csv=/tmp/powertop.csv` and look at the package C-state table for PC6 or
   deeper, or read the draw unplugged and idle. This battery has no `power_now`, so multiply
   `/sys/class/power_supply/BAT0/current_now` by `voltage_now`.
5. Only if all of that is clean, make it permanent with `sudo grubby --update-kernel=ALL --args=pcie_aspm=force`
   (remove it with `--remove-args=pcie_aspm=force`).

If you try it, a note on what happened (including failures) would help the next person.

## Undo the Radeon-off service

If the screen stays black, ssh in (or boot with `amd_dgpu_keep` added to the
kernel command line, which makes the script skip itself) and run:

```sh
sudo systemctl disable --now amd-dgpu-off.service
```

To go back to the Radeon as the main GPU: `sudo gpu-select amd`, then power off completely.
