<#
Project Singularity installer for Windows.

Sets up a FiveM server with Project Singularity as the monitor resource:
FXServer artifact, panel release, framework database, optional Apache
reverse proxy and a Windows service. The rest happens in the browser wizard.

Usage (elevated PowerShell):
    irm https://raw.githubusercontent.com/Sp3arHead/Project-Singularity-Dist/main/setup.ps1 | iex

Or download setup.ps1 and right click > Run with PowerShell: it asks Windows
for Administrator rights itself and keeps its window open at the end.

With options:
    & ([scriptblock]::Create((irm https://raw.githubusercontent.com/Sp3arHead/Project-Singularity-Dist/main/setup.ps1))) --dir D:\FiveM --yes

Options: --dir <path>, --build <n>, --tag <tag>, --no-apache, --no-mariadb, --yes, --help

Everything this script creates is removed again if a step fails.
Passwords, keys and tokens are never written to the log file.
Compatible with Windows PowerShell 5.1.
#>

function Invoke-SingularityInstaller {
    param([string[]]$CliArgs)

    #Version 1 only flags unset variables; API responses may lack optional fields
    Set-StrictMode -Version 1
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

    #MARK: Constants
    $DistRepo = 'Sp3arHead/Project-Singularity-Dist'
    $ReleaseAsset = 'monitor.zip'
    #GitHub API base of the release repository, overridable for mirrors and tests
    $DistApi = if ($env:SINGULARITY_DIST_API) { $env:SINGULARITY_DIST_API } else { "https://api.github.com/repos/$DistRepo" }
    $ArtifactListUrl = if ($env:SINGULARITY_ARTIFACT_LIST_URL) { $env:SINGULARITY_ARTIFACT_LIST_URL } else { 'https://artifacts.jgscripts.com/json' }
    #The old runtime.fivem.net directory listing now only redirects to this page.
    $CfxListingUrl = 'https://docs.fivem.net/docs/server-download/?platform=legacy&os=windows&branch=latest'
    $CfxDownloadHosts = '^https://(cfx-downloads\.akamaized\.net|runtime\.fivem\.net)/'
    $CfxChangelogUrl = 'https://changelogs-live.fivem.net/api/changelog/versions/win32/server'
    $DefaultDir = 'C:\FiveM'
    $PanelPort = 40120
    $GamePort = 30120
    $DbName = 'singularity_framework'
    $DbUser = 'sg_framework'
    $DbUserHosts = @('localhost', '127.0.0.1')
    $ServiceName = 'singularity'
    $ServiceDisplayName = 'Project Singularity'
    $ApacheSiteFile = 'singularity.conf'
    $ArtifactListSize = 10
    $MaxMonitorBackups = 3
    $NetTimeout = 30
    $NetRetries = 3
    $NetRetryDelay = 5

    #MARK: Options
    $opt = @{ Dir = ''; Build = ''; Tag = ''; NoApache = $false; NoMariaDb = $false; Yes = $false }
    $i = 0
    while ($i -lt $CliArgs.Count) {
        $a = $CliArgs[$i]
        switch -Regex ($a) {
            '^(--dir|-Dir)$' { $opt.Dir = $CliArgs[$i + 1]; $i += 2; continue }
            '^(--build|-Build)$' { $opt.Build = $CliArgs[$i + 1]; $i += 2; continue }
            '^(--tag|-Tag)$' { $opt.Tag = $CliArgs[$i + 1]; $i += 2; continue }
            '^(--no-apache|-NoApache)$' { $opt.NoApache = $true; $i++; continue }
            '^(--no-mariadb|-NoMariaDb)$' { $opt.NoMariaDb = $true; $i++; continue }
            '^(--yes|-Yes|-y)$' { $opt.Yes = $true; $i++; continue }
            '^(--help|-Help|-h)$' {
                Write-Host @'
Project Singularity installer for Windows

Options:
  --dir <path>     Installation folder (default: C:\FiveM)
  --build <n>      FXServer artifact build number (default: recommended build)
  --tag <tag>      Panel release tag (default: newest release, pre-releases included)
  --no-apache      Do not install or configure Apache, the panel is reached via its port
  --no-mariadb     Do not install MariaDB; an existing MariaDB/MySQL server is required
  --yes            Accept all defaults without asking
  --help           Show this help

If Project Singularity is already installed, the installer offers to update
or to uninstall it.

Supported systems: Windows 10, Windows 11, Windows Server 2019, Windows Server 2022.
'@
                return
            }
            default { throw "Unknown option: $a (use --help)" }
        }
    }
    if ($opt.Build -and $opt.Build -notmatch '^\d+$') { throw '--build must be a build number, for example 35945.' }

    #MARK: Rollback state
    $state = @{
        Ok = $false
        CreatedPaths = New-Object System.Collections.ArrayList
        CreatedDb = $false
        CreatedDbUser = $false
        CreatedService = $false
        ServiceWasRunning = $false
        CreatedApacheSite = ''
        ApacheConf = ''
        ApacheService = ''
        MonitorPath = ''
        MonitorBackup = ''
        MonitorInstalled = $false
        LogFile = ''
        Csc = ''
        MySqlExe = $null
        DbRootPassword = $null
    }

    #MARK: Logging
    #The log starts in a temp file and moves next to the install folder once it is known.
    $state.LogFile = Join-Path $env:TEMP ("singularity-install-{0}.log" -f [guid]::NewGuid().ToString('N'))
    $WorkDir = Join-Path $env:TEMP ("singularity-work-{0}" -f [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null

    function Write-Log([string]$msg) {
        Add-Content -LiteralPath $state.LogFile -Value ("[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg) -Encoding UTF8
    }
    function Info([string]$msg) { Write-Host "==> $msg" -ForegroundColor Cyan; Write-Log "INFO  $msg" }
    function Ok([string]$msg) { Write-Host "  + $msg" -ForegroundColor Green; Write-Log "OK    $msg" }
    function Warn([string]$msg) { Write-Host "  ! $msg" -ForegroundColor Yellow; Write-Log "WARN  $msg" }
    function Fail([string]$msg) { Write-Log "ERROR $msg"; throw $msg }

    #Runs an external program with its output in the log only. Never pass secrets as arguments.
    function Invoke-Logged([string]$file, [string[]]$arguments) {
        Write-Log ("RUN   {0} {1}" -f $file, ($arguments -join ' '))
        #PS 5.1 turns native stderr lines into terminating errors under 'Stop'
        $ErrorActionPreference = 'Continue'
        $out = & $file @arguments 2>&1
        $code = $LASTEXITCODE
        $ErrorActionPreference = 'Stop'
        if ($out) { Add-Content -LiteralPath $state.LogFile -Value ($out | Out-String) -Encoding UTF8 }
        if ($code -ne 0) { throw "$file exited with code $code" }
    }

    #MARK: Prompts
    function Ask([string]$prompt, [string]$default) {
        if ($opt.Yes) { return $default }
        $answer = Read-Host "$prompt [$default]"
        if ([string]::IsNullOrWhiteSpace($answer)) { return $default }
        return $answer.Trim()
    }
    function Confirm-Choice([string]$prompt, [bool]$default = $true) {
        if ($opt.Yes) { return $default }
        $hint = if ($default) { '[Y/n]' } else { '[y/N]' }
        $answer = Read-Host "$prompt $hint"
        if ([string]::IsNullOrWhiteSpace($answer)) { return $default }
        return $answer.Trim().ToLower() -in @('y', 'yes')
    }
    function New-Secret([int]$length) {
        #alphanumeric only, so it never needs quoting in SQL, JSON or a command line
        $chars = [char[]]'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789'
        $bytes = New-Object byte[] ($length * 2)
        $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
        $sb = New-Object Text.StringBuilder
        while ($sb.Length -lt $length) {
            $rng.GetBytes($bytes)
            foreach ($b in $bytes) {
                #rejection sampling keeps the distribution even
                if ($b -lt 248 -and $sb.Length -lt $length) { [void]$sb.Append($chars[$b % 62]) }
            }
        }
        return $sb.ToString()
    }

    #MARK: Network
    #Small requests: whole request limited to NetTimeout seconds, retried.
    function Invoke-Fetch([string]$url) {
        for ($attempt = 0; $attempt -le $NetRetries; $attempt++) {
            try {
                Write-Log "GET   $url"
                return Invoke-RestMethod -Uri $url -TimeoutSec $NetTimeout -UseBasicParsing -Headers @{ 'User-Agent' = 'project-singularity-installer' }
            } catch {
                Write-Log "request failed: $($_.Exception.Message)"
                if ($attempt -lt $NetRetries) { Start-Sleep -Seconds $NetRetryDelay }
            }
        }
        return $null
    }
    #Large downloads: connection limited to NetTimeout seconds, aborted if the
    #transfer stalls for NetTimeout seconds, retried.
    function Invoke-Download([string]$url, [string]$dest) {
        for ($attempt = 0; $attempt -le $NetRetries; $attempt++) {
            Write-Log "GET   $url"
            & curl.exe -fSL --connect-timeout $NetTimeout --speed-limit 1 --speed-time $NetTimeout `
                -A 'project-singularity-installer' --progress-bar -o $dest $url
            if ($LASTEXITCODE -eq 0) { return }
            Write-Log "download failed with curl exit code $LASTEXITCODE"
            if ($attempt -lt $NetRetries) { Start-Sleep -Seconds $NetRetryDelay }
        }
        Fail "Download failed: $url"
    }

    function New-TrackedDir([string]$path) {
        if (-not (Test-Path -LiteralPath $path)) {
            New-Item -ItemType Directory -Path $path -Force | Out-Null
            [void]$state.CreatedPaths.Add($path)
            Write-Log "created $path"
        }
    }

    #SQL goes through stdin and the root password through MYSQL_PWD, so neither
    #shows up in the process list or the log.
    function Invoke-MySql([string]$sql, [switch]$Scalar) {
        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = $state.MySqlExe
        $psi.Arguments = '-uroot -h127.0.0.1 -N -B'
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false
        if ($state.DbRootPassword) { $psi.EnvironmentVariables['MYSQL_PWD'] = $state.DbRootPassword }
        $p = [Diagnostics.Process]::Start($psi)
        $p.StandardInput.Write($sql)
        $p.StandardInput.Close()
        $out = $p.StandardOutput.ReadToEnd()
        $err = $p.StandardError.ReadToEnd()
        $p.WaitForExit()
        if ($p.ExitCode -ne 0) { throw "mysql failed: $err" }
        if ($Scalar) { return $out.Trim() }
        return $out
    }

    function Invoke-Rollback {
        Warn 'Installation failed, rolling back the changes of this run.'
        $ErrorActionPreference = 'Continue'

        if ($state.CreatedService) {
            & sc.exe stop $ServiceName *>> $state.LogFile
            Start-Sleep -Seconds 3
            & sc.exe delete $ServiceName *>> $state.LogFile
            Write-Log "removed service $ServiceName"
        } elseif ($state.ServiceWasRunning) {
            & sc.exe start $ServiceName *>> $state.LogFile
        }

        if ($state.CreatedApacheSite) {
            Remove-Item -LiteralPath $state.CreatedApacheSite -Force -ErrorAction SilentlyContinue
            if ($state.ApacheConf) {
                $conf = Get-Content -LiteralPath $state.ApacheConf -Raw
                $conf = $conf -replace "(?m)^# Project Singularity \(setup\.ps1\)\r?\nInclude .*\r?\n", ''
                Set-Content -LiteralPath $state.ApacheConf -Value $conf -Encoding ASCII -NoNewline
            }
            if ($state.ApacheService) { Restart-Service -Name $state.ApacheService -ErrorAction SilentlyContinue }
            Write-Log 'removed the Apache site'
        }

        if ($state.MySqlExe) {
            if ($state.CreatedDbUser) {
                foreach ($h in $DbUserHosts) {
                    try { Invoke-MySql ("DROP USER IF EXISTS '{0}'@'{1}';" -f $DbUser, $h) | Out-Null } catch { Write-Log $_.Exception.Message }
                }
                Write-Log "dropped database user $DbUser"
            }
            if ($state.CreatedDb) {
                try { Invoke-MySql ("DROP DATABASE IF EXISTS ``{0}``;" -f $DbName) | Out-Null } catch { Write-Log $_.Exception.Message }
                Write-Log "dropped database $DbName"
            }
        }

        if ($state.MonitorInstalled -and $state.MonitorPath) {
            Remove-Item -LiteralPath $state.MonitorPath -Recurse -Force -ErrorAction SilentlyContinue
            if ($state.MonitorBackup -and (Test-Path -LiteralPath $state.MonitorBackup)) {
                Move-Item -LiteralPath $state.MonitorBackup -Destination $state.MonitorPath
                Write-Log 'restored the previous monitor folder'
            }
        }

        for ($j = $state.CreatedPaths.Count - 1; $j -ge 0; $j--) {
            Remove-Item -LiteralPath $state.CreatedPaths[$j] -Recurse -Force -ErrorAction SilentlyContinue
            if (Test-Path -LiteralPath $state.CreatedPaths[$j]) {
                Warn "Could not remove $($state.CreatedPaths[$j]), please delete it by hand."
            } else {
                Write-Log "removed $($state.CreatedPaths[$j])"
            }
        }
        Warn "Rollback finished. Details: $($state.LogFile)"
    }

    #MARK: Checks
    function Test-Os {
        $os = Get-CimInstance Win32_OperatingSystem
        $build = [int]$os.BuildNumber
        $isServer = $os.ProductType -ne 1
        Write-Log ("OS: {0} build {1}, {2}" -f $os.Caption, $build, $env:PROCESSOR_ARCHITECTURE)
        if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64') { Fail 'FXServer for Windows only runs on 64-bit x86 systems.' }
        $supported = if ($isServer) { $build -in @(17763, 20348) } else { $build -ge 10240 }
        if ($supported) {
            Ok "System: $($os.Caption)"
        } else {
            Warn "This system ($($os.Caption)) is not supported. Supported: Windows 10/11, Windows Server 2019/2022."
            if (-not (Confirm-Choice 'Continue anyway?' $true)) { Fail 'Aborted by user.' }
        }
    }

    function Test-Admin {
        $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
        if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            Fail 'Run PowerShell as Administrator (right click > Run as administrator) and start the installer again.'
        }
        Ok 'Running as Administrator'
    }

    function Test-Tools {
        foreach ($tool in @('curl.exe', 'tar.exe', 'sc.exe', 'icacls.exe')) {
            if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { Fail "$tool was not found. It is part of Windows 10 1803 and newer." }
        }
        $state.Csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
        if (-not (Test-Path -LiteralPath $state.Csc)) { Fail '.NET Framework 4 was not found, it is needed to build the service host.' }
        Ok 'Tools present'
    }

    function Test-PortInUse([int]$port) {
        $tcp = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue
        $udp = Get-NetUDPEndpoint -LocalPort $port -ErrorAction SilentlyContinue
        return [bool]($tcp -or $udp)
    }

    function Test-Ports {
        $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -eq 'Running') {
            Info "Stopping the running $ServiceName service for the update."
            $state.ServiceWasRunning = $true
            Stop-Service -Name $ServiceName -Force
            Start-Sleep -Seconds 3
        }
        foreach ($port in @($PanelPort, $GamePort)) {
            if (Test-PortInUse $port) { Fail "Port $port is already in use. Stop the program using it and run the installer again." }
        }
        Ok "Ports $PanelPort and $GamePort are free"
    }

    function Test-InstallDir([string]$dir) {
        $full = [IO.Path]::GetFullPath($dir)
        if ($full -notmatch '^[A-Za-z]:\\[A-Za-z0-9._\\ -]*$' -or $full.Length -le 3) {
            Fail 'The installation folder may only contain letters, numbers, spaces, dots, dashes and underscores, and cannot be a drive root.'
        }
        #Windows strips leading/trailing spaces and trailing dots from path parts,
        #so a folder like "Desktop\ \server" cannot be written to by most tools
        $bad = $full.Substring(3).Split('\') | Where-Object { $_ -ne '' -and ($_ -ne $_.Trim() -or $_.EndsWith('.')) } | Select-Object -First 1
        if ($null -ne $bad) {
            Fail "The folder name '$bad' in $full starts or ends with a space or ends with a dot. Windows does not handle such names reliably, choose another folder (for example C:\FiveM)."
        }
        $parent = Split-Path -Parent $full
        while ($parent -and -not (Test-Path -LiteralPath $parent)) { $parent = Split-Path -Parent $parent }
        try {
            $probe = Join-Path $parent ('.singularity-write-test-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType File -Path $probe -Force | Out-Null
            Remove-Item -LiteralPath $probe -Force
        } catch {
            Fail "No write permission in $parent."
        }
        if ((Test-Path -LiteralPath $full) -and (Get-ChildItem -LiteralPath $full -Force | Select-Object -First 1)) {
            Warn "$full is not empty, existing files are kept and the artifact is updated in place."
        }
        return $full
    }

    function Test-Winget { return [bool](Get-Command winget.exe -ErrorAction SilentlyContinue) }

    #Offers a winget install, or waits for a manual install. Never rolls back
    #what the user installed by hand.
    function Install-Package([string]$name, [string]$wingetId, [scriptblock]$detect, [string]$manualUrl) {
        if (Test-Winget) {
            Info "Installing $name with winget"
            try {
                Invoke-Logged 'winget.exe' @('install', '--id', $wingetId, '-e', '--silent', '--accept-package-agreements', '--accept-source-agreements', '--scope', 'machine')
                if (& $detect) { Ok "$name installed"; return $true }
                Warn "$name was installed but could not be found yet."
            } catch {
                #a broken winget package (for example a download that fails its hash
                #check) falls back to the manual install instead of aborting
                Warn "winget could not install $name ($($_.Exception.Message)), the details are in the log file."
                Warn "Install $name manually: $manualUrl"
            }
        } else {
            Warn "winget is not available on this system, $name has to be installed manually: $manualUrl"
        }
        while ($true) {
            if ($opt.Yes) { return $false }
            $answer = Read-Host "Install $name manually, then press Enter to check again (or type 'skip')"
            if ($answer.Trim().ToLower() -eq 'skip') { return $false }
            if (& $detect) { Ok "$name found"; return $true }
            Warn "$name was still not found."
        }
    }

    #MARK: MariaDB
    function Find-MySql {
        $cmd = Get-Command mysql.exe -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
        $found = Get-ChildItem -Path "$env:ProgramFiles\MariaDB*\bin\mysql.exe", "$env:ProgramFiles\MySQL\MySQL Server*\bin\mysql.exe" -ErrorAction SilentlyContinue |
            Sort-Object FullName -Descending | Select-Object -First 1
        if ($found) { return $found.FullName }
        return $null
    }

    function Initialize-MariaDb {
        $state.MySqlExe = Find-MySql
        if (-not $state.MySqlExe) {
            if ($opt.NoMariaDb) { Fail 'No MariaDB/MySQL server found and --no-mariadb was given. The framework needs a database, install one first.' }
            if (-not (Confirm-Choice 'MariaDB is not installed. Install it now?' $true)) {
                Fail 'A database server is required because the framework needs a database later. Install MariaDB and run the installer again.'
            }
            $installed = Install-Package 'MariaDB' 'MariaDB.Server' { [bool](Find-MySql) } 'https://mariadb.org/download/'
            if (-not $installed) { Fail 'A database server is required because the framework needs a database later.' }
            $state.MySqlExe = Find-MySql
        } else {
            Ok 'MariaDB/MySQL client found'
        }
        $dbService = Get-Service | Where-Object { $_.Name -match '^(MariaDB|MySQL)' } | Select-Object -First 1
        if (-not $dbService) { $dbService = Register-MariaDbService }
        if ($dbService.Status -ne 'Running') {
            Start-Service -Name $dbService.Name
            (Get-Service -Name $dbService.Name).WaitForStatus('Running', [TimeSpan]::FromSeconds(30))
        }
        Ok "Database service $($dbService.Name) is running"

        #root without a password first (fresh MariaDB install), then ask
        try {
            Invoke-MySql 'SELECT 1;' | Out-Null
        } catch {
            Write-Log "root login without a password failed: $($_.Exception.Message)"
            $secure = Read-Host 'MariaDB root password' -AsSecureString
            $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
            try { $state.DbRootPassword = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
            finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
            try {
                Invoke-MySql 'SELECT 1;' | Out-Null
            } catch {
                #the mysql message says why (wrong password, server not reachable), never the password
                Write-Log "root login with the given password failed: $($_.Exception.Message)"
                Fail 'Cannot connect to the database server as root. Details are in the log file.'
            }
        }
        Ok 'Connected to the database server'
    }

    #A silent MariaDB MSI install (winget --silent) copies the programs and may
    #create the data folder, but registers no Windows service. This registers one
    #for an existing data folder, or creates the instance if there is none.
    #Like the MariaDB install itself, the service is kept on rollback.
    function Register-MariaDbService {
        $binDir = Split-Path -Parent $state.MySqlExe
        $baseDir = Split-Path -Parent $binDir
        $dataDir = Join-Path $baseDir 'data'
        $myIni = Join-Path $dataDir 'my.ini'
        $serviceName = 'MariaDB'

        if (Test-Path -LiteralPath $myIni) {
            Info "Registering the Windows service for the existing MariaDB data folder"
            $server = Join-Path $binDir 'mariadbd.exe'
            if (-not (Test-Path -LiteralPath $server)) { $server = Join-Path $binDir 'mysqld.exe' }
            Invoke-Logged $server @('--install', $serviceName, "--defaults-file=$myIni")
        } else {
            $installDb = Join-Path $binDir 'mariadb-install-db.exe'
            if (-not (Test-Path -LiteralPath $installDb)) { $installDb = Join-Path $binDir 'mysql_install_db.exe' }
            if (-not (Test-Path -LiteralPath $installDb)) {
                Fail "MariaDB has no database service and $installDb was not found. Install MariaDB with its installer and run this installer again."
            }
            Info 'Creating the MariaDB database instance and service'
            #no root password: root can only log in locally, like a default MariaDB install
            Invoke-Logged $installDb @("--datadir=$dataDir", "--service=$serviceName", '--port=3306')
        }

        $svc = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
        if (-not $svc) { Fail 'The MariaDB service could not be registered. Details are in the log file.' }
        Set-Service -Name $serviceName -StartupType Automatic
        Write-Log "registered the Windows service $serviceName"
        return $svc
    }

    function New-FrameworkDatabase([string]$hbStoreFile) {
        $dbExists = Invoke-MySql ("SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='{0}';" -f $DbName) -Scalar
        $userExists = Invoke-MySql ("SELECT COUNT(*) FROM mysql.user WHERE User='{0}';" -f $DbUser) -Scalar
        #reinstall: keep the existing database, the panel config already has the password
        if (($dbExists -ne '0' -or $userExists -ne '0') -and (Test-Path -LiteralPath $hbStoreFile) -and (Select-String -LiteralPath $hbStoreFile -Pattern '"frameworkPassword"' -Quiet)) {
            Ok "Database $DbName already exists, keeping it"
            return $null
        }
        #left over from an uninstall that kept the database: its password is gone
        #with the old panel config, so the user gets a new one
        if ($dbExists -ne '0' -or $userExists -ne '0') {
            Warn "Database $DbName or user $DbUser already exists without a panel configuration (for example after an uninstall that kept the database)."
            if (-not (Confirm-Choice "Reuse it? The user $DbUser gets a new password, the data is kept." $true)) {
                if (-not (Confirm-Choice "Delete the database $DbName and the user $DbUser and set them up fresh? All data in it is lost." $false)) {
                    Fail "Remove the database $DbName and the user $DbUser, or run the installer again and reuse them."
                }
                $sql = "DROP DATABASE IF EXISTS ``$DbName``;`n"
                foreach ($h in $DbUserHosts) { $sql += "DROP USER IF EXISTS '$DbUser'@'$h';`n" }
                Invoke-MySql $sql | Out-Null
                Write-Log "deleted the existing database $DbName and user $DbUser"
                Ok "Old database $DbName and user $DbUser deleted"
                $dbExists = '0'
                $userExists = '0'
            }
        }

        $password = New-Secret 32
        if ($dbExists -eq '0') {
            Invoke-MySql ("CREATE DATABASE ``{0}`` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;" -f $DbName) | Out-Null
            $state.CreatedDb = $true
            Write-Log "created database $DbName"
        } else {
            Write-Log "reusing the existing database $DbName"
        }
        if ($userExists -eq '0') { $state.CreatedDbUser = $true }
        $sql = ''
        foreach ($h in $DbUserHosts) {
            #IF NOT EXISTS + ALTER covers both a new and a reused user
            $sql += "CREATE USER IF NOT EXISTS '$DbUser'@'$h' IDENTIFIED BY '$password';`n"
            $sql += "ALTER USER '$DbUser'@'$h' IDENTIFIED BY '$password';`n"
            $sql += "GRANT ALL PRIVILEGES ON ``$DbName``.* TO '$DbUser'@'$h';`n"
        }
        $sql += "FLUSH PRIVILEGES;`n"
        Invoke-MySql $sql | Out-Null
        if ($userExists -eq '0') {
            Write-Log "created database user $DbUser with privileges on $DbName only"
        } else {
            Write-Log "set a new password for the existing database user $DbUser"
        }
        Ok "Database $DbName with user $DbUser"
        return $password
    }

    #MARK: Existing install
    #An installation is recognised by its service, which runs
    #<install folder>\service\singularity-service.exe.
    function Find-ExistingInstall {
        $svc = Get-CimInstance Win32_Service -Filter ("Name='{0}'" -f $ServiceName) -ErrorAction SilentlyContinue
        if (-not $svc) { return $null }
        $dir = '(unknown folder)'
        if ($svc.PathName -match '"?([^"]+)\\service\\singularity-service\.exe') { $dir = $Matches[1] }
        Write-Log "found an existing installation: $dir"
        return @{ Dir = $dir; State = [string]$svc.State }
    }

    #Ends every process still running from the install folder. Older versions of
    #the service host could leave FXServer running after the service stopped,
    #which keeps its files locked.
    function Stop-InstallProcesses([string]$dir) {
        $prefix = $dir.TrimEnd('\') + '\'
        for ($k = 0; $k -lt 10; $k++) {
            $procs = @(Get-CimInstance Win32_Process | Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) })
            if (-not $procs.Count) { return }
            foreach ($pr in $procs) {
                Write-Log "stopping leftover process $($pr.ProcessId) $($pr.ExecutablePath)"
                Stop-Process -Id $pr.ProcessId -Force -ErrorAction SilentlyContinue
            }
            Start-Sleep -Seconds 1
        }
        Warn "Some processes from $dir are still running."
    }

    #Deletes a folder, including installs of older installer versions whose
    #files only an elevated administrator could open.
    function Remove-InstallFolder([string]$dir) {
        Stop-InstallProcesses $dir
        #best effort: a single file that cannot be taken over must not stop the uninstall
        try { Invoke-Logged 'takeown.exe' @('/f', $dir, '/r', '/d', 'y') } catch { Write-Log $_.Exception.Message }
        try { Invoke-Logged 'icacls.exe' @($dir, '/reset', '/T', '/C', '/Q') } catch { Write-Log $_.Exception.Message }
        #files of a just ended process can stay locked for a moment
        for ($k = 0; $k -lt 5 -and (Test-Path -LiteralPath $dir); $k++) {
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
            if (Test-Path -LiteralPath $dir) { Start-Sleep -Seconds 2 }
        }
        return -not (Test-Path -LiteralPath $dir)
    }

    function Uninstall-Existing($existing) {
        Info 'Uninstalling Project Singularity'

        Stop-Service -Name $ServiceName -Force -ErrorAction SilentlyContinue
        Invoke-Logged 'sc.exe' @('delete', $ServiceName)
        Ok "Service $ServiceName removed"

        $apache = Find-Apache
        if ($apache) {
            $root = Split-Path -Parent (Split-Path -Parent $apache.Exe)
            $site = Join-Path $root "conf\extra\$ApacheSiteFile"
            if (Test-Path -LiteralPath $site) {
                Remove-Item -LiteralPath $site -Force
                $conf = Join-Path $root 'conf\httpd.conf'
                $confText = Get-Content -LiteralPath $conf -Raw
                $confText = $confText -replace "(?m)^# Project Singularity \(setup\.ps1\)\r?\nInclude .*\r?\n?", ''
                Set-Content -LiteralPath $conf -Value $confText -Encoding ASCII -NoNewline
                if ($apache.Service) { Restart-Service -Name $apache.Service -ErrorAction SilentlyContinue }
                Ok 'Apache site removed'
            }
        }

        if ($existing.Dir -match '^[A-Za-z]:\\' -and (Test-Path -LiteralPath $existing.Dir)) {
            if (Confirm-Choice "Delete $($existing.Dir) with the server files, server-data and the panel data?" $true) {
                if (Remove-InstallFolder $existing.Dir) { Ok "Deleted $($existing.Dir)" }
                else { Warn "Could not delete $($existing.Dir) completely, please delete it by hand." }
            } else {
                Warn "Kept $($existing.Dir)"
            }
        }

        $state.MySqlExe = Find-MySql
        if ($state.MySqlExe) {
            $dbService = Get-Service | Where-Object { $_.Name -match '^(MariaDB|MySQL)' } | Select-Object -First 1
            if ($dbService -and $dbService.Status -ne 'Running') { Start-Service -Name $dbService.Name -ErrorAction SilentlyContinue }
            $connected = $true
            try { Invoke-MySql 'SELECT 1;' | Out-Null } catch {
                $secure = Read-Host 'MariaDB root password (leave empty to keep the database)' -AsSecureString
                $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
                try { $state.DbRootPassword = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
                finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
                try { Invoke-MySql 'SELECT 1;' | Out-Null } catch { $connected = $false; Write-Log "database login failed: $($_.Exception.Message)" }
            }
            if ($connected) {
                Warn "The database $DbName holds the framework data (players, inventories, ...)."
                if (Confirm-Choice "Also delete the database $DbName and the user $DbUser?" $false) {
                    $sql = "DROP DATABASE IF EXISTS ``$DbName``;`n"
                    foreach ($h in $DbUserHosts) { $sql += "DROP USER IF EXISTS '$DbUser'@'$h';`n" }
                    Invoke-MySql $sql | Out-Null
                    Ok "Database $DbName and user $DbUser deleted"
                } else {
                    Ok "Database $DbName kept, a new installation can reuse it"
                }
            } else {
                Warn "Could not log in to the database server, the database $DbName was kept."
            }
        }

        Write-Log 'uninstall finished'
        Write-Host ''
        Write-Host '  Project Singularity was uninstalled. MariaDB, Apache and the log file were kept.' -ForegroundColor Green
        Write-Host "  Log file: $($state.LogFile)"
        Write-Host ''
    }

    #MARK: Apache
    function Find-Apache {
        $svc = Get-Service | Where-Object { $_.Name -match '^Apache' } | Select-Object -First 1
        $candidates = @()
        if ($svc) {
            $path = (Get-CimInstance Win32_Service -Filter ("Name='{0}'" -f $svc.Name)).PathName
            if ($path -match '"?([^"]+httpd\.exe)') { $candidates += $Matches[1] }
        }
        $candidates += @('C:\Apache24\bin\httpd.exe')
        $candidates += (Get-ChildItem -Path "$env:ProgramFiles\WinGet\Packages\ApacheLounge.httpd*\Apache24\bin\httpd.exe" -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
        foreach ($c in $candidates) {
            if ($c -and (Test-Path -LiteralPath $c)) {
                return @{ Exe = $c; Service = $(if ($svc) { $svc.Name } else { '' }) }
            }
        }
        return $null
    }

    #Apache Lounge replaces its zips under the same URL, which breaks the hash in
    #the winget manifest. The zip is taken from the download page instead and
    #checked against the SHA256 published next to it.
    function Install-ApacheDirect {
        $base = 'https://www.apachelounge.com'
        Info 'Downloading Apache from Apache Lounge'
        $page = Invoke-Fetch "$base/download/"
        if (-not $page) { throw 'the download page could not be loaded' }
        $m = [regex]::Match([string]$page, 'href="(/download/[^"]+/httpd-[^"/]+-Win64-VS\d+\.zip)"')
        if (-not $m.Success) { throw 'no Win64 zip was found on the download page' }
        $zipUrl = $base + $m.Groups[1].Value
        $sums = [string](Invoke-Fetch "$zipUrl.txt")
        $sm = [regex]::Match($sums, '(?s)SHA256-Checksum for:[^\r\n]*\r?\n\s*([0-9A-Fa-f]{64})')
        if (-not $sm.Success) { throw 'no SHA256 checksum was published for the zip' }
        $zip = Join-Path $WorkDir 'httpd.zip'
        Invoke-Download $zipUrl $zip
        $hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash
        if ($hash -ne $sm.Groups[1].Value.ToUpper()) { throw "checksum mismatch ($hash)" }
        Write-Log "verified $zipUrl ($hash)"

        #the VS18 builds need the Visual C++ runtime 14.50 or newer
        $vc = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64' -ErrorAction SilentlyContinue
        if (-not $vc -or $vc.Installed -ne 1 -or [int]$vc.Minor -lt 50) {
            Info 'Installing the Visual C++ runtime'
            $redist = Join-Path $WorkDir 'vc_redist.x64.exe'
            Invoke-Download 'https://aka.ms/vc14/vc_redist.x64.exe' $redist
            $sig = Get-AuthenticodeSignature -LiteralPath $redist
            if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') { throw 'the Visual C++ runtime installer is not signed by Microsoft' }
            $p = Start-Process -FilePath $redist -ArgumentList '/install', '/quiet', '/norestart' -Wait -PassThru
            #3010: installed, restart pending
            if ($p.ExitCode -notin @(0, 1638, 3010)) { throw "the Visual C++ runtime installer exited with code $($p.ExitCode)" }
            Ok 'Visual C++ runtime installed'
        }

        $extract = Join-Path $WorkDir 'httpd'
        New-Item -ItemType Directory -Path $extract -Force | Out-Null
        Invoke-Logged 'tar.exe' @('-xf', $zip, '-C', $extract)
        if (-not (Test-Path -LiteralPath (Join-Path $extract 'Apache24\bin\httpd.exe'))) { throw 'the zip has no Apache24 folder' }
        if (Test-Path -LiteralPath 'C:\Apache24') { throw 'C:\Apache24 already exists without httpd.exe' }
        Move-Item -LiteralPath (Join-Path $extract 'Apache24') -Destination 'C:\Apache24'
        Ok 'Apache installed in C:\Apache24'
        return [bool](Find-Apache)
    }

    function Select-Apache {
        if ($opt.NoApache) { Write-Log 'Apache skipped (--no-apache)'; return $null }
        $apache = Find-Apache
        if (-not $apache) {
            if (-not (Confirm-Choice 'Apache is not installed. Install it as a reverse proxy for the panel?' $true)) {
                Write-Log "Apache declined, the panel is reached via port $PanelPort"
                return $null
            }
            $direct = $false
            try { $direct = Install-ApacheDirect } catch { Warn "Direct Apache download failed ($($_.Exception.Message)), trying winget." }
            if (-not $direct -and -not (Install-Package 'Apache' 'ApacheLounge.httpd' { [bool](Find-Apache) } 'https://www.apachelounge.com/download/')) {
                Warn "Continuing without Apache, the panel is reached via port $PanelPort."
                return $null
            }
            $apache = Find-Apache
        }
        $domain = (Ask 'Domain for the panel (leave empty for none)' '').ToLower()
        if (-not $domain) { Write-Log 'no domain given, no virtual host is created'; return $null }
        if ($domain -notmatch '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$') { Fail "Invalid domain: $domain" }
        $apache.Domain = $domain
        return $apache
    }

    function Install-ApacheSite($apache) {
        if (-not $apache) { return }
        $root = Split-Path -Parent (Split-Path -Parent $apache.Exe)
        $conf = Join-Path $root 'conf\httpd.conf'
        $siteDir = Join-Path $root 'conf\extra'
        $site = Join-Path $siteDir $ApacheSiteFile
        if (Test-Path -LiteralPath $site) { Fail "$site already exists. Remove it or run with --no-apache." }

        #the ApacheLounge build expects its own folder as SRVROOT
        $confText = Get-Content -LiteralPath $conf -Raw
        $srvRoot = $root -replace '\\', '/'
        $confText = $confText -replace '(?m)^Define SRVROOT .*$', ('Define SRVROOT "{0}"' -f $srvRoot)
        foreach ($mod in @('proxy_module', 'proxy_http_module', 'proxy_wstunnel_module', 'rewrite_module', 'headers_module')) {
            $confText = $confText -replace ("(?m)^#\s*(LoadModule {0} )" -f $mod), '$1'
        }
        Set-Content -LiteralPath $site -Encoding ASCII -Value @"
# Project Singularity panel, created by setup.ps1
<VirtualHost *:80>
    ServerName $($apache.Domain)
    ProxyPreserveHost On
    ProxyRequests Off
    RewriteEngine On
    RewriteCond %{HTTP:Upgrade} =websocket [NC]
    RewriteRule ^/?(.*) ws://127.0.0.1:$PanelPort/`$1 [P,L]
    ProxyPass / http://127.0.0.1:$PanelPort/
    ProxyPassReverse / http://127.0.0.1:$PanelPort/
</VirtualHost>
"@
        $state.CreatedApacheSite = $site
        $state.ApacheConf = $conf
        $confText = $confText.TrimEnd() + "`r`n# Project Singularity (setup.ps1)`r`nInclude conf/extra/$ApacheSiteFile`r`n"
        Set-Content -LiteralPath $conf -Value $confText -Encoding ASCII -NoNewline
        Invoke-Logged $apache.Exe @('-t')

        if (-not $apache.Service) {
            Invoke-Logged $apache.Exe @('-k', 'install', '-n', 'Apache2.4')
            $apache.Service = 'Apache2.4'
        }
        $state.ApacheService = $apache.Service
        Set-Service -Name $apache.Service -StartupType Automatic
        Restart-Service -Name $apache.Service
        Ok "Apache virtual host for $($apache.Domain)"
        Warn 'Windows has no maintained certbot, so no HTTPS certificate was requested. Add one to the Apache site to use passkeys.'
    }

    #MARK: Artifact
    function Select-Artifact {
        Info 'Loading the list of FXServer builds'
        $recommended = ''
        $broken = @{}
        $jg = Invoke-Fetch $ArtifactListUrl
        if ($jg) {
            $recommended = [string]$jg.recommendedArtifact
            if ($jg.brokenArtifacts) { $jg.brokenArtifacts.PSObject.Properties | ForEach-Object { $broken[$_.Name] = $true } }
            Write-Log "artifact list: recommended $recommended from $ArtifactListUrl"
        } else {
            Warn "$ArtifactListUrl is not reachable, falling back to the official Cfx source."
        }
        #The changelog API names the channels and links a server.zip for each of them
        $cfx = Invoke-Fetch $CfxChangelogUrl
        if ($cfx -and -not $recommended) { $recommended = [string]$cfx.recommended }
        $zipFor = @{}
        if ($cfx) {
            foreach ($ch in 'recommended', 'optional', 'latest', 'critical') {
                $b = [string]$cfx.$ch
                $u = [string]$cfx."${ch}_download"
                if ($b -and $u -match $CfxDownloadHosts -and $u -match '\.zip$') { $zipFor[$b] = $u }
            }
        }
        if ($jg -and $jg.windowsDownloadLink -and $recommended -and -not $zipFor[$recommended] -and [string]$jg.windowsDownloadLink -match $CfxDownloadHosts) {
            $zipFor[$recommended] = [string]$jg.windowsDownloadLink
        }

        #The Cfx download page is a Next.js app: every build sits in its
        #__NEXT_DATA__ JSON as { downloadURL, subtitle = "build <n>" }.
        $entries = @()
        $page = $null
        try {
            Write-Log "GET   $CfxListingUrl"
            $html = (Invoke-WebRequest -Uri $CfxListingUrl -TimeoutSec $NetTimeout -UseBasicParsing -Headers @{ 'User-Agent' = 'project-singularity-installer' }).Content
            $m = [regex]::Match($html, '<script id="__NEXT_DATA__" type="application/json"[^>]*>(.*?)</script>', 'Singleline')
            if ($m.Success) { $page = $m.Groups[1].Value | ConvertFrom-Json }
            else { Write-Log 'listing: no __NEXT_DATA__ block on the page' }
        } catch { Write-Log "listing failed: $($_.Exception.Message)" }
        if ($page) {
            $legacy = $page.props.pageProps.legacy
            $seen = @{}
            foreach ($item in @($legacy.latest.windows) + @($legacy.recommended.windows)) {
                if (-not $item) { continue }
                $url = [string]$item.downloadURL
                $num = [regex]::Match([string]$item.subtitle, '\d+').Value
                if (-not $num -or $seen[$num] -or $url -notmatch $CfxDownloadHosts) { continue }
                $seen[$num] = $true
                #server.zip where Cfx links one (the channel builds), server.7z otherwise
                if ($zipFor[$num]) { $url = $zipFor[$num] }
                $entries += [pscustomobject]@{ Build = [int]$num; Url = $url }
            }
            $entries = @($entries | Sort-Object Build -Descending)
            Write-Log "listing: $($entries.Count) builds from $CfxListingUrl"
        }
        #the page is gone or changed: offer the channel builds from the changelog API
        if (-not $entries -and $zipFor.Count) {
            $entries = @($zipFor.GetEnumerator() | ForEach-Object { [pscustomobject]@{ Build = [int]$_.Key; Url = [string]$_.Value } } | Sort-Object Build -Descending)
        }
        if (-not $entries) {
            if ($jg -and $jg.windowsDownloadLink -and $recommended) {
                $entries = @([pscustomobject]@{ Build = [int]$recommended; Url = [string]$jg.windowsDownloadLink })
            } else {
                Fail "No artifact source is reachable ($ArtifactListUrl, $CfxListingUrl)."
            }
        }

        $list = @()
        foreach ($e in $entries) {
            if ($broken[[string]$e.Build]) { continue }
            if ($list.Count -lt $ArtifactListSize -or [string]$e.Build -eq $recommended -or [string]$e.Build -eq $opt.Build) { $list += $e }
        }
        if (-not $list) { Fail 'The artifact list is empty.' }

        if ($opt.Build) {
            $pick = $list | Where-Object { [string]$_.Build -eq $opt.Build } | Select-Object -First 1
            if (-not $pick) { Fail "Build $($opt.Build) was not found or is known to be broken." }
            Ok "Artifact build $($pick.Build) (--build)"
            return $pick
        }
        $default = 1
        Write-Host 'Available FXServer builds:'
        for ($k = 0; $k -lt $list.Count; $k++) {
            $label = ''
            if ([string]$list[$k].Build -eq $recommended) { $label = ' (recommended)'; $default = $k + 1 }
            Write-Host ("  {0,2}) {1}{2}" -f ($k + 1), $list[$k].Build, $label)
        }
        $choice = Ask 'Choose a build' ([string]$default)
        if ($choice -notmatch '^\d+$' -or [int]$choice -lt 1 -or [int]$choice -gt $list.Count) { Fail "Invalid choice: $choice" }
        $pick = $list[[int]$choice - 1]
        Ok "Artifact build $($pick.Build)"
        return $pick
    }

    function Install-Artifact($artifact, [string]$dir) {
        Info "Downloading FXServer build $($artifact.Build)"
        #server.zip for the channel builds, server.7z for the others; tar.exe reads both
        $name = if ($artifact.Url -match '\.7z$') { 'server.7z' } else { 'server.zip' }
        $zip = Join-Path $WorkDir $name
        Invoke-Download $artifact.Url $zip
        #neither source publishes checksums, so the archive is only checked for integrity
        Write-Log 'no checksum published by the artifact source, verifying the archive instead'
        try {
            Invoke-Logged 'tar.exe' @('-tf', $zip)
        } catch {
            if ($name -eq 'server.7z') { Fail "tar.exe on this Windows cannot read $name. Run the installer again and pick the recommended build, which comes as server.zip." }
            throw
        }
        Invoke-Logged 'tar.exe' @('-xf', $zip, '-C', $dir)
        if (-not (Test-Path -LiteralPath (Join-Path $dir 'FXServer.exe'))) { Fail 'The artifact does not contain FXServer.exe.' }
        Ok "FXServer extracted to $dir"
    }

    #MARK: Panel release
    function Resolve-Release {
        if ($opt.Tag) {
            $release = Invoke-Fetch "$DistApi/releases/tags/$($opt.Tag)"
            if (-not $release) { Fail "Release $($opt.Tag) was not found in $DistRepo." }
        } else {
            $all = Invoke-Fetch "$DistApi/releases?per_page=20"
            if ($null -eq $all) { Fail "Could not load the releases of $DistRepo, or it has no release yet." }
            #newest first, pre-releases included, drafts are not visible without a token
            $release = @($all) | Where-Object { -not $_.draft } | Sort-Object { [datetime]$_.published_at } -Descending | Select-Object -First 1
            if (-not $release) { Fail "No release of Project Singularity was found in $DistRepo." }
        }
        $asset = @($release.assets) | Where-Object { $_.name -eq $ReleaseAsset } | Select-Object -First 1
        if (-not $asset) { Fail "Release $($release.tag_name) has no $ReleaseAsset asset." }
        Ok "Panel release $($release.tag_name)"
        return @{ Tag = [string]$release.tag_name; Url = [string]$asset.browser_download_url }
    }

    function Install-Panel($release, [string]$dir) {
        $state.MonitorPath = Join-Path $dir 'citizen\system_resources\monitor'
        Info "Downloading Project Singularity $($release.Tag)"
        $zip = Join-Path $WorkDir $ReleaseAsset
        Invoke-Download $release.Url $zip
        Invoke-Logged 'tar.exe' @('-tf', $zip)

        #backups live outside system_resources so FXServer never sees them as resources
        if (Test-Path -LiteralPath $state.MonitorPath) {
            $backupDir = Join-Path $dir 'backups'
            New-TrackedDir $backupDir
            $state.MonitorBackup = Join-Path $backupDir ('monitor.bak.' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
            Move-Item -LiteralPath $state.MonitorPath -Destination $state.MonitorBackup
            Write-Log "moved the existing monitor folder to $($state.MonitorBackup)"
        }
        $state.MonitorInstalled = $true
        New-Item -ItemType Directory -Path $state.MonitorPath -Force | Out-Null
        Invoke-Logged 'tar.exe' @('-xf', $zip, '-C', $state.MonitorPath)
        if (-not (Test-Path -LiteralPath (Join-Path $state.MonitorPath 'fxmanifest.lua'))) { Fail "$ReleaseAsset does not contain fxmanifest.lua." }
        Ok 'Panel installed as the monitor resource'
    }

    #Keeps the newest backups. Runs only after a successful install, so a
    #rollback can always restore the latest one.
    function Remove-OldBackups([string]$dir) {
        $backupDir = Join-Path $dir 'backups'
        if (-not (Test-Path -LiteralPath $backupDir)) { return }
        Get-ChildItem -LiteralPath $backupDir -Directory -Filter 'monitor.bak.*' |
            Sort-Object Name -Descending | Select-Object -Skip $MaxMonitorBackups |
            ForEach-Object {
                Remove-Item -LiteralPath $_.FullName -Recurse -Force
                Write-Log "deleted old backup $($_.FullName)"
            }
    }

    #MARK: Files & permissions
    function Write-Utf8File([string]$path, [string]$content) {
        [IO.File]::WriteAllText($path, $content, (New-Object Text.UTF8Encoding($false)))
    }

    #Owner, SYSTEM and Administrators only, the Windows equivalent of 750/600.
    #The rights are set on the folder only; everything below is reset to inherit
    #them. Applying the folder ACEs to each file with /T would drop the inherited
    #rights of the files without granting new ones, locking everyone but an
    #elevated administrator out.
    function Set-RestrictedAcl([string]$path, [string]$user) {
        Invoke-Logged 'icacls.exe' @($path, '/inheritance:r', '/grant:r', "${user}:(OI)(CI)F", '*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F', '/Q')
        Invoke-Logged 'icacls.exe' @((Join-Path $path '*'), '/reset', '/T', '/C', '/Q')
    }
    function Set-RestrictedFileAcl([string]$path, [string]$user) {
        Invoke-Logged 'icacls.exe' @($path, '/inheritance:r', '/grant:r', "${user}:F", '*S-1-5-18:F', '*S-1-5-32-544:F', '/Q')
    }

    function JsonString([string]$s) { return ($s | ConvertTo-Json) }

    #MARK: Service
    #FXServer.exe is a console program, not a Windows service. This small host
    #is compiled with the csc.exe that ships with .NET Framework 4, so no third
    #party tool is needed. It runs FXServer in a kill-on-close job object, so
    #stopping the service always ends FXServer and the game server it started,
    #and exits with an error if FXServer dies so the service recovery restarts it.
    #It is also the update guard of the panel update: see the UpdateGuard class.
    $ServiceHostSource = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.ServiceProcess;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

//Panel update, Windows side. The panel swaps its folder, writes
//updates\guard.request and exits; the service recovery starts this host again,
//which claims the request and watches the new version. If it does not report
//"done" within ready_timeout seconds, the backup is put back and the service
//restarts with the old version. The claimed request (guard.request.active)
//survives restarts, so a new version that keeps crashing is rolled back too.
//A separate guard process would not work here: the job object below ends every
//process FXServer started, the guard included.
class UpdateGuard {
    public enum Result { Done, Stopped, TimedOut }

    private readonly Dictionary<string, string> values = new Dictionary<string, string>();
    private readonly string activePath;
    private readonly DateTime deadline;
    private readonly string logFile;

    private UpdateGuard(string activePath) {
        this.activePath = activePath;
        foreach (var line in File.ReadAllLines(activePath)) {
            var idx = line.IndexOf('=');
            if (idx > 0) values[line.Substring(0, idx).Trim()] = line.Substring(idx + 1).Trim();
        }
        logFile = Value("log_file");
        if (logFile.Length == 0 || !Path.IsPathRooted(logFile)) logFile = Path.Combine(Path.GetDirectoryName(activePath), "update-guard.log");
        foreach (var key in new[] { "state_file", "monitor_path", "backup_path" }) {
            if (!Path.IsPathRooted(Value(key))) throw new Exception(key + " is not an absolute path");
        }
        if (!Regex.IsMatch(Value("to_version"), "^[0-9.]+$")) throw new Exception("to_version is not a version");
        if (Value("supervisor") != "windows-service") throw new Exception("unsupported supervisor: " + Value("supervisor"));
        int timeout;
        if (!int.TryParse(Value("ready_timeout"), out timeout) || timeout <= 0) throw new Exception("ready_timeout is not a number");
        deadline = File.GetLastWriteTime(activePath).AddSeconds(timeout);
    }

    private string Value(string key) { string v; return values.TryGetValue(key, out v) ? v : ""; }

    public void Log(string msg) {
        try { File.AppendAllText(logFile, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " [service] " + msg + Environment.NewLine); } catch { }
    }

    /** Claims a new request or resumes a claimed one; null if there is none. */
    public static UpdateGuard Prepare(string dataPath) {
        var dir = Path.Combine(dataPath, "updates");
        var request = Path.Combine(dir, "guard.request");
        var active = request + ".active";
        var claimed = false;
        try {
            if (File.Exists(request)) {
                if (File.Exists(active)) File.Delete(active);
                File.Move(request, active);
                //the timeout counts from the claim
                File.SetLastWriteTime(active, DateTime.Now);
                claimed = true;
            }
            if (!File.Exists(active)) return null;
            var guard = new UpdateGuard(active);
            guard.Log(claimed
                ? "guard started (supervisor: windows-service, target version: " + guard.Value("to_version") + ", deadline: " + guard.deadline.ToString("HH:mm:ss") + ")"
                : "guard resumed after a service restart");
            return guard;
        } catch (Exception ex) {
            try {
                File.AppendAllText(Path.Combine(dir, "update-guard.log"), DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " [service] ERROR: invalid request, ignored: " + ex.Message + Environment.NewLine);
                File.Delete(active);
            } catch { }
            return null;
        }
    }

    public bool Expired { get { return DateTime.Now >= deadline; } }

    /** The panel writes its state file with JSON.stringify(state, null, 2). */
    public bool IsDone() {
        try {
            var text = File.ReadAllText(Value("state_file"));
            return text.Contains("\"phase\": \"done\"") && text.Contains("\"toVersion\": \"" + Value("to_version") + "\"");
        } catch { return false; }
    }

    public Result Wait(Func<bool> stopRequested) {
        while (!Expired) {
            if (IsDone()) { Finish(); return Result.Done; }
            if (stopRequested()) { Log("service is stopping, the guard resumes at the next start"); return Result.Stopped; }
            Thread.Sleep(2000);
        }
        if (IsDone()) { Finish(); return Result.Done; }
        return Result.TimedOut;
    }

    /** True if the new version already reported ready (e.g. after a restart). */
    public bool FinishIfDone() {
        if (!IsDone()) return false;
        Finish();
        return true;
    }

    private void Finish() {
        Log("version " + Value("to_version") + " reported ready, update finished");
        try { File.Delete(activePath); } catch { }
    }

    /** Must only run while FXServer is not running. */
    public void Rollback() {
        try {
            Log("version " + Value("to_version") + " did not report ready in time, rolling back");
            var monitor = Value("monitor_path");
            var backup = Value("backup_path");
            if (!Directory.Exists(backup)) {
                Log("ERROR: backup not found, cannot roll back: " + backup);
                return;
            }
            var failed = Path.Combine(Path.GetDirectoryName(backup), "monitor.failed." + DateTime.Now.ToString("yyyyMMdd-HHmmss"));
            if (Directory.Exists(monitor)) {
                MoveDir(monitor, failed);
                Log("moved the failed monitor folder to " + failed);
            }
            MoveDir(backup, monitor);
            Log("restored the backup " + backup + " to " + monitor);
            try {
                var state = Value("state_file");
                var tmp = state + ".guard.tmp";
                var text = File.ReadAllText(state).Replace("\"phase\": \"applying\"", "\"phase\": \"rolledBack\"");
                //no BOM: the panel parses the file as plain JSON
                File.WriteAllText(tmp, text, new UTF8Encoding(false));
                File.Copy(tmp, state, true);
                File.Delete(tmp);
                Log("state set to rolledBack");
            } catch (Exception ex) {
                Log("WARNING: could not update the state file: " + ex.Message);
            }
            Log("rollback finished, the service restarts with the previous version");
        } catch (Exception ex) {
            Log("ERROR: rollback failed: " + ex.Message);
        } finally {
            try { File.Delete(activePath); } catch { }
        }
    }

    //Windows may hold file handles of a just-killed process for a moment.
    private static void MoveDir(string src, string dest) {
        for (var i = 0; ; i++) {
            try { Directory.Move(src, dest); return; }
            catch (IOException) { if (i >= 14) throw; }
            catch (UnauthorizedAccessException) { if (i >= 14) throw; }
            Thread.Sleep(1000);
        }
    }
}

public class SingularityServiceHost : ServiceBase {
    //FXServer and every process it starts run in a job object that is
    //killed when this host closes it or exits in any way, so a stopped or
    //crashed service can never leave FXServer processes behind.
    [StructLayout(LayoutKind.Sequential)]
    struct BasicLimits {
        public long PerProcessUserTimeLimit, PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize, MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass, SchedulingClass;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct IoCounters { public ulong a, b, c, d, e, f; }
    [StructLayout(LayoutKind.Sequential)]
    struct ExtendedLimits {
        public BasicLimits Basic;
        public IoCounters Io;
        public UIntPtr ProcessMemoryLimit, JobMemoryLimit, PeakProcessMemoryUsed, PeakJobMemoryUsed;
    }
    const int JobObjectExtendedLimitInformation = 9;
    const uint JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x2000;
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr CreateJobObject(IntPtr attrs, string name);
    [DllImport("kernel32.dll")] static extern bool SetInformationJobObject(IntPtr job, int infoClass, ref ExtendedLimits info, uint length);
    [DllImport("kernel32.dll")] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll")] static extern bool TerminateJobObject(IntPtr job, uint exitCode);

    private Process proc;
    private StreamWriter stdin;
    private IntPtr job = IntPtr.Zero;
    private volatile bool stopping;
    private readonly string baseDir = AppDomain.CurrentDomain.BaseDirectory;

    public SingularityServiceHost() { ServiceName = "singularity"; CanStop = true; CanShutdown = true; }

    private string Setting(string key) {
        foreach (var line in File.ReadAllLines(Path.Combine(baseDir, "singularity-service.ini"))) {
            var idx = line.IndexOf('=');
            if (idx > 0 && line.Substring(0, idx).Trim() == key) return line.Substring(idx + 1).Trim();
        }
        throw new Exception("Missing setting " + key);
    }

    private void CreateKillOnCloseJob() {
        job = CreateJobObject(IntPtr.Zero, null);
        if (job == IntPtr.Zero) throw new Exception("CreateJobObject failed: " + Marshal.GetLastWin32Error());
        var limits = new ExtendedLimits();
        limits.Basic.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if (!SetInformationJobObject(job, JobObjectExtendedLimitInformation, ref limits, (uint)Marshal.SizeOf(typeof(ExtendedLimits)))) {
            throw new Exception("SetInformationJobObject failed: " + Marshal.GetLastWin32Error());
        }
    }

    protected override void OnStart(string[] args) {
        //Panel update: roll back before FXServer starts if the time is already up
        var guard = UpdateGuard.Prepare(Setting("datapath"));
        if (guard != null && (guard.FinishIfDone() || guard.Expired)) {
            if (guard.Expired && !guard.IsDone()) guard.Rollback();
            guard = null;
        }

        CreateKillOnCloseJob();
        var psi = new ProcessStartInfo(Setting("fxserver"));
        psi.WorkingDirectory = Setting("workdir");
        psi.UseShellExecute = false;
        psi.RedirectStandardInput = true;
        psi.RedirectStandardOutput = true;
        psi.RedirectStandardError = true;
        psi.EnvironmentVariables["SINGULARITY_DATA_PATH"] = Setting("datapath");
        //tells the panel that this host guards its updates
        psi.EnvironmentVariables["SINGULARITY_UPDATE_GUARD"] = "windows-service";
        var url = Setting("panelurl");
        if (url.Length > 0) psi.EnvironmentVariables["SINGULARITY_PANEL_URL"] = url;
        var log = new StreamWriter(Path.Combine(Setting("datapath"), "service-console.log"), false);
        log.AutoFlush = true;
        proc = new Process();
        proc.StartInfo = psi;
        proc.EnableRaisingEvents = true;
        proc.OutputDataReceived += (s, e) => { if (e.Data != null) lock (log) log.WriteLine(e.Data); };
        proc.ErrorDataReceived += (s, e) => { if (e.Data != null) lock (log) log.WriteLine(e.Data); };
        //FXServer died on its own: end the whole job and let the service recovery restart it
        proc.Exited += (s, e) => { if (!stopping) { TerminateJobObject(job, 1); Environment.Exit(1); } };
        proc.Start();
        //FXServer only starts its child processes later, so they all land in the job
        if (!AssignProcessToJobObject(job, proc.Handle)) {
            proc.Kill();
            throw new Exception("AssignProcessToJobObject failed: " + Marshal.GetLastWin32Error());
        }
        stdin = proc.StandardInput;
        proc.BeginOutputReadLine();
        proc.BeginErrorReadLine();

        if (guard != null) {
            var watcher = new Thread(() => WatchUpdate(guard));
            watcher.IsBackground = true;
            watcher.Start();
        }
    }

    private void WatchUpdate(UpdateGuard guard) {
        if (guard.Wait(() => stopping) != UpdateGuard.Result.TimedOut) return;
        //the new version did not come up: stop it, put the old one back, restart
        stopping = true;
        if (job != IntPtr.Zero) TerminateJobObject(job, 1);
        try { proc.WaitForExit(15000); } catch { }
        guard.Rollback();
        Environment.Exit(1);
    }

    private void StopServer() {
        stopping = true;
        if (proc != null && !proc.HasExited) {
            try { stdin.WriteLine("quit"); stdin.Flush(); } catch { }
            //a short grace period, well within the time Windows gives a stopping service
            proc.WaitForExit(5000);
        }
        if (job != IntPtr.Zero) TerminateJobObject(job, 0);
    }

    protected override void OnStop() { StopServer(); }
    protected override void OnShutdown() { StopServer(); }

    public static void Main() { ServiceBase.Run(new SingularityServiceHost()); }
}
'@

    #Services running as a user account need the "Log on as a service" right.
    function Grant-ServiceLogonRight([string]$account) {
        $sid = (New-Object Security.Principal.NTAccount($account)).Translate([Security.Principal.SecurityIdentifier]).Value
        $cfg = Join-Path $WorkDir 'secpol.inf'
        $db = Join-Path $WorkDir 'secpol.sdb'
        Invoke-Logged 'secedit.exe' @('/export', '/cfg', $cfg, '/areas', 'USER_RIGHTS', '/quiet')
        $lines = Get-Content -LiteralPath $cfg
        $line = $lines | Where-Object { $_ -match '^SeServiceLogonRight' } | Select-Object -First 1
        if ($line -and $line -match [regex]::Escape("*$sid")) { return }
        if ($line) {
            $lines = $lines -replace '^SeServiceLogonRight = (.*)$', ('SeServiceLogonRight = $1,*' + $sid)
        } else {
            $lines = $lines -replace '^\[Privilege Rights\]$', ("[Privilege Rights]`r`nSeServiceLogonRight = *" + $sid)
        }
        Set-Content -LiteralPath $cfg -Value $lines -Encoding Unicode
        Invoke-Logged 'secedit.exe' @('/configure', '/db', $db, '/cfg', $cfg, '/areas', 'USER_RIGHTS', '/quiet')
        Write-Log "granted the service logon right to $account"
    }

    function Install-Service([string]$dir, [string]$serverData, [string]$txData, [string]$panelUrl, [string]$account) {
        $hostDir = Join-Path $dir 'service'
        New-TrackedDir $hostDir
        $hostExe = Join-Path $hostDir 'singularity-service.exe'
        $src = Join-Path $WorkDir 'SingularityServiceHost.cs'
        Set-Content -LiteralPath $src -Value $ServiceHostSource -Encoding UTF8
        Invoke-Logged $state.Csc @('/nologo', '/target:exe', "/out:$hostExe", '/reference:System.ServiceProcess.dll', $src)
        Write-Utf8File (Join-Path $hostDir 'singularity-service.ini') (@(
                "fxserver=$(Join-Path $dir 'FXServer.exe')",
                "workdir=$serverData",
                "datapath=$txData",
                "panelurl=$panelUrl"
            ) -join "`r`n")

        #reinstall: the existing service already points to this host, only its files were updated
        $existing = Get-CimInstance Win32_Service -Filter ("Name='{0}'" -f $ServiceName)
        if ($existing) {
            if ($existing.PathName -notlike "*$hostExe*") {
                Fail "A service named $ServiceName already exists for another folder ($($existing.PathName)). Remove it first (sc.exe delete $ServiceName)."
            }
            Ok "Service $ServiceName updated"
            return
        }

        #the service runs as the user who started the installer, which needs their password.
        #New-Service keeps the password out of the command line and the log.
        Write-Host "The service runs as $account. Windows needs this account's password to start it."
        $secure = Read-Host "Password for $account" -AsSecureString
        $cred = New-Object Management.Automation.PSCredential($account, $secure)
        New-Service -Name $ServiceName -DisplayName $ServiceDisplayName -BinaryPathName ('"{0}"' -f $hostExe) `
            -StartupType Automatic -Credential $cred -Description 'FiveM server with the Project Singularity panel' | Out-Null
        $state.CreatedService = $true
        Grant-ServiceLogonRight $account
        #restart after 10 seconds on each failure, reset the failure count after a day
        Invoke-Logged 'sc.exe' @('failure', $ServiceName, 'reset=', '86400', 'actions=', 'restart/10000/restart/10000/restart/10000')
        Invoke-Logged 'sc.exe' @('failureflag', $ServiceName, '1')
        Ok "Service $ServiceName created"
    }

    function Start-AndVerify([string]$txData) {
        Info 'Starting the service'
        Start-Service -Name $ServiceName
        for ($k = 0; $k -lt 90; $k++) {
            try {
                Invoke-WebRequest -Uri "http://127.0.0.1:$PanelPort/" -TimeoutSec 2 -UseBasicParsing -MaximumRedirection 0 -ErrorAction Stop | Out-Null
                Ok "The panel answers on port $PanelPort"
                return
            } catch {
                if ($_.Exception.Response) { Ok "The panel answers on port $PanelPort"; return }
            }
            if ((Get-Service -Name $ServiceName).Status -eq 'Stopped') { break }
            Start-Sleep -Seconds 2
        }
        $consoleLog = Join-Path $txData 'service-console.log'
        if (Test-Path -LiteralPath $consoleLog) { Add-Content -LiteralPath $state.LogFile -Value (Get-Content -LiteralPath $consoleLog -Tail 50 | Out-String) }
        Fail "The panel did not start. The last console lines are in $($state.LogFile)."
    }

    #MARK: Main
    try {
        Write-Host ''
        Write-Host '  Project Singularity installer'
        Write-Host ''
        Write-Log ("Project Singularity installer started, options: dir='{0}' build='{1}' tag='{2}' no-apache={3} no-mariadb={4} yes={5}" -f $opt.Dir, $opt.Build, $opt.Tag, $opt.NoApache, $opt.NoMariaDb, $opt.Yes)

        Test-Os
        Test-Admin
        Test-Tools

        $existing = Find-ExistingInstall
        if ($existing) {
            Info "Project Singularity is already installed in $($existing.Dir) (service $ServiceName`: $($existing.State))."
            $choice = '1'
            if (-not $opt.Yes) {
                Write-Host '  1) Update / reinstall in the same folder'
                Write-Host '  2) Uninstall'
                Write-Host '  3) Cancel'
                $choice = Ask 'Choose' '1'
            }
            switch ($choice) {
                '1' {
                    if ($existing.Dir -match '^[A-Za-z]:\\') {
                        $DefaultDir = $existing.Dir
                        #files are replaced in place, so nothing may run from the folder
                        if ($existing.State -eq 'Running') {
                            Info "Stopping the running $ServiceName service for the update."
                            $state.ServiceWasRunning = $true
                            Stop-Service -Name $ServiceName -Force -ErrorAction SilentlyContinue
                        }
                        Stop-InstallProcesses $existing.Dir
                    }
                }
                '2' {
                    if ($existing.Dir -match '^[A-Za-z]:\\') {
                        $uninstallLog = Join-Path (Split-Path -Parent $existing.Dir) 'singularity-install.log'
                        Copy-Item -LiteralPath $state.LogFile -Destination $uninstallLog -Force
                        Remove-Item -LiteralPath $state.LogFile -Force
                        $state.LogFile = $uninstallLog
                    }
                    Uninstall-Existing $existing
                    #nothing to roll back, an uninstall cannot be undone
                    $state.Ok = $true
                    return
                }
                '3' { Info 'Cancelled, nothing was changed.'; $state.Ok = $true; return }
                default { Fail "Invalid choice: $choice" }
            }
        }

        $dirInput = if ($opt.Dir) { $opt.Dir } else { Ask 'Installation folder' $DefaultDir }
        $installDir = Test-InstallDir $dirInput
        $finalLog = Join-Path (Split-Path -Parent $installDir) 'singularity-install.log'
        Copy-Item -LiteralPath $state.LogFile -Destination $finalLog -Force
        Remove-Item -LiteralPath $state.LogFile -Force
        $state.LogFile = $finalLog
        Ok "Installation folder $installDir"
        $txData = Join-Path $installDir 'txData'
        $hbStoreFile = Join-Path $txData 'hb_store.json'
        $serverData = Join-Path $installDir 'server-data'
        $account = [Security.Principal.WindowsIdentity]::GetCurrent().Name

        Test-Ports
        Initialize-MariaDb
        $apache = Select-Apache
        $artifact = Select-Artifact
        $release = Resolve-Release

        #An empty folder that already exists is treated as created by this run,
        #so a rollback removes it with everything extracted into it.
        if ((Test-Path -LiteralPath $installDir) -and -not (Get-ChildItem -LiteralPath $installDir -Force | Select-Object -First 1)) {
            [void]$state.CreatedPaths.Add($installDir)
            Write-Log "$installDir exists but is empty, it is removed again on rollback"
        } else {
            New-TrackedDir $installDir
        }
        Install-Artifact $artifact $installDir
        Install-Panel $release $installDir

        New-TrackedDir $serverData
        New-TrackedDir (Join-Path $serverData 'resources')
        $cfgFile = Join-Path $serverData 'server.cfg'
        if (-not (Test-Path -LiteralPath $cfgFile)) {
            Write-Utf8File $cfgFile (@(
                    '# Minimal server.cfg created by the Project Singularity installer.',
                    '# The rest of the configuration is added by the setup wizard in the browser.',
                    "endpoint_add_tcp `"0.0.0.0:$GamePort`"",
                    "endpoint_add_udp `"0.0.0.0:$GamePort`"",
                    'sv_licenseKey "changeme"',
                    'set resources_path "resources"',
                    ''
                ) -join "`r`n")
            Write-Log "created $cfgFile"
        }
        Ok "Server data folder $serverData"

        New-TrackedDir $txData
        New-TrackedDir (Join-Path $txData 'default')
        $dbPassword = New-FrameworkDatabase $hbStoreFile

        $setupToken = ''
        $configFile = Join-Path $txData 'default\config.json'
        if (-not (Test-Path -LiteralPath $configFile)) {
            $setupToken = New-Secret 48
            #autoStart stays off until the setup wizard is completed
            Write-Utf8File $configFile @"
{
  "version": 3,
  "server": {
    "dataPath": $(JsonString $serverData),
    "artifactsPath": $(JsonString $installDir),
    "autoStart": false
  },
  "panel": {
    "port": $PanelPort
  },
  "setup": {
    "token": "$setupToken"
  }
}
"@
            Write-Log 'wrote the panel configuration (setup token not logged)'
        } else {
            Write-Log "kept the existing panel configuration $configFile"
        }
        if ($dbPassword) {
            Write-Utf8File $hbStoreFile @"
{
  "framework": {
    "kind": "none",
    "enabled": false,
    "connection": {
      "host": "127.0.0.1",
      "port": 3306,
      "user": "$DbUser",
      "database": "$DbName"
    }
  },
  "frameworkPassword": "$dbPassword"
}
"@
            $dbPassword = $null
            Write-Log 'wrote the framework database access (password not logged)'
        }
        Ok 'Panel configuration written'

        Install-ApacheSite $apache
        $panelUrl = ''
        if ($apache) { $panelUrl = "http://$($apache.Domain)" }

        Set-RestrictedAcl $installDir $account
        if (Test-Path -LiteralPath $configFile) { Set-RestrictedFileAcl $configFile $account }
        if (Test-Path -LiteralPath $hbStoreFile) { Set-RestrictedFileAcl $hbStoreFile $account }
        Ok "Folder permissions restricted to $account, SYSTEM and Administrators"

        Install-Service $installDir $serverData $txData $panelUrl $account
        Start-AndVerify $txData
        Remove-OldBackups $installDir

        $state.Ok = $true
        Write-Log 'installation finished'

        $hostUrl = if ($apache) { "http://$($apache.Domain)" } else {
            $ip = (Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -notmatch '^(127\.|169\.254\.)' } | Select-Object -First 1).IPAddress
            if (-not $ip) { $ip = 'localhost' }
            "http://${ip}:$PanelPort"
        }
        $wizard = "$hostUrl/setup"
        if ($setupToken) { $wizard = "$wizard`?token=$setupToken" }

        Write-Host ''
        Write-Host '  Project Singularity is installed.' -ForegroundColor Green
        Write-Host ''
        Write-Host "  Installation folder : $installDir"
        Write-Host "  Setup wizard        : $wizard"
        Write-Host "  Panel port          : $PanelPort"
        Write-Host "  Game server port    : $GamePort"
        Write-Host "  Database            : $DbName (user $DbUser)"
        Write-Host "  Service             : $ServiceName (Get-Service $ServiceName)"
        Write-Host "  Log file            : $($state.LogFile)"
        Write-Host ''
        if ($setupToken) { Write-Host '  The wizard link contains a one-time token, keep it private.' }
        Write-Host '  Passkeys need HTTPS or localhost. Over plain http the wizard uses a password instead.'
        Write-Host ''
    } catch {
        Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
        Write-Log "ERROR $($_.Exception.Message)"
        Write-Log ($_.ScriptStackTrace | Out-String)
    } finally {
        if (-not $state.Ok) { Invoke-Rollback }
        Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

#MARK: Start
#Started from the file (double click, "Run with PowerShell"), the console
#window closes the moment the script ends, so every message, the error as
#well as the wizard link, was gone before it could be read. That entry also
#cannot run as Administrator. So when started from the file: ask Windows for
#Administrator rights and start again, and keep the window open at the end.
#Through `irm ... | iex` in an open console nothing of this applies.
$sglFromFile = [bool]$PSCommandPath
$sglKeepOpen = $args -contains '--pause'
if ($sglFromFile -and -not $sglKeepOpen) {
    try {
        $sglParent = (Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -ErrorAction Stop).ParentProcessId
        $sglKeepOpen = (Get-Process -Id $sglParent -ErrorAction Stop).ProcessName -eq 'explorer'
    } catch { }
}
$sglIsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if ($sglFromFile -and -not $sglIsAdmin) {
    Write-Host ''
    Write-Host '  Project Singularity installer needs Administrator rights; Windows asks for them now.'
    #the elevated window is not started by Explorer, so it is told to stay open
    $sglArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"") +
        @($args | Where-Object { $_ -ne '--pause' } | ForEach-Object { "`"$_`"" }) + @('--pause')
    try {
        Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $sglArgs -ErrorAction Stop | Out-Null
    } catch {
        Write-Host '  Administrator rights were not granted, the installer did not run.' -ForegroundColor Red
        Write-Host '  Start it again and confirm the Windows prompt, or run it from a PowerShell opened as Administrator.'
        if ($sglKeepOpen) { Write-Host ''; [void](Read-Host '  Press Enter to close this window') }
    }
    return
}

try {
    Invoke-SingularityInstaller -CliArgs @($args | Where-Object { $_ -ne '--pause' })
} finally {
    if ($sglKeepOpen) { Write-Host ''; [void](Read-Host '  Press Enter to close this window') }
}
