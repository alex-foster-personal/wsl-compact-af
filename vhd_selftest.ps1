# vhd_selftest.ps1: does a compaction that is stopped early keep every byte? Uses a scratch VHDX only.
# Needs an elevated PowerShell. It attaches the scratch disk (no drive letter), writes to it and deletes it.
#   powershell -NoProfile -ExecutionPolicy Bypass -File vhd_selftest.ps1 -Mib 512 -StopAfterS "0,1"
[CmdletBinding()]
param(
    [string]$Dir = $env:TEMP,
    [ValidateRange(64, 65536)][int]$Mib = 512,
    [string]$StopAfterS = '0,1'  # deadlines in seconds, separated by commas
)
$ErrorActionPreference = 'Stop'
$me = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'The selftest needs an elevated PowerShell ("Run as administrator").' }
Add-Type -LiteralPath (Join-Path $PSScriptRoot 'vhd_compact.cs')
New-Item -ItemType Directory -Force -Path $Dir | Out-Null
$work = Join-Path (Resolve-Path -LiteralPath $Dir).ProviderPath "wsl-compact-af-selftest-$PID"
New-Item -ItemType Directory -Path $work | Out-Null
$v = Join-Path $work 'scratch.vhdx'
$stopFile = Join-Path $work 'stop'

function Get-Mib { [math]::Round((Get-Item -LiteralPath $v).Length / 1MB) }
function Assert-Intact([string]$After) {
    $bad = [WslVhd]::Verify($v, $Mib)
    Write-Host "  verify after ${After}: $bad MiB changed, file is $(Get-Mib) MiB"
    if ($bad -ne 0) { throw "$After changed $bad MiB of data" }
}
function New-FilledDisk {
    if (Test-Path -LiteralPath $v) { Remove-Item -LiteralPath $v }
    [WslVhd]::Create($v, $Mib + 512)
    [WslVhd]::Fill($v, $Mib)
    Assert-Intact 'filling'
}

try {
    # A verifier that always says 0 would prove nothing: an empty disk must fail it.
    [WslVhd]::Create($v, $Mib + 512)
    $bad = [WslVhd]::Verify($v, $Mib)
    if ($bad -eq 0) { throw 'the verifier did not notice an empty disk' }
    Write-Host "control: the verifier reports $bad differing MiB on an empty disk"

    $attempts = @('stop file') + @($StopAfterS -split '[,; ]+' | Where-Object { $_ } | ForEach-Object { [int]$_ })
    $early = 0
    foreach ($a in $attempts) {
        New-FilledDisk  # fresh each time, so every attempt has the same work to do
        if ($a -is [string]) {
            Set-Content -LiteralPath $stopFile -Value 'stop'
            $label = 'stop file present from the start'
            $s = [WslVhd]::Compact($v, 0, $stopFile, 3600) | ConvertFrom-Json
            Remove-Item -LiteralPath $stopFile
        }
        else {
            $label = "stop after $a s"
            $s = [WslVhd]::Compact($v, 0, $null, $a) | ConvertFrom-Json
        }
        if ($s.outcome -ne 'done') { $early++; Write-Host "${label}: the stop landed before the end (outcome $($s.outcome))" }
        else { Write-Host "${label}: the stop did NOT land, the compaction finished first" }
        Assert-Intact $label
    }

    $s = [WslVhd]::Compact($v, 1, $null, 3600) | ConvertFrom-Json
    Write-Host "quick stage: $($s.outcome)"
    Assert-Intact 'the quick stage'
    $s = [WslVhd]::Compact($v, 0, $null, 3600) | ConvertFrom-Json
    Write-Host "full stage: $($s.outcome)"
    Assert-Intact 'the full stage'

    New-FilledDisk
    $filled = Get-Mib
    $s = [WslVhd]::Compact($v, 0, $null, 3600) | ConvertFrom-Json
    Assert-Intact 'an uninterrupted full compaction'
    if ((Get-Mib) -ge $filled) { throw "a full compaction did not shrink the file ($filled MiB before, $(Get-Mib) MiB after)" }

    if ($early -eq 0) { throw "no stop landed before the end, so an early stop is not proven. Use a larger -Mib than $Mib." }
    Write-Host "[OK] selftest: $early of $($attempts.Count) stops landed early, no data changed"
}
finally { Remove-Item -Recurse -Force -LiteralPath $work -ErrorAction SilentlyContinue }
