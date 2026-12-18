#requires -Version 7
<#
.SYNOPSIS
  Tests the nFPM nested install_dir change (goreleaser/nfpm#1242) on real Windows.

.DESCRIPTION
  Clones (or updates) the PR branch from majorsilence/nfpm, runs the msi unit tests,
  builds nfpm.exe and a test app, then builds per-machine and per-user MSIs with
  install_dir "TownSuite\NfpmNested" and checks install, upgrade, INSTALLFOLDER
  redirection and uninstall with msiexec. Everything it installs is uninstalled again.

  Run per-machine checks from an elevated pwsh. Per-user checks run in any session;
  they are most realistic from a non-elevated one (use -SkipPerMachine there).

.EXAMPLE
  # elevated pwsh: everything
  .\Test-NfpmNestedInstallDir.ps1
.EXAMPLE
  # normal (non-elevated) pwsh: per-user only
  .\Test-NfpmNestedInstallDir.ps1 -SkipPerMachine
#>
param(
    [string]$WorkDir = (Join-Path $env:USERPROFILE 'src\nfpm-nested-test'),
    [string]$Branch = 'feat/msi-nested-install-dir',
    [switch]$SkipPerMachine,
    [switch]$SkipPerUser,
    [switch]$SkipUnitTests,
    # Use WorkDir as it is (for CI, where the branch is already checked out).
    [switch]$SkipGit
)
$ErrorActionPreference = 'Stop'
$script:failures = 0

function Assert-That([bool]$Condition, [string]$Message) {
    if ($Condition) { Write-Host "PASS  $Message" -ForegroundColor Green }
    else { Write-Host "FAIL  $Message" -ForegroundColor Red; $script:failures++ }
}
function Write-Info([string]$Message) { Write-Host "INFO  $Message" -ForegroundColor Cyan }

function Invoke-Msi([string[]]$MsiArgs, [string]$Log) {
    $p = Start-Process msiexec.exe -ArgumentList ($MsiArgs + @('/qn', '/l*v', "`"$Log`"")) -Wait -PassThru
    if ($p.ExitCode -notin 0, 3010) { throw "msiexec $($MsiArgs -join ' ') exited $($p.ExitCode); see $Log" }
}

# Products Windows Installer knows about, in every context, by ProductName.
function Get-InstalledProduct([string]$Name) {
    $installer = New-Object -ComObject WindowsInstaller.Installer
    foreach ($p in $installer.ProductsEx('', '', 7)) {
        try {
            if ($p.InstallProperty('ProductName') -eq $Name) {
                [pscustomobject]@{ Code = $p.ProductCode; Version = $p.InstallProperty('VersionString'); Context = $p.Context }
            }
        } catch { }
    }
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $SkipPerMachine -and -not $isAdmin) {
    throw 'Per-machine checks need an elevated pwsh. Re-run elevated, or pass -SkipPerMachine.'
}
foreach ($tool in @('go') + @(if (-not $SkipGit) { 'git' })) {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
        throw "$tool not found. Install with: winget install --id Git.Git -e; winget install --id GoLang.Go -e (then open a new terminal)"
    }
}

# --- source --------------------------------------------------------------------------
if ($SkipGit) {
    Write-Info "using the existing checkout in $WorkDir"
} elseif (Test-Path (Join-Path $WorkDir '.git')) {
    git -C $WorkDir fetch origin
    git -C $WorkDir checkout $Branch
    git -C $WorkDir pull --ff-only
} else {
    git clone --branch $Branch https://github.com/majorsilence/nfpm.git $WorkDir
}
if ($LASTEXITCODE) { throw 'git failed' }
Set-Location $WorkDir
Write-Info "testing $(git log -1 --oneline)"
Write-Info "go: $(go version)"

if (-not $SkipUnitTests) {
    Write-Info 'go test ./msi/ (includes the *_windows_test.go files)'
    go test ./msi/ -count=1
    Assert-That ($LASTEXITCODE -eq 0) 'msi unit tests pass on Windows'
}

# --- build -----------------------------------------------------------------------------
$dist = Join-Path $WorkDir 'dist-nested'
New-Item -ItemType Directory -Force $dist | Out-Null
go build -o "$dist\nfpm.exe" ./cmd/nfpm
if ($LASTEXITCODE) { throw 'building nfpm failed' }
go build -o "$dist\testapp.exe" ./testdata/acceptance/testapp
if ($LASTEXITCODE) { throw 'building the test app failed' }

function New-NestedConfig([string]$Name, [string]$Version, [bool]$PerUser, [string]$UpgradeCode, [string]$Product) {
    @"
name: NfpmNested
arch: amd64
version: $Version
maintainer: Test Company
description: nested install_dir test
contents:
  - src: ./dist-nested/testapp.exe
    dst: /testapp.exe
  - src: ./testdata/whatever.conf
    dst: /conf/sub/testapp.conf
msi:
  product_name: $Product
  manufacturer: Test Company
  install_dir: TownSuite\NfpmNested
  per_user: $($PerUser.ToString().ToLower())
  upgrade_code: "$UpgradeCode"
  file_versions:
    "/testapp.exe": ""
  shortcuts:
    - name: Nfpm Nested Test
      target: /testapp.exe
"@ | Set-Content -Encoding utf8NoBOM (Join-Path $dist "$Name.yaml")
}
$machineCode = '{5B8C2D1E-7A43-4F0B-9E6D-1C2A3B4D5E6F}'
$userCode = '{6C9D3E2F-8B54-4A1C-8F7E-2D3B4C5E6F70}'
New-NestedConfig 'machine-1' '1.0.0' $false $machineCode 'NfpmNestedMachine'
New-NestedConfig 'machine-2' '1.0.1' $false $machineCode 'NfpmNestedMachine'
New-NestedConfig 'user-1' '1.0.0' $true $userCode 'NfpmNestedUser'
New-NestedConfig 'user-2' '1.0.1' $true $userCode 'NfpmNestedUser'
foreach ($c in 'machine-1', 'machine-2', 'user-1', 'user-2') {
    & "$dist\nfpm.exe" pkg -p msi -f "$dist\$c.yaml" -t "$dist\$c.msi"
    if ($LASTEXITCODE) { throw "nfpm failed for $c" }
}

# --- per-machine ---------------------------------------------------------------------
if (-not $SkipPerMachine) {
    Write-Host "`n== per-machine" -ForegroundColor Yellow
    $root = Join-Path $env:ProgramFiles 'TownSuite'
    $dir = Join-Path $root 'NfpmNested'
    $rootExisted = Test-Path $root
    if ($rootExisted) { Write-Info "$root already exists, so the parent-removal check is skipped" }

    Invoke-Msi @('/i', "`"$dist\machine-1.msi`"") "$dist\machine-1-install.log"
    Assert-That (Test-Path "$dir\testapp.exe") "files land in $dir"
    Assert-That (Test-Path "$dir\conf\sub\testapp.conf") 'nested contents stay under the install folder'
    Assert-That (Test-Path "$env:ProgramData\Microsoft\Windows\Start Menu\Programs\Nfpm Nested Test.lnk") 'all-users Start Menu shortcut'
    $saved = Get-ItemProperty "HKLM:\SOFTWARE\WOW6432Node\nFPM\MSI\$machineCode\x64" -ErrorAction SilentlyContinue
    Assert-That ($saved.InstallFolder -like "*\TownSuite\NfpmNested\") "saved InstallFolder is the nested path ($($saved.InstallFolder))"

    Invoke-Msi @('/i', "`"$dist\machine-2.msi`"") "$dist\machine-2-upgrade.log"
    $products = @(Get-InstalledProduct 'NfpmNestedMachine')
    Assert-That ($products.Count -eq 1 -and $products[0].Version -eq '1.0.1') "upgrade leaves one product at 1.0.1 (found $($products.Count): $($products.Version -join ','))"
    Assert-That (Test-Path "$dir\testapp.exe") 'files still present after upgrade'

    Invoke-Msi @('/x', "`"$dist\machine-2.msi`"") "$dist\machine-2-uninstall.log"
    Assert-That (-not (Test-Path $dir)) 'uninstall removes the install folder'
    if (-not $rootExisted) { Assert-That (-not (Test-Path $root)) 'uninstall removes the TownSuite parent folder' }
    Assert-That (@(Get-InstalledProduct 'NfpmNestedMachine').Count -eq 0) 'product no longer registered'

    # INSTALLFOLDER redirection, and the upgrade keeping it
    $redirect = 'C:\NfpmNestedRedirect\'
    Invoke-Msi @('/i', "`"$dist\machine-1.msi`"", "INSTALLFOLDER=`"$redirect`"") "$dist\machine-redirect-install.log"
    Assert-That (Test-Path "$redirect\testapp.exe") "INSTALLFOLDER=$redirect is honoured"
    Assert-That (-not (Test-Path $dir)) 'nothing installed in the default folder when redirected'
    Invoke-Msi @('/i', "`"$dist\machine-2.msi`"") "$dist\machine-redirect-upgrade.log"
    Assert-That (Test-Path "$redirect\testapp.exe") 'upgrade keeps the redirected folder'
    Assert-That (-not (Test-Path $dir)) 'upgrade does not move back to the default folder'
    Invoke-Msi @('/x', "`"$dist\machine-2.msi`"") "$dist\machine-redirect-uninstall.log"
    Assert-That (-not (Test-Path "$redirect\testapp.exe")) 'redirected install removed'
}

# --- per-user ------------------------------------------------------------------------
if (-not $SkipPerUser) {
    Write-Host "`n== per-user$(if ($isAdmin) { ' (elevated session: still a per-user install, but run once non-elevated too)' })" -ForegroundColor Yellow
    $uroot = Join-Path $env:LOCALAPPDATA 'Programs\TownSuite'
    $udir = Join-Path $uroot 'NfpmNested'
    $urootExisted = Test-Path $uroot

    Invoke-Msi @('/i', "`"$dist\user-1.msi`"") "$dist\user-1-install.log"
    Assert-That (Test-Path "$udir\testapp.exe") "files land in $udir"
    Assert-That (Test-Path "$udir\conf\sub\testapp.conf") 'nested contents stay under the install folder'
    Assert-That (Test-Path "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\Nfpm Nested Test.lnk") 'per-user Start Menu shortcut'

    Invoke-Msi @('/i', "`"$dist\user-2.msi`"") "$dist\user-2-upgrade.log"
    $products = @(Get-InstalledProduct 'NfpmNestedUser')
    Assert-That ($products.Count -eq 1 -and $products[0].Version -eq '1.0.1') "upgrade leaves one product at 1.0.1 (found $($products.Count): $($products.Version -join ','))"

    Invoke-Msi @('/x', "`"$dist\user-2.msi`"") "$dist\user-2-uninstall.log"
    Assert-That (-not (Test-Path $udir)) 'uninstall removes the install folder'
    Assert-That (@(Get-InstalledProduct 'NfpmNestedUser').Count -eq 0) 'product no longer registered'
    if (-not $urootExisted) {
        if (Test-Path $uroot) {
            Write-Info "KNOWN: $uroot was left behind (needs RemoveFolder rows, see nfpm #1206/#1207). Removing it."
            Remove-Item $uroot -Recurse -Force
        } else {
            Write-Info "$uroot was removed too"
        }
    }
}

# --- optional ICE validation -----------------------------------------------------------
$msival = Join-Path ${env:ProgramFiles(x86)} 'MsiVal2\msival2.exe'
$cub = Join-Path ${env:ProgramFiles(x86)} 'MsiVal2\darice.cub'
if ((Test-Path $msival) -and (Test-Path $cub)) {
    Write-Host "`n== ICE validation (MsiVal2)" -ForegroundColor Yellow
    foreach ($m in 'machine-1', 'user-1') {
        $report = "$dist\$m-ice.txt"
        & $msival "$dist\$m.msi" $cub -f -l $report | Out-Null
        $errors = @(Select-String -Path $report -Pattern '^ICE\d+\s+ERROR' -ErrorAction SilentlyContinue)
        Write-Info "$m.msi: $($errors.Count) ICE error(s), report $report"
        $errors | ForEach-Object { Write-Host "      $($_.Line)" }
    }
    Write-Info 'Per-user ICE38/ICE64 errors are expected until nfpm #1207 lands; anything else is worth reporting.'
} else {
    Write-Info 'MsiVal2 not installed, ICE validation skipped (optional: install MsiVal2.msi from the Windows SDK bin\<version>\x86 folder).'
}

Write-Host ''
if ($script:failures) { Write-Host "$($script:failures) check(s) FAILED. Logs: $dist" -ForegroundColor Red; exit 1 }
Write-Host "All checks passed. Logs: $dist" -ForegroundColor Green
