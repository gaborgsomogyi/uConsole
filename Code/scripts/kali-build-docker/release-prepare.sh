#!/bin/bash
#
# Runs inside the uconsole-kali-builder container for release.sh /
# release.ps1, on the finished images in /data (the build workdir).
#
#   release-prepare.sh commit <image>...
#       Print the commit the images were built from, read from their .info
#       files. Fails unless every image has one, built from committed
#       sources, and they all agree.
#   release-prepare.sh prepare <tag> <owner/repo> <commit> <image>...
#       Write /data/release/<tag>/: the parts of images too big for one
#       GitHub release file, SHA256SUMS, notes.md, and assets.txt listing
#       every file to upload (paths relative to /data).
#
set -euo pipefail
cd /data

# GitHub release files must each be under 2 GiB; bigger ones go up in
# 2000 MiB parts.
LIMIT_BYTES=$((2 * 1024 * 1024 * 1024))
PART_SIZE=2000M

info_of() { echo "${1%.img}.info"; }

images_commit() {
	local img info commit first=""
	for img in "$@"; do
		info="$(info_of "$img")"
		if [ ! -f "$info" ]; then
			echo "$img has no $info, so it isn't a finished build of the current build script. Rebuild it." >&2
			return 1
		fi
		commit="$(sed -n 's/^Built with kali-build-cm4.sh, commit //p' "$info")"
		case "$commit" in
		'' | unknown)
			echo "$info doesn't record the commit it was built from. Rebuild from a git checkout." >&2
			return 1
			;;
		*-dirty)
			echo "$img was built with uncommitted changes (${commit}). Commit them and rebuild." >&2
			return 1
			;;
		esac
		if [ -n "$first" ] && [ "$commit" != "$first" ]; then
			echo "The images come from different commits ($first and $commit). Rebuild them from one commit." >&2
			return 1
		fi
		first="$commit"
	done
	echo "$first"
}

prepare() {
	local tag="$1" repo="$2" commit="$3"
	shift 3
	local out="release/$tag" img bz size part version="" rows="" joins="" checks=""
	rm -rf "$out"
	mkdir -p "$out"
	: >"$out/assets.txt"
	: >"$out/SHA256SUMS"
	for img in "$@"; do
		bz="$img.bz2"
		# pbzip2 gives the .bz2 the image's modification time without the
		# fraction of a second, so compare whole seconds.
		if [ ! -f "$bz" ] || [ "$(stat -c %Y "$bz")" -lt "$(stat -c %Y "$img")" ]; then
			echo "== Compressing $img =="
			pbzip2 -k -f "$img"
		fi
		echo "== Checksumming $bz =="
		sha256sum "$bz" >>"$out/SHA256SUMS"
		[ -n "$version" ] || version="$(sed -n '1s/^Kali Linux \([^ ]*\) .*/\1/p' "$(info_of "$img")")"
		local what="without 4G extension support"
		grep -qx '4G extension support: yes' "$(info_of "$img")" && what="with 4G extension support"
		size=$(stat -c %s "$bz")
		if [ "$size" -ge "$LIMIT_BYTES" ]; then
			echo "== Splitting $bz into ${PART_SIZE}iB parts =="
			split -b "$PART_SIZE" -a 2 "$bz" "$out/$bz.part-"
			local parts=() names=""
			for part in "$out/$bz.part-"*; do
				parts+=("$(basename "$part")")
				echo "$part" >>"$out/assets.txt"
			done
			rows+="| \`$bz\` (${#parts[@]} parts: \`$bz.part-aa\` ...) | Kali Linux $what |"$'\n'
			names="$(printf ' + %s' "${parts[@]}")"
			joins+="    cat $bz.part-* > $bz              # Linux, macOS"$'\n'
			joins+="    copy /b ${names:3} $bz   # Windows Command Prompt"$'\n'
		else
			echo "$bz" >>"$out/assets.txt"
			rows+="| \`$bz\` | Kali Linux $what |"$'\n'
		fi
		echo "$(info_of "$img")" >>"$out/assets.txt"
		checks+="    bzip2 -dk $bz"$'\n'
		checks+="    sudo dd if=$img of=/dev/sdX bs=4M status=progress"$'\n'
	done
	echo "$out/SHA256SUMS" >>"$out/assets.txt"

	{
		echo "Kali Linux $version images for the ClockworkPi uConsole CM4, built with"
		echo "[kali-build-cm4.sh](https://github.com/$repo/blob/$commit/Code/scripts/kali-build-cm4.sh)"
		echo "from commit $commit."
		echo
		echo "| File | Contents |"
		echo "|---|---|"
		printf '%s' "$rows"
		echo "| \`*.info\` | Build details and the installed packages of each image |"
		echo "| \`SHA256SUMS\` | Checksums of the complete \`.img.bz2\` files |"
		if [ -n "$joins" ]; then
			echo
			echo "### Joining split images"
			echo
			echo "GitHub limits each release file to 2 GiB, so bigger images come in parts."
			echo "Download every part of an image into one folder, then join them:"
			echo
			printf '%s' "$joins"
		fi
		echo
		echo "### Checking and flashing"
		echo
		echo "    sha256sum -c SHA256SUMS --ignore-missing"
		printf '%s' "$checks"
		echo
		echo "On Windows, unpack the \`.bz2\` with 7-Zip and flash the \`.img\` with balenaEtcher"
		echo "or Raspberry Pi Imager."
	} >"$out/notes.md"

	# OUTPUT_OWNER (uid:gid) hands the new files to the calling user instead
	# of leaving them root-owned on Linux hosts.
	if [ -n "${OUTPUT_OWNER:-}" ]; then
		chown -R "$OUTPUT_OWNER" release
		for img in "$@"; do chown "$OUTPUT_OWNER" "$img.bz2"; done
	fi
	echo "== Release files ready in /data/$out =="
}

case "${1:-}" in
commit)
	shift
	images_commit "$@"
	;;
prepare)
	shift
	prepare "$@"
	;;
*)
	echo "Usage: $0 commit <image>... | prepare <tag> <owner/repo> <commit> <image>..." >&2
	exit 1
	;;
esac
