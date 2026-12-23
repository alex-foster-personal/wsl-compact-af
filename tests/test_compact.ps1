# Parses every .ps1, then tests the disk lookup and the argument handling of compact_vhdx.ps1 with fakes.
# Stops no distro and needs no elevation or WSL.
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\test_compact.ps1
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot
$script:failures = 0

function Check([string]$Name, [bool]$Ok) {
    if ($Ok) { Write-Host "ok   $Name" } else { Write-Host "FAIL $Name"; $script:failures++ }
}
function Get-Failure([scriptblock]$Block) {
    try { & $Block 6>$null | Out-Null; '' } catch { $_.Exception.Message }
}

foreach ($f in Get-ChildItem -LiteralPath $repo -Recurse -Filter *.ps1) {
    $tokens = $null; $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$errors) | Out-Null
    foreach ($e in $errors) { Write-Host "     line $($e.Extent.StartLineNumber): $($e.Message)" }
    Check "parses: $($f.Name)" ($errors.Count -eq 0)
}

# Define the script's functions here without running its last lines.
$script = Join-Path $repo 'compact_vhdx.ps1'
$ast = [System.Management.Automation.Language.Parser]::ParseFile($script, [ref]$null, [ref]$null)
foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
    . ([scriptblock]::Create($fn.Extent.Text))
}
$outer = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath }) | Sort-Object
$common = [System.Management.Automation.PSCmdlet]::CommonParameters
$inner = @((Get-Command Invoke-WslCompact).Parameters.Keys | Where-Object { $common -notcontains $_ }) | Sort-Object
Check 'the script and its main function take the same parameters' (($outer -join ',') -eq ($inner -join ','))

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) "wsl-compact-af-test-$([guid]::NewGuid())"
New-Item -ItemType Directory -Path $tmp | Out-Null
$disk = Join-Path $tmp 'ext4.vhdx'
Set-Content -LiteralPath $disk -Value 'not a real disk'
$out = Join-Path $tmp 'result.json'
$regRoot = "HKCU:\Software\wsl-compact-af-test-$([guid]::NewGuid())"

