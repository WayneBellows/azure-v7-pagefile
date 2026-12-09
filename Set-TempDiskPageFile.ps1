<#
.SYNOPSIS
    Puts the Windows page file on the temporary NVMe disk of an Azure v6 / v7 VM
    (for example E4ads_v7), for use as a Nerdio Manager for Enterprise (NME)
    scripted action that runs when a session host starts.

.DESCRIPTION
    On Azure v6 and v7 VM sizes the temporary disk is a raw NVMe disk
    ("Microsoft NVMe Direct Disk v2") after every deallocate, redeploy or
    maintenance event that moves the VM. This script initialises and formats
    that disk as D:, points the page file at D:\pagefile.sys, and leaves the
    reboot to NME.

    Based on:
      - Original script by gnon17:
        https://github.com/gnon17/MS-Cloud-Scripts/blob/main/AVD/v6VM-SetTempStoragePageFile/SetPageFileOnStartup_v6vm.ps1
        Blog: https://smbtothecloud.com/azure-v6-vms-and-avd-automating-page-file-setup-on-temp-storage-with-intune/
      - NMM-SE adaptation:
        https://github.com/Get-Nerdio/NMM-SE/blob/main/ScriptedActions/v6VMSKU-AutomaticPagingFile.ps1

    Changes from the NMM-SE version:
      1. No Restart-Computer. Run the script with the NME execution mode
         "Individual with restart", so NME does the one reboot. The original
         restarted the VM itself and NME then restarted it again (two reboots).
      2. On the first boot of a new or re-imaged host, a virtual DVD drive holds
         the letter D:. The original then exits with "D: drive already exists"
         and exit code 0, so the page file stays on C: with no error. This
         version moves the DVD drive to Z: first.

.EXECUTION MODE NME
    Individual with restart.
    Put it first in "Run when host VM is STARTED", before any Combined scripts.

.NOTES
    Community script, provided as-is, with no warranty. It is NOT a supported
    Nerdio or Microsoft feature. Test it in your own environment first.

    Lab-tested 8 December 2026 on Standard_E4ads_v7, Windows 11 24H2
    multi-session, NME start, restart and re-image flows.

    The script runs only when NME starts the host. If Azure reboots the VM on
    its own (redeploy, or maintenance that moves the VM to new hardware), the
    temp disk comes back raw and Windows falls back to a page file on C: until
    the next NME start.

    Logs: C:\Windows\Logs\TempDiskPageFile\PageFileTask-<timestamp>.log
    (kept for 21 days). The source script logged to C:\Temp\Logs; that folder is
    user-writable on a multi-session host, so this version moves the logs.
#>

# Logs go under C:\Windows\Logs, which standard users cannot write to. The source
# script used C:\Temp\Logs; on a multi-session host any user can create that
# folder (or a junction in its place) and so redirect this SYSTEM script's writes
# and deletes.
$LogLocation = Join-Path $env:SystemRoot "Logs\TempDiskPageFile"
$logdatestamp = Get-Date -Format "yyyyMMdd-HHmmss"
$LogFile = "$LogLocation\PageFileTask-$logdatestamp.log"

if (-not (Test-Path $LogLocation)) {
        New-Item -Path $LogLocation -ItemType Directory -Force | Out-Null
}
if ((Get-Item -LiteralPath $LogLocation -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
    Write-Host "Log folder $LogLocation is a reparse point. Exiting."
    exit 1
}
function Write-Log {
    param([string]$Message)
    $line = "{0} {1}" -f (Get-Date -Format s), $Message
    Add-Content -Path $LogFile -Value $line
    Write-Host $line
}

Write-Log "==== Script Starting... ===="

#Only hold 3 weeks worth of logs
Get-ChildItem -Path $LogLocation -Filter 'PageFileTask-*.log' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-21) } | Remove-Item -Force -ErrorAction SilentlyContinue

#Boot loop guard: detects last 5 reboots and stops script if 4 or more reboots have been detected in the last 12 minutes ---
$bootEvents = Get-WinEvent -FilterHashtable @{LogName='System'; Id=6005} -MaxEvents 5 | Select-Object -ExpandProperty TimeCreated
$recentBoots = $bootEvents | Where-Object { $_ -gt (Get-Date).AddMinutes(-12) }
Write-Log "Running boot loop protection. Found $($recentBoots.Count) restarts in the past 12 minutes. Continuing..."

