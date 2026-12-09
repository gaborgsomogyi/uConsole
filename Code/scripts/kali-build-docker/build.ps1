# Build the uConsole CM4 Kali image inside Docker Desktop on Windows.
# build.cmd runs this script without changing the PowerShell execution
# policy. See README.md.
#
# Arguments are read from $args rather than a param() block, so options
# such as --with-4g reach kali-build-cm4.sh exactly as typed.

$here = $PSScriptRoot
$scriptsDir = Split-Path -Parent $here
$imageTag = 'uconsole-kali-builder'
$workDir = Join-Path $scriptsDir 'kali-build-work'
$buildArgs = @()

function Show-Usage {
	Write-Host @"
Usage: build.ps1 build [--with-4g] [--workdir DIR] [other options]
   or: build.cmd build [--with-4g] [--workdir DIR] [other options]

Runs kali-build-cm4.sh in a privileged Docker container. All files (the
downloaded Kali image, the working image and the finished image) go to the
workdir on this machine, default: $workDir

Options of kali-build-cm4.sh, all passed through:
  build               Required command.
  --with-4g, -4       Add support for the uConsole 4G extension.
  --force, -f         Re-download the Kali image.
  --workdir, -w DIR   Where all files go (a folder on this machine).
  --image-url, -u URL Kali RPi arm64 image URL (skips the checksum check).
  --extra-size, -s GB Build headroom added to the image (default 8).
"@
}

for ($i = 0; $i -lt $args.Count; $i++) {
	$arg = [string]$args[$i]
	if ($arg -ceq '--workdir' -or $arg -ceq '-w') {
		if ($i + 1 -ge $args.Count) {
			Write-Error "$arg needs a directory"
			exit 1
		}
		$i++
		$workDir = [string]$args[$i]
	}
	elseif ($arg -ceq '--help' -or $arg -ceq '-h') {
		Show-Usage
		exit 0
	}
	else {
		$buildArgs += $arg
	}
}

if ($buildArgs.Count -eq 0) {
	Show-Usage
	exit 1
}

if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
	Write-Error 'docker not found. Install Docker Desktop.'
	exit 1
}
& docker info *> $null
if ($LASTEXITCODE -ne 0) {
	Write-Error "Docker isn't running ('docker info' failed). Start Docker Desktop and try again."
	exit 1
}

New-Item -ItemType Directory -Force -Path $workDir | Out-Null
$workDir = (Resolve-Path -LiteralPath $workDir).Path

Write-Host "== Building the $imageTag container image =="
& docker build -t $imageTag $here
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

# The container has no git checkout, so the commit for the image's .info
# file is read here. "-dirty" marks uncommitted changes to tracked files.
$buildCommit = ''
if (Get-Command git -ErrorAction SilentlyContinue) {
	$buildCommit = (& git -C $scriptsDir rev-parse HEAD 2>$null | Out-String).Trim()
	if ($buildCommit -and (& git -C $scriptsDir status --porcelain --untracked-files=no | Out-String).Trim()) {
		$buildCommit = "$buildCommit-dirty"
	}
}

$runArgs = @('run', '--rm', '--init', '--privileged')
if (-not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected) {
	$runArgs += '-it'
}
$runArgs += @(
	'-e', "BUILD_COMMIT=$buildCommit",
	'-v', "${workDir}:/work",
	'-v', "$(Join-Path $scriptsDir 'kali-build-cm4.sh'):/src/kali-build-cm4.sh:ro",
	$imageTag, '--workdir', '/work'
)
$runArgs += $buildArgs

Write-Host "== Running the build (workdir $workDir is /work in the container) =="
& docker @runArgs
$rc = $LASTEXITCODE
Write-Host "Output files are in $workDir"
exit $rc
