#!/bin/bash
#
# Build the uConsole CM4 Kali image inside Docker, on Linux or macOS.
# On Windows use build.ps1 or build.cmd instead. See README.md.
#
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(dirname "$HERE")"
IMAGE_TAG="uconsole-kali-builder"
WORKDIR="$SCRIPTS_DIR/kali-build-work"
ARGS=()

usage() {
	cat <<EOF
Usage: $0 build [--with-4g] [--workdir DIR] [other options]

Runs kali-build-cm4.sh in a privileged Docker container. All files (the
downloaded Kali image, the working image and the finished image) go to the
workdir on this machine, default: $WORKDIR

Options of kali-build-cm4.sh, all passed through:

EOF
	bash "$SCRIPTS_DIR/kali-build-cm4.sh" --help | sed -n '/^  build/,$p'
}

while [ $# -gt 0 ]; do
	case "$1" in
	--workdir | -w)
		if [ $# -lt 2 ]; then
			echo "$1 needs a directory" >&2
			exit 1
		fi
		WORKDIR="$2"
		shift
		;;
	--help | -h)
		usage
		exit 0
		;;
	*) ARGS+=("$1") ;;
	esac
	shift
done

if [ ${#ARGS[@]} -eq 0 ]; then
	usage
	exit 1
fi

if ! command -v docker >/dev/null 2>&1; then
	echo "docker not found. Install Docker Desktop (macOS) or Docker Engine (Linux)." >&2
	exit 1
fi
if ! docker info >/dev/null 2>&1; then
	echo "Docker isn't running, or this user can't reach it ('docker info' failed)." >&2
	exit 1
fi

mkdir -p "$WORKDIR"
WORKDIR="$(cd "$WORKDIR" && pwd)"

echo "== Building the $IMAGE_TAG container image =="
docker build -t "$IMAGE_TAG" "$HERE"

# The container has no git checkout, so the commit for the image's .info
# file is read here. "-dirty" marks uncommitted changes to tracked files.
BUILD_COMMIT=""
if command -v git >/dev/null 2>&1 && git -C "$SCRIPTS_DIR" rev-parse HEAD >/dev/null 2>&1; then
	BUILD_COMMIT="$(git -C "$SCRIPTS_DIR" rev-parse HEAD)"
	if [ -n "$(git -C "$SCRIPTS_DIR" status --porcelain --untracked-files=no)" ]; then
		BUILD_COMMIT="$BUILD_COMMIT-dirty"
	fi
fi

TTY_ARGS=()
if [ -t 0 ] && [ -t 1 ]; then
	TTY_ARGS=(-it)
fi
# On Linux the container's root-owned output would land in the user's
# tree as root-owned files; hand them back to the caller instead.
OWNER_ARGS=()
if [ "$(uname -s)" = Linux ]; then
	OWNER_ARGS=(-e "OUTPUT_OWNER=$(id -u):$(id -g)")
fi

echo "== Running the build (workdir $WORKDIR is /work in the container) =="
docker run --rm --init --privileged \
	${TTY_ARGS[@]+"${TTY_ARGS[@]}"} \
	${OWNER_ARGS[@]+"${OWNER_ARGS[@]}"} \
	-e "BUILD_COMMIT=$BUILD_COMMIT" \
	-v "$WORKDIR:/work" \
	-v "$SCRIPTS_DIR/kali-build-cm4.sh:/src/kali-build-cm4.sh:ro" \
	"$IMAGE_TAG" --workdir /work "${ARGS[@]}"

echo "Output files are in $WORKDIR"
