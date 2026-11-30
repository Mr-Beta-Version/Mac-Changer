#Requires -Version 5.1
<#
.SYNOPSIS
    Interactive MAC address changer for Windows 10/11.

.DESCRIPTION
    - Lists network adapters and lets you pick one
    - Set a new MAC (typed, saved, or random)
    - Every MAC you enter is stored in saved_macs.json (next to this script) for reuse
    - Restore the adapter's original hardware MAC at any time

.USAGE
    Right-click > Run with PowerShell
    or:  powershell -ExecutionPolicy Bypass -File .\MacChanger.ps1
#>

# ---------------------------------------------------------------------------
# Self-elevate to Administrator (required to change adapter settings)
# ---------------------------------------------------------------------------
$currentIdentity  = [Security.Principal.WindowsIdentity]::GetCurrent()
$currentPrincipal = New-Object Security.Principal.WindowsPrincipal($currentIdentity)
if (-not $currentPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "Administrator rights required. Relaunching elevated..." -ForegroundColor Yellow
    Start-Process powershell.exe -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    exit
}

$storageFilePath   = Join-Path $PSScriptRoot "saved_macs.json"
$networkClassPath  = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}'

# ---------------------------------------------------------------------------
# Storage
# ---------------------------------------------------------------------------
function Get-MacStorage {
    $storageData = $null
    if (Test-Path $storageFilePath) {
        try {
            $storageData = Get-Content -Path $storageFilePath -Raw | ConvertFrom-Json
        } catch {
            Write-Host "Storage file is corrupted. Backed it up as saved_macs.json.bak and starting fresh." -ForegroundColor Red
            Copy-Item -Path $storageFilePath -Destination "$storageFilePath.bak" -Force
        }
    }
    $savedAddressList = @()
    if ($storageData -and $storageData.SavedAddresses) {
        $savedAddressList = @($storageData.SavedAddresses)
    }
    return [PSCustomObject]@{ SavedAddresses = $savedAddressList }
}

function Save-MacStorage($storageData) {
    $storageData | ConvertTo-Json -Depth 5 | Set-Content -Path $storageFilePath -Encoding UTF8
}

function Add-SavedMac([string]$normalizedMac) {
    $storageData   = Get-MacStorage
    $existingEntry = $storageData.SavedAddresses | Where-Object { $_.MacAddress -eq $normalizedMac }
    if ($existingEntry) {
        $existingEntry.LastUsedOn = (Get-Date -Format 'yyyy-MM-dd HH:mm')
        Save-MacStorage $storageData
        Write-Host "MAC already in saved list (label: $($existingEntry.Label))." -ForegroundColor DarkGray
        return
    }
    $entryLabel = Read-Host "Label for this MAC (Enter to skip)"
    if ([string]::IsNullOrWhiteSpace($entryLabel)) { $entryLabel = "-" }
    $storageData.SavedAddresses += [PSCustomObject]@{
        Label      = $entryLabel.Trim()
        MacAddress = $normalizedMac
        AddedOn    = (Get-Date -Format 'yyyy-MM-dd HH:mm')
        LastUsedOn = (Get-Date -Format 'yyyy-MM-dd HH:mm')
    }
    Save-MacStorage $storageData
    Write-Host "Saved for later use." -ForegroundColor Green
}

function Show-SavedMacs {
    $storageData = Get-MacStorage
    if ($storageData.SavedAddresses.Count -eq 0) {
        Write-Host "No saved MAC addresses yet." -ForegroundColor DarkGray
        return @()
    }
    Write-Host ""
    Write-Host ("{0,4}  {1,-24} {2,-18} {3}" -f "#", "Label", "MAC", "Last used") -ForegroundColor Cyan
    for ($entryIndex = 0; $entryIndex -lt $storageData.SavedAddresses.Count; $entryIndex++) {
        $savedEntry = $storageData.SavedAddresses[$entryIndex]
        Write-Host ("{0,4}  {1,-24} {2,-18} {3}" -f ($entryIndex + 1), $savedEntry.Label, (Format-MacForDisplay $savedEntry.MacAddress), $savedEntry.LastUsedOn)
    }
    return $storageData.SavedAddresses
}

# ---------------------------------------------------------------------------
# MAC helpers
# ---------------------------------------------------------------------------
function ConvertTo-NormalizedMac([string]$rawMacInput) {
    $cleanedMac = ($rawMacInput -replace '[\s:\-\.]', '').ToUpper()
    if ($cleanedMac -notmatch '^[0-9A-F]{12}$') { return $null }
    return $cleanedMac
}

