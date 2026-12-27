# Automatic Radeon power: how-to

For the MacBookPro14,3 with Fedora. Tested on one MacBookPro14,3 (Fedora 45, kernel 7.3.11): runtime suspend to
`DynOff`, on-demand `DRI_PRIME=1` wake/render/re-suspend (5/5 cycles), and `systemctl suspend`/wake all passed.

## Result

- The Intel GPU drives the built-in screen.
- The Radeon has no power while no program uses it.
- A program that starts with `DRI_PRIME=1` runs on the Radeon.
- The Radeon loses its power 5 seconds after the last such program stops.

## Before you start

- The Mac is a MacBookPro14,3 with Fedora from this repository.
- `/var/tmp` has 2 GB of free space.
- The Mac has an internet connection. The script downloads 160 MB of kernel source.
- The password login works.

Install the tools:

```sh
sudo dnf install "kernel-devel-$(uname -r)" gcc make binutils python3 xz curl glx-utils
```

Do all steps in a terminal, in the folder of this repository.

## Step 1: Give the built-in screen to the Intel GPU

In the default state, the Radeon drives the built-in screen. The firmware reads this setting only at power-on.

1. Install `gpu-select`.

   ```sh
   sudo install -m 755 gpu-power/gpu-select /usr/local/bin/gpu-select
   ```

2. Select Intel.

   ```sh
   sudo gpu-select intel
   ```

3. Shut down the Mac fully. A reboot is not sufficient.

   ```sh
   sudo poweroff
   ```

4. Start the Mac, then do a check.

   ```sh
   sudo gpu-select status
   ```

   The line `this boot` must show `Intel is the boot GPU`. If it does not, stop here.

## Step 2: Install the boot service

The service cuts the Radeon's power at each start. It does this job for a kernel that does not have the patched
driver, for example after a kernel update.

```sh
sudo install -m 755 gpu-power/amd-dgpu-off /usr/local/libexec/amd-dgpu-off
sudo restorecon -v /usr/local/libexec/amd-dgpu-off
sudo install -m 644 gpu-power/amd-dgpu-off.service /etc/systemd/system/amd-dgpu-off.service
sudo systemctl daemon-reload
sudo systemctl enable amd-dgpu-off.service
```

## Step 3: Do the test with Fedora's driver

This test shows if the automatic power can work on this Mac.

1. Give power to the Radeon.

   ```sh
   sudo gpu-select radeon-on
   ```

2. Make one program render on the Radeon.

   ```sh
   DRI_PRIME=1 glxinfo -B
   ```

   The line `OpenGL renderer string` must show a Radeon name. If it shows an Intel name, stop here.

3. Show the display connectors of each GPU.

   ```sh
   for c in /sys/class/drm/card*-*; do
     echo "$(cat "$c/device/device/vendor") $(basename "$c") $(cat "$c/status")"
   done
   ```

   `0x8086` is the Intel GPU and `0x1002` is the Radeon. On MacBookPro14,3, the Radeon's `eDP-2` reports `connected`
   by default even while Intel drives `eDP-1`; `amdgpu-auto-power.sh install` adds `video=eDP-2:d` so it stays
   `disconnected`. With no external display, no other `0x1002` connector should report `connected`.

## Step 4: Build the driver

This command installs nothing.

```sh
bash gpu-power/amdgpu-auto-power.sh build
```

The last line must start with `Built`. The build took 5 minutes on 2 ARM cores. If the script stops with an error,
stop here.

## Step 5: Install the driver

> CAUTION: IF `install` STOPS WITH A `dracut` ERROR, DO NOT START THE MAC AGAIN. RUN
> `sudo dracut --force --kver "$(uname -r)"` FIRST. A START IMAGE WITH A FAULT CAN PREVENT THE START OF FEDORA.

1. Install.

   ```sh
   sudo bash gpu-power/amdgpu-auto-power.sh install
   ```

   The script builds the driver again, puts it in `/lib/modules/<kernel>/updates/`, rebuilds each start image of the
   kernel that holds `amdgpu`, and adds `video=eDP-2:d amdgpu.ip_block_mask=0xffffff7f` to that kernel's GRUB entry
   via `grubby`. The last lines must start with `Installed for kernel`.

2. Start the Mac again. A reboot is sufficient.

   ```sh
   sudo reboot
   ```