if ($recentBoots.Count -ge 4) {
    Write-Log "Detected at least $($recentBoots.Count) restarts in the past 12 minutes. Skipping this run to prevent boot loop."

    #Logging to EventViewer
    $source = "PageFileScript"
    $logName = "Application"
    if (-not [System.Diagnostics.EventLog]::SourceExists($source)) {
        New-EventLog -LogName $logName -Source $source -ErrorAction SilentlyContinue
    }
    Write-EventLog -LogName $logName -Source $source -EventId 9876 -EntryType "Warning" -Message "Boot loop protection triggered. Detected $($recentBoots.Count) restarts in the past 12 minutes. Page File script skipped." -ErrorAction SilentlyContinue
    exit 0
}
#End boot loop guard

#Exit if pagefile is found on D
$usedpagefiles = Get-CimInstance Win32_PageFileUsage |
  ForEach-Object {
    ($_.Name -replace '^(\\\\\?\\\?\\|\\\?\\\?)','')
  }

# Check if any pagefile matches D:\pagefile.sys (handle both array and single value)
$pagefileOnD = if ($usedpagefiles -is [array]) {
    $null -ne ($usedpagefiles | Where-Object { $_ -match '^D:\\pagefile\.sys$' })
} else {
    $usedpagefiles -match '^D:\\pagefile\.sys$'
}

if ($pagefileOnD) {
    Write-Log "Pagefile is correctly set to D: exiting script"
    Write-Log "=== Script Ended ==="
    exit 0
}
else {
    Write-Log "Pagefile is not set to D. Continuing script."
}

#CHANGE 2: on a first boot (new or re-imaged host) a virtual DVD drive holds D:. Move it to Z: so the temp disk can take D:.
$cdOnD = Get-CimInstance Win32_Volume -Filter "DriveLetter='D:' AND DriveType=5" -ErrorAction SilentlyContinue
if ($cdOnD) {
    Write-Log "D: is held by a CD/DVD drive. Moving it to Z:."
    Set-CimInstance -InputObject $cdOnD -Property @{ DriveLetter = 'Z:' }
}

#Exit if there is already a D volume
if (Get-Volume -DriveLetter D -ErrorAction SilentlyContinue) {
    Write-Log "D: drive already exists. Exiting script."
    Write-Log "=== Script Ended ==="
    exit 0
}

#Identify Temp Storage Volume with name based on v6 VM
$TempStorage = Get-Disk | Where-Object {$_.PartitionStyle -eq 'RAW' -and $_.OperationalStatus -eq 'Online' -and $_.FriendlyName -eq 'Microsoft NVMe Direct Disk v2'}

#Falls back to alternate method if name ever changes
if (!$TempStorage) {
    $osDiskNumber = (Get-Partition -DriveLetter C | Get-Disk).Number
    $TempStorage = Get-Disk | Where-Object {
        $_.PartitionStyle -eq 'RAW' -and $_.OperationalStatus -eq 'Online' -and $_.Number -ne $osDiskNumber
    }
    if ($TempStorage) {
        Write-Log "Temporary storage identified with fallback method. Friendly name: $($TempStorage.FriendlyName)"
    }
}

#Stop Script if Temp Storage can't be identified
if (!$TempStorage) {
    Write-Log "Temp storage could not be identified. Exiting."
    Write-Log "=== Script Ended ==="
    exit 1
}
else {
    Write-Log "RAW Temporary storage found. Continuing script."
}

#Initialize the Disk, Format, and Name Partition
try {
    Write-Log "Initializing disk $($TempStorage.FriendlyName)..."
    Initialize-Disk -Number $TempStorage.Number -PartitionStyle GPT -ErrorAction Stop

    Write-Log "Creating partition and assigning drive letter D on disk $($TempStorage.FriendlyName)..."
    $partition = New-Partition -DiskNumber $TempStorage.Number -UseMaximumSize -DriveLetter D -ErrorAction Stop

    Write-Log "Formatting partition D: as NTFS..."
    Format-Volume -Partition $partition -FileSystem NTFS -NewFileSystemLabel 'Temporary Storage' -Confirm:$false -ErrorAction Stop

    Write-Log "Disk initialization, partition, and format completed successfully."
}
catch {
    Write-Log "ERROR in disk initialization, partitioning, or formatting: $($_.Exception.Message)"
    Write-Log "=== Script Ended ==="
    exit 1
}

