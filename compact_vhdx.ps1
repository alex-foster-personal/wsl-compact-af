# compact_vhdx.ps1: give Windows back the disk space held by a WSL 2 distro's ext4.vhdx.
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File compact_vhdx.ps1 -Distro Ubuntu -DryRun
#   powershell -NoProfile -ExecutionPolicy Bypass -File compact_vhdx.ps1 -Distro Ubuntu
#   powershell -NoProfile -ExecutionPolicy Bypass -File compact_vhdx.ps1 -Stop      (from a second window)
#
# Run elevated, as the Windows user who owns the distro. See README.md.
# Exit code: 0 done, stopped, deadline or dry run; 1 failed; 2 the disk stayed in use; 3 not confirmed.
[CmdletBinding()]
param(
    [string]$Distro,
    [string]$Scope,
    [string]$Stages,
    [int]$DeadlineS,
    [int]$ReleaseTimeoutS,
    [string]$KeepaliveTasks,
    [string]$ResultPath,
    [switch]$DryRun,
    [switch]$Yes,
    [switch]$Stop
)

function Get-LxssEntries([string]$Root = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss') {
    if (-not (Test-Path -LiteralPath $Root)) { return }
    Get-ChildItem -LiteralPath $Root | ForEach-Object { Get-ItemProperty -LiteralPath $_.PSPath } | Where-Object { $_.DistributionName }
}

# Returns the registered name and the full path of the distro's virtual disk.
function Resolve-Distro([string]$Name, [object[]]$Entries) {
    $found = @($Entries | Where-Object { $_.DistributionName -eq $Name })
    if ($found.Count -ne 1) {
        $known = @($Entries | ForEach-Object { $_.DistributionName }) -join ', '
        if (-not $known) { $known = 'none' }
        throw "No WSL distro named '$Name' for this Windows user. Registered: $known. If you elevated with a different account, its distros are not yours."
    }
    $e = $found[0]
    if ($e.Version -eq 1) { throw "'$($e.DistributionName)' is a WSL 1 distro. It has no virtual disk to compact." }
    if (-not $e.BasePath) { throw "The registry entry for '$($e.DistributionName)' has no BasePath." }
    $base = $e.BasePath -replace '^\\\\\?\\', ''
    $file = $e.VhdFileName
    if (-not $file) { $file = 'ext4.vhdx' }  # older registrations do not record the name
    New-Object psobject -Property @{ Name = $e.DistributionName; Vhdx = [System.IO.Path]::Combine($base, $file) }
}

function Test-Elevated {
    $me = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($me)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Read-Answer([string]$Prompt) {
    try { Read-Host $Prompt }
    catch { throw 'Cannot ask for confirmation in a non-interactive session. Pass -Yes to confirm.' }
}

function Import-Helper {
    Add-Type -LiteralPath (Join-Path $PSScriptRoot 'vhd_compact.cs')
}
function Get-ProbeCode([string]$Path) { [WslVhd]::Probe($Path) }
function Get-ErrorText($Code) { [WslVhd]::ErrorText($Code) }
function Invoke-Compaction([string]$Path, [int]$Flags, [string]$StopFile, [int]$Seconds) {
    [WslVhd]::Compact($Path, $Flags, $StopFile, $Seconds) | ConvertFrom-Json
}

function Invoke-Wsl([string[]]$Arguments) {
    $ErrorActionPreference = 'Continue'  # PS 5.1 turns native stderr into a terminating error under Stop
    $text = (& wsl.exe @Arguments 2>&1 | Out-String) -replace "`0", ''
    New-Object psobject -Property @{ Code = $LASTEXITCODE; Text = $text.Trim() }
}

# Matching against registered names ignores the translated "nothing is running" message.
function Get-RunningDistros([object[]]$Entries) {
    $names = @($Entries | ForEach-Object { $_.DistributionName })
    @((Invoke-Wsl @('--list', '--running', '--quiet')).Text -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $names -contains $_ })
}

