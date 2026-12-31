# =====================================================================
# GoogleUnlimited - Portable Google Photos Auto-Sync & Real-Time Watcher
# Runs on ANY Windows PC (PS 5.1 and PS 7+), zero hardcoded paths
# Self-contained SQLite engine with cross-platform deduplication
# =====================================================================
param(
    [string[]]$WatchDirs = @(),
    [string]$Account = "",
    [switch]$ForceResync,
    [switch]$StatusOnly,
    [switch]$ShowLogs,
    [switch]$EnableStartup,
    [switch]$DisableStartup,
    [switch]$StopWatcher,
    [switch]$CheckRunning,
    [switch]$ManageDirs,
    [string]$AddWatchDir = "",
    [string]$RemoveWatchDir = "",
    [switch]$ResetWatchDirs,
    [switch]$ListWatchDirs,
    [switch]$UpdateApp,
    [string]$Album = ""
)
$ErrorActionPreference = "Stop"

# ---------------------------------------------------------------------
# 1. ENVIRONMENT & BASE PATHS
# ---------------------------------------------------------------------
$script:BASE = $PSScriptRoot
if (-not $script:BASE) {
    $script:BASE = Split-Path -Parent $MyInvocation.MyCommand.Path
}
if (-not $script:BASE) {
    $script:BASE = (Get-Location).Path
}

$script:DB = Join-Path $script:BASE "gphotos.db"

# Live heartbeat file. The upload queue only exists in the watcher's memory,
# so a separate process cannot see it. The running watcher therefore mirrors
# its state here (which file is being uploaded right now, how far the current
# scan pass got, which phase it is in) for QueueStatus.ps1 to read.
$script:STATE_FILE = Join-Path $script:BASE "watcher_state.json"
$script:stateStartedAt = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
$script:stateTotal = 0
$script:stateIndex = 0

# Writes (merges) the heartbeat file. Only the fields passed in are replaced,
# so a light heartbeat never wipes the current-file info written by the
# uploader itself.
function Write-WatcherState {
    param([hashtable]$Fields = @{})
    try {
        $state = [ordered]@{}
        if ([System.IO.File]::Exists($script:STATE_FILE)) {
            try {
                $existing = [System.IO.File]::ReadAllText($script:STATE_FILE) | ConvertFrom-Json
                if ($existing) {
                    foreach ($prop in $existing.PSObject.Properties) { $state[$prop.Name] = $prop.Value }
                }
            } catch {}
        }
        $state["pid"]            = $PID
        $state["started_at"]     = $script:stateStartedAt
        $state["updated_at"]     = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        foreach ($key in $Fields.Keys) { $state[$key] = $Fields[$key] }
        [System.IO.File]::WriteAllText($script:STATE_FILE, ($state | ConvertTo-Json -Compress))
    } catch {}
}

# Discover gotohp-cli executable
$script:GOTOHP = $null
$binCandidates = @(
    "gotohp-cli-custom.exe",
    "gotohp-cli-x64.exe",
    "gotohp-cli.exe",
    "gotohp-x64.exe",
    "gotohp.exe"
)

foreach ($cand in $binCandidates) {
    $testPath = Join-Path $script:BASE $cand
    if ([System.IO.File]::Exists($testPath)) {
        $script:GOTOHP = $testPath
        break
    }
}

if (-not $script:GOTOHP) {
    foreach ($cand in $binCandidates) {
        $baseName = [System.IO.Path]::GetFileNameWithoutExtension($cand)
        $pathCmd = Get-Command $baseName -ErrorAction SilentlyContinue
        if ($pathCmd) {
            $script:GOTOHP = $pathCmd.Source
            break
        }
    }
}

function Get-FileHashSafe([string]$path) {
    try {
        if (-not [System.IO.File]::Exists($path)) { return "" }
        $sha = [System.Security.Cryptography.SHA256]::Create()
        $stream = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $bytes = $sha.ComputeHash($stream)
            return [System.BitConverter]::ToString($bytes).Replace("-", "").ToLower()
        } finally {
            $stream.Dispose()
            $sha.Dispose()
        }
    } catch {
        return ""
    }
}

function Assert-BinaryIntegrity([string]$binPath) {
    if (-not [System.IO.File]::Exists($binPath)) { return }
    $trustedHashes = @{
        "gotohp-cli-custom.exe"      = "96ec8ac92911e4551a53f6cd156245af9924cd5c3708a40ea0a6b155018a09dd"
        "gotohp-cli-x64.exe"         = "c272a285a03aeea02a909f0b74d36f84c4a29c235c8dee47f7de75c83f15d2b1"
        "gotohp-x64.exe"             = "5c3f757b9e6b2ffd83934b59274136cf4e67c000265e2eaaa4f34dca6a821088"
        "gotohp-cli_amd64"           = "945021d5dbc36a96f53121eb4f907ace39d9457cea1b43107ed1986441b29030"
        "gotohp-cli-macos-universal" = "d697e23c648881cf5e7db7b93f815f6d3dcbd9d7718a40d0edffee90456b0557"
    }
    $binName = [System.IO.Path]::GetFileName($binPath).ToLower()
    if ($trustedHashes.ContainsKey($binName)) {
        $expected = $trustedHashes[$binName]
        $actual = Get-FileHashSafe $binPath
        if ($actual -ne $expected) {
            Write-Host "CRITICAL: Binary integrity verification failed for $binName!" -ForegroundColor Red
            Write-Host "  Expected SHA-256: $expected" -ForegroundColor Red
            Write-Host "  Actual SHA-256:   $actual" -ForegroundColor Red
            throw "Binary integrity verification failed for $binName. Possible file tampering or corruption."
        }
    }
}

if ($script:GOTOHP) {
    Assert-BinaryIntegrity $script:GOTOHP
}

function Protect-FileAcl([string]$filePath) {
    if (-not [System.IO.File]::Exists($filePath)) { return }
    try {
        $acl = New-Object System.Security.AccessControl.FileSecurity
        $acl.SetAccessRuleProtection($true, $false) # Disable inheritance, purge inherited permissions
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
            [System.Security.Principal.WindowsIdentity]::GetCurrent().User,
            [System.Security.AccessControl.FileSystemRights]::FullControl,
            [System.Security.AccessControl.AccessControlType]::Allow
        )
        $acl.AddAccessRule($rule)
        Set-Acl -LiteralPath $filePath -AclObject $acl
    } catch {
        # Gracefully handle filesystems without Windows ACL support (e.g. FAT32/exFAT)
    }
}

# Discover portable configuration
$script:CONFIG_ARGS = @()
$portableConfig = Join-Path $script:BASE "gotohp.config"
if ([System.IO.File]::Exists($portableConfig)) {
    $script:CONFIG_ARGS = @("--config", $portableConfig)
    Protect-FileAcl $portableConfig
}

# The identity profile describes the emulated device on the wire.
# Keep it owner-only, exactly like the credentials file.
$identityProfile = Join-Path $script:BASE "identity.profile"
if ([System.IO.File]::Exists($identityProfile)) {
    Protect-FileAcl $identityProfile
}

# Proxy discovery.
#
# The CLI only reads credentials from the config file; the proxy must be
# passed as a flag. A background watcher started from the shell or the
# Startup folder does not inherit the interactive shell's proxy environment
# variables, so the proxy is resolved here and handed to every CLI call.
# Precedence: explicit GOTOHP_PROXY env var > gotohp.config "proxy" >
# HTTPS_PROXY / HTTP_PROXY environment variables.
$script:PROXY_ARGS = @()
$script:PROXY_URL = ""
try {
    $proxyFromEnv = ""
    foreach ($envName in @("GOTOHP_PROXY", "HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy")) {
        $v = [Environment]::GetEnvironmentVariable($envName)
        if (-not [string]::IsNullOrWhiteSpace($v)) { $proxyFromEnv = $v.Trim(); break }
    }

    $proxyFromConfig = ""
    if ([System.IO.File]::Exists($portableConfig)) {
        try {
            $cfgText = Get-Content $portableConfig -Raw -ErrorAction SilentlyContinue
            # The CLI rewrites gotohp.config itself and writes the value
            # unquoted ("proxy: http://..."), so a quoted-only pattern would
            # silently miss it and leave the watcher without a proxy.
            if ($cfgText -match '(?m)^\s*proxy:\s*"?([^"''\r\n]*?)"?\s*$') {
                $proxyFromConfig = $matches[1].Trim()
            }
        } catch {}
    }

    $proxyCandidate = ""
    $explicit = [Environment]::GetEnvironmentVariable("GOTOHP_PROXY")
    if (-not [string]::IsNullOrWhiteSpace($explicit)) {
        $proxyCandidate = $explicit.Trim()
    } elseif (-not [string]::IsNullOrWhiteSpace($proxyFromConfig)) {
        $proxyCandidate = $proxyFromConfig
    } else {
        $proxyCandidate = $proxyFromEnv
    }

    if (-not [string]::IsNullOrWhiteSpace($proxyCandidate)) {
        if ($proxyCandidate -notmatch '^[a-zA-Z][a-zA-Z0-9+.-]*://') {
            $proxyCandidate = "http://$proxyCandidate"
        }
        $script:PROXY_URL = $proxyCandidate
        $script:PROXY_ARGS = @("--proxy", $script:PROXY_URL)
    }
} catch {
    $script:PROXY_ARGS = @()
}

# ---------------------------------------------------------------------
# 2. APPLICATION UPDATER (SEC-PRESERVE-CONFIGS)
# ---------------------------------------------------------------------
function Update-Application {
    Write-Host ""
    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host "  *  Google Unlimited Photos - Application Updater"        -ForegroundColor Green
    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host "Target directory: $script:BASE" -ForegroundColor Gray

    # 1. Protect and back up user configuration files
    $backupDir = Join-Path ([System.IO.Path]::GetTempPath()) ("gotohp_update_backup_" + [System.Guid]::NewGuid().ToString("N"))
    [System.IO.Directory]::CreateDirectory($backupDir) | Out-Null
    Write-Host "[1/3] Backing up local configuration and database..." -ForegroundColor Yellow

    $protectedFiles = @("gotohp.config", "watch_dirs.txt", "gphotos.db", "gphotos.db-wal", "gphotos.db-shm", ".env")
    $backedUpCount = 0
    foreach ($fn in $protectedFiles) {
        $sourcePath = Join-Path $script:BASE $fn
        if ([System.IO.File]::Exists($sourcePath)) {
            $destPath = Join-Path $backupDir $fn
            [System.IO.File]::Copy($sourcePath, $destPath, $true)
            $backedUpCount++
        }
    }
    Write-Host "      [OK] Backed up $backedUpCount configuration/database file(s) to temp safe storage." -ForegroundColor Green

    # 2. Check update method: Git repository vs direct archive
    $gitDir = Join-Path $script:BASE ".git"
    $hasGit = (Test-Path $gitDir) -and (Get-Command git -ErrorAction SilentlyContinue)

    $updateSucceeded = $false

    if ($hasGit) {
        Write-Host "[2/3] Checking for updates via Git..." -ForegroundColor Yellow
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        $stashed = $false
        try {
            Push-Location $script:BASE
            $currentBranch = ((& git rev-parse --abbrev-ref HEAD 2>$null) | Out-String).Trim()
            if (-not $currentBranch -or $currentBranch -eq "HEAD") { $currentBranch = "main" }

            # Stash any local uncommitted script modifications
            $stashOutput = ((& git stash 2>$null) | Out-String)
            if ($stashOutput -match "Saved working directory") {
                $stashed = $true
            }

            $null = (& git fetch origin $currentBranch 2>$null)
            
            $localRev = ((& git rev-parse HEAD 2>$null) | Out-String).Trim()
            $remoteRev = ((& git rev-parse "origin/$currentBranch" 2>$null) | Out-String).Trim()

            if ($localRev -and $remoteRev -and ($localRev -eq $remoteRev)) {
                $shortRev = if ($localRev.Length -ge 7) { $localRev.Substring(0, 7) } else { $localRev }
                Write-Host "      [OK] Application is already up-to-date! Current commit: $shortRev" -ForegroundColor Green
                $updateSucceeded = $true
            } else {
                $shortLocal = if ($localRev.Length -ge 7) { $localRev.Substring(0, 7) } else { $localRev }
                $shortRemote = if ($remoteRev.Length -ge 7) { $remoteRev.Substring(0, 7) } else { $remoteRev }
                Write-Host "      New version found! Updating branch $currentBranch from $shortLocal to $shortRemote..." -ForegroundColor Cyan
                $pullOutput = ((& git pull --ff-only origin $currentBranch 2>$null) | Out-String)
                if ($LASTEXITCODE -ne 0) {
                    Write-Host "      Fast-forward failed, attempting rebase..." -ForegroundColor Yellow
                    $pullOutput = ((& git pull --rebase origin $currentBranch 2>$null) | Out-String)
                }
                if ($LASTEXITCODE -eq 0) {
                    Write-Host "      [OK] Git update completed successfully!" -ForegroundColor Green
                    $updateSucceeded = $true
                } else {
                    Write-Host "      [!] Git pull encountered conflicts: $pullOutput" -ForegroundColor Red
                }
            }
        } catch {
            Write-Host "      [!] Git update error: $_" -ForegroundColor Red
        } finally {
            if ($stashed) {
                & git stash pop 2>$null | Out-Null
            }
            if ((Get-Location).Path -ne $script:BASE) { Pop-Location }
            $ErrorActionPreference = $prevEap
        }
    }

    if (-not $updateSucceeded -and -not $hasGit) {
        Write-Host "[2/3] Standalone mode (non-git). Fetching latest scripts from GitHub..." -ForegroundColor Yellow
        $scriptFiles = @("WatchAndUpload.ps1", "GoogleUnlimited.bat", "google-unlimited.sh")
        $baseUrl = "https://raw.githubusercontent.com/shishir0x/GoogleUnlimited/main"
        
        $downloadSuccess = $true
        foreach ($sfile in $scriptFiles) {
            $url = "$baseUrl/$sfile"
            $tempFile = Join-Path $script:BASE "$sfile.new"
            $targetFile = Join-Path $script:BASE $sfile
            try {
                Invoke-WebRequest -Uri $url -OutFile $tempFile -UseBasicParsing -TimeoutSec 15
                if ((Get-Item $tempFile).Length -gt 100) {
                    Move-Item -LiteralPath $tempFile -Destination $targetFile -Force
                    Write-Host "      [OK] Updated $sfile" -ForegroundColor Green
                } else {
                    Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue
                    $downloadSuccess = $false
                }
            } catch {
                Write-Host "      [!] Could not update $sfile - $_" -ForegroundColor DarkYellow
                $downloadSuccess = $false
                if (Test-Path $tempFile) { Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue }
            }
        }
        if ($downloadSuccess) {
            $updateSucceeded = $true
        }
    }

    # 3. Safeguard and verify configuration files
    Write-Host "[3/3] Verifying configuration files and database..." -ForegroundColor Yellow
    foreach ($fn in $protectedFiles) {
        $sourceBackup = Join-Path $backupDir $fn
        $targetFile = Join-Path $script:BASE $fn
        if ([System.IO.File]::Exists($sourceBackup)) {
            if (-not [System.IO.File]::Exists($targetFile)) {
                [System.IO.File]::Copy($sourceBackup, $targetFile, $true)
                Write-Host "      [RESTORED] Restored $fn from pre-update backup." -ForegroundColor Green
            }
            Protect-FileAcl $targetFile
        }
    }

    try {
        [System.IO.Directory]::Delete($backupDir, $true)
    } catch {}

    Write-Host ""
    if ($updateSucceeded) {
        Write-Host "==========================================================" -ForegroundColor Cyan
        Write-Host "  *  Application is ready to run with latest updates!"       -ForegroundColor Green
        Write-Host "     Configuration & upload history database preserved."   -ForegroundColor Green
        Write-Host "==========================================================" -ForegroundColor Cyan
    } else {
        Write-Host "[WARN] Update could not complete automatically. Your configurations remain intact." -ForegroundColor Yellow
    }
}