try {
    # ----- registry reading, against a made-up key of our own
    New-Item -Path "$regRoot\{11111111-1111-1111-1111-111111111111}" -Force | Out-Null
    New-ItemProperty -Path "$regRoot\{11111111-1111-1111-1111-111111111111}" -Name DistributionName -Value 'Example-Linux' | Out-Null
    New-ItemProperty -Path "$regRoot\{11111111-1111-1111-1111-111111111111}" -Name BasePath -Value "\\?\$tmp" | Out-Null
    New-Item -Path "$regRoot\{22222222-2222-2222-2222-222222222222}" -Force | Out-Null
    $read = @(Get-LxssEntries $regRoot)
    Check 'registry: only keys with a DistributionName are distros' ($read.Count -eq 1)
    Check 'registry: \\?\ is stripped and ext4.vhdx assumed' ((Resolve-Distro 'Example-Linux' $read).Vhdx -eq $disk)
    Check 'registry: a missing key means no distros' (@(Get-LxssEntries "$regRoot\absent").Count -eq 0)

    # ----- lookup
    $fake = @(
        (New-Object psobject -Property @{ DistributionName = 'Ubuntu'; BasePath = "\\?\$tmp"; VhdFileName = 'ext4.vhdx'; Version = 2 }),
        (New-Object psobject -Property @{ DistributionName = 'Other'; BasePath = 'C:\Example\Other'; VhdFileName = 'other.vhdx'; Version = 2 }),
        (New-Object psobject -Property @{ DistributionName = 'Old'; BasePath = 'C:\Example\Old'; Version = 1 })
    )
    Check 'lookup: name is case-insensitive and returned as registered' ((Resolve-Distro 'ubuntu' $fake).Name -ceq 'Ubuntu')
    Check 'lookup: VhdFileName is used' ((Resolve-Distro 'Other' $fake).Vhdx -eq 'C:\Example\Other\other.vhdx')
    Check 'lookup: unknown name lists the known ones' ((Get-Failure { Resolve-Distro 'Nope' $fake }) -like '*Ubuntu, Other, Old*')
    Check 'lookup: WSL 1 is refused' ((Get-Failure { Resolve-Distro 'Old' $fake }) -like '*WSL 1*')
    Check 'lookup: no distros at all' ((Get-Failure { Resolve-Distro 'Ubuntu' @() }) -like '*Registered: none*')

    # ----- fakes for everything that would touch the machine
    function Get-LxssEntries { $fake }
    function Test-Elevated { $script:elevated }
    function Read-Answer { $script:asked++; $script:answer }
    function Import-Helper { }
    function Get-ErrorText { 'fake error text' }
    function Get-ProbeCode { if ($script:stopDuringWait) { Set-Content -LiteralPath "$out.stop" -Value 'stop' }; $script:probe }
    function Invoke-Compaction($Path, $Flags, $StopFile, $Seconds) {
        $script:calls += "compact $Flags"
        if ($script:compactError) { throw 'fake compaction error' }
        New-Object psobject -Property @{ outcome = $script:stageOutcome; seconds = 1; before_bytes = 2GB; after_bytes = 1GB }
    }
    function Invoke-Wsl($Arguments) {
        $script:calls += "wsl $($Arguments -join ' ')"
        New-Object psobject -Property @{ Code = 0; Text = 'Other' }
    }
    function Get-ScheduledTask($TaskName, $TaskPath) { New-Object psobject -Property @{ TaskName = $TaskName; TaskPath = '\'; State = 'Running' } }
    function Stop-ScheduledTask($TaskName, $TaskPath) { $script:calls += "task stop $TaskName" }
    function Disable-ScheduledTask($TaskName, $TaskPath) { $script:calls += "task disable $TaskName" }
    function Enable-ScheduledTask($TaskName, $TaskPath) { $script:calls += "task enable $TaskName" }
    function Start-ScheduledTask($TaskName, $TaskPath) { $script:calls += "task start $TaskName" }
    function Get-CimInstance {
        $script:calls += 'list processes'
        New-Object psobject -Property @{ ProcessId = 101; CommandLine = 'wsl.exe -d Ubuntu --exec sleep infinity' }
        New-Object psobject -Property @{ ProcessId = 102; CommandLine = 'wsl.exe -d Ubuntu-Extra --exec sleep infinity' }
        New-Object psobject -Property @{ ProcessId = 103; CommandLine = 'wsl.exe -d Ubuntu' }
    }
    function Stop-Process($Id, [switch]$Force, $ErrorAction) { $script:calls += "kill $Id" }
    function Start-Sleep { }

    function Reset-Fakes {
        $script:calls = @(); $script:asked = 0; $script:answer = 'y'; $script:elevated = $true
        $script:probe = 0; $script:stageOutcome = 'done'; $script:compactError = $false; $script:stopDuringWait = $false
    }
    function Run([hashtable]$More) {
        $a = @{ Distro = 'ubuntu'; ResultPath = $out }
        foreach ($k in $More.Keys) { $a[$k] = $More[$k] }
        Invoke-WslCompact @a 6>$null
    }
    function Saved { Get-Content -Raw -LiteralPath $out | ConvertFrom-Json }

    Reset-Fakes; $script:elevated = $false
    $rc = Run @{ DryRun = $true }
    Check 'dry run: exit 0 without elevation, nothing called or asked' ($rc -eq 0 -and $script:calls.Count -eq 0 -and $script:asked -eq 0)
    Check 'dry run: result says dry-run' ((Saved).outcome -eq 'dry-run')

    Reset-Fakes; $script:elevated = $false
    Check 'not elevated: says so plainly and calls nothing' ((Get-Failure { Run @{ Yes = $true } }) -like '*Run as administrator*' -and $script:calls.Count -eq 0)

    foreach ($no in 'n', '', 'yes please') {
        Reset-Fakes; $script:answer = $no
        $rc = Run @{}
        Check "answer '$no' stops nothing" ($rc -eq 3 -and $script:calls.Count -eq 0)
    }

    Reset-Fakes
    $rc = Run @{}
    Check 'typed y: asked once, then runs' ($rc -eq 0 -and $script:asked -eq 1)
    Check 'default: terminates only this distro, then quick, then full' (($script:calls -join '|') -eq 'wsl --terminate Ubuntu|compact 1|compact 0')
    Check 'default: result is done with two stages' ((Saved).outcome -eq 'done' -and (Saved).stages.Count -eq 2)

    Reset-Fakes
    $rc = Run @{ Yes = $true; Scope = 'vm'; Stages = 'quick' }
    Check '-Yes does not ask; vm scope shuts down' ($script:asked -eq 0 -and ($script:calls -join '|') -eq 'wsl --shutdown|compact 1')

    Reset-Fakes
    $rc = Run @{ Yes = $true; KeepaliveTasks = 'Example Task'; Stages = 'full' }
    Check 'keepalive: only the matching client is ended' ((@($script:calls -like 'kill *') -join '|') -eq 'kill 101')
    Check 'keepalive: task paused before the distro stops and restored after' (($script:calls -join '|') -eq 'task stop Example Task|task disable Example Task|list processes|kill 101|wsl --terminate Ubuntu|compact 0|task enable Example Task|task start Example Task')

    Reset-Fakes; $script:compactError = $true
    $rc = Run @{ Yes = $true; KeepaliveTasks = 'Example Task' }
    Check 'compaction error: exit 1, task restored, error saved' ($rc -eq 1 -and $script:calls -contains 'task start Example Task' -and (Saved).outcome -eq 'failed' -and (Saved).error -like '*fake compaction error*')

    Reset-Fakes; $script:probe = 32
    $rc = Run @{ Yes = $true; ReleaseTimeoutS = 0 }
    Check 'held: exit 2, no compaction' ($rc -eq 2 -and @($script:calls -like 'compact*').Count -eq 0 -and (Saved).outcome -eq 'held')

    Reset-Fakes; $script:probe = 5
    $rc = Run @{ Yes = $true }
    Check 'another open error is a failure, not held' ($rc -eq 1 -and (Saved).error -like '*error 5*')

    Reset-Fakes; $script:probe = 32; $script:stopDuringWait = $true
    $rc = Run @{ Yes = $true }
    Check 'stop file while waiting: stopped, no compaction' ($rc -eq 0 -and (Saved).outcome -eq 'stopped' -and @($script:calls -like 'compact*').Count -eq 0)

    Reset-Fakes; $script:stageOutcome = 'stopped'
    $rc = Run @{ Yes = $true }
    Check 'stopped stage: later stages skipped' ((Saved).outcome -eq 'stopped' -and @($script:calls -like 'compact*').Count -eq 1)

    Reset-Fakes
    Check 'bad -Stages refused before anything' ((Get-Failure { Run @{ Yes = $true; Stages = 'quick,fast' } }) -like '*-Stages*' -and $script:calls.Count -eq 0)
    Check 'bad -Scope refused' ((Get-Failure { Run @{ Yes = $true; Scope = 'all' } }) -like '*Scope*' -and $script:calls.Count -eq 0)
    Check 'missing -Distro explained' ((Get-Failure { Invoke-WslCompact -ResultPath $out }) -like '*-Distro*')

    # ----- the real script in a child process, only in ways that touch no distro
    $ps = (Get-Process -Id $PID).Path
    $childOut = Join-Path $tmp 'child.json'
    & $ps -NoProfile -ExecutionPolicy Bypass -File $script -Stop -ResultPath $childOut | Out-Null
    Check 'script -Stop writes the stop file and exits 0' ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath "$childOut.stop"))
    $said = & $ps -NoProfile -ExecutionPolicy Bypass -File $script | Out-String
    Check 'script without -Distro exits 1 and says why' ($LASTEXITCODE -eq 1 -and $said -like '*-Distro*')
    Remove-Item -LiteralPath "$childOut.stop"
    $ErrorActionPreference = 'Continue'
    & $ps -NoProfile -ExecutionPolicy Bypass -File $script -Stop -ResultPath $childOut -NoSuchSwitch 2>&1 | Out-Null
    $ErrorActionPreference = 'Stop'
    Check 'script refuses an unknown switch instead of ignoring it' (-not (Test-Path -LiteralPath "$childOut.stop"))
}
finally {
    Remove-Item -Recurse -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $regRoot) { Remove-Item -Recurse -Force -LiteralPath $regRoot }
}

if ($script:failures) { Write-Host "$($script:failures) check(s) failed"; exit 1 }
Write-Host 'all checks passed'
exit 0
