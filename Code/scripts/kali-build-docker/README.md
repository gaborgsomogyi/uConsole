# Building the uConsole CM4 Kali image with Docker

[`../kali-build-cm4.sh`](../kali-build-cm4.sh) turns the official Kali Linux
Raspberry Pi arm64 image into a uConsole CM4 image. It installs the uConsole
kernel, adds the hardware overlays, sets the screen rotation and, with
`--with-4g`, adds support for the 4G extension. It needs a Linux host. The
wrappers in this folder run the same script inside a Docker container, so
the build works on Windows, macOS and Linux alike and needs nothing on the
host besides Docker.

## Quick start

| Host | Command (from the repo root) |
|---|---|
| Windows (Docker Desktop) | `Code\scripts\kali-build-docker\build.cmd build --with-4g` |
| macOS (Docker Desktop) | `Code/scripts/kali-build-docker/build.sh build --with-4g` |
| Linux (Docker Engine) | `Code/scripts/kali-build-docker/build.sh build --with-4g` |
| Linux, without Docker | `sudo Code/scripts/kali-build-cm4.sh build --with-4g` |

Leave out `--with-4g` for an image without 4G extension support. The result
is `kali-linux-<version>-uconsole-cm4-arm64[-4g].img` plus a bzip2-compressed
`.img.bz2` copy, ready to flash:

```
bzip2 -dk kali-linux-<version>-uconsole-cm4-arm64-4g.img.bz2
sudo dd if=kali-linux-<version>-uconsole-cm4-arm64-4g.img of=/dev/sdX bs=4M status=progress
```

On Windows, flash the `.img` with a tool such as Raspberry Pi Imager or
balenaEtcher instead of `dd`.

Run `build.cmd --help` or `build.sh --help` for every option. `build.cmd` is
a shortcut for `build.ps1` that works without changing the PowerShell
execution policy.

## Where the files go and how much disk it takes

Everything is stored in one **workdir** on your own disk, not inside
Docker. The default is `Code/scripts/kali-build-work` in this repo (ignored
by git). Pick another folder, for example on a bigger drive, with
`--workdir`:

```
build.cmd build --with-4g --workdir E:\kali-build
```

| File in the workdir | Size (measured with Kali 2026.2) | Lifetime |
|---|---|---|
| `kali-linux-<version>-raspberry-pi-arm64.img.xz` | 3.3 GB | Downloaded once, reused by later builds (delete it any time) |
| `kali-linux-<version>-uconsole-cm4-arm64[-4g].img` | 23.9 GB while building, 15.9 GB when done | Replaced by the next build of the same config |
| `kali-linux-<version>-uconsole-cm4-arm64[-4g].img.bz2` | 4.6 GB | Replaced by the next build of the same config |
| `mnt/` | empty | Mount point used during the build |

So a build needs about **28 GB free** at its peak, download included, and
leaves about 24 GB behind (download, `.img` and `.img.bz2`). Each extra
config (with and without `--with-4g`) adds another 20.5 GB of results. The
script checks for the space before it starts the heavy part and stops with
a message if there isn't enough.

The 23.9 GB working image is the 15.3 GB Kali image plus 8 GiB of build
headroom (`--extra-size`). On Windows it takes its full size on disk. On
Linux filesystems such as ext4 the empty space inside it isn't stored, so
the real peak there is lower.

Docker's own storage only holds the build container image
(`uconsole-kali-builder`, 207 MB). Remove it with
`docker image rm uconsole-kali-builder`.

## Publishing a release on GitHub

Once a build is done, `release.cmd` (Windows) or `release.sh` (Linux,
macOS) uploads every finished image in the workdir as a GitHub release:

```
release.cmd --tag kali-2026.3-uconsole-1 --dry-run   # prepare and show, upload nothing
release.cmd --tag kali-2026.3-uconsole-1             # create a draft release
```

- **Draft first.** Without `--publish` the release is a draft: check it on
  GitHub, then press publish there.
- **Tied to the sources.** Each build writes a `.info` file next to its
  image with the commit it came from, the base image and the installed
  packages. The release tag points at that commit. The script refuses
  images built with uncommitted changes, images from different commits, and
  a commit that isn't pushed to GitHub yet.
- **GitHub's 2 GiB file limit.** An `.img.bz2` over 2 GiB is uploaded in
  2000 MiB parts numbered `.001`, `.002`, ... On Windows, 7-Zip opens the
  `.001` file and extracts the `.img` from all parts in one go; on Linux
  `cat` joins them. `SHA256SUMS` holds the checksum of each `.img`. The
  generated release notes give the steps for Windows and for Linux, and the
  microSD card size the image needs.
- **Needs** the GitHub CLI (`gh`), logged in with `gh auth login`, and
  Docker for compressing and splitting. The parts and notes go to
  `release/<tag>/` in the workdir and can be deleted after uploading.

Run `release.cmd --help` or `release.sh --help` for every option.

## How it works

1. `build.*` builds the `uconsole-kali-builder` image from the
   [Dockerfile](Dockerfile): Debian with the disk and compression tools the
   script uses.
2. It runs that image as a **privileged** container. Privileged mode is
   required: the build attaches the Kali image as loop devices, mounts its
   partitions and chroots into them, and none of that is allowed in a normal
   container.
3. The workdir is mounted at `/work` in the container, and the repo's
   `kali-build-cm4.sh` at `/src`. Editing the script needs no image rebuild.
4. The chroot steps run arm64 programs from the Kali image. On an arm64
   host (Apple Silicon Mac, arm64 Linux) they run natively. On an x86 host
   they run under qemu emulation; a full build still takes about 8 minutes
   on an x86 Windows PC:
   - Docker Desktop (Windows, Intel Mac) has the emulation set up already.
   - Docker Engine on x86 Linux needs it registered once per boot:
     `docker run --privileged --rm tonistiigi/binfmt --install arm64`.
     The build checks for it and prints this command if it's missing.

## Troubleshooting

- **"Not enough free space"**: point `--workdir` at a drive with more room.
- **"No arm64 (aarch64) binfmt handler"**: run the `tonistiigi/binfmt`
  command above, then the build again.
- **Run from Git Bash on Windows**: use `build.cmd` or `build.ps1`. Git
  Bash rewrites the Docker volume paths that `build.sh` passes.
- **Interrupted build**: just run it again. The download is saved under a
  `.part` name until it's complete, so a partial one is never used, and
  the working image always starts fresh from the download.