if ($UpdateApp) {
    Update-Application
    exit 0
}

# ---------------------------------------------------------------------
# 2. QUICK CLI ACTIONS (No database, lock, or directory scanning needed)
# ---------------------------------------------------------------------
if ($CheckRunning) {
    $cleanBase = $script:BASE.ToLower().Replace("\", "_").Replace(":", "").Replace(" ", "_")
    $script:instanceMutexName = "Local\GoogleUnlimited_Watcher_" + $cleanBase
    $isRunning = $false
    try {
        $testMutex = [System.Threading.Mutex]::OpenExisting($script:instanceMutexName)
        if ($testMutex) {
            $testMutex.Dispose()
            $isRunning = $true
        }
    } catch {
        $isRunning = $false
    }
    if ($isRunning) {
        Write-Host "RUNNING"
        exit 0
    } else {
        Write-Host "STOPPED"
        exit 1
    }
}

if ($StopWatcher) {
    Write-Host "Stopping Google Photos background watcher..." -ForegroundColor Cyan
    $currentPid = $PID
    $stopped = 0
    Get-CimInstance Win32_Process | Where-Object {
        $_.ProcessId -ne $currentPid -and
        $_.CommandLine -and
        ($_.CommandLine -like "*WatchAndUpload.ps1*")
    } | ForEach-Object {
        Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
        Write-Host "[OK] Stopped watcher (PID $($_.ProcessId))" -ForegroundColor Green
        $stopped++
    }

    # The watcher spawns the upload engine as a child process. Killing only
    # the watcher leaves that child running, still holding the upload session
    # and a proxy connection. Clean up the engines of this installation.
    $childStopped = 0
    Get-CimInstance Win32_Process | Where-Object {
        $_.ProcessId -ne $currentPid -and
        $_.Name -and
        ($_.Name -like "gotohp*.exe") -and
        $_.CommandLine -and
        ($_.CommandLine -like "*$($script:BASE)*")
    } | ForEach-Object {
        Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
        Write-Host "[OK] Stopped upload engine (PID $($_.ProcessId))" -ForegroundColor Green
        $childStopped++
    }
    if ($childStopped -gt 0) {
        Write-Host "Orphaned upload processes have been stopped." -ForegroundColor Green
    }
    if ($stopped -gt 0) {
        Write-Host "All background watcher instances have been stopped." -ForegroundColor Green
    } else {
        Write-Host "No active background watcher instances found running." -ForegroundColor Yellow
    }
    return
}

if ($EnableStartup) {
    $startupFolder = [Environment]::GetFolderPath([Environment+SpecialFolder]::Startup)
    $shortcutPath = Join-Path $startupFolder "GoogleUnlimited.lnk"

    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host "  *  Windows Startup Configuration"                          -ForegroundColor Green
    Write-Host "==========================================================" -ForegroundColor Cyan

    if ([System.IO.File]::Exists($shortcutPath)) {
        Write-Host ""
        Write-Host "[INFO] Auto-start on boot is ALREADY ENABLED." -ForegroundColor Yellow
        Write-Host "       Shortcut: $shortcutPath" -ForegroundColor Gray
        Write-Host "       Only one startup entry can be added. It is already set to run on Windows boot." -ForegroundColor Gray
        Write-Host "       (To remove it, select option [6] Disable Auto-Start)" -ForegroundColor Cyan
        Write-Host ""
        return
    }

    Write-Host "Setting up Google Photos Auto-Sync to run on Windows startup..." -ForegroundColor Cyan
    $scriptFile = Join-Path $script:BASE "WatchAndUpload.ps1"
    if (-not [System.IO.File]::Exists($scriptFile)) {
        Write-Host "[ERROR] Could not find $scriptFile" -ForegroundColor Red
        return
    }

    $psExe = if (Get-Command pwsh -ErrorAction SilentlyContinue) { (Get-Command pwsh).Source } else { "powershell.exe" }

    try {
        $ws = New-Object -ComObject WScript.Shell
        $s = $ws.CreateShortcut($shortcutPath)
        $s.TargetPath = $psExe
        $s.Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$scriptFile`""
        $s.WorkingDirectory = $script:BASE
        $s.Description = "Google Photos Unlimited Auto-Sync Watcher"
        $s.Save()

        if ([System.IO.File]::Exists($shortcutPath)) {
            Write-Host ""
            Write-Host "[OK] Startup shortcut created: $shortcutPath" -ForegroundColor Green
            Write-Host "Google Photos Auto-Sync will now start automatically in the background on boot." -ForegroundColor Green
            Write-Host ""
        } else {
            Write-Host "[ERROR] Failed to create startup shortcut at $shortcutPath" -ForegroundColor Red
        }
    } catch {
        Write-Host "[ERROR] Failed to create startup shortcut: $_" -ForegroundColor Red
    }
    return
}

if ($DisableStartup) {
    $startupFolder = [Environment]::GetFolderPath([Environment+SpecialFolder]::Startup)
    $shortcutPath = Join-Path $startupFolder "GoogleUnlimited.lnk"

    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host "  *  Windows Startup Configuration"                          -ForegroundColor Green
    Write-Host "==========================================================" -ForegroundColor Cyan

    if ([System.IO.File]::Exists($shortcutPath)) {
        try {
            Remove-Item -LiteralPath $shortcutPath -Force -ErrorAction Stop
            if (-not [System.IO.File]::Exists($shortcutPath)) {
                Write-Host ""
                Write-Host "[OK] Startup shortcut removed successfully." -ForegroundColor Green
                Write-Host "     Deleted: $shortcutPath" -ForegroundColor Gray
                Write-Host "Google Photos Auto-Sync will NO LONGER launch automatically on boot." -ForegroundColor Yellow
                Write-Host ""
            } else {
                Write-Host "[ERROR] Could not remove $shortcutPath. Please check file permissions." -ForegroundColor Red
            }
        } catch {
            Write-Host "[ERROR] Failed to remove startup shortcut: $_" -ForegroundColor Red
        }
    } else {
        Write-Host ""
        Write-Host "[INFO] Startup shortcut was NOT present (already disabled)." -ForegroundColor Yellow
        Write-Host "       Target: $shortcutPath" -ForegroundColor Gray
        Write-Host ""
    }
    return
}

# ---------------------------------------------------------------------
# BACKUP FOLDERS MANAGEMENT (Interactive & CLI)
# ---------------------------------------------------------------------
$script:customDirsFile = Join-Path $script:BASE "watch_dirs.txt"

function Get-StandardWindowsFolders {
    $userHome = [Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile)
    $regDown = $null
    try {
        $regDown = (Get-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders" -ErrorAction SilentlyContinue)."{374DE290-123F-4565-9164-39C4925E467B}"
    } catch {}
    $downPath = if ($regDown -and [System.IO.Directory]::Exists($regDown)) { $regDown } else { Join-Path $userHome "Downloads" }

    $oneDriveRoot = $env:OneDrive
    if (-not $oneDriveRoot -and [System.IO.Directory]::Exists((Join-Path $userHome "OneDrive"))) {
        $oneDriveRoot = Join-Path $userHome "OneDrive"
    }
    $oneDrivePic = if ($oneDriveRoot) { Join-Path $oneDriveRoot "Pictures" } else { Join-Path $userHome "OneDrive\Pictures" }

    return [ordered]@{
        "Pictures"         = [Environment]::GetFolderPath([Environment+SpecialFolder]::MyPictures)
        "Downloads"        = $downPath
        "OneDrivePictures" = $oneDrivePic
        "Desktop"          = [Environment]::GetFolderPath([Environment+SpecialFolder]::Desktop)
        "Videos"           = [Environment]::GetFolderPath([Environment+SpecialFolder]::MyVideos)
        "Documents"        = [Environment]::GetFolderPath([Environment+SpecialFolder]::MyDocuments)
        "Music"            = [Environment]::GetFolderPath([Environment+SpecialFolder]::MyMusic)
    }
}

function Get-ConfiguredFoldersList {
    $dirs = New-Object 'System.Collections.Generic.List[string]'
    $stdFolders = Get-StandardWindowsFolders
    $userHome = [Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile)

    if ([System.IO.File]::Exists($script:customDirsFile)) {
        $lines = [System.IO.File]::ReadAllLines($script:customDirsFile)
        foreach ($line in $lines) {
            $trimmed = $line.Trim()
            if ($trimmed -and -not $trimmed.StartsWith("#")) {
                $expanded = [Environment]::ExpandEnvironmentVariables($trimmed)
                if ([System.IO.Directory]::Exists($expanded)) {
                    $resolved = (Resolve-Path -LiteralPath $expanded).Path
                    if (-not $dirs.Contains($resolved)) { $dirs.Add($resolved) }
                } else {
                    if (-not $dirs.Contains($expanded)) { $dirs.Add($expanded) }
                }
            }
        }
    } else {
        # Default cleanly to image folders: Pictures & Downloads (plus cloud photos)
        if ($stdFolders["Pictures"] -and [System.IO.Directory]::Exists($stdFolders["Pictures"])) {
            $dirs.Add($stdFolders["Pictures"])
        }
        if ($stdFolders["Downloads"] -and [System.IO.Directory]::Exists($stdFolders["Downloads"])) {
            if (-not $dirs.Contains($stdFolders["Downloads"])) { $dirs.Add($stdFolders["Downloads"]) }
        }
        $cloudPic = $stdFolders["OneDrivePictures"]
        if ($cloudPic -and [System.IO.Directory]::Exists($cloudPic) -and -not $dirs.Contains($cloudPic)) { $dirs.Add($cloudPic) }
        $iCloud = Join-Path $userHome "Pictures\iCloud Photos\Photos"
        if ([System.IO.Directory]::Exists($iCloud) -and -not $dirs.Contains($iCloud)) { $dirs.Add($iCloud) }
    }
    return $dirs
}

function Get-MutableConfiguredFoldersList {
    $result = New-Object 'System.Collections.Generic.List[string]'
    $items = Get-ConfiguredFoldersList
    if ($items) {
        foreach ($item in $items) {
            if ($item -and -not $result.Contains($item)) {
                $result.Add($item)
            }
        }
    }
    return ,$result
}

function Save-ConfiguredFoldersList($folderList) {
    $content = New-Object 'System.Collections.Generic.List[string]'
    $content.Add("# GoogleUnlimited Watched Folders")
    $content.Add("# Add one folder path per line. Photos and videos in these folders are automatically backed up.")
    foreach ($f in $folderList) {
        if (-not [string]::IsNullOrWhiteSpace($f)) {
            $content.Add($f.Trim())
        }
    }
    [System.IO.File]::WriteAllLines($script:customDirsFile, $content.ToArray())
}

if ($ListWatchDirs) {
    $current = Get-ConfiguredFoldersList
    Write-Host "GoogleUnlimited Configured Watch Folders:" -ForegroundColor Cyan
    for ($i = 0; $i -lt $current.Count; $i++) {
        Write-Host "  [$($i + 1)] $($current[$i])"
    }
    return
}

if ($AddWatchDir) {
    $cleanPath = $AddWatchDir.Trim().Trim('"').Trim("'")
    $expanded = [Environment]::ExpandEnvironmentVariables($cleanPath)
    $resolved = if ([System.IO.Directory]::Exists($expanded)) { (Resolve-Path -LiteralPath $expanded).Path } else { $expanded }
    $current = Get-MutableConfiguredFoldersList
    if (-not $current.Contains($resolved)) {
        $current.Add($resolved)
        Save-ConfiguredFoldersList $current
        Write-Host "[OK] Added folder to watch list: $resolved" -ForegroundColor Green
    } else {
        Write-Host "[INFO] Folder is already in watch list: $resolved" -ForegroundColor Yellow
    }
    return
}

if ($RemoveWatchDir) {
    $current = Get-MutableConfiguredFoldersList
    [int]$idx = 0
    $removed = $null
    if ([int]::TryParse($RemoveWatchDir, [ref]$idx) -and $idx -ge 1 -and $idx -le $current.Count) {
        $removed = $current[$idx - 1]
        $current.RemoveAt($idx - 1)
    } else {
        $target = $RemoveWatchDir.Trim().Trim('"').Trim("'")
        $found = $current | Where-Object { $_ -eq $target -or (Resolve-Path -LiteralPath $_ -ErrorAction SilentlyContinue).Path -eq $target }
        if ($found) {
            $removed = $found
            $null = $current.Remove($found)
        }
    }
    if ($removed) {
        Save-ConfiguredFoldersList $current
        Write-Host "[OK] Removed folder from watch list: $removed" -ForegroundColor Green
    } else {
        Write-Host "[ERROR] Could not find folder to remove: $RemoveWatchDir" -ForegroundColor Red
    }
    return
}

if ($ResetWatchDirs) {
    if ([System.IO.File]::Exists($script:customDirsFile)) {
        Remove-Item -LiteralPath $script:customDirsFile -Force
    }
    Write-Host "[OK] Reset watch folders to default image folders (Pictures & Downloads)." -ForegroundColor Green
    return
}

if ($ManageDirs) {
    $stdFolders = Get-StandardWindowsFolders
    while ($true) {
        Clear-Host
        $current = Get-MutableConfiguredFoldersList
        $hasCustomFile = [System.IO.File]::Exists($script:customDirsFile)

        Write-Host "==========================================================" -ForegroundColor Cyan
        Write-Host "  *  Google Photos Backup Folders Manager"                   -ForegroundColor Green
        Write-Host "  Config: $script:customDirsFile $(if (-not $hasCustomFile) { '[Clean Defaults]' } else { '[Customized]' })" -ForegroundColor Gray
        Write-Host "==========================================================" -ForegroundColor Cyan
        Write-Host ""
        Write-Host "Active Backup Folders:" -ForegroundColor Yellow
        if ($current.Count -eq 0) {
            Write-Host "  (No folders configured! Choose an option below to add folders.)" -ForegroundColor Red
        } else {
            for ($i = 0; $i -lt $current.Count; $i++) {
                $f = $current[$i]
                $tag = "[Custom]"
                if ($f -eq $stdFolders["Pictures"]) { $tag = "[Default: Pictures]" }
                elseif ($f -eq $stdFolders["Downloads"]) { $tag = "[Default: Downloads]" }
                elseif ($f -eq $stdFolders["OneDrivePictures"]) { $tag = "[OneDrive: Pictures]" }
                elseif ($f -eq $stdFolders["Desktop"]) { $tag = "[Desktop]" }
                elseif ($f -eq $stdFolders["Videos"]) { $tag = "[Videos]" }
                elseif ($f -eq $stdFolders["Documents"]) { $tag = "[Documents]" }
                elseif ($f -eq $stdFolders["Music"]) { $tag = "[Music]" }

                $exists = [System.IO.Directory]::Exists($f)
                $statusColor = if ($exists) { "Green" } else { "DarkYellow" }
                $existsTag = if (-not $exists) { " (folder not found)" } else { "" }

                Write-Host "  [$($i + 1)] " -NoNewline -ForegroundColor Cyan
                Write-Host "$f " -NoNewline -ForegroundColor White
                Write-Host "$tag$existsTag" -ForegroundColor $statusColor
            }
        }
        Write-Host ""

        Write-Host "Quick-Toggle Standard Windows Folders:" -ForegroundColor Cyan
        $picActive  = $current.Contains($stdFolders["Pictures"])
        $downActive = $current.Contains($stdFolders["Downloads"])
        $onePicPath = $stdFolders["OneDrivePictures"]
        $oneActive  = if ($onePicPath) { $current.Contains($onePicPath) } else { $false }
        $vidActive  = $current.Contains($stdFolders["Videos"])
        $deskActive = $current.Contains($stdFolders["Desktop"])
        $docActive  = $current.Contains($stdFolders["Documents"])
        $musActive  = $current.Contains($stdFolders["Music"])

        Write-Host "  [P] Pictures  : $($stdFolders['Pictures']) " -NoNewline
        Write-Host $(if ($picActive) { "[ON  - Press P to Remove]" } else { "[OFF - Press P to Add]" }) -ForegroundColor $(if ($picActive) { "Green" } else { "DarkGray" })

        Write-Host "  [W] Downloads : $($stdFolders['Downloads']) " -NoNewline
        Write-Host $(if ($downActive) { "[ON  - Press W to Remove]" } else { "[OFF - Press W to Add]" }) -ForegroundColor $(if ($downActive) { "Green" } else { "DarkGray" })

        if ($onePicPath -and [System.IO.Directory]::Exists($onePicPath)) {
            Write-Host "  [O] OneDrive  : $onePicPath " -NoNewline
            Write-Host $(if ($oneActive) { "[ON  - Press O to Remove]" } else { "[OFF - Press O to Add]" }) -ForegroundColor $(if ($oneActive) { "Green" } else { "DarkGray" })
        }

        Write-Host "  [V] Videos    : $($stdFolders['Videos']) " -NoNewline
        Write-Host $(if ($vidActive) { "[ON  - Press V to Remove]" } else { "[OFF - Press V to Add]" }) -ForegroundColor $(if ($vidActive) { "Green" } else { "DarkGray" })

        Write-Host "  [D] Desktop   : $($stdFolders['Desktop']) " -NoNewline
        Write-Host $(if ($deskActive) { "[ON  - Press D to Remove]" } else { "[OFF - Press D to Add]" }) -ForegroundColor $(if ($deskActive) { "Green" } else { "DarkGray" })

        Write-Host "  [M] Documents : $($stdFolders['Documents']) " -NoNewline
        Write-Host $(if ($docActive) { "[ON  - Press M to Remove]" } else { "[OFF - Press M to Add]" }) -ForegroundColor $(if ($docActive) { "Green" } else { "DarkGray" })

        Write-Host "  [U] Music     : $($stdFolders['Music']) " -NoNewline
        Write-Host $(if ($musActive) { "[ON  - Press U to Remove]" } else { "[OFF - Press U to Add]" }) -ForegroundColor $(if ($musActive) { "Green" } else { "DarkGray" })

        Write-Host ""
        Write-Host "Actions:" -ForegroundColor Cyan
        Write-Host "  [A] Browse & Add Folder (Opens Windows Folder Picker)" -ForegroundColor Yellow
        Write-Host "  [T] Type or Paste a Custom Folder Path"
        Write-Host "  [R] Remove a Folder by Number"
        Write-Host "  [X] Reset to Clean Defaults (Pictures & Downloads only)"
        Write-Host "  [0] Done / Back to Main Menu" -ForegroundColor Green
        Write-Host "==========================================================" -ForegroundColor Cyan

        $action = Read-Host "Select an option"
        if (-not $action) { continue }
        $action = $action.Trim().ToUpper()

        switch ($action) {
            "0" { return }
            "A" {
                Write-Host "Opening Windows folder picker..." -ForegroundColor Yellow
                $selected = $null
                try {
                    $shell = New-Object -ComObject Shell.Application
                    $browse = $shell.BrowseForFolder(0, "Select a folder to back up to Google Photos", 0x41)
                    if ($browse) { $selected = $browse.Self.Path }
                } catch {
                    try {
                        Add-Type -AssemblyName System.Windows.Forms
                        $fbd = New-Object System.Windows.Forms.FolderBrowserDialog
                        $fbd.Description = "Select a folder to back up to Google Photos"
                        $fbd.ShowNewFolderButton = $true
                        if ($fbd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
                            $selected = $fbd.SelectedPath
                        }
                    } catch {}
                }

                if ($selected) {
                    $expanded = [Environment]::ExpandEnvironmentVariables($selected)
                    $resolved = if ([System.IO.Directory]::Exists($expanded)) { (Resolve-Path -LiteralPath $expanded).Path } else { $expanded }
                    if (-not $current.Contains($resolved)) {
                        $current.Add($resolved)
                        Save-ConfiguredFoldersList $current
                        Write-Host "[OK] Added folder: $resolved" -ForegroundColor Green
                    } else {
                        Write-Host "[INFO] Folder is already in the list: $resolved" -ForegroundColor Yellow
                    }
                    Start-Sleep -Seconds 1
                }
            }
            "T" {
                $newPath = Read-Host "Enter or paste the full folder path"
                $newPath = $newPath.Trim().Trim('"').Trim("'")
                if ($newPath) {
                    $expanded = [Environment]::ExpandEnvironmentVariables($newPath)
                    $resolved = if ([System.IO.Directory]::Exists($expanded)) { (Resolve-Path -LiteralPath $expanded).Path } else { $expanded }
                    if (-not $current.Contains($resolved)) {
                        $current.Add($resolved)
                        Save-ConfiguredFoldersList $current
                        Write-Host "[OK] Added folder: $resolved" -ForegroundColor Green
                    } else {
                        Write-Host "[INFO] Folder is already in the list." -ForegroundColor Yellow
                    }
                    Start-Sleep -Seconds 1
                }
            }
            "R" {
                if ($current.Count -eq 0) {
                    Write-Host "No folders to remove." -ForegroundColor Yellow
                    Start-Sleep -Seconds 1
                    continue
                }
                $numStr = Read-Host "Enter the number of the folder to remove [1-$($current.Count)]"
                [int]$idx = 0
                if ([int]::TryParse($numStr, [ref]$idx) -and $idx -ge 1 -and $idx -le $current.Count) {
                    $removed = $current[$idx - 1]
                    $current.RemoveAt($idx - 1)
                    Save-ConfiguredFoldersList $current
                    Write-Host "[OK] Removed: $removed" -ForegroundColor Green
                } else {
                    Write-Host "Invalid folder number." -ForegroundColor Red
                }
                Start-Sleep -Seconds 1
            }
            "P" {
                $p = $stdFolders["Pictures"]
                if ($p) {
                    if ($current.Contains($p)) { $null = $current.Remove($p); Write-Host "[OK] Removed Pictures" -ForegroundColor Yellow }
                    else { $current.Add($p); Write-Host "[OK] Added Pictures" -ForegroundColor Green }
                    Save-ConfiguredFoldersList $current
                    Start-Sleep -Milliseconds 600
                }
            }
            "W" {
                $d = $stdFolders["Downloads"]
                if ($d) {
                    if ($current.Contains($d)) { $null = $current.Remove($d); Write-Host "[OK] Removed Downloads" -ForegroundColor Yellow }
                    else { $current.Add($d); Write-Host "[OK] Added Downloads" -ForegroundColor Green }
                    Save-ConfiguredFoldersList $current
                    Start-Sleep -Milliseconds 600
                }
            }
            "O" {
                $o = $stdFolders["OneDrivePictures"]
                if ($o) {
                    if ($current.Contains($o)) { $null = $current.Remove($o); Write-Host "[OK] Removed OneDrive Pictures" -ForegroundColor Yellow }
                    else { $current.Add($o); Write-Host "[OK] Added OneDrive Pictures" -ForegroundColor Green }
                    Save-ConfiguredFoldersList $current
                    Start-Sleep -Milliseconds 600
                }
            }
            "V" {
                $v = $stdFolders["Videos"]
                if ($v) {
                    if ($current.Contains($v)) { $null = $current.Remove($v); Write-Host "[OK] Removed Videos" -ForegroundColor Yellow }
                    else { $current.Add($v); Write-Host "[OK] Added Videos" -ForegroundColor Green }
                    Save-ConfiguredFoldersList $current
                    Start-Sleep -Milliseconds 600
                }
            }
            "D" {
                $d = $stdFolders["Desktop"]
                if ($d) {
                    if ($current.Contains($d)) { $null = $current.Remove($d); Write-Host "[OK] Removed Desktop" -ForegroundColor Yellow }
                    else { $current.Add($d); Write-Host "[OK] Added Desktop" -ForegroundColor Green }
                    Save-ConfiguredFoldersList $current
                    Start-Sleep -Milliseconds 600
                }
            }
            "M" {
                $doc = $stdFolders["Documents"]
                if ($doc) {
                    if ($current.Contains($doc)) { $null = $current.Remove($doc); Write-Host "[OK] Removed Documents" -ForegroundColor Yellow }
                    else { $current.Add($doc); Write-Host "[OK] Added Documents" -ForegroundColor Green }
                    Save-ConfiguredFoldersList $current
                    Start-Sleep -Milliseconds 600
                }
            }
            "U" {
                $m = $stdFolders["Music"]
                if ($m) {
                    if ($current.Contains($m)) { $null = $current.Remove($m); Write-Host "[OK] Removed Music" -ForegroundColor Yellow }
                    else { $current.Add($m); Write-Host "[OK] Added Music" -ForegroundColor Green }
                    Save-ConfiguredFoldersList $current
                    Start-Sleep -Milliseconds 600
                }
            }
            "X" {
                $current.Clear()
                if ($stdFolders["Pictures"]) { $current.Add($stdFolders["Pictures"]) }
                if ($stdFolders["Downloads"]) { $current.Add($stdFolders["Downloads"]) }
                Save-ConfiguredFoldersList $current
                Write-Host "[OK] Reset to default photo folders (Pictures & Downloads)." -ForegroundColor Green
                Start-Sleep -Seconds 1
            }
        }
    }
    return
}

# ---------------------------------------------------------------------
# 3. SINGLE-INSTANCE PROTECTION (Named Windows Mutex)
# ---------------------------------------------------------------------
$script:instanceMutex = $null
$script:hasInstanceMutex = $false

# Diagnostic/management commands do not start background work and should not be blocked
if (-not ($StatusOnly -or $ShowLogs -or $CheckRunning -or $ManageDirs -or $AddWatchDir -or $RemoveWatchDir -or $ResetWatchDirs -or $ListWatchDirs -or $UpdateApp)) {
    $cleanBase = $script:BASE.ToLower().Replace("\", "_").Replace(":", "").Replace(" ", "_")
    $script:instanceMutexName = "Local\GoogleUnlimited_Watcher_" + $cleanBase

    try {
        [bool]$createdNew = $false
        $script:instanceMutex = New-Object System.Threading.Mutex($false, $script:instanceMutexName, [ref]$createdNew)
        try {
            $script:hasInstanceMutex = $script:instanceMutex.WaitOne(1000, $false)
        } catch [System.Threading.AbandonedMutexException] {
            $script:hasInstanceMutex = $true
        }
    } catch [System.Threading.AbandonedMutexException] {
        $script:hasInstanceMutex = $true
    } catch {
        Write-Host "Warning: Could not access instance mutex: $_" -ForegroundColor Yellow
        $script:hasInstanceMutex = $false
    }

    if (-not $script:hasInstanceMutex) {
        Write-Host "Another instance is already running. Exiting." -ForegroundColor Yellow
        if ($script:instanceMutex) {
            try { $script:instanceMutex.Dispose() } catch {}
            $script:instanceMutex = $null
        }
        exit 0
    }
}

try {
    # -----------------------------------------------------------------
    # 4. CONFIGURATION CONSTANTS & STATE
    # -----------------------------------------------------------------
    $script:MIN_BYTES = 10240   # 10 KB minimum file size
    # A large file over an unstable proxy line can drop the connection several
    # times. Retries resume from the last confirmed offset, so allowing more
    # attempts costs bandwidth rather than time.
    $script:MAX_RETRY = 5       # Max retry attempts per file
    # The upload engine can transfer several files at once on its own worker
    # pool. Handing it one file per process wasted that: every file paid a
    # fresh start-up and auth exchange, and only one connection was ever open.
    # Uploads run one file at a time, as requested. The engine can
    # open several connections at once (measured here: 2 -> 1.80 MB/s,
    # 4 -> 3.36, 6 -> 3.34, 8 -> 0.66 MB/s), but the upload is deliberately
    # kept sequential, so both switches stay at 1.
    $script:UPLOAD_THREADS = 1   # Parallel connections inside one engine run
    $script:BATCH_SIZE = 1       # Files handed to a single engine process
    $script:LOG_RETENTION_DAYS = 30
    $script:lastUploadSpeed = 2MB  # Adaptive baseline for smooth, realistic progress tracking
    # Safety sweep interval with per-run jitter. A perfectly periodic interval is
    # a behavioural fingerprint; the jitter also spreads out disk/CPU load.
    $script:SWEEP_BASE_SECS = 900          # 15 minutes nominal safety sweep
    $script:SWEEP_JITTER_SECS = 420       # +/- up to 7 minutes of jitter
    $script:SWEEP_INTERVAL_SECS = $script:SWEEP_BASE_SECS + (Get-Random -Minimum (-$script:SWEEP_JITTER_SECS) -Maximum $script:SWEEP_JITTER_SECS)
    $script:currentUploadProc = $null

    # Supported media extensions (photos, camera RAWs, and videos)
    $script:EXT = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    # Aligned with the upload engine's own whitelist (gotohp core/upload.go
    # supportedFormats). Two classes of mismatch caused wasted work:
    #   - Extensions the engine does NOT accept (svg/jfif/raw/flv/vob) were
    #     dropped silently, so the watcher saw no success and retried 3x.
    #   - Extensions Google rejects at commit (ico) always failed and retried.
    # The engine also accepts a few formats the watcher never watched
    # (sr2/asf/divx/m2t/mmv/mod/tod); those are added here so nothing is
    # silently skipped.
    $extList = @(
        # Standard Photos & Images
        ".jpg", ".jpeg", ".png", ".heic", ".heif", ".webp", ".gif", ".bmp", ".tiff", ".tif", ".avif",
        # Camera RAW Formats
        ".dng", ".cr2", ".cr3", ".nef", ".arw", ".orf", ".rw2", ".pef", ".srw", ".raf", ".sr2",
        # Video Formats
        ".mp4", ".mov", ".mkv", ".avi", ".m4v", ".3gp", ".3g2", ".wmv", ".webm", ".mpg", ".mpeg",
        ".mts", ".m2ts", ".m2t", ".ts", ".asf", ".divx", ".mmv", ".mod", ".tod"
    )
    foreach ($e in $extList) { $script:EXT.Add($e) | Out-Null }

    # Bounded in-memory LRU cache (capped at 5,000 items to prevent unbounded memory growth)
    $script:MAX_CACHE_SIZE = 5000
    $script:history        = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $script:cacheQueue     = New-Object 'System.Collections.Generic.Queue[string]'
    $script:fileLookup     = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $script:pathSize       = New-Object 'System.Collections.Generic.Dictionary[string,long]' ([System.StringComparer]::OrdinalIgnoreCase)
    $script:pathHash       = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $script:retryMap       = New-Object 'System.Collections.Generic.Dictionary[string,int]' ([System.StringComparer]::OrdinalIgnoreCase)
    $script:inFlight       = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    # Mutex for thread-safe cross-process SQLite database access
    $cleanPath = $script:DB.ToLower().Replace("\", "_").Replace(":", "").Replace(" ", "_")
    $mutexName = "GotohpDBMutex_" + $cleanPath
    try {
        $script:dbMutex = New-Object System.Threading.Mutex($false, $mutexName)
    } catch {
        $script:dbMutex = New-Object System.Threading.Mutex($false, ("Local\" + $cleanPath))
    }

    # -----------------------------------------------------------------
    # 5. UTILITY HELPERS
    # -----------------------------------------------------------------

    function Format-RemainingTime([double]$sec) {
        $s = [int][Math]::Round($sec)
        if ($s -ge 3600) {
            $h = [Math]::Floor($s / 3600)
            $m = [Math]::Floor(($s % 3600) / 60)
            return "~${h}h ${m}m left"
        } elseif ($s -ge 60) {
            $m = [Math]::Floor($s / 60)
            $remS = $s % 60
            return "~${m}m ${remS}s left"
        } elseif ($s -gt 0) {
            return "~${s}s left"
        } else {
            return "finishing..."
        }
    }

    function Format-WindowsArgument([string]$arg) {
        if ([string]::IsNullOrEmpty($arg)) { return '""' }
        if ($arg -notmatch '[\s"\\<>&|^]') { return $arg }
        $escaped = $arg -replace '(\\+)"', '$1$1\"' -replace '(\\+)$', '$1$1' -replace '"', '\"'
        return "`"$escaped`""
    }

    function Get-FileHashSafe([string]$path) {
        try {
            if (-not [System.IO.File]::Exists($path)) { return "" }
            $sha = [System.Security.Cryptography.SHA256]::Create()
            $stream = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            try {
                $bytes = $sha.ComputeHash($stream)
                return [System.BitConverter]::ToString($bytes).Replace("-", "").ToLower()
            } finally {
                $stream.Dispose()
                $sha.Dispose()
            }
        } catch {
            return ""
        }
    }

    function Safe-ConsoleWrite([string]$text) {
        try {
            $esc = [char]27
            try {
                $pos = $Host.UI.RawUI.CursorPosition
                $pos.X = 0
                $Host.UI.RawUI.CursorPosition = $pos
            } catch {
                try { [Console]::CursorLeft = 0 } catch {}
            }
            $cleanText = "`r$esc[2K$esc[1G" + $text.TrimStart("`r")
            Write-Host -NoNewline $cleanText
        } catch {
            try {
                if ([Environment]::UserInteractive) {
                    [Console]::Write($text)
                }
            } catch {}
        }
    }

    function Resolve-ExistingFolder([string]$fPath) {
        if (-not [string]::IsNullOrWhiteSpace($fPath)) {
            $expanded = [Environment]::ExpandEnvironmentVariables($fPath)
            if ([System.IO.Directory]::Exists($expanded)) {
                return (Resolve-Path -LiteralPath $expanded).Path
            }
        }
        return $null
    }

    # Discover watch folders (registry, shell special folders, custom folders, and CLI arguments)
    $userHome = [Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile)

    $regDownloads = $null
    try {
        $regDownloads = (Get-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders" -ErrorAction SilentlyContinue)."{374DE290-123F-4565-9164-39C4925E467B}"
    } catch {}

    $folderCandidates = @()
    $customDirsFile = Join-Path $script:BASE "watch_dirs.txt"

    if ([System.IO.File]::Exists($customDirsFile)) {
        # When watch_dirs.txt exists, watch ONLY user-configured directories
        try {
            $lines = [System.IO.File]::ReadAllLines($customDirsFile)
            foreach ($line in $lines) {
                $trimmed = $line.Trim()
                if ($trimmed -and -not $trimmed.StartsWith("#")) {
                    $expanded = [Environment]::ExpandEnvironmentVariables($trimmed)
                    $folderCandidates += $expanded
                }
            }
        } catch {}
    } else {
        # Default behavior: ONLY image and photo folders (Pictures, Downloads, cloud photo folders)
        $folderCandidates = @(
            $regDownloads,
            [Environment]::GetFolderPath([Environment+SpecialFolder]::MyPictures),
            (Join-Path $userHome "Pictures"),
            (Join-Path $userHome "Downloads"),
            (Join-Path $userHome "OneDrive\Pictures"),
            (Join-Path $userHome "OneDrive\Pictures\Camera Roll"),
            (Join-Path $userHome "Pictures\iCloud Photos\Photos"),
            (Join-Path $userHome "Google Drive\Google Photos"),
            (Join-Path $userHome "Google Photos")
        )
    }

    # Add CLI specified directories
    if ($WatchDirs -and $WatchDirs.Count -gt 0) {
        foreach ($wd in $WatchDirs) {
            if (-not [string]::IsNullOrWhiteSpace($wd)) {
                $expanded = [Environment]::ExpandEnvironmentVariables($wd.Trim())
                $folderCandidates += $expanded
            }
        }
    }

    $seenFolders = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $script:WATCH_DIRS = New-Object 'System.Collections.Generic.List[string]'

    foreach ($cand in $folderCandidates) {
        $resolved = Resolve-ExistingFolder $cand
        if ($resolved -and -not $seenFolders.Contains($resolved)) {
            $seenFolders.Add($resolved) | Out-Null
            $script:WATCH_DIRS.Add($resolved) | Out-Null
        }
    }

    # -----------------------------------------------------------------
    # 6. PORTABLE SQLITE ENGINE & DATABASE OPERATIONS
    # -----------------------------------------------------------------
    if (-not (Get-Module -Name PSSQLite)) {
        $modulePaths = @(
            (Join-Path $script:BASE "Modules\PSSQLite\PSSQLite.psd1"),
            (Join-Path $script:BASE "Modules\PSSQLite\1.1.0\PSSQLite.psd1"),
            (Join-Path $env:USERPROFILE "Documents\PowerShell\Modules\PSSQLite\1.1.0\PSSQLite.psd1"),
            (Join-Path $env:USERPROFILE "Documents\PowerShell\Modules\PSSQLite\PSSQLite.psd1"),
            (Join-Path $env:USERPROFILE "Documents\WindowsPowerShell\Modules\PSSQLite\1.1.0\PSSQLite.psd1"),
            (Join-Path $env:USERPROFILE "Documents\WindowsPowerShell\Modules\PSSQLite\PSSQLite.psd1")
        )

        $loaded = $false
        foreach ($mp in $modulePaths) {
            if ([System.IO.File]::Exists($mp)) {
                Import-Module -Name $mp -ErrorAction SilentlyContinue
                $loaded = $true
                break
            }
        }

        if (-not $loaded) {
            Import-Module -Name PSSQLite -ErrorAction SilentlyContinue
        }
    }

    # Fallback installer if running on a fresh PC without bundled modules
    if (-not (Get-Command -Name Invoke-SqliteQuery -ErrorAction SilentlyContinue)) {
        Write-Host "[Setup] SQLite module not detected. Installing automatically..." -ForegroundColor Yellow
        try {
            Install-Module -Name PSSQLite -Force -Scope CurrentUser -ErrorAction Stop
            Import-Module PSSQLite -ErrorAction Stop
            Write-Host "[Setup] SQLite module installed successfully." -ForegroundColor Green
        } catch {
            Write-Host "ERROR: Could not load or install PSSQLite. Please check internet connection." -ForegroundColor Red
            exit 1
        }
    }

    function Initialize-DB {
        # Security: Enforce restrictive user-only ACLs on database and journals (SEC-03)
        if (-not [System.IO.File]::Exists($script:DB)) {
            try { [System.IO.File]::WriteAllBytes($script:DB, @()) } catch {}
        }
        Protect-FileAcl $script:DB
        Protect-FileAcl ($script:DB + "-wal")
        Protect-FileAcl ($script:DB + "-shm")
        if ([System.IO.File]::Exists($portableConfig)) {
            Protect-FileAcl $portableConfig
        }

        $ddl = @"
PRAGMA journal_mode=WAL;
PRAGMA synchronous=NORMAL;

CREATE TABLE IF NOT EXISTS uploads (
    path        TEXT PRIMARY KEY,
    media_key   TEXT,
    uploaded_at TEXT NOT NULL DEFAULT (datetime('now','localtime'))
);

CREATE TABLE IF NOT EXISTS retry_queue (
    path         TEXT PRIMARY KEY,
    attempts     INTEGER NOT NULL DEFAULT 0,
    last_attempt TEXT
);

CREATE TABLE IF NOT EXISTS logs (
    id        INTEGER PRIMARY KEY AUTOINCREMENT,
    timestamp TEXT NOT NULL DEFAULT (datetime('now','localtime')),
    level     TEXT NOT NULL,
    message   TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_logs_ts    ON logs(timestamp);
CREATE INDEX IF NOT EXISTS idx_logs_level ON logs(level);
"@
        Invoke-SqliteQuery -DataSource $script:DB -Query $ddl | Out-Null

        # Schema migration for dual-boot cross-platform tracking and content hash verification
        try {
            Invoke-SqliteQuery -DataSource $script:DB -Query "ALTER TABLE uploads ADD COLUMN file_name TEXT;" -ErrorAction SilentlyContinue | Out-Null
        } catch {}
        try {
            Invoke-SqliteQuery -DataSource $script:DB -Query "ALTER TABLE uploads ADD COLUMN file_size INTEGER;" -ErrorAction SilentlyContinue | Out-Null
        } catch {}
        try {
            Invoke-SqliteQuery -DataSource $script:DB -Query "CREATE INDEX IF NOT EXISTS idx_uploads_file ON uploads(file_name, file_size);" -ErrorAction SilentlyContinue | Out-Null
        } catch {}
        try {
            Invoke-SqliteQuery -DataSource $script:DB -Query "ALTER TABLE uploads ADD COLUMN content_hash TEXT;" -ErrorAction SilentlyContinue | Out-Null
        } catch {}
        try {
            Invoke-SqliteQuery -DataSource $script:DB -Query "CREATE INDEX IF NOT EXISTS idx_uploads_hash ON uploads(content_hash);" -ErrorAction SilentlyContinue | Out-Null
        } catch {}
    }

    function Write-Log([string]$msg, [string]$level = "INFO") {
        $ts   = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
        $line = "[$ts][$level] $msg"
        $hasMutex = $false
        try {
            $hasMutex = $script:dbMutex.WaitOne(3000)
            if ($hasMutex) {
                Invoke-SqliteQuery -DataSource $script:DB `
                    -Query "INSERT INTO logs(level, message) VALUES(@lv, @m)" `
                    -SqlParameters @{ lv = $level; m = $msg } | Out-Null
            }
        } catch {}
        finally {
            if ($hasMutex) {
                try { $script:dbMutex.ReleaseMutex() } catch {}
            }
        }

        switch ($level) {
            "ERROR" { Write-Host $line -ForegroundColor Red }
            "WARN"  { Write-Host $line -ForegroundColor DarkYellow }
            "OK"    { Write-Host $line -ForegroundColor Green }
            default { Write-Host $line -ForegroundColor Gray }
        }
    }

    function Add-ToCache([string]$path, [long]$fileSize = 0, [string]$contentHash = "", [string]$fileName = "") {
        if (-not $path) { return }
        if (-not $fileName) {
            $fileName = [System.IO.Path]::GetFileName($path)
        }

        if (-not $script:history.Contains($path)) {
            while ($script:cacheQueue.Count -ge $script:MAX_CACHE_SIZE) {
                $evicted = $script:cacheQueue.Dequeue()
                if ($evicted) {
                    $null = $script:history.Remove($evicted)
                    $null = $script:pathSize.Remove($evicted)
                    $null = $script:pathHash.Remove($evicted)
                }
            }
            $script:history.Add($path) | Out-Null
            $script:cacheQueue.Enqueue($path)
        }

        if ($fileSize -gt 0) {
            $script:pathSize[$path] = $fileSize
        }
        if ($contentHash) {
            $script:pathHash[$path] = $contentHash
        }
        if ($fileName -and $fileSize -gt 0) {
            if ($script:fileLookup.Count -ge ($script:MAX_CACHE_SIZE * 2)) {
                $script:fileLookup.Clear()
            }
            $script:fileLookup.Add("$fileName|$fileSize") | Out-Null
        }
    }

    function Load-Cache {
        $totalCountRow = Invoke-SqliteQuery -DataSource $script:DB -Query "SELECT COUNT(*) AS c FROM uploads" -ErrorAction SilentlyContinue
        $totalCount = if ($totalCountRow -and $totalCountRow.c) { [int]$totalCountRow.c } else { 0 }

        # Preload the most recent items into LRU cache (bounded by MAX_CACHE_SIZE)
        $rows = Invoke-SqliteQuery -DataSource $script:DB `
            -Query "SELECT path, file_name, file_size, content_hash FROM uploads ORDER BY uploaded_at DESC LIMIT $($script:MAX_CACHE_SIZE)"
        foreach ($r in $rows) {
            if ($r.path) {
                $fSize = if ($r.file_size) { [long]$r.file_size } else { 0 }
                $fHash = if ($r.content_hash) { [string]$r.content_hash } else { "" }
                $fName = if ($r.file_name) { [string]$r.file_name } else { "" }
                Add-ToCache -path $r.path -fileSize $fSize -contentHash $fHash -fileName $fName
            }
        }
        Write-Log "Cache loaded: $($script:history.Count) recent uploaded files ($totalCount total in database)."

        $retries = Invoke-SqliteQuery -DataSource $script:DB -Query "SELECT path, attempts FROM retry_queue"
        foreach ($r in $retries) {
            if ($r.path) {
                $alreadyUploaded = $script:history.Contains($r.path)
                if (-not $alreadyUploaded) {
                    $dbCheck = Invoke-SqliteQuery -DataSource $script:DB `
                        -Query "SELECT 1 FROM uploads WHERE path = @p LIMIT 1" `
                        -SqlParameters @{ p = $r.path } -ErrorAction SilentlyContinue
                    if ($dbCheck) { $alreadyUploaded = $true }
                }
                if (-not $alreadyUploaded) {
                    $script:retryMap[$r.path] = [int]$r.attempts
                }
            }
        }
        if ($script:retryMap.Count -gt 0) {
            Write-Log "Retry queue: $($script:retryMap.Count) file(s) pending." "WARN"
        }

        Invoke-SqliteQuery -DataSource $script:DB `
            -Query "DELETE FROM logs WHERE timestamp < datetime('now', '-$($script:LOG_RETENTION_DAYS) days')" | Out-Null
    }

    function Save-Upload([string]$path, [string]$mediaKey, [string]$fileName = "", [long]$fileSize = 0, [string]$contentHash = "") {
        if (-not $fileName) { $fileName = [System.IO.Path]::GetFileName($path) }
        if ($fileSize -le 0 -and [System.IO.File]::Exists($path)) {
            try { $fileSize = (New-Object System.IO.FileInfo($path)).Length } catch {}
        }
        if (-not $contentHash -and [System.IO.File]::Exists($path)) {
            $contentHash = Get-FileHashSafe $path
        }

        $hasMutex = $false
        $saved = $false
        try {
            $hasMutex = $script:dbMutex.WaitOne(3000)
            if ($hasMutex) {
                Invoke-SqliteQuery -DataSource $script:DB `
                    -Query "INSERT OR REPLACE INTO uploads(path, media_key, file_name, file_size, content_hash) VALUES(@p, @k, @fn, @fs, @h)" `
                    -SqlParameters @{ p = $path; k = $mediaKey; fn = $fileName; fs = $fileSize; h = $contentHash } -ErrorAction Stop | Out-Null
                Invoke-SqliteQuery -DataSource $script:DB `
                    -Query "DELETE FROM retry_queue WHERE path = @p" `
                    -SqlParameters @{ p = $path } -ErrorAction SilentlyContinue | Out-Null
                $saved = $true
            } else {
                Write-Log "Database mutex timeout (3000ms) saving upload for $fileName." "ERROR"
            }
        } catch {
            Write-Log "Failed to persist upload record for $fileName to database: $_" "ERROR"
        } finally {
            if ($hasMutex) {
                try { $script:dbMutex.ReleaseMutex() } catch {}
            }
        }

        if ($saved) {
            Add-ToCache -path $path -fileSize $fileSize -contentHash $contentHash -fileName $fileName
            $null = $script:retryMap.Remove($path)
            return $true
        } else {
            Save-Retry $path 0
            return $false
        }
    }

    function Save-Retry([string]$path, [int]$attempts) {
        $hasMutex = $false
        try {
            $hasMutex = $script:dbMutex.WaitOne(3000)
            if ($hasMutex) {
                Invoke-SqliteQuery -DataSource $script:DB `
                    -Query "INSERT OR REPLACE INTO retry_queue(path, attempts, last_attempt) VALUES(@p, @a, datetime('now','localtime'))" `
                    -SqlParameters @{ p = $path; a = $attempts } -ErrorAction SilentlyContinue | Out-Null
            }
            $script:retryMap[$path] = $attempts
        } finally {
            if ($hasMutex) {
                try { $script:dbMutex.ReleaseMutex() } catch {}
            }
        }
    }

    function Remove-Retry([string]$path) {
        $hasMutex = $false
        try {
            $hasMutex = $script:dbMutex.WaitOne(3000)
            if ($hasMutex) {
                Invoke-SqliteQuery -DataSource $script:DB `
                    -Query "DELETE FROM retry_queue WHERE path = @p" `
                    -SqlParameters @{ p = $path } -ErrorAction SilentlyContinue | Out-Null
            }
            $null = $script:retryMap.Remove($path)
        } finally {
            if ($hasMutex) {
                try { $script:dbMutex.ReleaseMutex() } catch {}
            }
        }
    }

    # -----------------------------------------------------------------
    # 7. FILE READINESS, DEDUPLICATION & UPLOAD ENGINE
    # -----------------------------------------------------------------
    function Wait-ForFileReady([string]$path) {
        if (-not [System.IO.File]::Exists($path)) { return "NOT_FOUND" }

        $lastSize = -1

        for ($i = 0; $i -lt 30; $i++) {
            try {
                if (-not [System.IO.File]::Exists($path)) { return "NOT_FOUND" }
                $info = New-Object System.IO.FileInfo($path)

                if ($info.Length -le 0) {
                    Start-Sleep -Seconds 1
                    continue
                }

                if ($info.Length -ne $lastSize) {
                    $lastSize = $info.Length
                    $wait = if ($info.Length -ge 50MB) { 4 } else { 2 }
                    Start-Sleep -Seconds $wait
                    continue
                }

                # Verify write-exclusivity so active recordings (OBS, Game Bar) are not uploaded mid-recording
                try {
                    $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
                    $fs.Close()
                    $fs.Dispose()
                    return "READY"
                } catch {
                    try {
                        $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
                        $fs.Close()
                        $fs.Dispose()
                        return "READY"
                    } catch {
                        try {
                            # Fallback for cloud-synced files (OneDrive, iCloud) where sync engine holds shared read lock
                            $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                            $fs.Close()
                            $fs.Dispose()
                            return "READY"
                        } catch {}
                    }
                }
            } catch {
                Start-Sleep -Seconds 2
            }
        }
        return "LOCKED_OR_GROWING"
    }

    function Test-IsDuplicateUpload([string]$filePath) {
        # 1. Fast in-memory LRU cache check
        if ($script:history.Contains($filePath)) {
            $fiCheck = New-Object System.IO.FileInfo($filePath)
            if ($fiCheck.Exists) {
                if ($script:pathSize.ContainsKey($filePath) -and $script:pathSize[$filePath] -gt 0) {
                    if ($script:pathSize[$filePath] -ne $fiCheck.Length) {
                        $null = $script:history.Remove($filePath)
                        $null = $script:pathSize.Remove($filePath)
                        $null = $script:pathHash.Remove($filePath)
                        return $false
                    }
                }
                if ($script:pathHash.ContainsKey($filePath) -and -not [string]::IsNullOrEmpty($script:pathHash[$filePath])) {
                    $curHash = Get-FileHashSafe $filePath
                    if ($curHash -and $curHash -ne $script:pathHash[$filePath]) {
                        $null = $script:history.Remove($filePath)
                        $null = $script:pathSize.Remove($filePath)
                        $null = $script:pathHash.Remove($filePath)
                        return $false
                    }
                }
            }
            return $true
        }

        $fi = New-Object System.IO.FileInfo($filePath)
        if (-not $fi.Exists) { return $false }
        $name = $fi.Name
        $len = $fi.Length

        # 2. Database check for exact path (indexed PRIMARY KEY lookup on cache miss)
        $exactDb = Invoke-SqliteQuery -DataSource $script:DB `
            -Query "SELECT file_size, content_hash, uploaded_at FROM uploads WHERE path = @p LIMIT 1" `
            -SqlParameters @{ p = $filePath } -ErrorAction SilentlyContinue

        if ($exactDb) {
            $prevSize = if ($exactDb.file_size) { [long]$exactDb.file_size } else { 0 }
            $prevHash = if ($exactDb.content_hash) { [string]$exactDb.content_hash } else { "" }

            if ($prevSize -gt 0 -and $len -gt 0 -and $prevSize -ne $len) {
                return $false
            }
            if ($prevHash) {
                # 文件的上传时间不早于它的最后修改时间 -> 上传之后没人动过它 ->
                # 库里记的哈希仍然成立，不必再把整个文件重算一遍 SHA-256。
                # 大批量下这一步会拖住启动扫描（1188 段 x 470MB ≈ 16 分钟），
                # 只有确实被改动过的文件才重算。
                $trustStoredHash = $false
                if ($exactDb.uploaded_at) {
                    try {
                        $uploadedAt = [datetime]::Parse([string]$exactDb.uploaded_at)
                        $trustStoredHash = ($fi.LastWriteTime -le $uploadedAt)
                    } catch { $trustStoredHash = $false }
                }
                if (-not $trustStoredHash) {
                    $curHash = Get-FileHashSafe $filePath
                    if ($curHash -and $curHash -ne $prevHash) {
                        return $false
                    }
                }
            }
            # Cache the verified path in LRU cache so subsequent sweeps hit memory
            Add-ToCache -path $filePath -fileSize $len -contentHash $prevHash -fileName $name
            return $true
        }

        # 3. Dual-boot cross-platform deduplication check (matching name and size)
        $lookupKey = "$name|$len"
        $mightBeDuplicate = $script:fileLookup.Contains($lookupKey)
        if (-not $mightBeDuplicate) {
            # Check DB index idx_uploads_file on cache miss
            $dbNameCheck = Invoke-SqliteQuery -DataSource $script:DB `
                -Query "SELECT 1 FROM uploads WHERE file_name = @fn AND file_size = @fs AND file_size > 0 LIMIT 1" `
                -SqlParameters @{ fn = $name; fs = $len } -ErrorAction SilentlyContinue
            if ($dbNameCheck) {
                $mightBeDuplicate = $true
            }
        }

        if (-not $mightBeDuplicate) {
            return $false
        }

        $candidateHash = Get-FileHashSafe $filePath
        $existing = Invoke-SqliteQuery -DataSource $script:DB `
            -Query "SELECT content_hash FROM uploads WHERE file_name = @fn AND file_size = @fs AND file_size > 0 LIMIT 1" `
            -SqlParameters @{ fn = $name; fs = $len } -ErrorAction SilentlyContinue

        $isDuplicate = $false
        if ($existing -and $existing.content_hash) {
            if ($existing.content_hash -eq $candidateHash) {
                $isDuplicate = $true
            }
        } elseif ($existing) {
            $isDuplicate = $true
            if ($candidateHash) {
                Invoke-SqliteQuery -DataSource $script:DB `
                    -Query "UPDATE uploads SET content_hash = @h WHERE file_name = @fn AND file_size = @fs AND content_hash IS NULL" `
                    -SqlParameters @{ h = $candidateHash; fn = $name; fs = $len } -ErrorAction SilentlyContinue | Out-Null
            }
        }

        if ($isDuplicate) {
            Save-Upload $filePath "DUAL_BOOT_SYNC" $name $len $candidateHash | Out-Null
            return $true
        }
        return $false
    }

    function Test-IsSymlinkOrJunction($item) {
        if (-not $item) { return $false }
        try {
            if ($item -is [string]) {
                if ([System.IO.Directory]::Exists($item)) {
                    $item = New-Object System.IO.DirectoryInfo($item)
                } elseif ([System.IO.File]::Exists($item)) {
                    $item = New-Object System.IO.FileInfo($item)
                } else {
                    return $false
                }
            }
            if (-not ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
                return $false
            }
            # Reparse point is present: distinguish true links (Symlink, Junction, MountPoint) from Cloud Sync Reparse Points (OneDrive, iCloud, etc.)
            $lt = $item.LinkType
            if ($lt -and ($lt -eq "SymbolicLink" -or $lt -eq "Junction" -or $lt -eq "MountPoint")) {
                return $true
            }
            if ($item.PSObject.Properties["LinkTarget"] -and -not [string]::IsNullOrEmpty($item.LinkTarget)) {
                return $true
            }
            if ($item.PSObject.Properties["Target"] -and $item.Target) {
                return $true
            }
            return $false
        } catch {
            return $false
        }
    }

    function Test-IsEligibleMedia([System.IO.FileInfo]$fi) {
        if (-not $script:EXT.Contains($fi.Extension.ToLower())) { return $false }
        if ($fi.FullName.Contains("\Modules\")) { return $false }
        # Security: Skip symbolic links and junction directories (SEC-05), allow cloud sync files (OneDrive, iCloud)
        if (Test-IsSymlinkOrJunction $fi) { return $false }
        try {
            if ($fi.Directory -and (Test-IsSymlinkOrJunction $fi.Directory)) { return $false }
        } catch {}
        if ($script:inFlight.Contains($fi.FullName)) { return $false }
        if (-not $ForceResync -and (Test-IsDuplicateUpload $fi.FullName)) { return $false }
        return $true
    }

    function Invoke-Upload([string]$path, [int]$current = 1, [int]$total = 1) {
        if ($path.Contains("\Modules\")) { return }
        $ext = [System.IO.Path]::GetExtension($path).ToLower()
        if (-not $script:EXT.Contains($ext)) { return }
        if (-not $ForceResync -and (Test-IsDuplicateUpload $path)) { return }

        $name = [System.IO.Path]::GetFileName($path)
        $fileInfo = New-Object System.IO.FileInfo($path)
        if (-not $fileInfo.Exists) { return }
        # Security: Skip symbolic links and junction directories (SEC-05), allow cloud sync files (OneDrive, iCloud)
        if (Test-IsSymlinkOrJunction $fileInfo) { return }
        try {
            if ($fileInfo.Directory -and (Test-IsSymlinkOrJunction $fileInfo.Directory)) { return }
        } catch {}

        if (-not $script:inFlight.Add($path)) { return }

        # Mirror "what is being uploaded right now" into the heartbeat file so
        # `status` can show it from another process.
        Write-WatcherState -Fields @{
            current_file    = $name
            current_path    = $path
            current_size    = [long]$fileInfo.Length
            current_started = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        }

        try {
            $fileSizeMB = [Math]::Round($fileInfo.Length / 1MB, 2)
            if ($fileSizeMB -lt 1) {
                $sizeLabel = "$([Math]::Round($fileInfo.Length / 1KB, 1)) KB"
            } else {
                $sizeLabel = "$fileSizeMB MB"
            }

            Write-Host ""
            Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Detected  : $name ($sizeLabel)" -ForegroundColor Cyan
            Write-Host "             Path      : $path"                               -ForegroundColor DarkGray

            $status = Wait-ForFileReady $path
            if ($status -ne "READY") {
                if ($status -eq "NOT_FOUND") {
                    Remove-Retry $path
                    return
                }

                $prev = 0
                if ($script:retryMap.ContainsKey($path)) { $prev = $script:retryMap[$path] }
                Write-Log "File still downloading or locked ($name) - remaining in queue for completion." "WARN"
                # Do not count a not-ready file as a failed attempt; the
                # attempt counter is reserved for real upload failures.
                Save-Retry $path $prev
                return
            }

            # Start gotohp-cli and render live active progress bar with elapsed time
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $script:GOTOHP
            $uploadArgs = @()
            if ($script:CONFIG_ARGS.Count -gt 0) {
                $uploadArgs += $script:CONFIG_ARGS
            }
            if ($script:PROXY_ARGS.Count -gt 0) {
                $uploadArgs += $script:PROXY_ARGS
            }
            $uploadArgs += @("upload", "--no-tui")
            if ($Account) {
                $uploadArgs += @("--account", $Account)
            }
            if ($ForceResync) {
                $uploadArgs += @("--force")
            }
            if ($Album) {
                $uploadArgs += @("--album", $Album)
            }
            $uploadArgs += @($path)

            if ($psi.PSObject.Properties['ArgumentList']) {
                foreach ($arg in $uploadArgs) {
                    [void]$psi.ArgumentList.Add($arg)
                }
            } else {
                $psi.Arguments = ($uploadArgs | ForEach-Object { Format-WindowsArgument $_ }) -join " "
            }

            # The upload engine writes the byte counters the server confirmed
            # into this file. Older engines ignore the variable and the bar
            # falls back to an estimate.
            $progressFile = Join-Path ([System.IO.Path]::GetTempPath()) ("gotohp-progress-{0}.json" -f ([guid]::NewGuid().ToString('N')))
            try { $psi.EnvironmentVariables["GOTOHP_PROGRESS_FILE"] = $progressFile } catch {}

            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            # The engine writes UTF-8. Without an explicit encoding the
            # redirect decoder follows the console code page, so on a Chinese
            # Windows (GBK/936) the path in the JSON comes back as mojibake
            # and the result lookup by path silently misses -> every upload
            # is reported as "the upload engine reported no result" even
            # though the engine uploaded the file successfully.
            try {
                $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
                $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
            } catch {}

            $proc = [System.Diagnostics.Process]::Start($psi)
            $script:currentUploadProc = $proc
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $barWidth = 14

            # Asynchronously read standard output and standard error to avoid pipe deadlocks (BUG-02)
            $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
            $stderrTask = $proc.StandardError.ReadToEndAsync()

            # Overall cap for a single file. The cap scales with the file
            # size at a conservative 1 MB/s sustained rate, with a 30-minute
            # floor and a 3-hour ceiling, so a multi-GB file is never cut
            # off while it is still transferring. A dead connection is
            # caught much earlier by the stall detector below.
            $timeoutSeconds = [Math]::Max(1800, [Math]::Min(10800, [int]($fileInfo.Length / 1MB)))
            $hardCapSeconds = 10800
            $timedOut = $false
            $stalled = $false
            # Stall detection. A proxy tunnel can die without the socket
            # closing, and the upload engine then waits forever on a
            # connection that will never deliver another byte. The progress
            # file carries the byte count the server confirmed, so a frozen
            # count means the transfer is dead and has to be dropped.
            $stallTimeoutSec = 150
            $lastUploadedSeen = -1
            $lastProgressAt = Get-Date

            $fileBytes = [double]$fileInfo.Length
            $isMB = $fileBytes -ge 1MB
            $unitDiv = if ($isMB) { 1MB } else { 1KB }
            $unitName = if ($isMB) { "MB" } else { "KB" }
            $totalFormatted = [Math]::Round($fileBytes / $unitDiv, 1).ToString("0.0")

            # Scale baseline speed estimation: multi-GB files estimate using realistic sustained home upload speed (e.g. 2 MB/s ~ 16 Mbps)
            # to prevent the simulated progress bar from racing to 50% and stalling
            $estSpeed = if ($fileBytes -gt 1GB) {
                2MB
            } elseif ($script:lastUploadSpeed -and $script:lastUploadSpeed -gt 0) {
                $script:lastUploadSpeed
            } else {
                3MB
            }
            $estTotalSec = [Math]::Max(3.0, $fileBytes / $estSpeed)

            try {
                while (-not $proc.WaitForExit(150)) {
                    $elapsedSec = $sw.Elapsed.TotalSeconds

                    # Real counters from the upload engine, when it reports them.
                    # These are the bytes the server confirmed, so the bar and
                    # the ETA are facts instead of estimates.
                    $realUploaded = -1
                    $realTotal = -1
                    if ($progressFile) {
                        try {
                            $raw = [System.IO.File]::ReadAllText($progressFile)
                            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                                $state = ConvertFrom-Json $raw
                                foreach ($entry in $state.files) {
                                    if ($entry.file -eq $path) {
                                        $realUploaded = [long]$entry.uploaded
                                        $realTotal = [long]$entry.total
                                    }
                                }
                            }
                        } catch {}
                    }

                    # Kill the upload when the confirmed byte count stops
                    # advancing. The resumable session keeps the bytes the
                    # server already holds, so the retry continues from
                    # there instead of sending the file again.
                    if ($realUploaded -ge 0) {
                        if ($realUploaded -ne $lastUploadedSeen) {
                            $lastUploadedSeen = $realUploaded
                            $lastProgressAt = Get-Date
                        } elseif (((Get-Date) - $lastProgressAt).TotalSeconds -ge $stallTimeoutSec) {
                            $stalled = $true
                            $timedOut = $true
                            Safe-ConsoleWrite ("  [--------------] STALLED after {0:N0}s at {1:N1} MB - dropping the dead connection".PadRight(70))
                            Write-Host ""
                            Write-Log "STALLED | No confirmed bytes for $stallTimeoutSec seconds at $([Math]::Round($realUploaded/1MB,1)) MB - connection dropped, queued for retry" "WARN"
                            try { $proc.Kill() } catch {}
                            break
                        }
                    }

                    # Overall deadline. A transfer that keeps delivering
                    # confirmed bytes is alive, so the deadline moves out
                    # instead of killing a working upload. Only a transfer
                    # that stopped making progress gets dropped here.
                    if ($elapsedSec -ge $timeoutSeconds) {
                        $stillMoving = ($realUploaded -ge 0) -and (((Get-Date) - $lastProgressAt).TotalSeconds -lt $stallTimeoutSec)
                        if ($stillMoving -and $timeoutSeconds -lt $hardCapSeconds) {
                            $timeoutSeconds = [Math]::Min($hardCapSeconds, $timeoutSeconds + 600)
                            Write-Log "EXTENDED | Still transferring at $([Math]::Round($realUploaded/1MB,1)) MB after ${elapsedSec}s - deadline moved to ${timeoutSeconds}s, upload kept alive" "WARN"
                        } else {
                            $timedOut = $true
                            try {
                                $proc.Kill()
                            } catch {}
                            break
                        }
                    }

                    if ($realUploaded -ge 0 -and $realTotal -gt 0) {
                        $totalBytes = [double]$realTotal
                        $uploadedBytes = [double]$realUploaded
                        $ratio = [Math]::Min(1.0, $uploadedBytes / $totalBytes)
                    } else {
                        # Adaptive monotonic progression for smooth, realistic upload tracking without unmanaged code
                        $ratio = 0.0
                        if ($elapsedSec -lt $estTotalSec) {
                            $ratio = [Math]::Min(0.90, [Math]::Max(0.01, ($elapsedSec / $estTotalSec) * 0.90))
                        } else {
                            $overSec = $elapsedSec - $estTotalSec
                            $ratio = 0.90 + (0.09 * (1.0 - [Math]::Exp(-$overSec / [Math]::Max(30.0, $estTotalSec))))
                        }
                        $totalBytes = $fileBytes
                        $uploadedBytes = [Math]::Min($fileBytes * 0.99, $fileBytes * $ratio)
                    }

                    $pct = [Math]::Round($ratio * 100.0, 1)
                    $filled = [int][Math]::Floor($ratio * $barWidth)
                    $filled = [Math]::Max(0, [Math]::Min($barWidth, $filled))
                    $bar = ("#" * $filled) + ("-" * ($barWidth - $filled))

                    $currFormatted = [Math]::Round($uploadedBytes / $unitDiv, 1).ToString("0.0")
                    $totalNow = [Math]::Round($totalBytes / $unitDiv, 1).ToString("0.0")
                    $pctStr = ($pct.ToString("0.0")).PadLeft(5)

                    $timeStr = "$([Math]::Round($elapsedSec, 1).ToString('0.0'))s"
                    $etaStr = ""
                    if ($ratio -ge 0.99) {
                        $etaStr = ", finalizing..."
                    } elseif ($ratio -gt 0.03 -and $elapsedSec -gt 0.8) {
                        $speedBytes = $uploadedBytes / $elapsedSec
                        $remainBytes = [Math]::Max(0.0, $totalBytes - $uploadedBytes)
                        if ($speedBytes -gt 1024) {
                            $remainSec = $remainBytes / $speedBytes
                            $etaStr = ", " + (Format-RemainingTime $remainSec)
                        }
                    }

                    $progLine = "  [$bar] $pctStr% | $currFormatted / $totalNow $unitName ($timeStr$etaStr)"
                    Safe-ConsoleWrite ($progLine.PadRight(68))
                }
            } finally {
                $script:currentUploadProc = $null
                if ([System.IO.File]::Exists($portableConfig)) {
                    Protect-FileAcl $portableConfig
                }
                if ($progressFile) {
                    try { Remove-Item -LiteralPath $progressFile -Force -ErrorAction SilentlyContinue } catch {}
                }
            }

            $stdout = ""
            $stderr = ""
            try {
                $stdout = $stdoutTask.GetAwaiter().GetResult()
                $stderr = $stderrTask.GetAwaiter().GetResult()
            } catch {}

            $exitCode = if ($timedOut) { -1 } else { $proc.ExitCode }
            $totalTime = [Math]::Round($sw.Elapsed.TotalSeconds, 1)
            $doneBar = "#" * $barWidth

            $mediaKey = ""
            $cliErr = ""

            if ($stdout) {
                if ($stdout -match '"mediaKey":\s*"([^"]+)"') {
                    $mediaKey = $matches[1]
                }
                # Extract the error field without truncating at an escaped quote:
                # the CLI emits JSON, so an inner quote must not cut the message.
                if ($stdout -match '"error":\s*"((?:[^"\\]|\\.)*)"') {
                    $cliErr = $matches[1] -replace '\\"', '"'
                } elseif ($stdout -match '"message":\s*"((?:[^"\\]|\\.)*)"') {
                    $cliErr = $matches[1] -replace '\\"', '"'
                }
            }
            if (-not $cliErr -and $stderr) {
                $cliErr = $stderr.Trim()
            }

            $hasExplicitSuccess = ($stdout -match '"success":\s*true') -or (-not [string]::IsNullOrEmpty($mediaKey))
            $isSuccess = ($exitCode -eq 0) -and (-not $timedOut) -and (-not $cliErr) -and $hasExplicitSuccess

            if ($isSuccess) {
                $contentHash = Get-FileHashSafe $path
                if ($totalTime -ge 1.0 -and $fileBytes -ge 1MB) {
                    $speed = $fileBytes / $totalTime
                    $script:lastUploadSpeed = [Math]::Max(200KB, [Math]::Min(200MB, ($script:lastUploadSpeed * 0.4) + ($speed * 0.6)))
                }
                $avgSpeed = if ($totalTime -gt 0 -and $fileBytes -gt 0) {
                    $speed = $fileBytes / $totalTime
                    if ($speed -ge 1MB) {
                        " ($([Math]::Round($speed / 1MB, 1)) MB/s)"
                    } else {
                        " ($([Math]::Round($speed / 1KB, 1)) KB/s)"
                    }
                } else { "" }
                Safe-ConsoleWrite ("  [$doneBar] 100.0% [OK] Uploaded in $($totalTime)s$($avgSpeed): $name ($totalFormatted $unitName)".PadRight(70))
                Write-Host ""
                Write-Log "SUCCESS | $name ($totalFormatted $unitName in $($totalTime)s$($avgSpeed))" "OK"
                Save-Upload $path $mediaKey $name $fileInfo.Length $contentHash | Out-Null
            } else {
                if ($stalled) {
                    # Already logged when the stall was detected.
                } elseif ($timedOut) {
                    Safe-ConsoleWrite ("  [--------------] TIMED OUT after $($totalTime)s: $name".PadRight(70))
                    Write-Host ""
                    Write-Log "TIMEOUT | Upload exceeded ${timeoutSeconds}s threshold: $name" "ERROR"
                } else {
                    Safe-ConsoleWrite ("  [--------------] FAILED in $($totalTime)s: $name".PadRight(70))
                    Write-Host ""
                    if ($cliErr) {
                        Write-Log "CLI error for ${name}: $cliErr" "WARN"
                    }
                }

                $attempts = 1
                if ($script:retryMap.ContainsKey($path)) {
                    $attempts = $script:retryMap[$path] + 1
                }

                if ($attempts -ge $script:MAX_RETRY) {
                    Write-Log "GAVE UP after $attempts upload attempts: $name" "ERROR"
                    Remove-Retry $path
                } else {
                    $errSuffix = if ($cliErr) { " ($cliErr)" } else { "" }
                    Write-Log "FAILED upload$errSuffix (attempt $attempts/$($script:MAX_RETRY)) - queued for retry: $name" "WARN"
                    Save-Retry $path $attempts
                }
            }
        } catch {
            Write-Log "EXCEPTION for $([System.IO.Path]::GetFileName($path)): $_" "ERROR"
        } finally {
            $null = $script:inFlight.Remove($path)
            Write-WatcherState -Fields @{
                current_file    = ""
                current_path    = ""
                current_size    = 0
                current_started = ""
            }
        }
    }

    # -----------------------------------------------------------------
    # BATCH UPLOAD
    #
    # Hands a group of files to one upload engine process so the engine can
    # transfer them on several connections at the same time. The per file
    # rules (eligibility, duplicate check, readiness, retry accounting and
    # the database record) stay exactly the same as the single file path.
    # -----------------------------------------------------------------

    # Reads a JSON array that follows a key in a text blob. The engine prints
    # progress records and the final summary to the same stream, so the
    # summary has to be cut out by structure instead of by a blind match.
    function Get-JsonArray([string]$text, [string]$key) {
        if (-not $text) { return $null }
        $keyIdx = $text.LastIndexOf($key)
        if ($keyIdx -lt 0) { return $null }
        $start = $text.IndexOf('[', $keyIdx)
        if ($start -lt 0) { return $null }
        $depth = 0
        $inStr = $false
        $esc = $false
        for ($i = $start; $i -lt $text.Length; $i++) {
            $ch = $text[$i]
            if ($inStr) {
                if ($esc) { $esc = $false }
                elseif ($ch -eq [char]92) { $esc = $true }
                elseif ($ch -eq '"') { $inStr = $false }
                continue
            }
            if ($ch -eq '"') { $inStr = $true; continue }
            if ($ch -eq '[') {
                $depth++
            } elseif ($ch -eq ']') {
                $depth--
                if ($depth -eq 0) {
                    try { return ($text.Substring($start, $i - $start + 1) | ConvertFrom-Json) }
                    catch { return $null }
                }
            }
        }
        return $null
    }

    function Invoke-UploadBatch([string[]]$paths, [int]$index = 0, [int]$total = 0) {
        if (-not $paths -or $paths.Count -eq 0) { return }

        $ready = New-Object 'System.Collections.Generic.List[string]'
        foreach ($p in $paths) {
            if (-not $p) { continue }
            $ext = [System.IO.Path]::GetExtension($p).ToLower()
            if (-not $script:EXT.Contains($ext)) { continue }
            if (-not $ForceResync -and (Test-IsDuplicateUpload $p)) { continue }
            $fi = New-Object System.IO.FileInfo($p)
            if (-not $fi.Exists) { continue }
            if (Test-IsSymlinkOrJunction $fi) { continue }
            try {
                if ($fi.Directory -and (Test-IsSymlinkOrJunction $fi.Directory)) { continue }
            } catch {}
            if (-not $script:inFlight.Add($p)) { continue }

            $readyState = Wait-ForFileReady $p
            if ($readyState -ne "READY") {
                if ($readyState -eq "NOT_FOUND") {
                    Remove-Retry $p
                } else {
                    $prev = 0
                    if ($script:retryMap.ContainsKey($p)) { $prev = $script:retryMap[$p] }
                    Write-Log "File still downloading or locked ($([System.IO.Path]::GetFileName($p))) - remaining in queue for completion." "WARN"
                    Save-Retry $p $prev
                }
                $null = $script:inFlight.Remove($p)
                continue
            }
            $ready.Add($p)
        }

        if ($ready.Count -eq 0) { return }

        $cursor = 0
        while ($cursor -lt $ready.Count) {
            $chunk = New-Object 'System.Collections.Generic.List[string]'
            $end = [Math]::Min($cursor + $script:BATCH_SIZE, $ready.Count)
            while ($cursor -lt $end) { $chunk.Add($ready[$cursor]); $cursor++ }

            $chunkBytes = 0L
            foreach ($c in $chunk) {
                try { $chunkBytes += (New-Object System.IO.FileInfo($c)).Length } catch {}
            }

            Write-Host ""
            Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Batch    : $($chunk.Count) file(s), $([Math]::Round($chunkBytes/1MB,1)) MB, $script:UPLOAD_THREADS parallel connection(s)" -ForegroundColor Cyan

            Write-WatcherState -Fields @{
                current_file    = "$($chunk.Count) files in batch"
                current_path    = ($chunk -join '; ')
                current_size    = $chunkBytes
                current_started = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
            }

            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $script:GOTOHP
            $uploadArgs = @()
            if ($script:CONFIG_ARGS.Count -gt 0) { $uploadArgs += $script:CONFIG_ARGS }
            if ($script:PROXY_ARGS.Count -gt 0) { $uploadArgs += $script:PROXY_ARGS }
            $uploadArgs += @("upload", "--no-tui", "--threads", "$script:UPLOAD_THREADS")
            if ($Account) { $uploadArgs += @("--account", $Account) }
            if ($ForceResync) { $uploadArgs += @("--force") }
            $progressFile = Join-Path ([System.IO.Path]::GetTempPath()) ("gotohp-progress-{0}.json" -f ([guid]::NewGuid().ToString('N')))
            $uploadArgs += @("--progress-file", $progressFile)
            $uploadArgs += @($chunk.ToArray())

            if ($psi.PSObject.Properties['ArgumentList']) {
                foreach ($arg in $uploadArgs) { [void]$psi.ArgumentList.Add($arg) }
            } else {
                $psi.Arguments = ($uploadArgs | ForEach-Object { Format-WindowsArgument $_ }) -join " "
            }
            try { $psi.EnvironmentVariables["GOTOHP_PROGRESS_FILE"] = $progressFile } catch {}
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            # 显式指定 UTF-8：引擎输出是 UTF-8，若跟随控制台代码页（中文
            # Windows 是 GBK/936），JSON 里的路径会解成乱码，按路径查结果
            # 必然落空 -> 上传其实成功了却被记成 "engine reported no result"。
            try {
                $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
                $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
            } catch {}

            $proc = [System.Diagnostics.Process]::Start($psi)
            $script:currentUploadProc = $proc
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
            $stderrTask = $proc.StandardError.ReadToEndAsync()

            $timeoutSeconds = [Math]::Max(1800, [Math]::Min(10800, [int]($chunkBytes / 1MB)))
            $hardCapSeconds = 10800
            $timedOut = $false
            $stalled = $false
            $stallTimeoutSec = 180
            $lastSeen = -1L
            $lastProgressAt = Get-Date
            $barWidth = 14

            try {
                while (-not $proc.WaitForExit(200)) {
                    $elapsedSec = $sw.Elapsed.TotalSeconds

                    $moved = 0L
                    $totalSeen = 0L
                    if (Test-Path $progressFile) {
                        try {
                            $raw = [System.IO.File]::ReadAllText($progressFile)
                            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                                $pstate = ConvertFrom-Json $raw
                                foreach ($entry in $pstate.files) {
                                    $moved += [long]$entry.uploaded
                                    $totalSeen += [long]$entry.total
                                }
                            }
                        } catch {}
                    }

                    if ($moved -ne $lastSeen) {
                        $lastSeen = $moved
                        $lastProgressAt = Get-Date
                    } elseif ($moved -gt 0 -and ((Get-Date) - $lastProgressAt).TotalSeconds -ge $stallTimeoutSec) {
                        $stalled = $true
                        $timedOut = $true
                        Write-Host "  [--------------] STALLED after $stallTimeoutSec s - dropping the dead connection(s)" -ForegroundColor Yellow
                        Write-Log "STALLED | Batch of $($chunk.Count) file(s) made no progress for $stallTimeoutSec seconds - connection dropped" "WARN"
                        try { $proc.Kill() } catch {}
                        break
                    }

                    # Overall deadline. A batch that keeps delivering
                    # confirmed bytes is alive, so the deadline moves out
                    # instead of killing a working upload. Only a batch
                    # that stopped making progress gets dropped here.
                    if ($elapsedSec -ge $timeoutSeconds) {
                        $stillMoving = ($moved -gt 0) -and (((Get-Date) - $lastProgressAt).TotalSeconds -lt $stallTimeoutSec)
                        if ($stillMoving -and $timeoutSeconds -lt $hardCapSeconds) {
                            $timeoutSeconds = [Math]::Min($hardCapSeconds, $timeoutSeconds + 600)
                            Write-Log "EXTENDED | Batch still transferring at $([Math]::Round($moved/1MB,1)) MB after ${elapsedSec}s - deadline moved to ${timeoutSeconds}s, upload kept alive" "WARN"
                        } else {
                            $timedOut = $true
                            try { $proc.Kill() } catch {}
                            break
                        }
                    }

                    $pct = 0.0
                    if ($totalSeen -gt 0) { $pct = [Math]::Min(99.0, [Math]::Round(($moved * 100.0) / $totalSeen, 1)) }
                    $filled = [int][Math]::Floor(($pct / 100.0) * $barWidth)
                    $bar = ("#" * $filled) + ("-" * ($barWidth - $filled))
                    Safe-ConsoleWrite ("  [$bar] $pct% | $([Math]::Round($moved/1MB,1)) MB moved ($([Math]::Round($elapsedSec,0))s)")
                }
            } finally {
                $script:currentUploadProc = $null
                if ($progressFile) {
                    try { Remove-Item -LiteralPath $progressFile -Force -ErrorAction SilentlyContinue } catch {}
                }
            }

            $stdout = ""
            $stderr = ""
            try { $stdout = $stdoutTask.GetAwaiter().GetResult() } catch {}
            try { $stderr = $stderrTask.GetAwaiter().GetResult() } catch {}
            $batchTime = [Math]::Round($sw.Elapsed.TotalSeconds, 1)

            $results = Get-JsonArray $stdout '"results"'
            $byPath = @{}
            if ($results) {
                foreach ($r in $results) {
                    if ($r.path) { $byPath[$r.path] = $r }
                }
            }

            foreach ($c in $chunk) {
                $name = [System.IO.Path]::GetFileName($c)
                try {
                    $fi = New-Object System.IO.FileInfo($c)
                    $mediaKey = ""
                    $errMsg = ""
                    $ok = $false
                    $r = $null
                    if ($byPath.ContainsKey($c)) { $r = $byPath[$c] }
                    if ($r) {
                        if ($r.success -eq $true) { $ok = $true }
                        if ($r.mediaKey) { $mediaKey = $r.mediaKey }
                        if ($r.error) { $errMsg = $r.error }
                    } elseif ($stalled) {
                        $errMsg = "upload stalled and the connection was dropped"
                    } elseif ($timedOut) {
                        $errMsg = "upload exceeded the $timeoutSeconds s threshold"
                    } else {
                        $errMsg = "the upload engine reported no result"
                        if ($stderr) { $errMsg = $stderr.Trim() }
                    }

                    if ($ok -and $mediaKey) {
                        $contentHash = Get-FileHashSafe $c
                        Write-Log "SUCCESS | $name ($([Math]::Round($fi.Length/1MB,1)) MB, batch of $($chunk.Count) in $batchTime s)" "OK"
                        Save-Upload $c $mediaKey $name $fi.Length $contentHash | Out-Null
                    } else {
                        $attempts = 1
                        if ($script:retryMap.ContainsKey($c)) { $attempts = $script:retryMap[$c] + 1 }
                        if ($attempts -ge $script:MAX_RETRY) {
                            Write-Log "GAVE UP after $attempts upload attempts: $name" "ERROR"
                            Remove-Retry $c
                        } else {
                            Write-Log "FAILED upload ($errMsg) (attempt $attempts/$($script:MAX_RETRY)) - queued for retry: $name" "WARN"
                            Save-Retry $c $attempts
                        }
                    }
                } catch {
                    Write-Log "EXCEPTION for $($name): $_" "ERROR"
                } finally {
                    $null = $script:inFlight.Remove($c)
                }
            }
        }
    }

    # -----------------------------------------------------------------
    # 8. BINARY VALIDATION, ACCOUNT CHECK & DIAGNOSTICS
    # -----------------------------------------------------------------
    if (-not [System.IO.File]::Exists($script:GOTOHP)) {
        Write-Host "ERROR: gotohp binary not found in $script:BASE or system PATH." -ForegroundColor Red
        exit 1
    }

    if ($Account) {
        Write-Host "Setting active Google Photos account to: $Account" -ForegroundColor Cyan
        & $script:GOTOHP $script:CONFIG_ARGS creds set $Account 2>&1 | Out-Null
    }

    # The creds subcommand does not accept --proxy; only upload does.
    $listArgs = $script:CONFIG_ARGS + @("creds", "list")
    $credsOutput = & $script:GOTOHP $listArgs 2>&1 | Out-String

    # Auto-recovery: If credentials exist but none has '*', activate the first available account
    if ($credsOutput -notmatch "No credentials found" -and $credsOutput -notmatch "\*") {
        if ($credsOutput -match '(?m)^\s*([a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,})') {
            $firstAcc = $matches[1]
            Write-Host "  [Auto-Recovery] Activating Google Photos account: $firstAcc" -ForegroundColor Yellow
            & $script:GOTOHP $script:CONFIG_ARGS creds set $firstAcc 2>&1 | Out-Null
            $credsOutput = & $script:GOTOHP $listArgs 2>&1 | Out-String
        }
    }

    $hasAccount = ($credsOutput -notmatch "No credentials found") -and ($credsOutput -match "\*")
    if ($env:GOOGLEUNLIMITED_TEST_MODE -eq "1") {
        $hasAccount = $true
    }

    if (-not $hasAccount) {
        Write-Host ""
        Write-Host "==========================================================" -ForegroundColor Red
        Write-Host "  ACTION REQUIRED: No Google Account Logged In!"            -ForegroundColor Yellow
        Write-Host "==========================================================" -ForegroundColor Red
        Write-Host "  Please sign in to Google Photos first:"                  -ForegroundColor White
        Write-Host "    1. Double-click 'gotohp-x64.exe' to log in via GUI, OR" -ForegroundColor Gray
        Write-Host "    2. Run: .\gotohp-cli-x64.exe creds add"                 -ForegroundColor Gray
        Write-Host "==========================================================" -ForegroundColor Red
        Write-Host ""
        if (-not $StatusOnly) {
            exit 1
        }
    } else {
        if ($credsOutput -match '\*\s*([a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,})') {
            Write-Host "  Active Account: $($matches[1])" -ForegroundColor Green
        }
    }

    Initialize-DB

    Load-Cache

    if ($StatusOnly) {
        Write-Host ""
        Write-Host "==========================================================" -ForegroundColor Cyan
        Write-Host "  *  Google Photos Sync Status"                             -ForegroundColor Green
        Write-Host "  Database: $script:DB"                                     -ForegroundColor Gray
        Write-Host "==========================================================" -ForegroundColor Cyan
        
        # Display active background watcher service state
        $cleanBase = $script:BASE.ToLower().Replace("\", "_").Replace(":", "").Replace(" ", "_")
        $mutexName = "Local\GoogleUnlimited_Watcher_" + $cleanBase
        $watcherRunning = $false
        try {
            $m = [System.Threading.Mutex]::OpenExisting($mutexName)
            if ($m) {
                $m.Dispose()
                $watcherRunning = $true
            }
        } catch {}

        if ($watcherRunning) {
            Write-Host "  Watcher Service State: RUNNING (Active in Background)" -ForegroundColor Green
        } else {
            Write-Host "  Watcher Service State: STOPPED (Not running)" -ForegroundColor DarkGray
        }
        Write-Host ""
        
        $totalCountRow = Invoke-SqliteQuery -DataSource $script:DB -Query "SELECT COUNT(*) AS c FROM uploads" -ErrorAction SilentlyContinue
        $totalCount = if ($totalCountRow -and $totalCountRow.c) { [int]$totalCountRow.c } else { $script:history.Count }
        $retCount   = $script:retryMap.Count
        Write-Host "  Total Uploaded Files : $totalCount" -ForegroundColor Yellow
        Write-Host "  Pending Retries      : $retCount"   -ForegroundColor $(if ($retCount -gt 0) { "Red" } else { "Green" })
        
        $recent = Invoke-SqliteQuery -DataSource $script:DB `
            -Query "SELECT path, uploaded_at FROM uploads ORDER BY uploaded_at DESC LIMIT 10"
        if ($recent) {
            Write-Host ""
            Write-Host "  Last 10 Uploads:" -ForegroundColor Cyan
            foreach ($r in $recent) {
                $name = [System.IO.Path]::GetFileName($r.path)
                Write-Host "    [$($r.uploaded_at)] $name" -ForegroundColor Gray
            }
        }
        
        if ($retCount -gt 0) {
            Write-Host ""
            Write-Host "  Pending Retries in Queue:" -ForegroundColor DarkYellow
            foreach ($qf in $script:retryMap.Keys) {
                Write-Host "    $qf (attempt $($script:retryMap[$qf]))" -ForegroundColor DarkYellow
            }
        }

        Write-Host "==========================================================" -ForegroundColor Cyan
        return
    }

    if ($ShowLogs) {
        Write-Host ""
        Write-Host "==========================================================" -ForegroundColor Cyan
        Write-Host "  *  Google Photos Sync - Activity Logs (Last 30)"          -ForegroundColor Green
        Write-Host "  Database: $script:DB"                                     -ForegroundColor Gray
        Write-Host "==========================================================" -ForegroundColor Cyan

        $logRows = Invoke-SqliteQuery -DataSource $script:DB `
            -Query "SELECT timestamp, level, message FROM logs ORDER BY id DESC LIMIT 30"
        if ($logRows) {
            $logArray = @($logRows)
            [Array]::Reverse($logArray)
            foreach ($l in $logArray) {
                $color = switch ($l.level) {
                    "ERROR" { "Red" }
                    "WARN"  { "DarkYellow" }
                    "OK"    { "Green" }
                    default { "Gray" }
                }
                Write-Host "[$($l.timestamp)][$($l.level)] $($l.message)" -ForegroundColor $color
            }
        } else {
            Write-Host "  No activity logs found." -ForegroundColor DarkGray
        }
        Write-Host "==========================================================" -ForegroundColor Cyan
        return
    }

    # -----------------------------------------------------------------
    # 9. STARTUP BANNER & SYNCHRONIZATION ENGINE
    # -----------------------------------------------------------------
    Write-Host ""
    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host "  *  Google Photos Auto-Sync - gotohp (Portable Edition)"   -ForegroundColor Green
    Write-Host "  Location: $script:BASE"                                   -ForegroundColor Yellow
    Write-Host "  Database: $script:DB"                                     -ForegroundColor Gray
    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host "  Watched Folders:" -ForegroundColor DarkCyan
    foreach ($dir in $script:WATCH_DIRS) {
        Write-Host "    -> $dir" -ForegroundColor Gray
    }
    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host ""

    # Reset the heartbeat so `status` never reports a stale file from a
    # previous run.
    Write-WatcherState -Fields @{
        phase           = "scanning"
        index           = 0
        total           = 0
        queue_remaining = -1
        current_file    = ""
        current_path    = ""
        current_size    = 0
        current_started = ""
    }

    # -----------------------------------------------------------------
    # 10. PERIODIC MAINTENANCE + MAIN LOOP
    #
    # The retry flush and the safety sweep are shared by the startup scan and
    # the main loop. The startup scan on a large library can run for hours,
    # so without this the retry queue would stay frozen until it finished.
    # -----------------------------------------------------------------

    # Flushes the retry queue. Every attempt is synchronous, so only a bounded
    # number of files is processed per call to keep the caller responsive.
    function Invoke-RetryFlush([int]$maxFiles = 10) {
        if ($script:retryMap.Count -eq 0) { return }
        $processed = 0
        $flushBatch = New-Object 'System.Collections.Generic.List[string]'
        foreach ($qf in @($script:retryMap.Keys)) {
            if ($processed -ge $maxFiles) { break }
            if ($script:inFlight.Contains($qf)) { continue }

            $alreadyUploaded = $script:history.Contains($qf)
            if (-not $alreadyUploaded) {
                $dbCheck = Invoke-SqliteQuery -DataSource $script:DB `
                    -Query "SELECT 1 FROM uploads WHERE path = @p LIMIT 1" `
                    -SqlParameters @{ p = $qf } -ErrorAction SilentlyContinue
                if ($dbCheck) {
                    $alreadyUploaded = $true
                    Add-ToCache -path $qf
                }
            }
            if ($alreadyUploaded) {
                Remove-Retry $qf
                continue
            }
            if (-not [System.IO.File]::Exists($qf)) {
                Remove-Retry $qf
                continue
            }
            $flushBatch.Add($qf)
            $processed++
            if ($flushBatch.Count -ge $script:BATCH_SIZE) {
                Invoke-UploadBatch $flushBatch.ToArray() 1 1
                $flushBatch.Clear()
            }
        }
        if ($flushBatch.Count -gt 0) {
            Invoke-UploadBatch $flushBatch.ToArray() 1 1
        }
    }

    # Recursive safety sweep over the watched directories.
    # maxFiles limits how many files are uploaded in one sweep so a large
    # backlog does not block the main loop for hours.
    function Invoke-SafetySweep([int]$maxFiles = 0) {
        $script:SWEEP_INTERVAL_SECS = $script:SWEEP_BASE_SECS + (Get-Random -Minimum (-$script:SWEEP_JITTER_SECS) -Maximum $script:SWEEP_JITTER_SECS)
        $found = 0
        foreach ($dir in $script:WATCH_DIRS) {
            if ($maxFiles -gt 0 -and $found -ge $maxFiles) { break }
            if (-not [System.IO.Directory]::Exists($dir)) { continue }
            try {
                # Collect the candidates first, then upload with a real loop so
                # the file limit can break out of it. A `return` inside
                # ForEach-Object only leaves the script block, not the sweep.
                $candidates = @(
                    Get-ChildItem -LiteralPath $dir -File -Recurse -ErrorAction SilentlyContinue |
                        Where-Object {
                            -not (Test-IsSymlinkOrJunction $_) -and
                            (-not $_.Directory -or -not (Test-IsSymlinkOrJunction $_.Directory))
                        } |
                        Where-Object { Test-IsEligibleMedia $_ } |
                        Where-Object { -not (Test-IsDuplicateUpload $_.FullName) }
                )
                $sweepBatch = New-Object 'System.Collections.Generic.List[string]'
                foreach ($cand in $candidates) {
                    if ($maxFiles -gt 0 -and $found -ge $maxFiles) { break }
                    Write-Log "Sweep detected new file: $($cand.Name)" "INFO"
                    $sweepBatch.Add($cand.FullName)
                    $found++
                    if ($sweepBatch.Count -ge $script:BATCH_SIZE) {
                        Invoke-UploadBatch $sweepBatch.ToArray() 1 1
                        $sweepBatch.Clear()
                    }
                }
                if ($sweepBatch.Count -gt 0) {
                    Invoke-UploadBatch $sweepBatch.ToArray() 1 1
                }
            } catch {
                Write-Log "Sweep error in $dir - $_" "WARN"
            }
        }
        # Clean up memory in long-running background sessions
        [System.GC]::Collect()
    }

    # Runs whichever periodic task is due. -force runs the retry flush only,
    # which is what the startup scan needs between batches.
    function Invoke-PeriodicMaintenance([switch]$force) {
        $now = [DateTime]::Now

        # The startup scan (Phase 1) calls this every 20 files, i.e. before the
        # Phase 2 setup used to initialise these two timestamps. An undefined
        # value makes `$now - $script:lastX` a terminating error under
        # $ErrorActionPreference = 'Stop', which silently killed the watcher
        # after exactly 20 uploads. Seed and re-check them here, and never let
        # maintenance errors escape.
        if ($script:lastRetryFlush -isnot [datetime]) { $script:lastRetryFlush = [DateTime]::MinValue }
        if ($script:lastSweep -isnot [datetime]) { $script:lastSweep = [DateTime]::MinValue }

        try {
            if (($now - $script:lastRetryFlush).TotalSeconds -ge 30) {
                $script:lastRetryFlush = $now
                # A small batch keeps the caller responsive; the startup scan
                # calls this between batches of its own.
                if ($force) { Invoke-RetryFlush -maxFiles 3 } else { Invoke-RetryFlush -maxFiles 10 }
            }

            if (-not $force -and ($now - $script:lastSweep).TotalSeconds -ge $script:SWEEP_INTERVAL_SECS) {
                $script:lastSweep = $now
                Invoke-SafetySweep
            }
        } catch {
            Write-Log "Periodic maintenance error (watcher keeps running): $_" "WARN"
        }
    }

    # Phase 1 below calls Invoke-PeriodicMaintenance, so these must exist first.
    $script:lastSweep = [DateTime]::MinValue
    $script:lastRetryFlush = [DateTime]::MinValue

    # Retry queued files first. They already failed once, so they take
    # priority over a fresh full scan of never-seen files.
    if ($script:retryMap.Count -gt 0) {
        Write-Host "[Phase 0] Flushing $($script:retryMap.Count) retry-queued file(s) first..." -ForegroundColor Cyan
        $retryGuard = 0
        while ($script:retryMap.Count -gt 0 -and $retryGuard -lt 500) {
            $before = $script:retryMap.Count
            Invoke-RetryFlush -maxFiles 10
            $retryGuard++
            if ($script:retryMap.Count -ge $before) { break }
        }
        Write-Host "[Phase 0] Retry flush done ($($script:retryMap.Count) still pending)." -ForegroundColor Cyan
    }

    # Phase 1 - Startup scan for unrecorded files
    Write-Host "[Phase 1] Scanning for unrecorded files..." -ForegroundColor Cyan

    $unrecorded = New-Object 'System.Collections.Generic.List[System.IO.FileInfo]'

    foreach ($dir in $script:WATCH_DIRS) {
        try {
            Get-ChildItem -LiteralPath $dir -File -Recurse -ErrorAction SilentlyContinue |
                Where-Object {
                    -not (Test-IsSymlinkOrJunction $_) -and
                    (-not $_.Directory -or -not (Test-IsSymlinkOrJunction $_.Directory))
                } |
                Where-Object { Test-IsEligibleMedia $_ } |
                Where-Object { $ForceResync -or (-not (Test-IsDuplicateUpload $_.FullName)) } |
                ForEach-Object { $unrecorded.Add($_) }
        } catch {
            Write-Log "Scan error in $dir - $_" "WARN"
        }
    }

    # Include pending retry queue files
    foreach ($qf in @($script:retryMap.Keys)) {
        $fi = New-Object System.IO.FileInfo($qf)
        if ($fi.Exists -and ($ForceResync -or (-not (Test-IsDuplicateUpload $qf)))) {
            $unrecorded.Add($fi)
        }
    }

    if ($unrecorded.Count -eq 0) {
        Write-Host "[Phase 1] [OK] Everything backed up - zero new files." -ForegroundColor Green
    } else {
        $total = $unrecorded.Count
        Write-Host "[Phase 1] Found $total file(s) to upload." -ForegroundColor Yellow
        $script:stateTotal = $total
        $script:stateIndex = 0
        Write-WatcherState -Fields @{ phase = "uploading"; index = 0; total = $total; queue_remaining = $total }
        $i = 0
        $batch = New-Object 'System.Collections.Generic.List[string]'
        $batchSeen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($f in $unrecorded) {
            $i++
            $script:stateIndex = $i
            Write-WatcherState -Fields @{ index = $i; total = $total; queue_remaining = ($total - $i) }
            $pct = [Math]::Round(($i / $total) * 100)
            Write-Progress -Activity "Startup sync" -Status "[$i/$total] $($f.Name)" -PercentComplete $pct
            # The same file can be listed twice (once by the scan and
            # once by the retry queue), and handing the engine the same path
            # twice would upload it twice.
            if (-not $batchSeen.Add($f.FullName)) { continue }
            $batch.Add($f.FullName)

            # The startup scan can run for hours on a large library. Yield
            # after every batch so the periodic maintenance tasks (retry
            # flush and safety sweep) still run instead of being starved
            # until the scan finishes.
            if ($batch.Count -ge $script:BATCH_SIZE) {
                Invoke-UploadBatch $batch.ToArray() $i $total
                $batch.Clear()
                Invoke-PeriodicMaintenance -force
            }
        }
        if ($batch.Count -gt 0) {
            Invoke-UploadBatch $batch.ToArray() $i $total
        }
        Write-Progress -Activity "Startup sync" -Completed
        Write-Host "[Phase 1] [OK] Startup sync complete ($total file(s))." -ForegroundColor Green
    }

    # Phase 2 - Real-time watchers
    $script:stateTotal = 0
    $script:stateIndex = 0
    Write-WatcherState -Fields @{ phase = "watching"; index = 0; total = 0; queue_remaining = 0 }
    Write-Host ""
    Write-Host "[Phase 2] Real-time watcher active." -ForegroundColor Yellow
    Write-Host "  Waiting for new downloads... Press Ctrl+C to stop." -ForegroundColor DarkGray
    Write-Host ""

    $script:recentEvents = New-Object 'System.Collections.Generic.Dictionary[string,DateTime]' ([System.StringComparer]::OrdinalIgnoreCase)

    function Process-WatchEvent([string]$evPath) {
        if (-not $evPath) { return }
        if ([System.IO.Directory]::Exists($evPath)) {
            # Subfolder added or moved into watched directory (Issue #13)
            try {
                Get-ChildItem -LiteralPath $evPath -File -Recurse -ErrorAction SilentlyContinue |
                    Where-Object {
                        -not (Test-IsSymlinkOrJunction $_) -and
                        (-not $_.Directory -or -not (Test-IsSymlinkOrJunction $_.Directory))
                    } |
                    Where-Object { Test-IsEligibleMedia $_ } |
                    ForEach-Object {
                        Process-WatchEvent $_.FullName
                    }
            } catch {
                Write-Log "Error scanning added subfolder $evPath - $_" "WARN"
            }
            return
        }

        $ext = [System.IO.Path]::GetExtension($evPath).ToLower()
        if (-not $script:EXT.Contains($ext)) { return }

        # Debounce duplicate filesystem events within 1.5 seconds
        $now = [DateTime]::Now
        $shouldProcess = $false
        if ($script:recentEvents.ContainsKey($evPath)) {
            $diff = ($now - $script:recentEvents[$evPath]).TotalSeconds
            if ($diff -ge 1.5) {
                $script:recentEvents[$evPath] = $now
                $shouldProcess = $true
            }
        } else {
            $script:recentEvents[$evPath] = $now
            $shouldProcess = $true
        }

        if ($shouldProcess) {
            # Prune debouncer entries older than 60 seconds when table grows
            if ($script:recentEvents.Count -gt 200) {
                $cutoff = $now.AddSeconds(-60)
                $expiredKeys = @($script:recentEvents.Keys | Where-Object { $script:recentEvents[$_] -lt $cutoff })
                foreach ($k in $expiredKeys) {
                    $null = $script:recentEvents.Remove($k)
                }
            }
            Invoke-Upload $evPath 1 1
        }
    }

    $action = {
        try {
            $p = $Event.SourceEventArgs.FullPath
            if ($p) {
                Process-WatchEvent $p
            }
        } catch {
            Write-Log "Error processing watcher event: $_" "WARN"
        }
    }

    $script:watchers = New-Object 'System.Collections.Generic.List[System.IO.FileSystemWatcher]'

    foreach ($dir in $script:WATCH_DIRS) {
        try {
            $w = New-Object System.IO.FileSystemWatcher
            $w.Path                  = $dir
            $w.IncludeSubdirectories = $true
            $w.InternalBufferSize    = 65536
            $w.NotifyFilter          = [System.IO.NotifyFilters]::FileName -bor `
                                       [System.IO.NotifyFilters]::LastWrite -bor `
                                       [System.IO.NotifyFilters]::Size -bor `
                                       [System.IO.NotifyFilters]::CreationTime -bor `
                                       [System.IO.NotifyFilters]::DirectoryName

            Register-ObjectEvent $w 'Error' -Action {
                Write-Log "FSW buffer overflow on $($Event.Sender.Path)" "WARN"
            } | Out-Null
            Register-ObjectEvent $w 'Created' -Action $action | Out-Null
            Register-ObjectEvent $w 'Changed' -Action $action | Out-Null
            Register-ObjectEvent $w 'Renamed' -Action $action | Out-Null

            $w.EnableRaisingEvents = $true
            $script:watchers.Add($w)
        } catch {
            Write-Log "Could not watch $dir - $_" "WARN"
        }
    }

    $script:lastSweep = [DateTime]::MinValue
    $script:lastRetryFlush = [DateTime]::MinValue
    $lastHeartbeat = [DateTime]::MinValue
    while ($true) {
        Start-Sleep -Seconds 1
        Invoke-PeriodicMaintenance
        # Refresh the heartbeat so `status` can tell a live watcher from a stale
        # state file. Only the cheap fields are touched here; the current-file
        # fields are owned by Invoke-Upload.
        if (([DateTime]::Now - $lastHeartbeat).TotalSeconds -ge 10) {
            $lastHeartbeat = [DateTime]::Now
            Write-WatcherState -Fields @{ phase = "watching" }
        }
    }
} finally {
    if ($script:watchers) {
        foreach ($w in $script:watchers) {
            try {
                $w.EnableRaisingEvents = $false
                $w.Dispose()
            } catch {}
        }
    }
    Get-EventSubscriber -ErrorAction SilentlyContinue |
        Where-Object { $_.SourceIdentifier -notlike "PowerShell*" } |
        Unregister-Event -ErrorAction SilentlyContinue

    if ($script:currentUploadProc -and -not $script:currentUploadProc.HasExited) {
        try {
            $script:currentUploadProc.Kill()
        } catch {}
        $script:currentUploadProc = $null
    }

    if ($script:hasInstanceMutex -and $script:instanceMutex) {
        try {
            $script:instanceMutex.ReleaseMutex()
        } catch {}
        $script:hasInstanceMutex = $false
    }
    if ($script:instanceMutex) {
        try {
            $script:instanceMutex.Dispose()
        } catch {}
        $script:instanceMutex = $null
    }

    if (-not ($StatusOnly -or $ShowLogs -or $CheckRunning -or $ManageDirs -or $AddWatchDir -or $RemoveWatchDir -or $ResetWatchDirs -or $ListWatchDirs -or $EnableStartup -or $DisableStartup -or $StopWatcher -or $UpdateApp)) {
        Write-Host ""
        Write-Host "Watcher stopped. Database: $script:DB" -ForegroundColor Red
        if (Get-Command -Name Invoke-SqliteQuery -ErrorAction SilentlyContinue) {
            Write-Log "Watcher stopped cleanly." "INFO"
        }
    }
} catch {
    # Before this, a terminating error shut the watcher down while only logging
    # the harmless "stopped cleanly" line, which made these deaths invisible.
    $fatal = $_
    $where = "unknown"
    if ($fatal.InvocationInfo -and $fatal.InvocationInfo.ScriptName) {
        $where = "$(Split-Path -Leaf $fatal.InvocationInfo.ScriptName):$($fatal.InvocationInfo.ScriptLineNumber)"
    }
    Write-Host ""
    Write-Host "FATAL: watcher stopped because of an error at $where" -ForegroundColor Red
    Write-Host "  $($fatal.Exception.Message)" -ForegroundColor Red
    if (Get-Command -Name Invoke-SqliteQuery -ErrorAction SilentlyContinue) {
        Write-Log "FATAL: watcher stopped due to an error at ${where}: $($fatal.Exception.Message)" "ERROR"
    }
}
