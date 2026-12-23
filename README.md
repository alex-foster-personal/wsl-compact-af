# wsl-compact-af

A PowerShell script and a small C# helper that give a Windows PC its disk space back from a WSL 2 distro's `ext4.vhdx`, in stages that can be stopped early. It is for people who deleted files inside WSL and found that the file on the Windows side did not get smaller.

Started Thu 29 Oct 2026 as a private tool. This public copy was cleaned up and published, with a fresh history, on Wed 23 Dec 2026.

![The disk test on GitHub's Windows machine: a compaction is stopped early three times and no data changes, then a full one shrinks the file from 508 to 172 MiB, again with no data changed.](docs/demo.svg)

The text is the real output of `vhd_selftest.ps1` in this repository's CI run on Windows, on a scratch disk.

## Requirements

- Windows with a WSL 2 distro, registered for the Windows user who runs the script.
- Windows PowerShell 5.1 (part of Windows).
- A PowerShell started with "Run as administrator", as that same user. `-DryRun` also works without it.
- A dynamically expanding VHDX, which is what WSL creates. A fixed-size disk does not shrink.

## Install

Download or clone this repository. Keep `compact_vhdx.ps1` and `vhd_compact.cs` in the same folder. Nothing is installed.

## Use

1. **Back up first.** For example `wsl --export Ubuntu D:\backup\ubuntu.tar`, with your own distro name and path. This tool rewrites the file that holds your whole Linux system.
2. **Trim inside the distro:** `sudo fstrim -av`. Deleting a file in Linux does not by itself tell the virtual disk that the blocks are free. `fstrim` does, and without it there may be little to reclaim.
3. Save your work and close what is running in the distro.
4. In an elevated PowerShell, in this folder:

```powershell
# See which file would be compacted. Stops nothing.
powershell -NoProfile -ExecutionPolicy Bypass -File compact_vhdx.ps1 -Distro Ubuntu -DryRun

# Compact it. Asks you to type y before stopping the distro.
powershell -NoProfile -ExecutionPolicy Bypass -File compact_vhdx.ps1 -Distro Ubuntu

# If the disk stays in use: stop every distro, without the question.
powershell -NoProfile -ExecutionPolicy Bypass -File compact_vhdx.ps1 -Distro Ubuntu -Scope vm -Yes
```

The distro is not restarted afterwards. It starts again the next time you open it. Do not open it while the script is running.

### Options

| Option | Default | Meaning |
|:--|:--|:--|
| `-Distro NAME` | required | The distro whose disk is compacted. `wsl -l -v` lists names. |
| `-DryRun` | off | Find the disk and report. Stops and compacts nothing, writes only the result file. |
| `-Yes` | off | Do not ask before stopping. |
| `-Scope distro\|vm` | `distro` | `distro` runs `wsl --terminate` on this distro. `vm` runs `wsl --shutdown`, which ends every distro, including any used by Docker Desktop. |
| `-Stages quick,full` | `quick,full` | Which stages run, see below. |
| `-DeadlineS N` | `1800` | Cancel once the run has taken this many seconds. |
| `-ReleaseTimeoutS N` | `90` | How long to wait for Windows to let go of the disk. |
| `-Stop` | off | Ask a running compaction to stop, then exit. |
| `-ResultPath FILE` | `%LOCALAPPDATA%\wsl-compact-af\result.json` | Where the JSON result goes. |
| `-KeepaliveTasks "A;B"` | none | Names of Windows scheduled tasks that keep WSL running, separated by `;`. See below. |

### Quick and full

- **quick** releases the blocks the virtual disk already knows are unused, which is what `fstrim` reports. It does not read the data looking for zeros.
- **full** also scans for blocks that hold only zeros. It reads much more, so it takes longer, and after a good `fstrim` it may find little or nothing.

Use `-Stages quick` if you want the shorter run.

### How to stop it

- From a second PowerShell window, as the same user: `powershell -NoProfile -ExecutionPolicy Bypass -File compact_vhdx.ps1 -Stop`. If you gave `-ResultPath` to the run, give the same one here.
- Or press Ctrl+C in the running window. During a stage this asks Windows to cancel the compaction. The automated tests do not cover Ctrl+C.
- Or set `-DeadlineS`.

A stop cancels the running stage and skips the rest. Do not count on an unfinished stage having freed anything; the summary shows the file size before and after. `vhd_selftest.ps1` checks on a scratch disk that stopped compactions change no data. Closing the window, killing the process or losing power is not tested.

### "held" and other outcomes

| Outcome | Meaning | Exit code |
|:--|:--|:--|
| `done` | All stages finished. | 0 |
| `stopped`, `deadline` | Ended early, as asked. | 0 |
| `dry-run` | Report only. | 0 |
| `held` | Windows still had the file open after the wait, so nothing was compacted. | 2 |
| failed | See `ERROR:` and the result file. | 1 |
| not confirmed | You did not type `y`. | 3 |

`held` is likely with the default scope: WSL 2 distros share one virtual machine, which can keep a stopped distro's disk attached while other distros run. Close them, or use `-Scope vm`. Docker Desktop, scheduled tasks, backup tools and antivirus can also hold the file or start WSL again.

### Sparse disks

If the distro's disk was made sparse (`wsl --manage <distro> --set-sparse true`, or the `sparseVhd` setting), Windows may refuse to compact it. The script warns when the file is marked sparse and reports the error Windows returns. It does not change the setting.

### Keepalive tasks

Skip this unless you have a scheduled task that keeps WSL running. Name it with `-KeepaliveTasks` and the script disables it for the run, ends the `wsl.exe -d <distro> ... sleep infinity` processes for this distro, and afterwards puts the task back as it found it. Without this option the script ends no `wsl.exe` process itself. If the script is killed part way, the task may stay disabled; enable it in Task Scheduler.

## How it works

1. Reads `HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss` to find the distro's `BasePath` and `VhdFileName` (`ext4.vhdx` if the name is not recorded).
2. Stops the distro or the whole WSL VM, then waits until the file can be opened for compaction.
3. Calls `CompactVirtualDisk` in `virtdisk.dll` asynchronously, so `CancelIoEx` can stop it. Windows gives no usable percentage, so long stages print elapsed time and file size.
4. Writes the result file and prints a summary.

## Test

```powershell
# Parses the scripts and tests lookup and argument handling with fakes. No elevation or WSL needed. Creates and removes its own temporary key under HKCU:\Software.
powershell -NoProfile -ExecutionPolicy Bypass -File tests\test_compact.ps1

# Elevated. Creates, attaches and deletes a scratch VHDX in %TEMP%.
powershell -NoProfile -ExecutionPolicy Bypass -File vhd_selftest.ps1 -Mib 512 -StopAfterS "0,1"
```

The selftest fails if any MiB changed, if a full compaction does not shrink the scratch file, or if no stop landed before the compaction finished. On a fast drive a later stop time can miss; it says so for each one. Use a larger `-Mib` if none lands.

## Uninstall

Delete the folder, and `%LOCALAPPDATA%\wsl-compact-af` for the result file.

## Known gaps

- A real compaction of a distro has not been run with this published copy. Check that CI passes for the version you use, and keep your backup.
- The automated tests use fakes for WSL and scheduled tasks and a scratch disk for compaction. They do not compact a real distro.
- Ctrl+C, killing the process and power loss during compaction are not tested.
- It cannot predict how much space you will get back.
- One distro per run. It does not run `fstrim` for you, limit how large the disk can grow, or run on a schedule.
- Elevating with a different Windows account finds that account's distros, not yours.

## Licence

Apache-2.0, see [LICENSE](LICENSE). Copyright 2026 Alex Foster.