function Format-MacForDisplay([string]$normalizedMac) {
    return (($normalizedMac -split '(..)' | Where-Object { $_ }) -join '-')
}

function New-RandomMac {
    $randomBytes = New-Object byte[] 6
    (New-Object System.Random).NextBytes($randomBytes)
    # Unicast + locally administered (2nd hex digit = 2, 6, A or E) -> works on Wi-Fi too
    $randomBytes[0] = ($randomBytes[0] -band 0xFC) -bor 0x02
    return (($randomBytes | ForEach-Object { $_.ToString('X2') }) -join '')
}

function Test-IsWirelessAdapter($selectedAdapter) {
    return ($selectedAdapter.PhysicalMediaType -match '802\.11') -or
           ($selectedAdapter.InterfaceDescription -match 'Wi-?Fi|Wireless|WLAN|802\.11')
}

function Confirm-MacForAdapter([string]$normalizedMac, $selectedAdapter) {
    $firstOctet = [Convert]::ToByte($normalizedMac.Substring(0, 2), 16)

    if ($firstOctet -band 0x01) {
        Write-Host "Invalid: this is a multicast address (2nd hex digit must be even)." -ForegroundColor Red
        return $null
    }

    if ((Test-IsWirelessAdapter $selectedAdapter) -and -not ($firstOctet -band 0x02)) {
        $fixedMac = (($firstOctet -bor 0x02).ToString('X2')) + $normalizedMac.Substring(2)
        Write-Host "Warning: Wi-Fi adapters on Windows usually ignore MACs whose 2nd hex digit isn't 2, 6, A or E." -ForegroundColor Yellow
        $fixAnswer = Read-Host "Use $(Format-MacForDisplay $fixedMac) instead? (Y/n)"
        if ($fixAnswer -notmatch '^[Nn]') { return $fixedMac }
    }
    return $normalizedMac
}

# ---------------------------------------------------------------------------
# Adapter operations
# ---------------------------------------------------------------------------
function Get-AdapterList {
    $adapterList = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Sort-Object Name)
    if ($adapterList.Count -eq 0) { $adapterList = @(Get-NetAdapter | Sort-Object Name) }
    return $adapterList
}

function Show-AdapterList($adapterList) {
    Write-Host ""
    Write-Host ("{0,4}  {1,-24} {2,-13} {3,-18} {4}" -f "#", "Name", "Status", "Current MAC", "Description") -ForegroundColor Cyan
    for ($adapterIndex = 0; $adapterIndex -lt $adapterList.Count; $adapterIndex++) {
        $adapter = $adapterList[$adapterIndex]
        Write-Host ("{0,4}  {1,-24} {2,-13} {3,-18} {4}" -f ($adapterIndex + 1), $adapter.Name, $adapter.Status, $adapter.MacAddress, $adapter.InterfaceDescription)
    }
}

function Get-AdapterRegistryPath($selectedAdapter) {
    foreach ($classSubKey in (Get-ChildItem -Path $networkClassPath -ErrorAction SilentlyContinue)) {
        $subKeyProperties = Get-ItemProperty -Path $classSubKey.PSPath -ErrorAction SilentlyContinue
        if ($subKeyProperties -and $subKeyProperties.NetCfgInstanceId -eq $selectedAdapter.InterfaceGuid) {
            return $classSubKey.PSPath
        }
    }
    return $null
}

function Get-AdapterByGuid([string]$interfaceGuid) {
    # InterfaceGuid stays the same even while a USB adapter re-enumerates
    return Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.InterfaceGuid -eq $interfaceGuid } | Select-Object -First 1
}

function Wait-ForAdapter([string]$interfaceGuid, [int]$timeoutSeconds = 15) {
    for ($elapsedSeconds = 0; $elapsedSeconds -lt $timeoutSeconds; $elapsedSeconds++) {
        $foundAdapter = Get-AdapterByGuid $interfaceGuid
        if ($foundAdapter) { return $foundAdapter }
        Start-Sleep -Seconds 1
    }
    return $null
}

