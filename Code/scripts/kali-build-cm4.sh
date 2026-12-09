#!/bin/bash
#
# Build a Kali Linux image for the uConsole CM4, following ClockworkPi's
# official process (see wiki/Kali-linux-image-for-uConsole-cm4.md in this
# repo), updated for the current Kali RPi arm64 image.
#
# Runs directly on a Linux host as root, or on any Docker host through the
# wrappers in kali-build-docker/ (see kali-build-docker/README.md).
#
set -euo pipefail

# Default workdir lives inside the repo (next to this script) rather than
# /tmp, since /tmp is commonly a small RAM-backed tmpfs and these images
# are multi-GB. It's gitignored so the downloaded/built artifacts never
# get committed.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"

IMG_URL="https://kali.download/arm-images/kali-2026.2/kali-linux-2026.2-raspberry-pi-arm64.img.xz"
IMG_SHA256="795495b65b31e567613304cdfcccf67e0e1e5d018a006fdee00a5b5d2d49d72c"
WORKDIR="$SCRIPT_DIR/kali-build-work"
WITH_4G=0
FORCE=0
EXTRA_SIZE_GB=8
COMMAND=""

usage() {
	cat <<EOF
Usage: $0 build [--with-4g|-4] [--force|-f] [--workdir|-w DIR] [--image-url|-u URL] [--extra-size|-s GB]

  build             Required command. This is currently the only supported
                    command.
  --with-4g, -4     Install pppoe + uconsole-4g-util-cm4 and blacklist
                    qmi_wwan/cdc_wdm for the uConsole 4G extension.
  --force, -f       Re-download the Kali image even if a (possibly
                    corrupt/partial) copy already exists in the workdir.
  --workdir, -w DIR   Working directory (default: $WORKDIR)
  --image-url, -u URL Kali RPi arm64 image URL (default: $IMG_URL)
  --extra-size, -s GB Grow the image's root partition by this many GiB before
                    chrooting (default: $EXTRA_SIZE_GB). Kali's RPi image
                    ships with its root partition sized tight to the base
                    install (meant to auto-expand on first real boot from
                    an SD card), so there's normally no room to install
                    anything else without growing it first.
  --help, -h          Show this help

Disk use in the workdir: the downloaded .img.xz (kept for later runs), plus
the working image while it's built (the uncompressed Kali image plus the
extra size, checked before it starts), which ends up as the finished .img
and .img.bz2.
EOF
}

while [ $# -gt 0 ]; do
	case "$1" in
	--with-4g | -4) WITH_4G=1 ;;
	--force | -f) FORCE=1 ;;
	--workdir | -w)
		WORKDIR="$2"
		shift
		;;
	--image-url | -u)
		IMG_URL="$2"
		IMG_SHA256=""
		shift
		;;
	--extra-size | -s)
		EXTRA_SIZE_GB="$2"
		shift
		;;
	--help | -h)
		usage
		exit 0
		;;
	-*)
		echo "Unknown argument: $1" >&2
		usage
		exit 1
		;;
	build)
		COMMAND="build"
		;;
	*)
		echo "Unknown command: $1" >&2
		usage
		exit 1
		;;
	esac
	shift
done

if [ -z "$COMMAND" ]; then
	usage
	exit 1
fi

if ! [[ "$EXTRA_SIZE_GB" =~ ^[0-9]+$ ]]; then
	echo "--extra-size must be a whole number of GiB, got: $EXTRA_SIZE_GB" >&2
	exit 1
fi

if [ "$(id -u)" -ne 0 ]; then
	echo "Must be run as root" >&2
	exit 1
fi

MISSING=()
for cmd in curl sha256sum xz dd truncate df sfdisk losetup mknod mount umount \
	chroot e2fsck resize2fs tune2fs python3 pbzip2; do
	command -v "$cmd" >/dev/null 2>&1 || MISSING+=("$cmd")
