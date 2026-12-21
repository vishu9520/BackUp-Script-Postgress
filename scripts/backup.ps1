<#
.SYNOPSIS
    Daily PostgreSQL backup script for Neon with a 5-backup sliding window.
.DESCRIPTION
    Pulls a compressed custom-format backup from Neon using DATABASE_URL_UNPOOLED
    (or DATABASE_URL) in .env.local. Only after the new backup succeeds and is
    verified non-empty are backups beyond the newest 5 deleted. If a backup fails,
    all existing backups are preserved.
#>
[CmdletBinding()]
param(
    [string]$EnvFile = "",
    [string]$BackupDir = "D:\Enkreate\EnkreateBackupPostgress",
    [int]$KeepCount = 5,
    [string]$PgDumpPath = "",
    [string]$PgRestorePath = ""
)

$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($EnvFile)) {
    $EnvFile = Join-Path (Split-Path -Parent $PSScriptRoot) ".env.local"
}

if ($KeepCount -lt 1) {
    throw "KeepCount must be at least 1."
}

if (-not (Test-Path -LiteralPath $BackupDir)) {
    New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
}

$LogFile = Join-Path $BackupDir "backup.log"

function Write-BackupLog {
    param(
        [string]$Level,
        [string]$Message
    )
    $entry = "[{0}] [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Message
    Add-Content -LiteralPath $LogFile -Value $entry -Encoding UTF8
    if ($Level -eq "ERROR") {
        [Console]::Error.WriteLine($entry)
    } else {
        Write-Host $entry
    }
}

function Get-EnvValue {
    param(
        [string]$Path,
        [string[]]$Keys
    )
    foreach ($key in $Keys) {
        $envVal = [Environment]::GetEnvironmentVariable($key)
        if (-not [string]::IsNullOrWhiteSpace($envVal)) {
            return $envVal
        }
    }

    if (-not (Test-Path -LiteralPath $Path)) {
        return $null
    }

    $map = @{}
    foreach ($rawLine in Get-Content -LiteralPath $Path -Encoding UTF8) {
        $line = $rawLine.Trim()
        if ([string]::IsNullOrWhiteSpace($line) -or $line.StartsWith("#")) {
            continue
        }
        $eqIndex = $line.IndexOf("=")
        if ($eqIndex -lt 1) {
            continue
        }
        $k = $line.Substring(0, $eqIndex).Trim()
        $v = $line.Substring($eqIndex + 1).Trim()
        if (($v.StartsWith('"') -and $v.EndsWith('"')) -or ($v.StartsWith("'") -and $v.EndsWith("'"))) {
            if ($v.Length -ge 2) {
                $v = $v.Substring(1, $v.Length - 2)
            }
        }
        $map[$k] = $v
    }

    foreach ($key in $Keys) {
        if ($map.ContainsKey($key) -and -not [string]::IsNullOrWhiteSpace($map[$key])) {
            return $map[$key]
        }
    }
    return $null
}

function Resolve-PgBinary {
    param(
        [string]$ExplicitPath,
        [string]$BinaryName
    )
    if (-not [string]::IsNullOrWhiteSpace($ExplicitPath)) {
        if (Test-Path -LiteralPath $ExplicitPath) {
            return $ExplicitPath
        }
        throw "$BinaryName not found at explicit path: $ExplicitPath"
    }

    $cmd = Get-Command $BinaryName -ErrorAction SilentlyContinue
    if ($cmd) {
        return $cmd.Source
    }

    $pgRoot = "C:\Program Files\PostgreSQL"
    if (Test-Path -LiteralPath $pgRoot) {
        $candidates = Get-ChildItem -Path $pgRoot -Directory -ErrorAction SilentlyContinue |
            Sort-Object Name -Descending |
            ForEach-Object { Join-Path $_.FullName "bin\$BinaryName" } |
            Where-Object { Test-Path -LiteralPath $_ }
        if ($candidates) {
            return ($candidates | Select-Object -First 1)
        }
    }

    return $null
}

$timestamp = Get-Date -Format "yyyy-MM-dd_HHmmss"
$tempFile = Join-Path $BackupDir ".tmp_neondb_$timestamp.dump"
$finalFile = Join-Path $BackupDir "neondb_$timestamp.dump"