function Restart-AdapterSafely($selectedAdapter) {
    $interfaceGuid  = $selectedAdapter.InterfaceGuid
    $currentAdapter = Wait-ForAdapter $interfaceGuid
    if (-not $currentAdapter) { return $false }

    if ($currentAdapter.Status -ne 'Disabled') {
        Disable-NetAdapter -Name $currentAdapter.Name -Confirm:$false -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
    }

    for ($attemptNumber = 1; $attemptNumber -le 5; $attemptNumber++) {
        $currentAdapter = Wait-ForAdapter $interfaceGuid
        if ($currentAdapter) {
            Enable-NetAdapter -Name $currentAdapter.Name -Confirm:$false -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 2
            $currentAdapter = Get-AdapterByGuid $interfaceGuid
            if ($currentAdapter -and $currentAdapter.Status -ne 'Disabled') { return $true }
        }
        Start-Sleep -Seconds 2
    }
    return $false
}

function Wait-ForMacChange([string]$interfaceGuid, [string]$expectedMac) {
    for ($attemptNumber = 1; $attemptNumber -le 15; $attemptNumber++) {
        $refreshedAdapter = Get-AdapterByGuid $interfaceGuid
        if ($refreshedAdapter -and (($refreshedAdapter.MacAddress -replace '-', '') -eq $expectedMac)) { return $true }
        Start-Sleep -Seconds 1
    }
    return $false
}

function Set-AdapterMac($selectedAdapter, [string]$normalizedMac) {
    Write-Host "Applying $(Format-MacForDisplay $normalizedMac) to '$($selectedAdapter.Name)'... (adapter will reconnect)" -ForegroundColor Yellow

    $adapterRegistryPath = Get-AdapterRegistryPath $selectedAdapter
    if (-not $adapterRegistryPath) {
        Write-Host "Failed: could not locate the adapter's registry key." -ForegroundColor Red
        return
    }
    if (-not (Test-Path (Join-Path $adapterRegistryPath 'Ndi\Params\NetworkAddress'))) {
        Write-Host "Note: driver doesn't advertise 'Network Address' support. Trying anyway..." -ForegroundColor DarkGray
    }

    try {
        Set-ItemProperty -Path $adapterRegistryPath -Name NetworkAddress -Value $normalizedMac -Type String -ErrorAction Stop
    } catch {
        Write-Host "Failed to write setting: $($_.Exception.Message)" -ForegroundColor Red
        return
    }

    if (-not (Restart-AdapterSafely $selectedAdapter)) {
        Write-Host "Setting saved, but the adapter didn't come back up. Replug it or run option [1]/[2] again." -ForegroundColor Red
        return
    }

    if (Wait-ForMacChange $selectedAdapter.InterfaceGuid $normalizedMac) {
        Write-Host "Success. New MAC: $(Format-MacForDisplay $normalizedMac)" -ForegroundColor Green
    } else {
        Write-Host "Setting was written, but the adapter is not reporting the new MAC." -ForegroundColor Red
        Write-Host "Driver likely ignores it (common on Wi-Fi). Try a MAC with 2nd digit 2/6/A/E, or replug/reboot." -ForegroundColor DarkGray
    }
}

function Restore-OriginalMac($selectedAdapter) {
    $adapterRegistryPath = Get-AdapterRegistryPath $selectedAdapter
    if (-not $adapterRegistryPath) {
        Write-Host "Could not locate the adapter's registry key." -ForegroundColor Red
        return
    }
    $currentOverride = (Get-ItemProperty -Path $adapterRegistryPath -ErrorAction SilentlyContinue).NetworkAddress
    if ([string]::IsNullOrEmpty($currentOverride)) {
        Write-Host "No custom MAC set; adapter is already using its hardware MAC." -ForegroundColor DarkGray
        return
    }
    Remove-ItemProperty -Path $adapterRegistryPath -Name NetworkAddress -ErrorAction SilentlyContinue
    Write-Host "Restarting adapter..." -ForegroundColor Yellow
    if (-not (Restart-AdapterSafely $selectedAdapter)) {
        Write-Host "Override removed, but the adapter didn't come back up. Replug it." -ForegroundColor Red
        return
    }
    $refreshedAdapter = Get-AdapterByGuid $selectedAdapter.InterfaceGuid
    Write-Host "Restored. Hardware MAC: $($refreshedAdapter.MacAddress)" -ForegroundColor Green
}

# ---------------------------------------------------------------------------
# Menus
# ---------------------------------------------------------------------------
function Read-MenuNumber([string]$promptText, [int]$maximumValue) {
    $userInput = Read-Host $promptText
    $parsedNumber = 0
    if ([int]::TryParse($userInput, [ref]$parsedNumber) -and $parsedNumber -ge 1 -and $parsedNumber -le $maximumValue) {
        return $parsedNumber
    }
    return $null
}