done
if [ ${#MISSING[@]} -gt 0 ]; then
	echo "Missing required commands: ${MISSING[*]}" >&2
	exit 1
fi

# The commit this build comes from, recorded in the image's .info file so a
# release can be tied to exact sources. The Docker wrappers pass it in (the
# container has no git checkout); a direct run reads it from the repo.
# "-dirty" marks uncommitted changes to tracked files.
if [ -z "${BUILD_COMMIT:-}" ] && command -v git >/dev/null 2>&1 &&
	git -c safe.directory='*' -C "$SCRIPT_DIR" rev-parse HEAD >/dev/null 2>&1; then
	BUILD_COMMIT="$(git -c safe.directory='*' -C "$SCRIPT_DIR" rev-parse HEAD)"
	if [ -n "$(git -c safe.directory='*' -C "$SCRIPT_DIR" status --porcelain --untracked-files=no)" ]; then
		BUILD_COMMIT="$BUILD_COMMIT-dirty"
	fi
fi
BUILD_COMMIT="${BUILD_COMMIT:-unknown}"

# The chroot steps run the image's arm64 programs. On any other host CPU
# that needs a qemu-aarch64 binfmt handler registered with the F
# (fix-binary) flag, so the interpreter is found from inside the chroot.
# Checked up front so a missing handler fails in seconds rather than after
# the download and decompression.
check_arm64_handler() {
	case "$(uname -m)" in
	aarch64 | arm64) return 0 ;;
	esac
	local binfmt=/proc/sys/fs/binfmt_misc entry
	[ -e "$binfmt/status" ] || mount -t binfmt_misc binfmt_misc "$binfmt" 2>/dev/null || true
	for entry in "$binfmt"/*; do
		case "$(basename "$entry")" in
		register | status) continue ;;
		esac
		if grep -qx enabled "$entry" 2>/dev/null &&
			grep -q '^magic 7f454c460201010000000000000000000200b700' "$entry" 2>/dev/null; then
			return 0
		fi
	done
	cat >&2 <<EOF
No arm64 (aarch64) binfmt handler is registered on this $(uname -m) host, so
the Kali image's arm64 programs can't run in the chroot. Register one with
the F (fix-binary) flag, for example:
  docker run --privileged --rm tonistiigi/binfmt --install arm64
Docker Desktop (Windows, macOS) has one registered already.
EOF
	return 1
}
check_arm64_handler

IMG_XZ_NAME="$(basename "$IMG_URL")"
IMG_XZ_PATH="$WORKDIR/$IMG_XZ_NAME"
MNT="$WORKDIR/mnt"
SECTOR_SIZE=512

mkdir -p "$WORKDIR" "$MNT"

BUILD_IMG_PATH=""
BUILD_INFO_PATH=""
BOOT_LOOP=""
ROOT_LOOP=""
MOUNTED_BOOT=0
MOUNTED_ROOT=0
BOUND_DEV=0
BOUND_SYS=0
BOUND_PROC=0
BOUND_DEVPTS=0
RESOLV_REPLACED=0
RESOLV_SAVED=0

# The chroot gets this host's resolv.conf for its apt/wget steps. The
# image's own one is moved aside and put back before unmounting, so the
# finished image ships unchanged DNS settings.
restore_resolv() {
	if [ "$RESOLV_REPLACED" = 1 ]; then
		rm -f "$MNT/etc/resolv.conf"
		RESOLV_REPLACED=0
	fi
	if [ "$RESOLV_SAVED" = 1 ]; then
		mv "$MNT/etc/resolv.conf.kali-build-orig" "$MNT/etc/resolv.conf"
		RESOLV_SAVED=0
	fi
}

cleanup() {
	local rc=$?
	set +e
	echo "== Cleaning up (exit code $rc) =="
	[ "$MOUNTED_ROOT" = 1 ] && restore_resolv
	[ "$BOUND_DEVPTS" = 1 ] && umount "$MNT/dev/pts" 2>/dev/null
	[ "$BOUND_DEV" = 1 ] && umount "$MNT/dev" 2>/dev/null
	[ "$BOUND_SYS" = 1 ] && umount "$MNT/sys" 2>/dev/null
	[ "$BOUND_PROC" = 1 ] && umount "$MNT/proc" 2>/dev/null
	[ "$MOUNTED_BOOT" = 1 ] && umount "$MNT/boot/firmware" 2>/dev/null
	[ "$MOUNTED_ROOT" = 1 ] && umount "$MNT" 2>/dev/null && MOUNTED_ROOT=0
	[ -n "$BOOT_LOOP" ] && losetup -d "$BOOT_LOOP" 2>/dev/null
	[ -n "$ROOT_LOOP" ] && losetup -d "$ROOT_LOOP" 2>/dev/null
	# OUTPUT_OWNER (uid:gid) hands the workdir files to a non-root user,
	# e.g. the Docker wrapper's caller, instead of leaving them root-owned.
	if [ -n "${OUTPUT_OWNER:-}" ]; then
		local f
		for f in "$WORKDIR" "$IMG_XZ_PATH" "$BUILD_IMG_PATH" "$BUILD_IMG_PATH.bz2" "$BUILD_INFO_PATH"; do
			[ -n "$f" ] && [ -e "$f" ] && chown "$OUTPUT_OWNER" "$f"
		done
		[ "$MOUNTED_ROOT" = 0 ] && chown "$OUTPUT_OWNER" "$MNT"
	fi
	exit "$rc"
}
trap cleanup EXIT

if [ "$FORCE" = 1 ]; then
	rm -f "$IMG_XZ_PATH" "$IMG_XZ_PATH.part"
fi

echo "== Downloading Kali image (skip if already present) =="
if [ ! -f "$IMG_XZ_PATH" ]; then
	# Downloaded under a temporary name so an interrupted download is never
	# mistaken for a complete one on the next run.
	curl -L --fail -o "$IMG_XZ_PATH.part" "$IMG_URL"
	mv "$IMG_XZ_PATH.part" "$IMG_XZ_PATH"
fi
if [ -n "$IMG_SHA256" ]; then
	echo "$IMG_SHA256  $IMG_XZ_PATH" | sha256sum -c -
fi

# Name the build kali-linux-<kali-version>-uconsole-cm4-arm64[-4g].img,
# matching Kali's own naming scheme (kali-linux-<ver>-<board>-<arch>.img)
# since that's fundamentally what this is - a re-spun Kali image. Without a
# version in the name, every rebuild produces an identical filename with
# no way to tell builds apart once they're floating around on shared
# drives/SD cards.
if [[ "$IMG_XZ_NAME" =~ kali-linux-([0-9]+\.[0-9]+)- ]]; then
	KALI_VERSION="${BASH_REMATCH[1]}"
else
	KALI_VERSION="unknown"
fi
CONFIG_SUFFIX=""
[ "$WITH_4G" = 1 ] && CONFIG_SUFFIX="-4g"
BUILD_IMG_NAME="kali-linux-${KALI_VERSION}-uconsole-cm4-arm64${CONFIG_SUFFIX}.img"
BUILD_IMG_PATH="$WORKDIR/$BUILD_IMG_NAME"
BUILD_INFO_PATH="${BUILD_IMG_PATH%.img}.info"

echo "== Checking free space in $WORKDIR =="
IMG_BYTES=$(xz --robot --list "$IMG_XZ_PATH" | awk -F'\t' '$1 == "totals" {print $5}')
# The previous build of this same config is replaced, so its space counts
# as available.
rm -f "$BUILD_IMG_PATH"
# The .info file only appears once a build has finished, so it never
# vouches for an older or half-built image.
rm -f "$BUILD_INFO_PATH" "$BUILD_INFO_PATH.tmp"
NEED_BYTES=$((IMG_BYTES + (EXTRA_SIZE_GB + 1) * 1024 * 1024 * 1024))
AVAIL_BYTES=$(df -B1 --output=avail "$WORKDIR" | tail -n 1 | tr -d ' ')
GIB=$((1024 * 1024 * 1024))
echo "Need up to $(((NEED_BYTES + GIB - 1) / GIB)) GiB, $((AVAIL_BYTES / GIB)) GiB available"
if [ "$AVAIL_BYTES" -lt "$NEED_BYTES" ]; then
	echo "Not enough free space in $WORKDIR. Use --workdir on a bigger disk." >&2
	exit 1
fi

# Each build decompresses straight from the downloaded .xz into its own
# working image, so builds of different configs never share or clobber a
# file and no second full-size copy of the image is kept around. Zero
# blocks are skipped rather than written, which keeps the empty space in
# the image from taking disk space on filesystems with sparse-file support.
echo "== Decompressing into working image: $BUILD_IMG_NAME =="
xz -dc -T0 "$IMG_XZ_PATH" | dd of="$BUILD_IMG_PATH" bs=4M iflag=fullblock conv=sparse status=progress
truncate -s "$IMG_BYTES" "$BUILD_IMG_PATH"

# Partition layout is read from the image file itself (sfdisk) and each
# partition is attached as its own offset loop device, instead of a
# partitioned loop device with /dev/loopNpM nodes. Those nodes only appear
# where udev creates them, which isn't the case inside a container.
partition_field() { # <partition number> <start|size>, in sectors
	sfdisk -J "$BUILD_IMG_PATH" | python3 -c '
import json, sys
table = json.load(sys.stdin)["partitiontable"]
print(table["partitions"][int(sys.argv[1]) - 1][sys.argv[2]])
' "$1" "$2"
}

disk_id() {
	sfdisk -J "$BUILD_IMG_PATH" | python3 -c '
import json, sys
print(json.load(sys.stdin)["partitiontable"]["id"])
'
}

# cmdline.txt hardcodes root=PARTUUID=<disk-id>-02, so the disk identifier
# must survive every partition table change, or the kernel hangs forever
# at rootwait (no journal, no cloud-init log, not even a display, since it
# never reaches userspace). Learned this the hard way on real hardware.
DISK_ID="$(disk_id)"
echo "Disk identifier: $DISK_ID"
check_disk_id() {
	local now
	now="$(disk_id)"
	if [ "$now" != "$DISK_ID" ]; then
		echo "Disk identifier changed from $DISK_ID to $now, which would break root=PARTUUID= in cmdline.txt" >&2
		exit 1
	fi
}

attach_loop() { # <offset bytes> <size bytes>; prints the loop device
	local dev attempt
	for attempt in 1 2 3 4 5; do
		dev="$(losetup -f)"
		# A container's /dev is populated once at start, so a loop device
		# the kernel adds later has no node there yet.
		[ -b "$dev" ] || mknod "$dev" b 7 "${dev#/dev/loop}" 2>/dev/null || true
		if losetup -o "$1" --sizelimit "$2" "$dev" "$BUILD_IMG_PATH"; then
			echo "$dev"
			return 0
		fi
	done
	echo "Could not attach a loop device to $BUILD_IMG_PATH" >&2
	return 1
}

echo "== Growing image by ${EXTRA_SIZE_GB}G and its root partition to fill it =="
truncate -s "+${EXTRA_SIZE_GB}G" "$BUILD_IMG_PATH"
echo ", +" | sfdisk --no-reread --no-tell-kernel -N 2 "$BUILD_IMG_PATH"
check_disk_id

BOOT_START=$(partition_field 1 start)
BOOT_SIZE=$(partition_field 1 size)
ROOT_START=$(partition_field 2 start)
ROOT_SIZE=$(partition_field 2 size)

echo "== Setting up loop devices =="
BOOT_LOOP="$(attach_loop $((BOOT_START * SECTOR_SIZE)) $((BOOT_SIZE * SECTOR_SIZE)))"
ROOT_LOOP="$(attach_loop $((ROOT_START * SECTOR_SIZE)) $((ROOT_SIZE * SECTOR_SIZE)))"
echo "Boot: $BOOT_LOOP  Root: $ROOT_LOOP"

echo "== Growing root filesystem =="
e2fsck -f -y "$ROOT_LOOP" || true
resize2fs "$ROOT_LOOP"

echo "== Mounting partitions =="
mount "$ROOT_LOOP" "$MNT"
MOUNTED_ROOT=1
# This image's fstab mounts the FAT boot partition at /boot/firmware, not
# /boot (/boot itself lives on the rootfs, holding vmlinuz-*/initrd.img-*
# for Debian's kernel package tooling). Mounting at the wrong path left
# raspi-firmware's kernel postinst hook unable to see /boot/firmware as a
# real mountpoint, silently breaking kernel8.img sync and leaving Kali's
# stock kernel actually booting despite uconsole-kernel-cm4-rpi installing
# cleanly.
mkdir -p "$MNT/boot/firmware"
mount "$BOOT_LOOP" "$MNT/boot/firmware"
MOUNTED_BOOT=1

echo "== Bind-mounting chroot environment =="
mount --bind /dev "$MNT/dev"
BOUND_DEV=1
mount --bind /sys "$MNT/sys"
BOUND_SYS=1
mount --bind /proc "$MNT/proc"
BOUND_PROC=1
mount --bind /dev/pts "$MNT/dev/pts"
BOUND_DEVPTS=1

echo "== Giving the chroot this host's DNS settings =="
if [ -e "$MNT/etc/resolv.conf" ] || [ -L "$MNT/etc/resolv.conf" ]; then
	mv "$MNT/etc/resolv.conf" "$MNT/etc/resolv.conf.kali-build-orig"
	RESOLV_SAVED=1
fi
RESOLV_REPLACED=1
cp -L /etc/resolv.conf "$MNT/etc/resolv.conf"

if ! chroot "$MNT" /bin/true; then
	echo "Can't run the image's arm64 programs in the chroot (see the arm64 binfmt handler note above)" >&2
	exit 1
fi

# Package scripts never stop to ask questions, whether or not the build
# runs in a terminal: debconf takes each question's default. apt-get, not
# apt, since apt's command line is meant for interactive use; installs pass
# APT::Keep-Downloaded-Packages=false so the downloaded .deb files are
# deleted afterwards, as apt does, instead of staying in the image.
export DEBIAN_FRONTEND=noninteractive

echo "== Removing Kali's stock rpi-v8 kernel packages =="
# As of Kali 2026.2 the RPi image ships upstream Raspberry Pi Foundation
# kernel packages directly (linux-image-rpi-v8 etc.) rather than the old
# kalipi-kernel meta-package the ClockworkPi wiki was written against.
# Glob on the "-rpi-v8" (arm64 v8 / Pi3-4-400-class, which covers CM4)
# packages instead of hardcoding the kernel version, since that changes
# with every Kali release. The separate rpi-2712 (Pi5/500) packages are
# left alone as irrelevant to CM4.
chroot "$MNT" /bin/bash -c "apt-get remove -y 'linux-image-*rpi-v8*' 'linux-headers-*rpi-v8*' 'linux-headers-*common-rpi*'"

echo "== Adding ClockworkPi apt repo =="
# The wiki this script is based on used the "debian" channel of
# clockworkpi/apt, but that only serves uconsole-kernel-cm4-rpi v0.13
# (Linux 5.10.17 from ~2021) - wildly incompatible with Kali rolling's
# current systemd, which needs kernel features that didn't exist yet
# (caused every unit's mandatory credential-setup step to fail with
# "Invalid argument" and drop to emergency mode). pi-gen's own
# clockworkpi.list uses the "bookworm" channel instead, which serves a
# current 6.12.62-v8+ build - use that one instead. Both channels share
# the same signing key.
chroot "$MNT" /bin/bash -c 'wget -q -O- https://raw.githubusercontent.com/clockworkpi/apt/main/bookworm/KEY.gpg | gpg --dearmor > /etc/apt/trusted.gpg.d/clockworkpi.gpg'
chroot "$MNT" /bin/bash -c 'echo "deb https://raw.githubusercontent.com/clockworkpi/apt/main/bookworm stable main" > /etc/apt/sources.list.d/clockworkpi.list'
chroot "$MNT" /bin/bash -c 'apt-get update'

echo "== Installing uConsole CM4 kernel =="
chroot "$MNT" /bin/bash -c 'apt-get install -y -o APT::Keep-Downloaded-Packages=false uconsole-kernel-cm4-rpi'

echo "== Adding uConsole hardware overlays to config.txt =="
# uconsole-kernel-cm4-rpi (unlike the old wiki-era kalipi-kernel package)
# doesn't ship its own config.txt, and Kali's stock one only has generic
# vc4-kms-v3d/dwc2 overlays - nothing for the uConsole's DSI panel,
# keyboard, PMU/battery, or backlight GPIO. Without this, the kernel/repo
# fix alone still leaves you with a Kali screen on some fallback output
# and no uConsole screen or keyboard.
if ! grep -q '^dtoverlay=clockworkpi-uconsole$' "$MNT/boot/firmware/config.txt"; then
	python3 - "$MNT/boot/firmware/config.txt" <<'PYEOF'
import sys
path = sys.argv[1]
with open(path) as f:
	content = f.read()
anchor = "otg_mode=1\n"
addition = """
# uConsole CM4 hardware: DSI panel, keyboard, PMU/battery, backlight GPIO
dtoverlay=clockworkpi-uconsole
dtoverlay=audremap,pins_12_13
dtparam=ant2
dtparam=spi=on
gpio=10=ip,np
gpio=9=op,dh
enable_uart=1
"""
if anchor not in content:
	raise SystemExit(f"anchor {anchor!r} not found in {path}")
content = content.replace(anchor, anchor + addition, 1)
with open(path, "w") as f:
	f.write(content)
PYEOF
fi

echo "== Forcing persistent journal storage =="
# Default Storage=auto only commits to /var/log/journal once /var is
# writable, and if the device gets hard-power-cycled at a crash/emergency
# prompt rather than cleanly shut down, whatever's still sitting in
# volatile /run is lost. Storage=persistent makes journald write straight
# to the SD card from the start, so a boot-log survives even a hard
# power-cut - important for debugging over "pull the card and read it
# here" rather than a live console.
mkdir -p "$MNT/etc/systemd/journald.conf.d"
cat >"$MNT/etc/systemd/journald.conf.d/persistent.conf" <<'EOL'
[Journal]
Storage=persistent
EOL

echo "== Configuring lightdm screen rotation =="
cat >"$MNT/etc/lightdm/setup.sh" <<'EOL'
#!/bin/bash
xrandr --output DSI-1 --rotate right
exit 0
EOL
chmod +x "$MNT/etc/lightdm/setup.sh"
# Use a drop-in rather than editing the package's lightdm.conf: an edited
# conffile triggers dpkg's keep/replace prompt on lightdm upgrades, and
# accepting the maintainer's version silently drops the rotation.
mkdir -p "$MNT/etc/lightdm/lightdm.conf.d"
cat >"$MNT/etc/lightdm/lightdm.conf.d/50-uconsole.conf" <<'EOL'
[LightDM]
logind-check-graphical=false

[Seat:*]
greeter-setup-script=/etc/lightdm/setup.sh
EOL

if [ "$WITH_4G" = 1 ]; then
	echo "== Installing 4G extension support =="
	chroot "$MNT" /bin/bash -c 'apt-get install -y -o APT::Keep-Downloaded-Packages=false pppoe uconsole-4g-util-cm4'
	cat >"$MNT/etc/modprobe.d/blacklist-qmi.conf" <<'EOL'
blacklist qmi_wwan
blacklist cdc_wdm
EOL
fi

echo "== Pinning Kali's rpi-v8 kernel packages to prevent reinstall =="
cat >"$MNT/etc/apt/preferences.d/kali-rpi-v8-kernel" <<'EOL'
Package: linux-image-*rpi-v8*
Pin: release *
Pin-Priority: -1

Package: linux-headers-*rpi-v8*
Pin: release *
Pin-Priority: -1

Package: linux-headers-*common-rpi*
Pin: release *
Pin-Priority: -1
EOL

echo "== Clearing bash history =="
rm -f "$MNT/root/.bash_history"

echo "== Writing build info: $(basename "$BUILD_INFO_PATH") =="
# Same idea as pi-gen's .info file: where the image came from, then the
# installed packages.
{
	echo "Kali Linux $KALI_VERSION for the ClockworkPi uConsole CM4"
	echo "Built with kali-build-cm4.sh, commit $BUILD_COMMIT"
	echo "Built at: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
	echo "Base image: $IMG_URL"
	echo "Base image SHA256: ${IMG_SHA256:-not checked}"
	echo "4G extension support: $([ "$WITH_4G" = 1 ] && echo yes || echo no)"
	echo
	echo "Packages:"
	chroot "$MNT" dpkg -l
} >"$BUILD_INFO_PATH.tmp"

echo "== Restoring the image's DNS settings =="
restore_resolv

echo "== Unmounting before shrink =="
umount "$MNT/dev/pts"
BOUND_DEVPTS=0
umount "$MNT/dev"
BOUND_DEV=0
umount "$MNT/sys"
BOUND_SYS=0
umount "$MNT/proc"
BOUND_PROC=0
umount "$MNT/boot/firmware"
MOUNTED_BOOT=0
umount "$MNT"
MOUNTED_ROOT=0

echo "== Shrinking image to minimum size =="
# The +${EXTRA_SIZE_GB}G growth earlier was only ever needed as headroom
# during the build (apt installs, kernel swap, etc.) - reclaim it now so
# the distributed image is as small as possible to download/flash.
# cloud-init's growpart+resizefs (confirmed present and enabled in this
# image) will grow it back to fill whatever card it's flashed onto on
# first real boot, so shrinking here is safe.
e2fsck -f -y "$ROOT_LOOP"
resize2fs -M "$ROOT_LOOP"

BLOCK_COUNT=$(tune2fs -l "$ROOT_LOOP" | awk -F': *' '/^Block count:/ {print $2}')
BLOCK_SIZE=$(tune2fs -l "$ROOT_LOOP" | awk -F': *' '/^Block size:/ {print $2}')
MIN_BYTES=$((BLOCK_COUNT * BLOCK_SIZE))
SLACK_BYTES=$((500 * 1024 * 1024))
ALIGN_BYTES=$((1024 * 1024))
TARGET_BYTES=$(((MIN_BYTES + SLACK_BYTES + ALIGN_BYTES - 1) / ALIGN_BYTES * ALIGN_BYTES))

NEW_PART_SECTORS=$((TARGET_BYTES / SECTOR_SIZE))
NEW_END_SECTOR=$((ROOT_START + NEW_PART_SECTORS - 1))
NEW_TOTAL_BYTES=$(((NEW_END_SECTOR + 1) * SECTOR_SIZE))

losetup -d "$BOOT_LOOP"
BOOT_LOOP=""
losetup -d "$ROOT_LOOP"
ROOT_LOOP=""

# sfdisk, not "parted --script", which prints a "shrinking can cause data
# loss" confirmation prompt that --script does NOT suppress in this
# parted version - it silently no-ops instead of resizing, which (learned
# the hard way) leaves the partition table claiming a larger size than a
# subsequent truncate actually provides. The label-id line keeps the disk
# identifier, which sfdisk would otherwise regenerate at random.
sfdisk "$BUILD_IMG_PATH" <<SFEOF
label: dos
label-id: $DISK_ID
unit: sectors

start=$BOOT_START, size=$BOOT_SIZE, type=c
start=$ROOT_START, size=$NEW_PART_SECTORS, type=83
SFEOF
check_disk_id

truncate -s "$NEW_TOTAL_BYTES" "$BUILD_IMG_PATH"
echo "Shrunk image to $((NEW_TOTAL_BYTES / 1024 / 1024 / 1024)) GiB ($NEW_TOTAL_BYTES bytes)"

echo "== Compressing image =="
# -k keeps the uncompressed .img alongside (useful for re-flashing/
# re-inspecting without re-extracting), -f overwrites a .bz2 from a
# previous run of this same config.
pbzip2 -k -f "$BUILD_IMG_PATH"
mv "$BUILD_INFO_PATH.tmp" "$BUILD_INFO_PATH"

echo "== Done. Image ready at: $BUILD_IMG_PATH =="
echo "Compressed: $BUILD_IMG_PATH.bz2"
echo "Build info: $BUILD_INFO_PATH"
echo "Flash with: sudo dd if=$BUILD_IMG_PATH of=/dev/sdX bs=1M status=progress"
