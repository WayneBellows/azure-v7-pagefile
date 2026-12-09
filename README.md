# Page file on the Azure v6 / v7 temp disk (NME scripted action)

On Azure v6 and v7 VM sizes (for example `Standard_E4ads_v7`) the temporary disk is a raw NVMe disk after every deallocate, redeploy, or maintenance event that moves the VM. Windows cannot put the page file on it until the disk is formatted, and the change needs a reboot.

[`Set-TempDiskPageFile.ps1`](Set-TempDiskPageFile.ps1) formats the temp disk as `D:`, points the page file at `D:\pagefile.sys`, and leaves the reboot to Nerdio Manager for Enterprise (NME).

> Community script, provided as-is. It is **not** a supported Nerdio or Microsoft feature. Test it in your own environment first.

## How to use it in NME

1. Add the script as a Windows scripted action.
2. In the host pool's VM deployment settings, under **Run when host VM is STARTED**, put this script **first**, with execution mode **Individual with restart**.
3. Add any other start scripts after it, as **Combined**. NME runs them once, after the reboot.
4. Set **On failure** to the option that keeps a failed host out of service (drain mode, optionally excluded from auto-scale).

NME keeps the host in drain mode while the start scripts and the reboot run.

## What changed from the source script

Based on [gnon17's original](https://github.com/gnon17/MS-Cloud-Scripts/blob/main/AVD/v6VM-SetTempStoragePageFile/SetPageFileOnStartup_v6vm.ps1) ([blog post](https://smbtothecloud.com/azure-v6-vms-and-avd-automating-page-file-setup-on-temp-storage-with-intune/)) and the [NMM-SE adaptation](https://github.com/Get-Nerdio/NMM-SE/blob/main/ScriptedActions/v6VMSKU-AutomaticPagingFile.ps1). All credit for the main logic goes to them.

1. **No `Restart-Computer`.** The source script restarts the VM itself, and NME's "Individual with restart" then restarts it again, so each start had two reboots. This version leaves the one reboot to NME. Saved about a minute per host in the lab.
2. **DVD drive on `D:`.** On the first boot of a new or re-imaged host, a virtual DVD drive holds `D:`. The source script then exits with "D: drive already exists" and exit code 0, so the page file stays on `C:` and nothing reports a failure. This version moves the DVD drive to `Z:` first.

## Lab results (8 December 2026)

Tested on `Standard_E4ads_v7`, Windows 11 24H2 multi-session, East US.

| Event | Result |
|---|---|
| NME start from deallocated | Temp disk formatted as `D:`, page file on `D:`, one reboot |
| NME restart | `D:` and page file kept, scripts not needed |
| Re-image, then script run by hand and NME restart | DVD moved to `Z:`, page file on `D:` |
| Azure redeploy (no NME start) | Temp disk raw again, page file back on `C:`, host stays in service until the next NME start |

Start to ready took about 6 to 10 minutes with the reboot, against about 2.5 minutes without it.

Not tested: running the script from the NME "create" slot, and starting hundreds of hosts at once.

## Logs

`C:\Windows\Logs\TempDiskPageFile\PageFileTask-<timestamp>.log` on the host, kept for 21 days.

The source script logged to `C:\Temp\Logs`. On a multi-session host any user can create that folder, or a junction in its place, and so redirect the writes and deletes of a script that runs as SYSTEM. This version logs under `C:\Windows\Logs`, which standard users cannot write to, and stops if the log folder is a reparse point. This log change was made after the lab run.