function Show-AdapterMenu($selectedAdapter) {
    while ($true) {
        $refreshedAdapter = Wait-ForAdapter $selectedAdapter.InterfaceGuid 5
        if ($refreshedAdapter) { $selectedAdapter = $refreshedAdapter }
        Write-Host ""
        Write-Host "=== $($selectedAdapter.Name) ===" -ForegroundColor Cyan
        Write-Host "  $($selectedAdapter.InterfaceDescription)"
        Write-Host "  Current MAC: $($selectedAdapter.MacAddress)   Status: $($selectedAdapter.Status)"
        Write-Host ""
        Write-Host "  [1] Enter a new MAC"
        Write-Host "  [2] Use a saved MAC"
        Write-Host "  [3] Generate a random MAC"
        Write-Host "  [4] Restore original (hardware) MAC"
        Write-Host "  [5] Delete a saved MAC"
        Write-Host "  [0] Back to adapter list"
        $menuChoice = Read-Host "Choose"

        switch ($menuChoice) {
            '1' {
                $rawMacInput   = Read-Host "New MAC (e.g. 02-1A-2B-3C-4D-5E, 02:1A:..., or 021A2B3C4D5E)"
                $normalizedMac = ConvertTo-NormalizedMac $rawMacInput
                if (-not $normalizedMac) { Write-Host "Invalid format. Need 12 hex digits." -ForegroundColor Red; continue }
                $normalizedMac = Confirm-MacForAdapter $normalizedMac $selectedAdapter
                if (-not $normalizedMac) { continue }
                Add-SavedMac $normalizedMac
                Set-AdapterMac $selectedAdapter $normalizedMac
            }
            '2' {
                $savedAddressList = @(Show-SavedMacs)
                if ($savedAddressList.Count -eq 0) { continue }
                $selectedNumber = Read-MenuNumber "Pick a saved MAC #" $savedAddressList.Count
                if (-not $selectedNumber) { Write-Host "Invalid selection." -ForegroundColor Red; continue }
                $normalizedMac = Confirm-MacForAdapter $savedAddressList[$selectedNumber - 1].MacAddress $selectedAdapter
                if (-not $normalizedMac) { continue }
                Add-SavedMac $normalizedMac
                Set-AdapterMac $selectedAdapter $normalizedMac
            }
            '3' {
                $randomMac = New-RandomMac
                Write-Host "Generated: $(Format-MacForDisplay $randomMac)"
                $applyAnswer = Read-Host "Apply it? (Y/n)"
                if ($applyAnswer -match '^[Nn]') { continue }
                Add-SavedMac $randomMac
                Set-AdapterMac $selectedAdapter $randomMac
            }
            '4' { Restore-OriginalMac $selectedAdapter }
            '5' {
                $savedAddressList = @(Show-SavedMacs)
                if ($savedAddressList.Count -eq 0) { continue }
                $selectedNumber = Read-MenuNumber "Delete saved MAC #" $savedAddressList.Count
                if (-not $selectedNumber) { Write-Host "Invalid selection." -ForegroundColor Red; continue }
                $storageData = Get-MacStorage
                $macToDelete = $savedAddressList[$selectedNumber - 1].MacAddress
                $storageData.SavedAddresses = @($storageData.SavedAddresses | Where-Object { $_.MacAddress -ne $macToDelete })
                Save-MacStorage $storageData
                Write-Host "Deleted $(Format-MacForDisplay $macToDelete)." -ForegroundColor Green
            }
            '0' { return }
            default { Write-Host "Invalid choice." -ForegroundColor Red }
        }
    }
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
while ($true) {
    Write-Host ""
    Write-Host "================ MAC Address Changer ================" -ForegroundColor Magenta
    $adapterList = @(Get-AdapterList)
    if ($adapterList.Count -eq 0) {
        Write-Host "No network adapters found." -ForegroundColor Red
        Read-Host "Press Enter to exit"
        break
    }
    Show-AdapterList $adapterList
    Write-Host ""
    $userInput = Read-Host "Select adapter # (Q to quit)"
    if ($userInput -match '^[Qq]$') { break }

    $parsedNumber = 0
    if ([int]::TryParse($userInput, [ref]$parsedNumber) -and $parsedNumber -ge 1 -and $parsedNumber -le $adapterList.Count) {
        Show-AdapterMenu $adapterList[$parsedNumber - 1]
    } else {
        Write-Host "Invalid selection." -ForegroundColor Red
    }
}