function Get-Gib([string]$Path) { [math]::Round((Get-Item -LiteralPath $Path -Force).Length / 1GB, 2) }

function Get-FreeGib([string]$Path) {
    try { [math]::Round((New-Object System.IO.DriveInfo([System.IO.Path]::GetPathRoot($Path))).AvailableFreeSpace / 1GB, 2) }
    catch { $null }  # a path with no drive letter has no figure to report
}

function Save-Result($Result, [string]$Path) {
    New-Item -ItemType Directory -Force -Path (Split-Path $Path) | Out-Null
    $Result | ConvertTo-Json -Depth 5 | Set-Content -Encoding UTF8 -LiteralPath $Path
}

# Ends the `wsl.exe -d <distro> ... sleep infinity` processes that can outlive their stopped keepalive task.
function Stop-KeepaliveClients([string]$Name) {
    $pattern = '(^|\s)(-d|--distribution)\s+"?' + [regex]::Escape($Name) + '"?(\s|$)'
    $clients = @(Get-CimInstance Win32_Process -Filter "Name='wsl.exe'" | Where-Object { $_.CommandLine -match $pattern -and $_.CommandLine -match 'sleep infinity' })
    foreach ($c in $clients) { Stop-Process -Id $c.ProcessId -Force -ErrorAction SilentlyContinue }
    $clients.Count
}

