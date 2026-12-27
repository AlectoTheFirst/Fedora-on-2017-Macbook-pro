#!/usr/bin/env bash
# Optional: automatic power for the Radeon on a MacBook Pro with two GPUs.
#
# Fedora's amdgpu driver logs "Runtime PM not available" on these Macs and leaves the Radeon powered. This
# builds a copy of the kernel's own amdgpu driver with one change: on a Mac with gmux, a Radeon that is not
# the boot GPU gets the driver power control of vga_switcheroo. The kernel then cuts the Radeon's power
# through gmux when the driver is idle, and gives the power back when a program opens the Radeon.
#
#   sudo bash gpu-power/amdgpu-auto-power.sh install
#   sudo bash gpu-power/amdgpu-auto-power.sh remove
#        bash gpu-power/amdgpu-auto-power.sh status
#        bash gpu-power/amdgpu-auto-power.sh build      (test the build only; installs nothing)
#
# The build passed once, in a Fedora 44 ARM container with kernel 7.1.3. Not run on a MacBook.
# Intel must be the boot GPU: sudo gpu-select intel, then a full power-off.
#
# Run "install" again after every kernel update. Until then the new kernel uses Fedora's own driver.
# amdgpu.runpm=0 on the kernel command line turns the automatic power off.
set -euo pipefail

marker='gmux controls the power of this GPU'
cached_source=/opt/macbook-setup/snd_hda_macbookpro/build
kver=$(uname -r)
base=${kver%%-*}
base=${base%.0}                      # kernel.org names 7.4.0 as 7.4
series=v${base%%.*}.x

work=""
die() { echo "Error: $*" >&2; [ -z "$work" ] || rm -rf "$work"; exit 1; }
need_root() { [ "$EUID" = 0 ] || die "run this with sudo."; }

ours() { grep -aqF "$marker" "$1" 2>/dev/null; }

find_source() {  # prints the path of the kernel source tarball
    local tar=$cached_source/linux-$base.tar.xz
    if [ -f "$tar" ]; then echo "$tar"; return; fi
    # The folder of wifi/macbook-wifi-80mhz.sh: one download serves both scripts.
    local dir=${TMPDIR:-/tmp}/macbook-wifi-source
    mkdir -p "$dir"
    tar=$dir/linux-$base.tar.xz
    if [ ! -f "$tar" ]; then
        echo "Downloading linux-$base.tar.xz from kernel.org (about 150 MB)..." >&2
        curl -fL --retry 3 -o "$tar.part" "https://cdn.kernel.org/pub/linux/kernel/$series/linux-$base.tar.xz" >&2
        curl -fsSL "https://cdn.kernel.org/pub/linux/kernel/$series/sha256sums.asc" -o "$dir/sums" >&2
        local want got
        want=$(awk -v f="linux-$base.tar.xz" '$2 == f {print $1}' "$dir/sums")
        got=$(sha256sum "$tar.part" | cut -d' ' -f1)
        [ -n "$want" ] && [ "$want" = "$got" ] || { rm -f "$tar.part"; die "the download did not match kernel.org's checksum."; }
        mv "$tar.part" "$tar"
    fi
    echo "$tar"
}