## Step 6: Do the checks

1. Show the state.

   ```sh
   bash gpu-power/amdgpu-auto-power.sh status
   ```

   A good result has these lines:

   ```
   Running driver: patched
   Radeon 0000:01:00.0: boot GPU 0, power suspended, control auto
   ... gmux controls the power of this GPU
   ... Using ATPX for runtime pm
   ```

   The PCI address can be different. The text `Using ATPX` is the driver's name for this mode.

2. Start a program on the Radeon and let it run.

   ```sh
   DRI_PRIME=1 glxgears
   ```

3. In a second terminal, show the state again. The Radeon line must show `power active`.

4. Stop `glxgears`. Wait 10 seconds. Show the state again. The Radeon line must show `power suspended`.

5. Show the power that the battery supplies, with the power cable disconnected.

   ```sh
   echo "$(( $(cat /sys/class/power_supply/BAT0/current_now) * $(cat /sys/class/power_supply/BAT0/voltage_now) / 1000000000 )) mW"
   ```

   With the Radeon off, the test machine of this repository used about 12.7 W at idle with the screen at 28%.

## Step 7: Select the programs for the Radeon

| Program start | Method |
|---|---|
| From a terminal | `DRI_PRIME=1 program` |
| From the desktop menu | Add the line `PrefersNonDefaultGPU=true` to the program's `.desktop` file |
| A Steam game | Set the launch options of the game to `DRI_PRIME=1 %command%` |

For the desktop menu, make a copy of the `.desktop` file and change the copy. `ls /usr/share/applications` shows the
file names. Set `app` to the file name of the program:

```sh
app=blender.desktop
sudo dnf install switcheroo-control desktop-file-utils
sudo systemctl enable --now switcheroo-control
mkdir -p ~/.local/share/applications
cp "/usr/share/applications/$app" ~/.local/share/applications/
desktop-file-edit --set-key=PrefersNonDefaultGPU --set-value=true ~/.local/share/applications/"$app"
```

To remove the program from the Radeon, delete the copy.

## Step 8: Do the long tests

1. Do 20 power cycles.

   ```sh
   for d in /sys/bus/pci/devices/*; do
     [ "$(cat "$d/vendor")" = 0x1002 ] && case "$(cat "$d/class")" in 0x03*) radeon=$d ;; esac
   done
   for i in $(seq 20); do
     DRI_PRIME=1 glxinfo -B >/dev/null
     sleep 10
     echo "$i $(cat "$radeon/power/runtime_status")"
   done
   ```

   Each line must show `suspended`.

2. Do a sleep test.

   ```sh
   systemctl suspend
   ```

   Wake the Mac. Do the checks of step 6 again.

3. Show the kernel messages of the two drivers.

   ```sh
   journalctl -k -b | grep -iE "amdgpu|gmux|switcheroo" | tail -40
   ```

   Look for lines with `error`, `fail` or `timeout`.

## After a kernel update

Run step 5 again. Until then, the new kernel uses Fedora's driver, and the boot service cuts the Radeon's power at
each start.

## Go back

| Aim | Action |
|---|---|
| One start without the automatic power | At the GRUB menu press `e`, add `amdgpu.runpm=0` to the line that starts with `linux`, and press Ctrl+X |
| Fedora's driver again | `sudo bash gpu-power/amdgpu-auto-power.sh remove`, then a reboot |
| The Radeon on the built-in screen again | `sudo gpu-select amd`, then a full power-off |
| No boot service | `sudo systemctl disable --now amd-dgpu-off.service` |

## Limits

- An external display works only through the Radeon. A display that is connected while the Radeon is suspended is
  not detected.
- Hardware video decode on the Radeon (`uvd_v6_0`) is disabled (`amdgpu.ip_block_mask=0xffffff7f`) because it hangs on
  D3cold resume. Intel HD 630 still provides hardware video decode.
- The Radeon's HDMI sound device can hold the Radeon awake if opened.
- With the patched driver, `gpu-select radeon-on` and `gpu-select radeon-off` have no effect.
- A program that starts on the Radeon starts slightly later (~100 ms), because the Radeon must power on and appear on
  PCIe first.
- A program that opens each GPU to read its properties gives power to the Radeon. The Radeon suspends again 5
  seconds after the program closes it.
