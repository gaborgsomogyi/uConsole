# Publish the finished uConsole CM4 Kali images as a GitHub release, on
# Windows. release.cmd runs this script without changing the PowerShell
# execution policy. See README.md.
#
# Arguments are read from $args rather than a param() block, so options
# keep the same spelling as release.sh (--tag, --publish, ...).

$here = $PSScriptRoot
$scriptsDir = Split-Path -Parent $here
$imageTag = 'uconsole-kali-builder'
$workDir = Join-Path $scriptsDir 'kali-build-work'
$tag = ''
$title = ''
$notesFile = ''
$repo = ''
$publish = $false
$dryRun = $false

function Show-Usage {
	Write-Host @"
Usage: release.ps1 --tag TAG [--title TEXT] [--notes-file FILE] [--workdir DIR] [--repo OWNER/NAME] [--publish] [--dry-run]
   or: release.cmd (same options)

Uploads every finished kali-linux-*-uconsole-cm4-arm64*.img in the workdir
as a GitHub release: compressed (.img.bz2), split into parts when over
GitHub's 2 GiB file limit, with each image's .info file and SHA256SUMS. The
release tag points at the commit the images were built from.

  --tag TAG           Release tag to create, e.g. kali-2026.2-uconsole-1
  --title TEXT        Release title (default: "uConsole CM4 Kali Linux TAG")
  --notes-file FILE   Release notes (default: generated, with join, check
                      and flash instructions)
  --workdir, -w DIR   Build workdir holding the images,
                      default: $workDir
  --repo OWNER/NAME   GitHub repository (default: this checkout's origin)
  --publish           Publish right away. Without it the release is created
                      as a draft to review and publish on GitHub.
  --dry-run           Prepare the release files and show what would be
                      uploaded, without creating the release
  --help, -h          Show this help
"@
}

for ($i = 0; $i -lt $args.Count; $i++) {
	$arg = [string]$args[$i]
	if ($arg -cin @('--tag', '--title', '--notes-file', '--workdir', '-w', '--repo')) {
		if ($i + 1 -ge $args.Count) {
			Write-Error "$arg needs a value"
			exit 1
		}
		$i++
		$value = [string]$args[$i]
		switch -CaseSensitive ($arg) {
			'--tag' { $tag = $value }
			'--title' { $title = $value }
			'--notes-file' { $notesFile = $value }
			{ $_ -in '--workdir', '-w' } { $workDir = $value }
			'--repo' { $repo = $value }
		}
	}
	elseif ($arg -ceq '--publish') {
		$publish = $true
	}
	elseif ($arg -ceq '--dry-run') {
		$dryRun = $true
	}
	elseif ($arg -ceq '--help' -or $arg -ceq '-h') {
		Show-Usage
		exit 0
	}
	else {
		Write-Error "Unknown argument: $arg"
		Show-Usage
		exit 1
	}
}

if (-not $tag) {
	Show-Usage
	exit 1
}
foreach ($cmd in 'gh', 'docker') {
	if (-not (Get-Command $cmd -ErrorAction SilentlyContinue)) {
		Write-Error "$cmd not found."
		exit 1
	}
}
& gh auth status *> $null
if ($LASTEXITCODE -ne 0) {
	Write-Error "gh isn't logged in. Run: gh auth login"
	exit 1
}
& docker info *> $null
if ($LASTEXITCODE -ne 0) {
	Write-Error "Docker isn't running ('docker info' failed). Start Docker Desktop and try again."
	exit 1
}
if ($notesFile -and -not (Test-Path -LiteralPath $notesFile -PathType Leaf)) {
	Write-Error "Notes file not found: $notesFile"
	exit 1
}

if (-not $repo) {
	$origin = (& git -C $scriptsDir remote get-url origin 2>$null | Out-String).Trim()
	$repo = $origin -replace '^(git@github\.com:|https://github\.com/)', '' -replace '\.git$', ''
}
if ($repo -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') {
	Write-Error "Can't tell the GitHub repository (got: $repo). Pass --repo OWNER/NAME."
	exit 1
}

$workDir = (Resolve-Path -LiteralPath $workDir).Path
$images = @(Get-ChildItem -LiteralPath $workDir -File -Filter 'kali-linux-*-uconsole-cm4-arm64*.img' |
	Where-Object { $_.Name -like '*.img' } | ForEach-Object { $_.Name })
if ($images.Count -eq 0) {
	Write-Error "No kali-linux-*-uconsole-cm4-arm64*.img in $workDir. Build first."
	exit 1
}

& gh release view $tag --repo $repo *> $null
if ($LASTEXITCODE -eq 0) {
	Write-Error "$repo already has a release $tag. Pick another tag or delete that release first."
	exit 1
}

& docker build -q -t $imageTag $here | Out-Null
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
$prepareScript = Join-Path $here 'release-prepare.sh'
function Invoke-InContainer {
	& docker run --rm -v "${workDir}:/data" -v "${prepareScript}:/src/release-prepare.sh:ro" `
		--entrypoint bash $imageTag /src/release-prepare.sh @args
}

$commit = (Invoke-InContainer commit @images | Out-String).Trim()
if ($LASTEXITCODE -ne 0) { exit 1 }
$onGitHub = (& gh api "repos/$repo/commits/$commit" --jq .sha 2>$null | Out-String).Trim()
if ($onGitHub -ne $commit) {
	Write-Error "The images were built from commit $commit, which isn't on GitHub ($repo). Push it first."
	exit 1
}

Write-Host "== Release $tag of $repo, commit $commit, images: $($images -join ' ') =="
Invoke-InContainer prepare $tag $repo $commit @images
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

$out = Join-Path $workDir "release\$tag"
$assets = @(Get-Content -LiteralPath (Join-Path $out 'assets.txt') |
	Where-Object { $_ } | ForEach-Object { Join-Path $workDir ($_ -replace '/', '\') })
if (-not $notesFile) { $notesFile = Join-Path $out 'notes.md' }
if (-not $title) { $title = "uConsole CM4 Kali Linux $tag" }

$createArgs = @('release', 'create', $tag) + $assets + @(
	'--repo', $repo, '--target', $commit, '--title', $title, '--notes-file', $notesFile)
if (-not $publish) { $createArgs += '--draft' }

if ($dryRun) {
	Write-Host "== Dry run: would upload $($assets.Count) files =="
	$assets | ForEach-Object { Write-Host "  $_" }
	Write-Host "with: gh release create $tag <files> --repo $repo --target $commit --title `"$title`" --notes-file $notesFile$(if (-not $publish) { ' --draft' })"
	exit 0
}

Write-Host "== Uploading $($assets.Count) files =="
& gh @createArgs
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
if ($publish) {
	Write-Host 'Published.'
}
else {
	Write-Host 'Created as a draft: review it on GitHub, then publish it there.'
}
