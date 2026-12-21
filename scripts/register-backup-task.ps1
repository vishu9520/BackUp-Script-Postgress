<#
.SYNOPSIS
    Registers a daily Windows Scheduled Task to run scripts\backup.ps1.
#>
[CmdletBinding()]
param(
    [string]$TaskName = "EnkreateNeonDailyBackup",
    [string]$Time = "02:00"
)

$ErrorActionPreference = "Stop"

$backupScript = Join-Path $PSScriptRoot "backup.ps1"
if (-not (Test-Path -LiteralPath $backupScript)) {
    throw "Backup script not found at $backupScript"
}

$action = New-ScheduledTaskAction `
    -Execute "powershell.exe" `
    -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$backupScript`""

$trigger = New-ScheduledTaskTrigger -Daily -At $Time

$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable

Register-ScheduledTask `
    -TaskName $TaskName `
    -Action $action `
    -Trigger $trigger `
    -Settings $settings `
    -Description "Daily Neon PostgreSQL backup with 5-day sliding window retention." `
    -Force

Write-Host "Scheduled task '$TaskName' registered to run daily at $Time."
