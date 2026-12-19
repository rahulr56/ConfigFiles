<#
.SYNOPSIS
  Standalone Windows malware/resource triage: top CPU/memory consumers plus
  a battery of heuristic indicators (persistence, masquerading, suspicious
  command lines, parent-child anomalies, network connections, etc.).

  Designed to need nothing beyond stock Windows PowerShell 5.1 - no EDR,
  no proxy/security-stack assumptions, no extra modules.

  Heuristic triage only. Not a verdict, not a replacement for real EDR/AV.
  Cross-check anything flagged here before taking action.
#>

param(
    [int]$TopN = 15,
    [int]$RecentFileHours = 48,
    [int]$MaxParallel = 8
)

$scriptStart = Get-Date
$selfPID = $PID   # this script's own process - excluded from every flagged/indicator section below

function Get-ProcessDetails {
    Get-CimInstance Win32_Process | ForEach-Object {
        $cim = $_
        $proc = Get-Process -Id $cim.ProcessId -ErrorAction SilentlyContinue
        [PSCustomObject]@{
            Name        = $cim.Name
            PID         = $cim.ProcessId
            ParentPID   = $cim.ParentProcessId
            Path        = $cim.ExecutablePath
            CommandLine = $cim.CommandLine
            CPU_Sec     = if ($proc) { [math]::Round($proc.CPU, 1) } else { $null }
            Mem_MB      = if ($proc) { [math]::Round($proc.WorkingSet64 / 1MB, 1) } else { $null }
        }
    }
}

$all = Get-ProcessDetails
# Candidate set used by every indicator/flag category - excludes this script's own process.
$flagCandidates = $all | Where-Object { $_.PID -ne $selfPID }

Write-Host "`n=== Top $TopN by CPU time (cumulative seconds) ===" -ForegroundColor Cyan
$all | Where-Object { $_.CPU_Sec } | Sort-Object CPU_Sec -Descending |
    Select-Object -First $TopN Name, PID, CPU_Sec, Mem_MB, Path | Format-Table -AutoSize

Write-Host "`n=== Top $TopN by Memory (Working Set) ===" -ForegroundColor Cyan
$all | Where-Object { $_.Mem_MB } | Sort-Object Mem_MB -Descending |
    Select-Object -First $TopN Name, PID, Mem_MB, Path | Format-Table -AutoSize

# ---------------------------------------------------------------------------
# Category definitions. Each runs in its own runspace (see Invoke-CategoriesInParallel
# below), so every scriptblock must be fully self-contained - no closures over
# functions/variables defined elsewhere in this file.
# ---------------------------------------------------------------------------

