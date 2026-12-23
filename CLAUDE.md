# Notes for coding agents

- `compact_vhdx.ps1`: the command. `vhd_compact.cs`: virtdisk.dll calls. `vhd_selftest.ps1`: scratch-disk data test. `tests/test_compact.ps1`: tests with fakes.
- Windows PowerShell 5.1 and C# 5 only.
- Never run `compact_vhdx.ps1` without `-DryRun` or `-Stop` to try something out: it stops a WSL distro.
- `tests/test_compact.ps1` loads the script's functions from its syntax tree and replaces the ones that touch the machine. Keep machine access inside functions, and give a new one a fake.
- The script's `param` block and `Invoke-WslCompact`'s must list the same names. Defaults live in the function.
- Safety rules: nothing stops before confirmation, no process is ended without a named keepalive task, and `vhd_compact.cs` fill/verify code is for scratch disks only.
