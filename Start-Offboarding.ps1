<#
.SYNOPSIS
    Offboards a Microsoft 365 / Entra ID user in a safe, logged order.

.DESCRIPTION
    Snapshot -> block sign-in -> revoke sessions -> mailbox (optional) -> groups -> licences -> device list.
    Writes a JSON log with everything it removed so the change can be reversed.
    Supports -WhatIf and asks for confirmation by default.

.EXAMPLE
    ./Start-Offboarding.ps1 -UserPrincipalName jdoe@contoso.com -ManagerUpn boss@contoso.com -ConvertToShared -WhatIf
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)][string]$UserPrincipalName,
    [string]$ManagerUpn,
    [switch]$ConvertToShared,
    [string]$AutoReplyMessage,
    [string]$LogFolder = (Join-Path $PSScriptRoot 'logs')
)

$ErrorActionPreference = 'Stop'
$needsExchange = $ConvertToShared -or $ManagerUpn -or $AutoReplyMessage

if (-not (Get-MgContext)) {
    Connect-MgGraph -NoWelcome -Scopes 'User.ReadWrite.All', 'GroupMember.ReadWrite.All', 'User.RevokeSessions.All',
        'LicenseAssignment.ReadWrite.All', 'DeviceManagementManagedDevices.Read.All'
}

$user = Get-MgUser -UserId $UserPrincipalName -Property 'id,displayName,userPrincipalName,accountEnabled,licenseAssignmentStates'
$log = [ordered]@{
    User      = $user.UserPrincipalName
    Started   = (Get-Date).ToString('o')
    Operator  = (Get-MgContext).Account
    Actions   = [System.Collections.Generic.List[string]]::new()
    Groups    = @()
    Skipped   = @()
    Licences  = @()
    Devices   = @()
}
function Add-LogAction([string]$Text) { $log.Actions.Add($Text); Write-Host "  - $Text" }

# 1. Snapshot
$memberOf = Get-MgUserMemberOf -UserId $user.Id -All | Where-Object { $_.AdditionalProperties.'@odata.type' -eq '#microsoft.graph.group' }
$groups = foreach ($g in $memberOf) {
    $p = $g.AdditionalProperties
    [pscustomobject]@{
        Id          = $g.Id
        Name        = $p.displayName
        Dynamic     = @($p.groupTypes) -contains 'DynamicMembership'
        Unified     = @($p.groupTypes) -contains 'Unified'
        MailEnabled = [bool]$p.mailEnabled
        Synced      = [bool]$p.onPremisesSyncEnabled
    }
}
$directSkus = @($user.LicenseAssignmentStates | Where-Object { -not $_.AssignedByGroup } | ForEach-Object SkuId | Select-Object -Unique)
$devices = Get-MgDeviceManagementManagedDevice -All -Filter "userPrincipalName eq '$($user.UserPrincipalName)'" |
    Select-Object DeviceName, OperatingSystem, SerialNumber, Id
$log.Devices = @($devices)

Write-Host "Offboarding $($user.DisplayName) <$($user.UserPrincipalName)>: $(@($groups).Count) groups, $($directSkus.Count) direct licences, $(@($devices).Count) devices"

if (-not $PSCmdlet.ShouldProcess($user.UserPrincipalName, 'Block sign-in, revoke sessions, remove groups and licences')) { return }

# 2. Block sign-in and revoke sessions
Update-MgUser -UserId $user.Id -AccountEnabled:$false
Add-LogAction 'Blocked sign-in'
Revoke-MgUserSignInSession -UserId $user.Id | Out-Null
Add-LogAction 'Revoked sessions and refresh tokens'

# 3. Mailbox
$keepLicence = $false
if ($needsExchange) {
    if (-not (Get-ConnectionInformation -ErrorAction SilentlyContinue)) { Connect-ExchangeOnline -ShowBanner:$false }
    if ($ConvertToShared) {
        $stats = Get-EXOMailboxStatistics -Identity $user.UserPrincipalName
        $bytes = [int64]([regex]::Match([string]$stats.TotalItemSize, '\(([\d,]+) bytes\)').Groups[1].Value -replace ',', '')
        Set-Mailbox -Identity $user.UserPrincipalName -Type Shared
        Add-LogAction ("Converted mailbox to shared ({0:N1} GB)" -f ($bytes / 1GB))
        if ($bytes -gt 49GB) {
            $keepLicence = $true
            Write-Warning 'Shared mailbox is over 50 GB, so it still needs a licence. Licences were kept.'
        }
    }
    if ($ManagerUpn) {
        Add-MailboxPermission -Identity $user.UserPrincipalName -User $ManagerUpn -AccessRights FullAccess -InheritanceType All -AutoMapping $true | Out-Null
        Add-LogAction "Gave $ManagerUpn Full Access to the mailbox"
    }
    if ($AutoReplyMessage) {
        Set-MailboxAutoReplyConfiguration -Identity $user.UserPrincipalName -AutoReplyState Enabled `
            -InternalMessage $AutoReplyMessage -ExternalMessage $AutoReplyMessage -ExternalAudience All
        Add-LogAction 'Set automatic reply'
    }
}

# 4. Groups
foreach ($g in $groups) {
    if ($g.Dynamic -or $g.Synced) {
        $log.Skipped += "$($g.Name) ($(if ($g.Dynamic) { 'dynamic' } else { 'synced from on-prem' }))"
        continue
    }
    try {
        if ($g.MailEnabled -and -not $g.Unified) {
            if (-not (Get-ConnectionInformation -ErrorAction SilentlyContinue)) { Connect-ExchangeOnline -ShowBanner:$false }
            Remove-DistributionGroupMember -Identity $g.Id -Member $user.UserPrincipalName -BypassSecurityGroupManagerCheck -Confirm:$false
        } else {
            Remove-MgGroupMemberByRef -GroupId $g.Id -DirectoryObjectId $user.Id
        }
        $log.Groups += $g
    } catch {
        $log.Skipped += "$($g.Name) (error: $($_.Exception.Message))"
    }
}
Add-LogAction "Removed from $(@($log.Groups).Count) groups; skipped $(@($log.Skipped).Count)"

# 5. Licences
if ($directSkus -and -not $keepLicence) {
    Set-MgUserLicense -UserId $user.Id -AddLicenses @() -RemoveLicenses $directSkus | Out-Null
    $log.Licences = $directSkus
    Add-LogAction "Removed $($directSkus.Count) directly assigned licences"
}

# 6. Devices: list only
if ($devices) {
    Write-Host "`nIntune devices to retire or wipe by hand:"
    $devices | Format-Table DeviceName, OperatingSystem, SerialNumber -AutoSize | Out-Host
}

# Log
New-Item -ItemType Directory -Force -Path $LogFolder | Out-Null
$log.Finished = (Get-Date).ToString('o')
$logPath = Join-Path $LogFolder ("offboard-{0}-{1:yyyyMMdd-HHmm}.json" -f ($user.UserPrincipalName -replace '@.*'), (Get-Date))
$log | ConvertTo-Json -Depth 5 | Set-Content -Path $logPath -Encoding utf8
Write-Host "`nDone. Log: $logPath"
if ($log.Skipped) { Write-Warning ("Review skipped groups: " + ($log.Skipped -join '; ')) }