radeons() {  # prints the sysfs folder of each AMD display device
    local d
    for d in /sys/bus/pci/devices/*; do
        [ "$(cat "$d/vendor" 2>/dev/null)" = 0x1002 ] || continue
        case "$(cat "$d/class" 2>/dev/null)" in 0x03*) echo "$d" ;; esac
    done
}

build() {  # build [DIR]: leaves DIR/amdgpu.ko
    local out=${1:-$(mktemp -d -p /var/tmp)}
    [ -d "/lib/modules/$kver/build" ] || die "kernel headers for $kver are missing (sudo dnf install kernel-devel)."
    command -v make gcc strip python3 xz >/dev/null || die "make, gcc, binutils, python3 and xz are needed."
    local src
    src=$(find_source)
    # /var/tmp is on disk. The source folder is about 550 MB, and the build needs about 2 GB in all.
    work=$(mktemp -d -p /var/tmp)
    tar -xJf "$src" -C "$work" --strip-components=4 "linux-$base/drivers/gpu/drm/amd"
    local dir=$work/amd/amdgpu
    python3 -I - "$dir/amdgpu_device.c" "$dir/amdgpu_drv.c" "$dir/amdgpu_trace.h" <<'EOF'
import sys
path, drv, trace = sys.argv[1:4]
# The trace header names its own folder as a path in the kernel tree. "." finds it through the -I flags.
text = open(trace).read()
tree = "#define TRACE_INCLUDE_PATH ../../drivers/gpu/drm/amd/amdgpu\n"
if text.count(tree) != 1:
    sys.exit("This kernel's driver source is not what the patch expects.")
open(trace, "w").write(text.replace(tree, "#define TRACE_INCLUDE_PATH .\n"))
text = open(path).read()
anchor = "\t\tadev->flags |= AMD_IS_PX;\n"
needs = ("#include <linux/apple-gmux.h>", "#include <linux/vgaarb.h>")
if text.count(anchor) != 1 or "gmux controls the power" in text or not all(n in text for n in needs):
    sys.exit("This kernel's driver source is not what the patch expects.")
block = '''
	/* Apple gmux has no ATPX. vga_switcheroo cuts the power of this GPU through gmux. */
	if (apple_gmux_detect(NULL, NULL) &&
	    !(adev->flags & (AMD_IS_APU | AMD_IS_PX)) &&
	    !dev_is_removable(&adev->pdev->dev) &&
	    adev->pdev != vga_default_device()) {
		adev->flags |= AMD_IS_PX;
		dev_info(adev->dev, "gmux controls the power of this GPU\\n");
	}
'''
at = text.index(anchor) + len(anchor)
open(path, "w").write(text[:at] + block + text[at:])
text = open(drv).read()
drv_anchor = (
    "\tif (adev->pm.rpm_mode == AMDGPU_RUNPM_NONE)\n"
    "\t\treturn -EINVAL;\n\n"
    "\t/* Avoids registers access if device is physically gone */\n"
)
if text.count(drv_anchor) != 1:
    sys.exit("This kernel's amdgpu_drv.c is not what the patch expects.")
wait_block = '''	/* Wait for the GPU to reappear on PCIe after gmux restores power (~100 ms on MacBookPro14,3). */
	if (adev->pm.rpm_mode == AMDGPU_RUNPM_PX) {
		int i;

		for (i = 0; i < 100 && !pci_device_is_present(adev->pdev); i++)
			msleep(10);
		if (i > 0)
			msleep(20);
	}

'''
at = text.index(drv_anchor) + len("\tif (adev->pm.rpm_mode == AMDGPU_RUNPM_NONE)\n\t\treturn -EINVAL;\n\n")
open(drv, "w").write(text[:at] + wait_block + text[at:])
EOF
    echo "Building the driver (several minutes)..."
    # -g0: no debug data, which keeps the object files small.
    make -s -j"$(nproc)" -C "/lib/modules/$kver/build" M="$dir" KCFLAGS=-g0 modules >"$work/build.log" 2>&1 \
        || { tail -20 "$work/build.log"; die "the build failed."; }
    strip --strip-debug "$dir/amdgpu.ko"

    # Safety checks against Fedora's own driver: only the code of the change may differ.
    local stock="$work/stock.ko" packed="" f
    for f in "/lib/modules/$kver/kernel/drivers/gpu/drm/amd/amdgpu"/amdgpu.ko*; do packed=$f; done
    case "$packed" in
        *.ko.xz) xz -dc "$packed" > "$stock" ;;
        *.ko) cp "$packed" "$stock" ;;
        *) die "Fedora's own amdgpu driver was not found for $kver." ;;
    esac
    ours "$dir/amdgpu.ko" || die "the built driver does not contain the change."
    [ "$(modinfo -F vermagic "$dir/amdgpu.ko")" = "$(modinfo -F vermagic "$stock")" ] || die "built for a different kernel build than Fedora's driver."
    [ "$(modinfo -F depends "$dir/amdgpu.ko")" = "$(modinfo -F depends "$stock")" ] || die "dependencies differ from Fedora's driver."
    diff <(nm "$stock" | awk '/__ksymtab_/ {print $NF}' | sort) <(nm "$dir/amdgpu.ko" | awk '/__ksymtab_/ {print $NF}' | sort) >/dev/null \
        || die "exported functions differ from Fedora's driver."
    diff <(modinfo -F parm "$stock" | cut -d: -f1 | sort) <(modinfo -F parm "$dir/amdgpu.ko" | cut -d: -f1 | sort) >/dev/null \
        || die "options differ from Fedora's driver."
    mkdir -p "$out"
    cp "$dir/amdgpu.ko" "$out/amdgpu.ko"
    rm -rf "$work"
    work=""
    echo "Built $out/amdgpu.ko"
}

refresh_images() {  # makes again each start image of this kernel that holds amdgpu
    local img=/boot/initramfs-$kver.img t1=/boot/initramfs-$kver-t1stack.img list
    # Keeps the Wi-Fi driver out of the images: loaded there, it crashes the card's firmware.
    install -d /etc/dracut.conf.d
    echo 'omit_drivers+=" brcmfmac brcmfmac_wcc brcmutil "' >/etc/dracut.conf.d/50-macbook-brcmfmac.conf
    if [ -f "$img" ]; then
        list=$(lsinitrd "$img" 2>/dev/null || true)   # read it all first: "grep -q" would stop lsinitrd early
        if [[ $list == *amdgpu.ko* ]]; then
            echo "Making $img again..."
            dracut --force --kver "$kver" || die "dracut failed for $img."
        fi
    fi
    if [ -f "$t1" ]; then
        list=$(lsinitrd "$t1" 2>/dev/null || true)
        if [[ $list == *amdgpu.ko* ]]; then
            [ -x /usr/local/sbin/t1stack-ctl ] || die "$t1 holds amdgpu, and t1stack-ctl is missing."
            echo "Making $t1 again..."
            /usr/local/sbin/t1stack-ctl update "$kver" || die "t1stack-ctl failed for $t1."
        fi
    fi
}

status() {
    echo "Kernel: $kver"
    local found=0 f d
    for f in /lib/modules/*/updates/amdgpu.ko; do
        [ -e "$f" ] && ours "$f" && { echo "Patched driver installed for: $(echo "$f" | cut -d/ -f4)"; found=1; }
    done
    [ $found = 1 ] || echo "Patched driver: not installed"
    f=/lib/modules/$kver/updates/amdgpu.ko
    if [ ! -d /sys/module/amdgpu ]; then
        echo "Running driver: amdgpu is not loaded"
    elif [ -r /sys/module/amdgpu/srcversion ] && [ -e "$f" ] && ours "$f" && [ "$(cat /sys/module/amdgpu/srcversion)" = "$(modinfo -F srcversion "$f")" ]; then
        echo "Running driver: patched"
    elif journalctl -k -b --no-pager 2>/dev/null | grep -F "$marker" >/dev/null; then
        echo "Running driver: patched"
    else
        echo "Running driver: Fedora's own"
    fi
    for d in $(radeons); do
        echo "Radeon $(basename "$d"): boot GPU $(cat "$d/boot_vga" 2>/dev/null || echo "?"), power $(cat "$d/power/runtime_status"), control $(cat "$d/power/control")"
    done
    journalctl -k -b --no-pager 2>/dev/null | grep -E "$marker|[Rr]untime (PM|pm)" | tail -3 || true
}

install_all() {
    need_root
    local acpi d found=0 tmp
    acpi=$(ls /sys/bus/acpi/devices/)
    [[ $acpi == *APP000B* ]] || die "no Apple gmux found."
    for d in $(radeons); do
        found=1
        [ "$(cat "$d/boot_vga" 2>/dev/null)" = 1 ] && echo "Warning: the Radeon is the boot GPU. The change has no effect until Intel is: sudo gpu-select intel, then a full power-off." >&2
    done
    [ $found = 1 ] || die "no Radeon found."

    tmp=$(mktemp -d -p /var/tmp)
    build "$tmp"

    install -D -m 644 "$tmp/amdgpu.ko" "/lib/modules/$kver/updates/amdgpu.ko"
    rm -rf "$tmp"
    depmod -a "$kver"
    refresh_images
    if command -v grubby >/dev/null && [ -f "/boot/vmlinuz-$kver" ]; then
        grubby --update-kernel="/boot/vmlinuz-$kver" --args="video=eDP-2:d amdgpu.ip_block_mask=0xffffff7f"
    fi
    echo
    echo "Installed for kernel $kver. Reboot, then run: bash $0 status"
    echo "A good result shows the patched driver running and the Radeon with power \"suspended\"."
}

remove_all() {
    need_root
    local f
    for f in /lib/modules/*/updates/amdgpu.ko; do
        if [ -e "$f" ] && ours "$f"; then
            rm -f "$f"
            rmdir --ignore-fail-on-non-empty "$(dirname "$f")" 2>/dev/null || true
        fi
    done
    depmod -a
    refresh_images
    if command -v grubby >/dev/null; then
        grubby --update-kernel=ALL --remove-args="video=eDP-2:d amdgpu.ip_block_mask=0xffffff7f"
    fi
    echo "Removed. Reboot to go back to Fedora's driver."
}

case "${1:-}" in
    install) install_all ;;
    remove) remove_all ;;
    status) status ;;
    build) build "${2:-}" ;;
    *) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