$categories = @(
    [PSCustomObject]@{
        Name = 'Masquerading system process names (outside System32/SysWOW64)'
        Script = {
            param($candidates)
            $systemNames = @('svchost.exe','csrss.exe','lsass.exe','winlogon.exe','explorer.exe',
                              'services.exe','smss.exe','wininit.exe','taskhost.exe','taskhostw.exe',
                              'spoolsv.exe','dwm.exe','conhost.exe','lsaiso.exe','registry')
            $trustedDirs = @("$env:SystemRoot\System32", "$env:SystemRoot\SysWOW64", "$env:SystemRoot")
            foreach ($p in $candidates) {
                if ($p.Path -and ($systemNames -contains $p.Name.ToLower())) {
                    $inTrusted = $false
                    foreach ($dir in $trustedDirs) {
                        if ($p.Path.ToLower().StartsWith($dir.ToLower())) { $inTrusted = $true; break }
                    }
                    if (-not $inTrusted) { $p }
                }
            }
        }
        ArgumentList = @(, $flagCandidates)
    }

    [PSCustomObject]@{
        Name = 'Running from Temp/Public/Downloads/Recycle Bin'
        Script = {
            param($candidates)
            $candidates | Where-Object {
                $_.Path -match '\\AppData\\Local\\Temp\\' -or
                $_.Path -match '\\Windows\\Temp\\' -or
                $_.Path -match '\\Users\\Public\\' -or
                $_.Path -match '\\Downloads\\' -or
                $_.Path -match '\$Recycle\.Bin'
            }
        }
        ArgumentList = @(, $flagCandidates)
    }

    [PSCustomObject]@{
        Name = 'Unsigned or invalid-signature binaries (offline check, skips Windows dir)'
        Script = {
            param($candidates)
            function Test-FileSignatureOffline {
                param([string]$Path)
                try { $cert = [System.Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromSignedFile($Path) }
                catch { return 'NotSigned' }
                if (-not $cert) { return 'NotSigned' }
                $chain = New-Object System.Security.Cryptography.X509Certificates.X509Chain
                $chain.ChainPolicy.RevocationMode = [System.Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
                if ($chain.Build($cert)) { 'Valid' } else { 'ChainError' }
            }
            foreach ($p in $candidates) {
                if ($p.Path -and (Test-Path -LiteralPath $p.Path -ErrorAction SilentlyContinue) -and
                    -not $p.Path.ToLower().StartsWith("$env:SystemRoot".ToLower())) {
                    $status = Test-FileSignatureOffline -Path $p.Path
                    if ($status -ne 'Valid') {
                        [PSCustomObject]@{ Name = $p.Name; PID = $p.PID; Path = $p.Path; SignatureStatus = $status }
                    }
                }
            }
        }
        ArgumentList = @(, $flagCandidates)
    }

    [PSCustomObject]@{
        Name = 'Persistence - Registry Run/RunOnce keys'
        Script = {
            $keys = @(
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run',
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\RunOnce',
                'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run',
                'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce'
            )
            foreach ($key in $keys) {
                $item = Get-Item -LiteralPath $key -ErrorAction SilentlyContinue
                if ($item) {
                    foreach ($name in $item.Property) {
                        [PSCustomObject]@{ Key = $key; Name = $name; Command = $item.GetValue($name) }
                    }
                }
            }
        }
        ArgumentList = @()
    }

    [PSCustomObject]@{
        Name = 'Persistence - Startup folder contents'
        Script = {
            $folders = @([Environment]::GetFolderPath('Startup'), [Environment]::GetFolderPath('CommonStartup'))
            foreach ($folder in $folders) {
                if (Test-Path -LiteralPath $folder) {
                    Get-ChildItem -LiteralPath $folder -File -ErrorAction SilentlyContinue | ForEach-Object {
                        [PSCustomObject]@{ Folder = $folder; Name = $_.Name; FullPath = $_.FullName; Modified = $_.LastWriteTime }
                    }
                }
            }
        }
        ArgumentList = @()
    }

    [PSCustomObject]@{
        Name = 'Persistence - Non-Microsoft Scheduled Tasks (enabled)'
        Script = {
            try {
                Get-ScheduledTask -ErrorAction Stop | Where-Object {
                    $_.State -ne 'Disabled' -and $_.TaskPath -notlike '\Microsoft\Windows\*'
                } | ForEach-Object {
                    $task = $_
                    $actions = ($task.Actions | ForEach-Object { "$($_.Execute) $($_.Arguments)" }) -join '; '
                    [PSCustomObject]@{ TaskName = $task.TaskName; TaskPath = $task.TaskPath; State = $task.State; Actions = $actions }
                }
            } catch { }
        }
        ArgumentList = @()
    }

    [PSCustomObject]@{
        Name = 'Suspicious parent-child relationships (Office/browser spawning a shell/LOLBin)'
        Script = {
            param($all, $candidates)
            $suspiciousParents = @('winword.exe','excel.exe','powerpnt.exe','outlook.exe','chrome.exe','msedge.exe','firefox.exe','acrobat.exe','acrord32.exe')
            $shellChildren = @('powershell.exe','pwsh.exe','cmd.exe','wscript.exe','cscript.exe','mshta.exe','rundll32.exe','regsvr32.exe','certutil.exe','bitsadmin.exe')
            $byPid = @{}
            foreach ($p in $all) { $byPid[$p.PID] = $p }
            foreach ($p in $candidates) {
                if ($shellChildren -contains $p.Name.ToLower()) {
                    $parent = $byPid[$p.ParentPID]
                    if ($parent -and ($suspiciousParents -contains $parent.Name.ToLower())) {
                        [PSCustomObject]@{ Child = $p.Name; ChildPID = $p.PID; Parent = $parent.Name; ParentPID = $parent.PID; CommandLine = $p.CommandLine }
                    }
                }
            }
        }
        ArgumentList = @($all, $flagCandidates)
    }

    [PSCustomObject]@{
        Name = 'Suspicious command-line content (encoded/hidden PowerShell, LOLBin download patterns)'
        Script = {
            param($candidates)
            $patterns = @(
                '-enc(odedcommand)?\s',
                '-w(indowstyle)?\s+hidden',
                '\biex\b|invoke-expression',
                'downloadstring|downloadfile',
                'certutil(\.exe)?.*-decode',
                'bitsadmin(\.exe)?.*\/transfer',
                'regsvr32(\.exe)?.*scrobj'
            )
            foreach ($p in $candidates) {
                if ($p.CommandLine) {
                    foreach ($pat in $patterns) {
                        if ($p.CommandLine -match $pat) {
                            [PSCustomObject]@{ Name = $p.Name; PID = $p.PID; MatchedPattern = $pat; CommandLine = $p.CommandLine }
                            break
                        }
                    }
                }
            }
        }
        ArgumentList = @(, $flagCandidates)
    }

    [PSCustomObject]@{
        Name = "Executables created in the last $RecentFileHours h under user-writable paths"
        Script = {
            param($candidates, $hours)
            $cutoff = (Get-Date).ToUniversalTime().AddHours(-$hours)
            foreach ($p in $candidates) {
                if ($p.Path -and ($p.Path -match '\\AppData\\|\\Temp\\|\\Downloads\\|\\ProgramData\\|\\Users\\Public\\') -and
                    (Test-Path -LiteralPath $p.Path -ErrorAction SilentlyContinue)) {
                    $item = Get-Item -LiteralPath $p.Path -ErrorAction SilentlyContinue
                    if ($item -and $item.CreationTimeUtc -ge $cutoff) {
                        [PSCustomObject]@{ Name = $p.Name; PID = $p.PID; Path = $p.Path; CreatedUtc = $item.CreationTimeUtc }
                    }
                }
            }
        }
        ArgumentList = @($flagCandidates, $RecentFileHours)
    }

    [PSCustomObject]@{
        Name = "Processes whose parent has already exited (common/often benign on its own - review alongside other indicators)"
        Script = {
            param($all, $candidates)
            $pidSet = @{}
            foreach ($p in $all) { $pidSet[$p.PID] = $true }
            foreach ($p in $candidates) {
                if ($p.ParentPID -and $p.ParentPID -ne 0 -and -not $pidSet.ContainsKey($p.ParentPID)) {
                    [PSCustomObject]@{ Name = $p.Name; PID = $p.PID; MissingParentPID = $p.ParentPID; Path = $p.Path }
                }
            }
        }
        ArgumentList = @($all, $flagCandidates)
    }

    [PSCustomObject]@{
        Name = 'WMI permanent event-subscription persistence (informational - management agents like SCCM/Intune also use this)'
        Script = {
            $results = @()
            try {
                Get-CimInstance -Namespace root\subscription -ClassName __EventFilter -ErrorAction Stop | ForEach-Object {
                    $results += [PSCustomObject]@{ Type = 'EventFilter'; Name = $_.Name; Detail = $_.Query }
                }
                Get-CimInstance -Namespace root\subscription -ClassName CommandLineEventConsumer -ErrorAction SilentlyContinue | ForEach-Object {
                    $results += [PSCustomObject]@{ Type = 'CommandLineConsumer'; Name = $_.Name; Detail = $_.CommandLineTemplate }
                }
                Get-CimInstance -Namespace root\subscription -ClassName ActiveScriptEventConsumer -ErrorAction SilentlyContinue | ForEach-Object {
                    $results += [PSCustomObject]@{ Type = 'ActiveScriptConsumer'; Name = $_.Name; Detail = $_.ScriptText }
                }
            } catch { }
            $results
        }
        ArgumentList = @()
    }

    [PSCustomObject]@{
        Name = 'Network connections (established/listening), with remote endpoint'
        Script = {
            param($all, $self)
            $conns = Get-NetTCPConnection -State Established, Listen -ErrorAction SilentlyContinue
            $byPid = @{}
            foreach ($p in $all) { $byPid[$p.PID] = $p }
            foreach ($c in $conns) {
                if ([int]$c.OwningProcess -eq $self) { continue }
                $p = $byPid[[int]$c.OwningProcess]
                [PSCustomObject]@{
                    PID           = $c.OwningProcess
                    Name          = if ($p) { $p.Name } else { $null }
                    LocalAddress  = $c.LocalAddress
                    LocalPort     = $c.LocalPort
                    RemoteAddress = $c.RemoteAddress
                    RemotePort    = $c.RemotePort
                    State         = $c.State
                    Path          = if ($p) { $p.Path } else { $null }
                }
            }
        }
        ArgumentList = @($all, $selfPID)
    }
)

function Invoke-CategoriesInParallel {
    param(
        [Parameter(Mandatory)] [array]$Categories,
        [int]$MaxThreads = 8
    )

    $pool = [runspacefactory]::CreateRunspacePool(1, [Math]::Max(1, [Math]::Min($MaxThreads, $Categories.Count)))
    $pool.Open()

    try {
        # Start every category first (BeginInvoke is async) so they genuinely run concurrently.
        $running = foreach ($cat in $Categories) {
            $ps = [powershell]::Create()
            $ps.RunspacePool = $pool
            [void]$ps.AddScript($cat.Script)
            foreach ($arg in $cat.ArgumentList) { [void]$ps.AddArgument($arg) }
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            [PSCustomObject]@{ Name = $cat.Name; PS = $ps; Handle = $ps.BeginInvoke(); Sw = $sw }
        }

        # Collect in definition order (deterministic print order) even though execution overlapped.
        foreach ($r in $running) {
            $output = $r.PS.EndInvoke($r.Handle)
            $r.Sw.Stop()
            $errText = ($r.PS.Streams.Error | ForEach-Object { $_.ToString() }) -join '; '
            [PSCustomObject]@{ Name = $r.Name; Output = $output; Elapsed = $r.Sw.Elapsed; Error = $errText }
            $r.PS.Dispose()
        }
    } finally {
        $pool.Close()
        $pool.Dispose()
    }
}

Write-Host "`nRunning $($categories.Count) checks in parallel (max $MaxParallel concurrent)..." -ForegroundColor DarkGray
$results = Invoke-CategoriesInParallel -Categories $categories -MaxThreads $MaxParallel

foreach ($r in $results) {
    Write-Host "`n=== $($r.Name) ===" -ForegroundColor Yellow
    if ($r.Error) {
        Write-Host "  [error during check] $($r.Error)" -ForegroundColor DarkRed
    }
    if ($r.Output -and @($r.Output).Count -gt 0) {
        $r.Output | Format-Table -AutoSize -Wrap
    } else {
        Write-Host "  (none found)" -ForegroundColor Green
    }
}

Write-Host "`n=== Timing (per check, ran concurrently) ===" -ForegroundColor Cyan
$results | Select-Object Name, @{Name='Seconds'; Expression={ [math]::Round($_.Elapsed.TotalSeconds, 2) }} | Format-Table -AutoSize -Wrap

$totalElapsed = (Get-Date) - $scriptStart
Write-Host "Total wall-clock time: $([math]::Round($totalElapsed.TotalSeconds, 1))s" -ForegroundColor Cyan

Write-Host "`nNote: this is heuristic triage, not a verdict. This machine's own process" -ForegroundColor DarkGray
Write-Host "(PID $selfPID) is excluded from every check above. Cross-check anything" -ForegroundColor DarkGray
Write-Host "flagged here (and treat 'parent already exited' hits as low-signal on their" -ForegroundColor DarkGray
Write-Host "own) before taking action." -ForegroundColor DarkGray

# Keep the window open when launched by double-click/"Run with PowerShell" (no
# -NoExit, so the host would otherwise close the instant the script ends).
# Read-Host returns immediately instead of blocking when there's no real
# console attached (scheduled tasks, automation, etc.), so this is safe there too.
Read-Host "`nPress Enter to close this window"
