#!/bin/bash
#
# Publish the finished uConsole CM4 Kali images as a GitHub release, on
# Linux or macOS. On Windows use release.ps1 or release.cmd instead. See
# README.md.
#
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(dirname "$HERE")"
IMAGE_TAG="uconsole-kali-builder"
WORKDIR="$SCRIPTS_DIR/kali-build-work"
TAG=""
TITLE=""
NOTES_FILE=""
REPO=""
PUBLISH=0
DRY_RUN=0

usage() {
	cat <<EOF
Usage: $0 --tag TAG [--title TEXT] [--notes-file FILE] [--workdir DIR] [--repo OWNER/NAME] [--publish] [--dry-run]

Uploads every finished kali-linux-*-uconsole-cm4-arm64*.img in the workdir
as a GitHub release: compressed (.img.bz2), split into parts when over
GitHub's 2 GiB file limit, with each image's .info file and SHA256SUMS. The
release tag points at the commit the images were built from.

  --tag TAG           Release tag to create, e.g. kali-2026.3-uconsole-1
  --title TEXT        Release title (default: "uConsole CM4 Kali Linux TAG")
  --notes-file FILE   Release notes (default: generated, with join, check
                      and flash instructions)
  --workdir, -w DIR   Build workdir holding the images,
                      default: $WORKDIR
  --repo OWNER/NAME   GitHub repository (default: this checkout's origin)
  --publish           Publish right away. Without it the release is created
                      as a draft to review and publish on GitHub.
  --dry-run           Prepare the release files and show what would be
                      uploaded, without creating the release
  --help, -h          Show this help
EOF
}

while [ $# -gt 0 ]; do
	case "$1" in
	--tag | --title | --notes-file | --workdir | -w | --repo)
		if [ $# -lt 2 ]; then
			echo "$1 needs a value" >&2
			exit 1
		fi
		case "$1" in
		--tag) TAG="$2" ;;
		--title) TITLE="$2" ;;
		--notes-file) NOTES_FILE="$2" ;;
		--workdir | -w) WORKDIR="$2" ;;
		--repo) REPO="$2" ;;
		esac
		shift
		;;
	--publish) PUBLISH=1 ;;
	--dry-run) DRY_RUN=1 ;;
	--help | -h)
		usage
		exit 0
		;;
	*)
		echo "Unknown argument: $1" >&2
		usage
		exit 1
		;;
	esac
	shift
done

if [ -z "$TAG" ]; then
	usage
	exit 1
fi
for cmd in gh docker; do
	if ! command -v "$cmd" >/dev/null 2>&1; then
		echo "$cmd not found." >&2
		exit 1
	fi
done
if ! gh auth status >/dev/null 2>&1; then
	echo "gh isn't logged in. Run: gh auth login" >&2
	exit 1
fi
if ! docker info >/dev/null 2>&1; then
	echo "Docker isn't running, or this user can't reach it ('docker info' failed)." >&2
	exit 1
fi
if [ -n "$NOTES_FILE" ] && [ ! -f "$NOTES_FILE" ]; then
	echo "Notes file not found: $NOTES_FILE" >&2
	exit 1
fi

if [ -z "$REPO" ]; then
	ORIGIN="$(git -C "$SCRIPTS_DIR" remote get-url origin)"
	REPO="$(echo "$ORIGIN" | sed -E 's#^(git@github\.com:|https://github\.com/)##; s#\.git$##')"
fi
if ! [[ "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
	echo "Can't tell the GitHub repository (got: $REPO). Pass --repo OWNER/NAME." >&2
	exit 1
fi

WORKDIR="$(cd "$WORKDIR" && pwd)"
IMAGES=()
for f in "$WORKDIR"/kali-linux-*-uconsole-cm4-arm64*.img; do
	[ -f "$f" ] && IMAGES+=("$(basename "$f")")
done
if [ ${#IMAGES[@]} -eq 0 ]; then
	echo "No kali-linux-*-uconsole-cm4-arm64*.img in $WORKDIR. Build first." >&2
	exit 1
fi

if gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
	echo "$REPO already has a release $TAG. Pick another tag or delete that release first." >&2
	exit 1
fi

docker build -q -t "$IMAGE_TAG" "$HERE" >/dev/null
OWNER_ARGS=()
if [ "$(uname -s)" = Linux ]; then
	OWNER_ARGS=(-e "OUTPUT_OWNER=$(id -u):$(id -g)")
fi
in_container() {
	docker run --rm \
		${OWNER_ARGS[@]+"${OWNER_ARGS[@]}"} \
		-v "$WORKDIR:/data" \
		-v "$HERE/release-prepare.sh:/src/release-prepare.sh:ro" \
		--entrypoint bash "$IMAGE_TAG" /src/release-prepare.sh "$@"
}

COMMIT="$(in_container commit "${IMAGES[@]}")"
if [ "$(gh api "repos/$REPO/commits/$COMMIT" --jq .sha 2>/dev/null)" != "$COMMIT" ]; then
	echo "The images were built from commit $COMMIT, which isn't on GitHub ($REPO). Push it first." >&2
	exit 1
fi

echo "== Release $TAG of $REPO, commit $COMMIT, images: ${IMAGES[*]} =="
in_container prepare "$TAG" "$REPO" "$COMMIT" "${IMAGES[@]}"

OUT="$WORKDIR/release/$TAG"
ASSETS=()
while IFS= read -r line; do
	[ -n "$line" ] && ASSETS+=("$WORKDIR/$line")
done <"$OUT/assets.txt"
[ -n "$NOTES_FILE" ] || NOTES_FILE="$OUT/notes.md"
[ -n "$TITLE" ] || TITLE="uConsole CM4 Kali Linux $TAG"
DRAFT_ARGS=(--draft)
[ "$PUBLISH" = 1 ] && DRAFT_ARGS=()

if [ "$DRY_RUN" = 1 ]; then
	echo "== Dry run: would upload ${#ASSETS[@]} files =="
	printf '  %s
' "${ASSETS[@]}"
	echo "with: gh release create $TAG <files> --repo $REPO --target $COMMIT --title \"$TITLE\" --notes-file $NOTES_FILE ${DRAFT_ARGS[*]-}"
	exit 0
fi

echo "== Uploading ${#ASSETS[@]} files =="
gh release create "$TAG" "${ASSETS[@]}" \
	--repo "$REPO" \
	--target "$COMMIT" \
	--title "$TITLE" \
	--notes-file "$NOTES_FILE" \
	${DRAFT_ARGS[@]+"${DRAFT_ARGS[@]}"}

if [ "$PUBLISH" = 1 ]; then
	echo "Published."
else
	echo "Created as a draft: review it on GitHub, then publish it there."
fi