try {
    $connStr = Get-EnvValue -Path $EnvFile -Keys @("DATABASE_URL_UNPOOLED", "DATABASE_URL")
    if ([string]::IsNullOrWhiteSpace($connStr)) {
        throw "DATABASE_URL_UNPOOLED or DATABASE_URL not found in '$EnvFile' or environment."
    }

    $pgDump = Resolve-PgBinary -ExplicitPath $PgDumpPath -BinaryName "pg_dump.exe"
    if (-not $pgDump) {
        throw "pg_dump.exe was not found in PATH or C:\Program Files\PostgreSQL\*\bin. Install PostgreSQL client tools and retry."
    }

    $pgRestore = Resolve-PgBinary -ExplicitPath $PgRestorePath -BinaryName "pg_restore.exe"

    # If system DNS fails to resolve the Neon endpoint (e.g. ISP DNS issue), fall back to 8.8.8.8 via PGHOSTADDR
    $prevPgHostAddr = [Environment]::GetEnvironmentVariable("PGHOSTADDR")
    $dbUri = $null
    try { $dbUri = [System.Uri]$connStr } catch { $dbUri = $null }
    if ($dbUri -and -not [string]::IsNullOrWhiteSpace($dbUri.Host)) {
        try {
            $null = [System.Net.Dns]::GetHostAddresses($dbUri.Host)
        } catch {
            $resolved = Resolve-DnsName -Name $dbUri.Host -Server "8.8.8.8" -Type A -ErrorAction SilentlyContinue |
                Where-Object { $_.QueryType -eq "A" -and $_.IPAddress } |
                Select-Object -First 1 -ExpandProperty IPAddress
            if ($resolved) {
                $env:PGHOSTADDR = $resolved
                Write-BackupLog -Level "INFO" -Message "System DNS failed for $($dbUri.Host); using fallback DNS IP via PGHOSTADDR."
            }
        }
    }

    Write-BackupLog -Level "INFO" -Message "Starting backup to $finalFile"

    $dumpArgs = @(
        "--format=custom",
        "--no-owner",
        "--no-acl",
        "--file=$tempFile",
        "--dbname=$connStr"
    )

    try {
        & $pgDump @dumpArgs
    } finally {
        if ($null -eq $prevPgHostAddr) {
            Remove-Item Env:PGHOSTADDR -ErrorAction SilentlyContinue
        } else {
            $env:PGHOSTADDR = $prevPgHostAddr
        }
    }
    if ($LASTEXITCODE -ne 0) {
        throw "pg_dump exited with code $LASTEXITCODE."
    }

    if (-not (Test-Path -LiteralPath $tempFile)) {
        throw "Backup output file was not created."
    }

    $fileInfo = Get-Item -LiteralPath $tempFile
    if ($fileInfo.Length -le 0) {
        throw "Backup output file is empty (0 bytes)."
    }

    if ($pgRestore) {
        & $pgRestore --list $tempFile | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "pg_restore --list verification failed with exit code $LASTEXITCODE."
        }
    }

    Move-Item -LiteralPath $tempFile -Destination $finalFile -Force
    Write-BackupLog -Level "INFO" -Message "Backup verified and saved ($($fileInfo.Length) bytes): $finalFile"

    # Enforce sliding window ONLY after the new backup succeeds and is verified.
    $allBackups = Get-ChildItem -LiteralPath $BackupDir -Filter "neondb_*.dump" -File |
        Sort-Object Name -Descending

    $toDelete = $allBackups | Select-Object -Skip $KeepCount
    foreach ($old in $toDelete) {
        Remove-Item -LiteralPath $old.FullName -Force
        Write-BackupLog -Level "INFO" -Message "Pruned old backup outside $KeepCount-backup window: $($old.Name)"
    }

    $retainedCount = @($allBackups | Select-Object -First $KeepCount).Count
    Write-BackupLog -Level "INFO" -Message "Backup complete. Retained $retainedCount of max $KeepCount backups."
    exit 0
}
catch {
    if (Test-Path -LiteralPath $tempFile) {
        Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue
    }
    Write-BackupLog -Level "ERROR" -Message "Backup failed: $($_.Exception.Message). Existing backups were NOT deleted."
    exit 1
}