function Invoke-WslCompact {
    [CmdletBinding()]
    param(
        [string]$Distro,
        [ValidateSet('distro', 'vm')][string]$Scope = 'distro',
        [string]$Stages = 'quick,full',
        [ValidateRange(10, 604800)][int]$DeadlineS = 1800,
        [ValidateRange(0, 3600)][int]$ReleaseTimeoutS = 90,
        [string]$KeepaliveTasks = '',
        [string]$ResultPath = '',
        [switch]$DryRun,
        [switch]$Yes,
        [switch]$Stop
    )
    $ErrorActionPreference = 'Stop'

    if (-not $ResultPath) {
        if (-not $env:LOCALAPPDATA) { throw 'LOCALAPPDATA is not set. Pass -ResultPath.' }
        $ResultPath = [System.IO.Path]::Combine($env:LOCALAPPDATA, 'wsl-compact-af', 'result.json')
    }
    $ResultPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ResultPath)
    $stopFile = "$ResultPath.stop"

    if ($Stop) {
        New-Item -ItemType Directory -Force -Path (Split-Path $stopFile) | Out-Null
        Set-Content -LiteralPath $stopFile -Value 'stop'
        Write-Host "Stop requested: $stopFile"
        return 0
    }
    if (-not $Distro) { throw 'Name the distro with -Distro, for example -Distro Ubuntu. `wsl -l -v` lists them.' }
    $stageList = @($Stages -split '[,; ]+' | Where-Object { $_ })
    if (-not $stageList -or @($stageList | Where-Object { @('quick', 'full') -notcontains $_ })) { throw "-Stages takes quick, full or quick,full. Got '$Stages'." }

    $entries = @(Get-LxssEntries)
    $target = Resolve-Distro $Distro $entries
    $Distro = $target.Name
    $vhdx = $target.Vhdx
    if (-not (Test-Path -LiteralPath $vhdx)) { throw "Virtual disk not found: $vhdx" }
    $elevated = Test-Elevated
    if (-not $elevated -and -not $DryRun) { throw 'This needs an elevated PowerShell. Right-click PowerShell, choose "Run as administrator", and run the command again.' }
    $tasks = @(foreach ($n in @($KeepaliveTasks -split ';' | Where-Object { $_ })) {
            $t = @(Get-ScheduledTask -TaskName $n)
            if ($t.Count -ne 1) { throw "Keepalive task '$n' matches $($t.Count) scheduled tasks. It must match one." }
            $t[0]
        })
    Import-Helper  # compile before anything is stopped, so a failure here costs nothing

    Write-Host "Distro: $Distro"
    Write-Host "Disk:   $vhdx ($(Get-Gib $vhdx) GiB)"
    if ((Get-Item -LiteralPath $vhdx -Force).Attributes -band [System.IO.FileAttributes]::SparseFile) {
        Write-Host 'Note: this file is marked sparse. Windows may refuse to compact it.'
    }
    if ($Scope -eq 'vm') { Write-Host 'Will stop: ALL WSL 2 distros (wsl --shutdown), including any used by Docker Desktop. Open programs in them end.' }
    else { Write-Host "Will stop: the distro '$Distro' (wsl --terminate). Open programs in it end. Unsaved work in them is lost." }
    foreach ($t in $tasks) { Write-Host "Will pause and then restore the scheduled task '$($t.TaskName)', and end its 'sleep infinity' wsl.exe clients." }

    $result = [ordered]@{ distro = $Distro; vhdx = $vhdx; scope = $Scope; started_utc = (Get-Date).ToUniversalTime().ToString('o'); ok = $false; outcome = 'failed'; stages = @() }
    $result.before_vhdx_gib = Get-Gib $vhdx
    $result.before_free_gib = Get-FreeGib $vhdx

    if ($DryRun) {
        $code = Get-ProbeCode $vhdx
        $result.ok = $true; $result.outcome = 'dry-run'; $result.probe_rc = $code; $result.elevated = $elevated
        Save-Result $result $ResultPath
        if ($code -eq 0) { Write-Host 'Disk is free to compact now.' }
        else {
            Write-Host "Disk cannot be opened now (error $code): $(Get-ErrorText $code)"
            if (@(32, 33) -contains $code) { Write-Host 'This is normal while WSL is running.' }
        }
        if (-not $elevated) { Write-Host 'This PowerShell is not elevated. A real run needs "Run as administrator".' }
        Write-Host "Dry run: nothing was stopped or changed. Result: $ResultPath"
        return 0
    }

    New-Item -ItemType Directory -Force -Path (Split-Path $ResultPath) | Out-Null
    Remove-Item -Force -LiteralPath $stopFile -ErrorAction SilentlyContinue  # only a stop asked for after this point counts
    if (-not $Yes) {
        if ((Read-Answer 'Type y to continue') -ne 'y') { Write-Host 'Not confirmed. Nothing was stopped.'; return 3 }
    }
    Write-Host "To stop early: press Ctrl+C during a stage, or run this script with -Stop from a second window."

    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $taskStates = @($tasks | ForEach-Object { "$($_.State)" })
    try {
        foreach ($t in $tasks) {
            Stop-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath
            Disable-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath | Out-Null
        }
        if ($tasks) { $result.keepalive_clients_ended = Stop-KeepaliveClients $Distro }

        if ($Scope -eq 'vm') { $wsl = Invoke-Wsl @('--shutdown') } else { $wsl = Invoke-Wsl @('--terminate', $Distro) }
        if ($wsl.Code -ne 0) { throw "wsl exited $($wsl.Code): $($wsl.Text)" }

        # The disk can stay attached after the distro has stopped: wait for the file itself.
        Write-Host 'Waiting for Windows to release the disk...'
        $wait = [System.Diagnostics.Stopwatch]::StartNew()
        while ($true) {
            $code = Get-ProbeCode $vhdx
            $result.probe_rc = $code
            if ($code -eq 0) { break }
            if (@(32, 33) -notcontains $code) { throw "Windows cannot open the disk for compaction (error $code): $(Get-ErrorText $code)" }
            if ((Test-Path -LiteralPath $stopFile) -or $wait.Elapsed.TotalSeconds -gt $ReleaseTimeoutS) { break }
            Start-Sleep -Seconds 1
        }

        if (Test-Path -LiteralPath $stopFile) { $result.outcome = 'stopped' }
        elseif ($code -ne 0) {
            $result.outcome = 'held'
            $result.others_running = @(Get-RunningDistros $entries)
        }
        else {
            $end = 'done'  # recorded only after the loop, so a stage that throws stays 'failed'
            foreach ($stage in $stageList) {
                $left = $DeadlineS - [int]$clock.Elapsed.TotalSeconds
                if (Test-Path -LiteralPath $stopFile) { $end = 'stopped'; break }
                if ($left -lt 5) { $end = 'deadline'; break }
                if ($stage -eq 'quick') { $flags = 1 } else { $flags = 0 }
                Write-Host "Stage $stage..."
                $s = Invoke-Compaction $vhdx $flags $stopFile $left
                $result.stages += [ordered]@{ stage = $stage; outcome = $s.outcome; seconds = $s.seconds; freed_gib = [math]::Round(($s.before_bytes - $s.after_bytes) / 1GB, 2) }
                if ($s.outcome -ne 'done') { $end = $s.outcome; break }
            }
            $result.outcome = $end
        }
        $result.ok = $true
    }
    catch {
        $result.error = $_.Exception.Message
    }
    finally {
        if ($result.outcome -eq 'failed' -and -not $result.error) { $result.outcome = 'interrupted' }
        # Put each task back as it was found. One failure must not skip the others.
        for ($i = 0; $i -lt $tasks.Count; $i++) {
            $t = $tasks[$i]
            try {
                if ($taskStates[$i] -ne 'Disabled') { Enable-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath | Out-Null }
                if ($taskStates[$i] -eq 'Running') { Start-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath }
            }
            catch {
                $result.ok = $false
                $result.error = "$($result.error) Could not restore task '$($t.TaskName)': $($_.Exception.Message)".Trim()
            }
        }
        if ($tasks) {
            Start-Sleep -Seconds 15  # give a task that exits at once time to show it
            for ($i = 0; $i -lt $tasks.Count; $i++) {
                if ($taskStates[$i] -eq 'Running' -and "$((Get-ScheduledTask -TaskName $tasks[$i].TaskName -TaskPath $tasks[$i].TaskPath).State)" -ne 'Running') {
                    $result.ok = $false
                    $result.error = "$($result.error) Task '$($tasks[$i].TaskName)' is not running again.".Trim()
                }
            }
        }
        $result.after_vhdx_gib = Get-Gib $vhdx
        $result.after_free_gib = Get-FreeGib $vhdx
        $result.seconds = [int]$clock.Elapsed.TotalSeconds
        $result.finished_utc = (Get-Date).ToUniversalTime().ToString('o')
        Remove-Item -Force -LiteralPath $stopFile -ErrorAction SilentlyContinue
        Save-Result $result $ResultPath
    }

    Write-Host ''
    Write-Host "Outcome: $($result.outcome) after $($result.seconds) s"
    foreach ($s in $result.stages) { Write-Host "  $($s.stage): $($s.outcome), $($s.freed_gib) GiB freed, $($s.seconds) s" }
    Write-Host "Disk file:  $($result.before_vhdx_gib) GiB before, $($result.after_vhdx_gib) GiB after"
    Write-Host "Drive free: $($result.before_free_gib) GiB before, $($result.after_free_gib) GiB after"
    if ($result.outcome -eq 'held') {
        Write-Host "Windows still held the disk after $ReleaseTimeoutS s, so nothing was compacted."
        if ($Scope -eq 'distro') { Write-Host 'Close anything using WSL and try again, or add -Scope vm, which stops every distro.' }
        else { Write-Host 'Something restarted WSL or has the file open (Docker Desktop, a scheduled task, a backup or antivirus tool). Close it and try again.' }
    }
    if ($result.error) { Write-Host "ERROR: $($result.error)" }
    Write-Host "Details: $ResultPath"
    if (-not $result.ok) { return 1 }
    if ($result.outcome -eq 'held') { return 2 }
    return 0
}

try { $exitCode = Invoke-WslCompact @PSBoundParameters }
catch { Write-Host "ERROR: $($_.Exception.Message)"; exit 1 }
exit $exitCode