#set reg values
$regsettings = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management'
$pagefiles = (Get-ItemProperty -Path $regsettings -Name PagingFiles -ErrorAction SilentlyContinue).PagingFiles
$pagefilesarray = @($pagefiles)

# Check if registry already has D:\pagefile.sys configured
$pagefileDConfigured = if ($pagefilesarray -is [array]) {
    $null -ne ($pagefilesarray | Where-Object { $_ -match '^D:\\pagefile\.sys\s+0\s+0$' })
} else {
    $pagefilesarray -match '^D:\\pagefile\.sys\s+0\s+0$'
}

if ($pagefileDConfigured) {
    Try {
        New-ItemProperty -Path $regsettings -Name 'TempPageFile' -PropertyType DWord -Value 0 -Force | Out-Null
        New-ItemProperty -Path $regsettings -Name 'ExistingPageFiles' -PropertyType MultiString -Value @('D:\pagefile.sys') -Force
        Write-Log "Reg settings are set to use D drive as page file. Setting temp/existing page file values."
    }
    Catch {
        Write-Log "Error updating TempPageFile or ExistingPageFiles registry value: $($_.Exception.Message)"
        Write-Log "=== Script Ended ==="
        exit 1
    }
    }
else {
    Try {
    New-ItemProperty -Path $regsettings -Name 'AutomaticManagedPagefile' -PropertyType DWord -Value 0 -Force
    New-ItemProperty -Path $regsettings -Name 'PagingFiles' -PropertyType MultiString -Value @('D:\pagefile.sys 0 0') -Force
    New-ItemProperty -Path $regsettings -Name 'ExistingPageFiles' -PropertyType MultiString -Value @('D:\pagefile.sys') -Force
    New-ItemProperty -Path $regsettings -Name 'TempPageFile' -PropertyType DWord -Value 0 -Force | Out-Null
    Write-Log "Reg settings are not configured to use D drive as page file. Updating Reg values."
}
Catch {
    Write-Log "Error updating a registry value for AutomaticManagedPagefile, PagingFiles, ExistingPageFiles, or TempPageFile: $($_.Exception.Message)"
    Write-Log "=== Script Ended ==="
    exit 1
}
}

#final checks before reboot
# Re-check pagefile usage (may have changed after registry update)
$usedpagefilesFinal = Get-CimInstance Win32_PageFileUsage |
  ForEach-Object {
    ($_.Name -replace '^(\\\\\?\\\?\\|\\\?\\\?)','')
  }

$pagefileOnDFinal = if ($usedpagefilesFinal -is [array]) {
    $null -ne ($usedpagefilesFinal | Where-Object { $_ -match '^D:\\pagefile\.sys$' })
} else {
    $usedpagefilesFinal -match '^D:\\pagefile\.sys$'
}

if ($pagefileOnDFinal) {
    Write-Log "Pagefile is correctly in use on D:. No reboot needed."
    Write-Log "=== Script Ended ==="
    exit 0
}
else {
    #verify that reg values for Page file are correct prior to reboot
    $regpagefiles = (Get-ItemProperty -Path $regsettings -Name PagingFiles -ErrorAction SilentlyContinue).PagingFiles
    $regpagefilesArray = @($regpagefiles)

    $pagefileD = if ($regpagefilesArray -is [array]) {
        $null -ne ($regpagefilesArray | Where-Object { $_ -match '^D:\\pagefile\.sys\s+0\s+0$' })
    } else {
        $regpagefilesArray -match '^D:\\pagefile\.sys\s+0\s+0$'
    }

    if ($pagefileD) {
        #CHANGE 1: no Restart-Computer here. NME "Individual with restart" does the one reboot.
        Write-Log "Registry confirmed set to D:\pagefile.sys 0 0. NME will reboot the host so the D: page file is picked up."
        Write-Log "=== Script Ended ==="
        exit 0
    }
    else {
        Write-Log "Registry check failed: PagingFiles is not set to D:\pagefile.sys 0 0. Skipping reboot."
        Write-Log "=== Script Ended ==="
        exit 1
    }
}
