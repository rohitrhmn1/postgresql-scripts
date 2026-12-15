#Requires -Version 5.1
<#
.SYNOPSIS
    Builds pgvector and VectorChord for PostgreSQL 18 on Windows x64 and packages the result.

.DESCRIPTION
    Builds pgvector and VectorChord for one PostgreSQL major version on Windows x64:
    preflight checks, dependency installation (Git, Visual Studio Build Tools, LLVM,
    Rust via winget), x64 build environment, PostgreSQL folder detection, latest-tag
    resolution, source clones, PostgreSQL-version support check, cargo-pgrx setup,
    both builds, packaging into two zip files, a smoke test on a throw-away copy of
    PostgreSQL, and install instructions. Nothing is installed into your PostgreSQL.

    Run with -DemoUi first to preview the spinner and the failure output.

.PARAMETER SkipTest
    Skip the smoke test (used by a later stage).
.PARAMETER CheckOnly
    Only report missing dependencies; do not install anything.
.PARAMETER Clean
    Remove this script's earlier work and output folders before starting.
.PARAMETER NoColor
    Disable ANSI colors.
.PARAMETER Ascii
    Use ASCII-only symbols (for terminals that cannot render the default glyphs).
.PARAMETER DemoUi
    Show a short demo of the progress display, then exit.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\build-pg-vector-vectorchord-pg18.ps1

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\build-pg-vector-vectorchord-pg18.ps1 -DemoUi
#>
[CmdletBinding()]
param(
    [switch]$SkipTest,
    [switch]$CheckOnly,
    [switch]$Clean,
    [switch]$NoColor,
    [switch]$Ascii,
    [switch]$DemoUi
)

# ============================================================================
#  CONFIGURATION  (edit this block; keep the rest of the file as is)
# ============================================================================
$POSTGRESQL_VERSION      = 18                  # PostgreSQL major version to build for

$PG_VECTOR_REPOSITORY    = 'https://github.com/pgvector/pgvector.git'
$PG_VECTOR_VERSION       = 'latest'            # 'latest' or a tag such as 'v0.8.7'

$VECTORCHORD_REPOSITORY  = 'https://github.com/pgsty/vchord.git'
$VECTORCHORD_LATEST_URL  = 'https://github.com/pgsty/vchord/releases/latest'
$VECTORCHORD_VERSION     = 'latest'            # 'latest' or a tag such as '1.4.0'

$POSTGRESQL_ROOT         = 'auto'              # 'auto' or a folder like 'C:\pg18'
                                               # (must contain include\server, lib\postgres.lib, bin\pg_config.exe)

$OUTPUT_DIR              = '.\build'           # logs, packages (relative paths: relative to this script)
$WORK_DIR                = 'C:\bld'            # clones and cargo target dir; keep it SHORT (path-length limits)

$SMOKE_TEST_PORT         = 54329               # spare port for the throwaway test cluster
$MIN_FREE_DISK_GB        = 20                  # fail below this on the work drive
$MIN_RAM_GB              = 8                   # warn below this
# ============================================================================

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

$SCRIPT_TITLE   = 'pgvector + VectorChord builder'
$SCRIPT_VERSION = '1.0.1'
$STAGE_DONE     = 6
$global:LASTEXITCODE = 0
$PG_TAG         = 'pg{0}' -f $POSTGRESQL_VERSION

# ---------------------------------------------------------------- paths ----
$ScriptDir = $PSScriptRoot
if (-not $ScriptDir) { $ScriptDir = (Get-Location).Path }

function Resolve-FullPath {
    param([string]$Path, [string]$Base)
    if ([IO.Path]::IsPathRooted($Path)) { return [IO.Path]::GetFullPath($Path) }
    return [IO.Path]::GetFullPath((Join-Path $Base $Path))
}

$OutputDirFull = Resolve-FullPath $OUTPUT_DIR $ScriptDir
$WorkDirFull   = Resolve-FullPath $WORK_DIR   $ScriptDir
$script:LogDir  = Join-Path $OutputDirFull 'logs'
$script:MainLog = $null

# ------------------------------------------------------------------- UI ----
$script:UI = @{
    Interactive = $false
    Color       = $false
    Unicode     = $false
    Vt          = $false
    Ok = '+'; Fail = 'x'; Warn = '!'; Info = '-'; Rule = '-'
    Spinner     = @('|', '/', '-', '\')
}
$script:Esc         = [string][char]27
$script:StepIndex   = 0
$script:StepTotal   = 8
$script:StepTitle   = ''
$script:StepWatch   = $null
$script:StepResults = New-Object System.Collections.ArrayList
$script:PlannedSteps = @(
    'Preflight', 'Dependencies', 'Resolve versions', 'Build pgvector',
    'Build VectorChord', 'Package', 'Smoke test', 'Summary'
)

function Enable-VirtualTerminal {
    # Windows PowerShell 5.1 needs ANSI processing switched on explicitly.
    try {
        if (-not ('PgBuild.ConsoleNative' -as [type])) {
            Add-Type -Namespace PgBuild -Name ConsoleNative -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern IntPtr GetStdHandle(int nStdHandle);
[DllImport("kernel32.dll")] public static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);
[DllImport("kernel32.dll")] public static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);
'@
        }
        $handle = [PgBuild.ConsoleNative]::GetStdHandle(-11)
        [uint32]$mode = 0
        if (-not [PgBuild.ConsoleNative]::GetConsoleMode($handle, [ref]$mode)) { return $false }
        if (($mode -band 4) -ne 0) { return $true }
        return [PgBuild.ConsoleNative]::SetConsoleMode($handle, ($mode -bor 4))
    } catch {
        return $false
    }
}

function Initialize-Ui {
    $redirected = $false
    try { $redirected = [Console]::IsOutputRedirected } catch { $redirected = $true }
    $script:UI.Interactive = (-not $redirected) -and ($Host.Name -eq 'ConsoleHost')

    $utf8 = $false
    try {
        [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
        $utf8 = $true
    } catch { $utf8 = $false }
    $script:UI.Unicode = $utf8 -and (-not $Ascii)

    $vt = $false
    if ($script:UI.Interactive) { $vt = Enable-VirtualTerminal }
    $script:UI.Vt = $vt
    $script:UI.Color = $vt -and (-not $NoColor) -and (-not $env:NO_COLOR)

    if ($script:UI.Unicode) {
        $script:UI.Ok   = [string][char]0x221A      # square-root sign: plain text glyph, takes ANSI color
        $script:UI.Fail = [string][char]0x2718
        $script:UI.Warn = '!'
        $script:UI.Info = [string][char]0x2022
        $script:UI.Rule = [string][char]0x2500
        $script:UI.Spinner = @(0x280B, 0x2819, 0x2839, 0x2838, 0x283C, 0x2834, 0x2826, 0x2827, 0x2807, 0x280F |
            ForEach-Object { [string][char]$_ })
    }
}

function Paint {
    param([string]$Text, [string]$Style)
    if (-not $script:UI.Color) { return $Text }
    $code = switch ($Style) {
        'green'  { '32' }
        'red'    { '31' }
        'yellow' { '33' }
        'cyan'   { '36' }
        'dim'    { '90' }
        'bold'   { '1' }
        default  { '0' }
    }
    return ('{0}[{1}m{2}{0}[0m' -f $script:Esc, $code, $Text)
}

function Out-Line {
    param([string]$Text = '')
    [Console]::WriteLine($Text)
}

function Get-ConsoleWidth {
    try {
        $w = [Console]::WindowWidth
        if ($w -gt 30) { return ($w - 1) }
    } catch { }
    return 100
}

function Hide-Cursor { if ($script:UI.Interactive -and $script:UI.Vt) { [Console]::Write($script:Esc + '[?25l') } }
function Show-Cursor { if ($script:UI.Interactive -and $script:UI.Vt) { [Console]::Write($script:Esc + '[?25h') } }

function Format-Elapsed {
    param([TimeSpan]$Span)
    if ($Span.TotalHours -ge 1) {
        return ('{0}:{1:00}:{2:00}' -f [int][Math]::Floor($Span.TotalHours), $Span.Minutes, $Span.Seconds)
    }
    return ('{0:00}:{1:00}' -f $Span.Minutes, $Span.Seconds)
}

# -------------------------------------------------------------- logging ----
function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    if (-not $script:MainLog) { return }
    $line = '{0:yyyy-MM-dd HH:mm:ss.fff} [{1}] {2}' -f (Get-Date), $Level, $Message
    try { Add-Content -LiteralPath $script:MainLog -Value $line -Encoding UTF8 } catch { }
}

function Initialize-Logging {
    New-Item -ItemType Directory -Force -Path $script:LogDir | Out-Null
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $script:MainLog = Join-Path $script:LogDir ('build-{0}-{1}.log' -f $PG_TAG, $stamp)
    Write-Log ('{0} {1}' -f $SCRIPT_TITLE, $SCRIPT_VERSION)
}

# ----------------------------------------------------- steps and items ----
function Start-Step {
    param([string]$Title)
    $script:StepIndex++
    $script:StepTitle = $Title
    $script:StepWatch = [Diagnostics.Stopwatch]::StartNew()
    Out-Line ''
    $tag = '[{0}/{1}]' -f $script:StepIndex, $script:StepTotal
    Out-Line ((Paint $tag 'cyan') + ' ' + (Paint $Title 'bold'))
    Write-Log ('STEP {0}/{1}: {2}' -f $script:StepIndex, $script:StepTotal, $Title)
}

function Complete-Step {
    param([string]$Status = 'ok')
    $script:StepWatch.Stop()
    [void]$script:StepResults.Add([pscustomobject]@{
        Index   = $script:StepIndex
        Title   = $script:StepTitle
        Status  = $Status
        Elapsed = $script:StepWatch.Elapsed
    })
}

function Write-Item {
    param([string]$Status, [string]$Text, [string]$Detail = '')
    switch ($Status) {
        'ok'    { $glyph = Paint $script:UI.Ok   'green';  $level = 'INFO' }
        'warn'  { $glyph = Paint $script:UI.Warn 'yellow'; $level = 'WARN' }
        'fail'  { $glyph = Paint $script:UI.Fail 'red';    $level = 'ERROR' }
        default { $glyph = Paint $script:UI.Info 'dim';    $level = 'INFO' }
    }
    $line = '      ' + $glyph + ' ' + $Text
    if ($Detail) { $line += '  ' + (Paint $Detail 'dim') }
    Out-Line $line
    $logText = ('{0} {1}' -f $Text, $Detail).Trim()
    Write-Log $logText $level
}

function Stop-Build {
    param([string]$Message, [string[]]$Hints = @())
    $ex = New-Object System.Exception($Message)
    $ex.Data['Hints'] = $Hints
    throw $ex
}

function Show-Banner {
    $rule = $script:UI.Rule * 56
    Out-Line ''
    Out-Line (' ' + (Paint $SCRIPT_TITLE 'bold') + '  ' + (Paint $SCRIPT_VERSION 'dim'))
    Out-Line (' ' + (Paint ('PostgreSQL {0} / Windows x64' -f $POSTGRESQL_VERSION) 'cyan'))
    Out-Line (' ' + (Paint $rule 'dim'))
}

# ------------------------------------------------- native command runner ----
function Format-NativeArg {
    param([string]$Arg)
    if ($Arg.Length -eq 0) { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    return '"' + ($Arg -replace '"', '\"') + '"'
}

function Read-TailLine {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    try {
        $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try {
            $len = $fs.Length
            if ($len -eq 0) { return '' }
            $take = [int][Math]::Min($len, 2048)
            [void]$fs.Seek(-$take, [IO.SeekOrigin]::End)
            $buf = New-Object byte[] $take
            $read = $fs.Read($buf, 0, $take)
            $text = [Text.Encoding]::UTF8.GetString($buf, 0, $read)
        } finally {
            $fs.Dispose()
        }
        $lines = $text -split "`r`n|`n|`r"
        for ($i = $lines.Count - 1; $i -ge 0; $i--) {
            $clean = $lines[$i] -replace '\x1B\[[0-9;?]*[A-Za-z]', '' -replace '[\x00-\x1F]', ''
            $clean = $clean.Trim()
            if ($clean.Length -gt 2) { return $clean }
        }
    } catch { }
    return ''
}

function Get-LatestLogLine {
    param([string]$OutFile, [string]$ErrFile)
    $outTime = [DateTime]::MinValue
    $errTime = [DateTime]::MinValue
    if (Test-Path -LiteralPath $OutFile) { $outTime = [IO.File]::GetLastWriteTimeUtc($OutFile) }
    if (Test-Path -LiteralPath $ErrFile) { $errTime = [IO.File]::GetLastWriteTimeUtc($ErrFile) }
    if ($errTime -gt $outTime) {
        $line = Read-TailLine $ErrFile
        if ($line) { return $line }
        return (Read-TailLine $OutFile)
    }
    $line = Read-TailLine $OutFile
    if ($line) { return $line }
    return (Read-TailLine $ErrFile)
}

function Write-SpinnerLine {
    param([string]$Title, [string]$Elapsed, [string]$Tail, [int]$Frame)
    $frames = $script:UI.Spinner
    $glyph  = $frames[$Frame % $frames.Count]
    $width  = Get-ConsoleWidth
    $head   = '      {0} {1}  {2}' -f $glyph, $Title, $Elapsed
    $room   = $width - $head.Length - 3
    $tailText = ''
    if ($Tail -and $room -gt 12) {
        if ($Tail.Length -gt $room) { $Tail = $Tail.Substring(0, $room - 1) + '~' }
        $tailText = '  ' + $Tail
    }
    $pad = [Math]::Max(0, $width - $head.Length - $tailText.Length)
    $line = '      ' + (Paint $glyph 'cyan') + ' ' + $Title + '  ' + (Paint $Elapsed 'dim') + (Paint $tailText 'dim') + (' ' * $pad)
    [Console]::Write("`r" + $line)
}

function Write-FinalLine {
    param([bool]$Success, [string]$Title, [string]$Elapsed)
    if ($script:UI.Interactive) {
        $width = Get-ConsoleWidth
        [Console]::Write("`r" + (' ' * $width) + "`r")
    }
    if ($Success) {
        Out-Line ('      ' + (Paint $script:UI.Ok 'green') + ' ' + $Title + '  ' + (Paint $Elapsed 'dim'))
    } else {
        Out-Line ('      ' + (Paint $script:UI.Fail 'red') + ' ' + $Title + '  ' + (Paint $Elapsed 'dim'))
    }
}

function Merge-LogFile {
    param([string]$Destination, [string]$Source)
    if (-not (Test-Path -LiteralPath $Source)) { return }
    $in  = [IO.File]::Open($Source, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $out = [IO.File]::Open($Destination, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::Read)
        try { $in.CopyTo($out) } finally { $out.Dispose() }
    } finally {
        $in.Dispose()
    }
}

function Stop-ProcessTree {
    # Never throws: the process may already be gone, and taskkill writes to stderr in that case.
    param($Process)
    if (-not $Process) { return }
    try {
        if (-not $Process.HasExited) { $null = & taskkill.exe /T /F /PID $Process.Id 2>$null }
    } catch { }
}

function Invoke-Native {
    <#
      Runs an external program with a live spinner, elapsed time and the latest output line.
      Full output goes to <LogDir>\<LogName>.log. Throws via Stop-Build on a non-zero exit code
      unless -AllowFailure is given.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [string]$WorkingDirectory = '',
        [Parameter(Mandatory)][string]$LogName,
        [switch]$AllowFailure
    )
    if (-not $WorkingDirectory) { $WorkingDirectory = (Get-Location).Path }
    $logFile = Join-Path $script:LogDir ($LogName + '.log')
    $outTmp  = Join-Path $script:LogDir ($LogName + '.out.tmp')
    $errTmp  = Join-Path $script:LogDir ($LogName + '.err.tmp')
    Remove-Item -LiteralPath $outTmp, $errTmp -Force -ErrorAction SilentlyContinue

    $quoted  = @($FilePath) + @($ArgumentList) | ForEach-Object { Format-NativeArg $_ }
    $cmdLine = $quoted -join ' '
    Write-Log ('RUN [{0}] {1}  (cwd: {2})' -f $LogName, $cmdLine, $WorkingDirectory)

    $startArgs = @{
        FilePath               = $FilePath
        WorkingDirectory       = $WorkingDirectory
        RedirectStandardOutput = $outTmp
        RedirectStandardError  = $errTmp
        PassThru               = $true
        NoNewWindow            = $true
    }
    if ($ArgumentList.Count -gt 0) {
        $startArgs['ArgumentList'] = (@($ArgumentList) | ForEach-Object { Format-NativeArg $_ }) -join ' '
    }

    $started = Get-Date
    $watch   = [Diagnostics.Stopwatch]::StartNew()
    $proc    = $null
    $frame   = 0
    $lastBeat = [DateTime]::UtcNow

    try {
        try {
            $proc = Start-Process @startArgs
        } catch {
            Stop-Build ('Could not start "{0}": {1}' -f $FilePath, $_.Exception.Message) @(
                'Check that the program is installed and on PATH.')
        }
        $null = $proc.Handle     # keeps the process handle so ExitCode stays readable

        if ($script:UI.Interactive) { Hide-Cursor }
        while (-not $proc.HasExited) {
            if ($script:UI.Interactive) {
                $tail = Get-LatestLogLine $outTmp $errTmp
                Write-SpinnerLine -Title $Title -Elapsed (Format-Elapsed $watch.Elapsed) -Tail $tail -Frame $frame
            } elseif (([DateTime]::UtcNow - $lastBeat).TotalSeconds -ge 30) {
                # no terminal (CI): print a heartbeat that includes the newest line of the command's output
                $beatTail = Get-LatestLogLine $outTmp $errTmp
                $beatText = ''
                if ($beatTail) {
                    if ($beatTail.Length -gt 90) { $beatTail = $beatTail.Substring(0, 90) }
                    $beatText = '  | ' + $beatTail
                }
                Out-Line ('      ... {0}  {1}{2}' -f $Title, (Format-Elapsed $watch.Elapsed), $beatText)
                $lastBeat = [DateTime]::UtcNow
            }
            $frame++
            Start-Sleep -Milliseconds 120
        }
        $proc.WaitForExit()
        $exitCode = $proc.ExitCode
    } finally {
        Stop-ProcessTree $proc
        if ($script:UI.Interactive) { Show-Cursor }
        $watch.Stop()
    }

    Set-Content -LiteralPath $logFile -Encoding UTF8 -Value @(
        ('# command : {0}' -f $cmdLine),
        ('# cwd     : {0}' -f $WorkingDirectory),
        ('# started : {0:yyyy-MM-dd HH:mm:ss}' -f $started),
        ('# exit    : {0}' -f $exitCode),
        ('# elapsed : {0}' -f (Format-Elapsed $watch.Elapsed)),
        '', '--- stdout ---')
    Merge-LogFile $logFile $outTmp
    Add-Content -LiteralPath $logFile -Encoding UTF8 -Value @('', '--- stderr ---')
    Merge-LogFile $logFile $errTmp
    Remove-Item -LiteralPath $outTmp, $errTmp -Force -ErrorAction SilentlyContinue

    $elapsedText = Format-Elapsed $watch.Elapsed
    $success = ($exitCode -eq 0)
    Write-FinalLine -Success $success -Title $Title -Elapsed $elapsedText
    Write-Log ('DONE [{0}] exit={1} elapsed={2}' -f $LogName, $exitCode, $elapsedText)

    if ((-not $success) -and (-not $AllowFailure)) {
        Out-Line ''
        Out-Line ('      ' + (Paint ('Last lines of {0}:' -f $logFile) 'yellow'))
        foreach ($line in (Get-Content -LiteralPath $logFile -Tail 25)) {
            Out-Line ('      ' + (Paint $line 'dim'))
        }
        Stop-Build ('"{0}" failed with exit code {1}.' -f $Title, $exitCode) @(
            ('Full log: {0}' -f $logFile))
    }
    return [pscustomobject]@{ ExitCode = $exitCode; Elapsed = $watch.Elapsed; LogFile = $logFile }
}

# ----------------------------------------------------------- preflight ----
function Remove-Safe {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $root = [IO.Path]::GetPathRoot($Path)
    if ($Path.TrimEnd('\') -eq $root.TrimEnd('\')) {
        Stop-Build ('Refusing to delete a drive root: {0}' -f $Path)
    }
    Remove-Item -LiteralPath $Path -Recurse -Force
}

function Get-FreeGb {
    param([string]$Path)
    try {
        $root = [IO.Path]::GetPathRoot($Path)
        $drive = New-Object IO.DriveInfo($root)
        return [Math]::Round($drive.AvailableFreeSpace / 1GB, 1)
    } catch {
        return -1
    }
}

function Test-IsAdmin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object Security.Principal.WindowsPrincipal($id)
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Invoke-Preflight {
    Start-Step 'Preflight'

    # --- platform ---
    if ($env:OS -ne 'Windows_NT') {
        Stop-Build 'This script only runs on Windows.'
    }
    if (-not [Environment]::Is64BitOperatingSystem) {
        Stop-Build 'A 64-bit version of Windows is required.'
    }
    if (-not [Environment]::Is64BitProcess) {
        Stop-Build 'This PowerShell is a 32-bit process.' @(
            'Open the normal "Windows PowerShell" or "PowerShell 7" (not the "(x86)" entry) and run the script again.')
    }
    $osName = [Environment]::OSVersion.VersionString
    $cores  = [Environment]::ProcessorCount
    $ramGb  = 0.0
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem
        $osName = '{0} (build {1})' -f $os.Caption, $os.BuildNumber
        $cs = Get-CimInstance -ClassName Win32_ComputerSystem
        $ramGb = [Math]::Round($cs.TotalPhysicalMemory / 1GB, 1)
    } catch { }
    Write-Item 'ok' $osName ('{0} cores, {1} GB RAM' -f $cores, $ramGb)
    Write-Item 'ok' ('PowerShell {0}' -f $PSVersionTable.PSVersion) ($(if (Test-IsAdmin) { 'elevated' } else { 'not elevated' }))

    if (-not $script:UI.Interactive) {
        Write-Item 'warn' 'Output is redirected or not a console host' 'live spinner disabled, progress printed every 30 s'
    }

    # --- configuration ---
    if ($POSTGRESQL_VERSION -isnot [int] -or $POSTGRESQL_VERSION -lt 15) {
        Stop-Build ('POSTGRESQL_VERSION must be an integer of 15 or higher (got "{0}").' -f $POSTGRESQL_VERSION) @(
            'VectorChord ships features for PostgreSQL 15 and newer only.')
    }
    Write-Item 'ok' ('Target: PostgreSQL {0}' -f $POSTGRESQL_VERSION) ('pgrx feature "{0}"' -f $PG_TAG)
    Write-Item 'info' 'pgvector' ('{0}  [{1}]' -f $PG_VECTOR_REPOSITORY, $PG_VECTOR_VERSION)
    Write-Item 'info' 'VectorChord' ('{0}  [{1}]' -f $VECTORCHORD_REPOSITORY, $VECTORCHORD_VERSION)
    Write-Item 'info' 'PostgreSQL root' $POSTGRESQL_ROOT

    # --- resources ---
    if ($ramGb -gt 0 -and $ramGb -lt $MIN_RAM_GB) {
        Write-Item 'warn' ('Only {0} GB RAM (recommended {1} GB or more)' -f $ramGb, $MIN_RAM_GB) 'the VectorChord link step may run out of memory'
    }
    $jobs = 1
    if ($ramGb -gt 0) { $jobs = [int][Math]::Max(1, [Math]::Min($cores, [Math]::Floor($ramGb / 3))) }
    $script:CargoJobs = $jobs
    Write-Item 'ok' ('Cargo parallel jobs: {0}' -f $jobs) 'about 1 job per 3 GB RAM, capped by CPU cores'

    # --- folders ---
    if ($WorkDirFull.Length -gt 30) {
        Write-Item 'warn' ('Work folder path is long ({0} chars)' -f $WorkDirFull.Length) 'a short path such as C:\bld avoids Windows path-length errors'
    }
    if ($Clean) {
        Remove-Safe (Join-Path $WorkDirFull 'pgvector')
        Remove-Safe (Join-Path $WorkDirFull 'vchord')
        Remove-Safe (Join-Path $WorkDirFull 'smoke')
        Remove-Safe (Join-Path $OutputDirFull $PG_TAG)
        Remove-Safe (Join-Path $OutputDirFull ('pg-vector-{0}.zip' -f $PG_TAG))
        Remove-Safe (Join-Path $OutputDirFull ('pg-vectorchord-{0}.zip' -f $PG_TAG))
        Remove-Safe (Join-Path $OutputDirFull 'build-info.json')
        Write-Item 'ok' 'Cleaned earlier work and output folders' '-Clean'
    }
    foreach ($dir in @($WorkDirFull, $OutputDirFull, $script:LogDir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $workFree = Get-FreeGb $WorkDirFull
    $outFree  = Get-FreeGb $OutputDirFull
    if ($workFree -ge 0 -and $workFree -lt $MIN_FREE_DISK_GB) {
        Stop-Build ('Only {0} GB free on the work drive; at least {1} GB is needed.' -f $workFree, $MIN_FREE_DISK_GB) @(
            ('Free some space, or set WORK_DIR to a folder on another drive (now: {0}).' -f $WorkDirFull))
    }
    Write-Item 'ok' ('Work folder   {0}' -f $WorkDirFull) ('{0} GB free' -f $workFree)
    Write-Item 'ok' ('Output folder {0}' -f $OutputDirFull) ('{0} GB free' -f $outFree)
    Write-Item 'ok' ('Log file      {0}' -f $script:MainLog)

    Complete-Step
}

# --------------------------------------------------------- dependencies ----
$script:MissingDeps = New-Object System.Collections.ArrayList
$script:UacNoted    = $false
$script:Deps        = @{}

function Get-ToolOutput {
    # Runs "<tool> <args>" through cmd.exe so stderr is merged safely. Returns $null on a non-zero exit code.
    param([string]$CommandLine)
    try {
        $out = & cmd.exe /d /c ($CommandLine + ' 2>&1')
        if ($LASTEXITCODE -ne 0) { return $null }
        return (($out | Out-String).Trim())
    } catch {
        return $null
    }
}

function Update-SessionPath {
    # Pick up PATH changes made by installers without restarting PowerShell. Existing entries keep their order.
    $machine = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $user    = [Environment]::GetEnvironmentVariable('Path', 'User')
    $parts = New-Object System.Collections.ArrayList
    foreach ($source in @($env:Path, $machine, $user)) {
        if ($source) { foreach ($p in ($source -split ';')) { [void]$parts.Add($p) } }
    }
    $cargoBin = Join-Path $env:USERPROFILE '.cargo\bin'
    if (Test-Path -LiteralPath $cargoBin) { [void]$parts.Add($cargoBin) }
    $seen = @{}
    $result = New-Object System.Collections.ArrayList
    foreach ($p in $parts) {
        $t = $p.Trim()
        if ($t.Length -eq 0) { continue }
        $key = $t.TrimEnd('\').ToLowerInvariant()
        if (-not $seen.ContainsKey($key)) { $seen[$key] = $true; [void]$result.Add($t) }
    }
    $env:Path = ($result -join ';')
}

function Add-ToSessionPath {
    param([string]$Dir)
    if (-not $Dir) { return }
    $present = @($env:Path -split ';' | ForEach-Object { $_.Trim().TrimEnd('\').ToLowerInvariant() })
    if ($present -notcontains $Dir.TrimEnd('\').ToLowerInvariant()) { $env:Path = $Dir + ';' + $env:Path }
}

function Test-RebootPending {
    $keys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
    foreach ($k in $keys) { if (Test-Path -LiteralPath $k) { return $true } }
    try {
        $v = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction Stop
        if ($v.PendingFileRenameOperations) { return $true }
    } catch { }
    return $false
}

function Get-WingetPath {
    $cmd = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

function Confirm-Install {
    # Returns $true when the caller should install the tool now.
    param([string]$Name)
    if ($CheckOnly) {
        Write-Item 'fail' ('{0} is missing' -f $Name) '-CheckOnly: not installing'
        [void]$script:MissingDeps.Add($Name)
        return $false
    }
    Write-Item 'warn' ('{0} is missing' -f $Name) 'installing with winget'
    if ((-not $script:UacNoted) -and (-not (Test-IsAdmin))) {
        Write-Item 'info' 'A Windows permission prompt (UAC) may appear' 'accept it to continue'
        $script:UacNoted = $true
    }
    return $true
}

function Install-WithWinget {
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string]$PackageId,
        [Parameter(Mandatory)][string]$LogName,
        [string[]]$ExtraArgs = @()
    )
    $winget = Get-WingetPath
    if (-not $winget) {
        Stop-Build 'winget is not available on this computer.' @(
            'Install "App Installer" from the Microsoft Store (it provides winget), then run the script again.',
            ('Or install {0} manually and run the script again.' -f $PackageId))
    }
    $wingetArgs = @('install', '--id', $PackageId, '-e', '--source', 'winget',
        '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity') + $ExtraArgs
    $result = Invoke-Native -Title $Title -FilePath $winget -ArgumentList $wingetArgs -LogName $LogName -AllowFailure
    Update-SessionPath
    return $result
}

function Stop-InstallFailed {
    param([string]$Name, [string]$LogFile)
    $hints = @()
    if (Test-RebootPending) {
        $hints += 'Windows reports a pending restart. Restart the computer, then run this script again.'
    }
    $hints += 'If a permission prompt (UAC) was declined or missed, run the script again and accept it.'
    $hints += ('Install log: {0}' -f $LogFile)
    Stop-Build ('{0} could not be installed or was not detected afterwards.' -f $Name) $hints
}

# --- Git ---
function Get-GitInfo {
    $out = Get-ToolOutput 'git --version'
    if ($out -and ($out -match 'git version (\S+)')) { return $Matches[1] }
    return $null
}

function Invoke-EnsureGit {
    $ver = Get-GitInfo
    if ($ver) { Write-Item 'ok' ('Git {0}' -f $ver); return }
    if (-not (Confirm-Install 'Git')) { return }
    $r = Install-WithWinget -Title 'Installing Git' -PackageId 'Git.Git' -LogName '02-install-git' -ExtraArgs @('--silent')
    $ver = Get-GitInfo
    if (-not $ver) { Stop-InstallFailed 'Git' $r.LogFile }
    Write-Item 'ok' ('Git {0}' -f $ver) 'installed'
}

# --- Visual Studio Build Tools (C++) ---
function Get-VsWherePath {
    $pf86 = ${env:ProgramFiles(x86)}
    if (-not $pf86) { return $null }
    $p = Join-Path $pf86 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (Test-Path -LiteralPath $p) { return $p }
    return $null
}

function Get-BuildToolsInfo {
    $vswhere = Get-VsWherePath
    if (-not $vswhere) { return $null }
    $component = 'Microsoft.VisualStudio.Component.VC.Tools.x86.x64'
    $path = & $vswhere -latest -products '*' -requires $component -property installationPath 2>$null
    if (($LASTEXITCODE -ne 0) -or (-not $path)) { return $null }
    $path = ([string]($path | Select-Object -First 1)).Trim()
    if (-not $path) { return $null }
    $version = & $vswhere -latest -products '*' -requires $component -property installationVersion 2>$null
    $name    = & $vswhere -latest -products '*' -requires $component -property displayName 2>$null
    return [pscustomobject]@{
        Path    = $path
        Version = ([string]($version | Select-Object -First 1)).Trim()
        Name    = ([string]($name | Select-Object -First 1)).Trim()
    }
}

function Invoke-EnsureBuildTools {
    $bt = Get-BuildToolsInfo
    if ($bt) { Write-Item 'ok' ('{0} {1}' -f $bt.Name, $bt.Version) 'C++ tools present'; return }
    if (-not (Confirm-Install 'Visual Studio Build Tools (C++ workload)')) { return }
    Write-Item 'info' 'This download is several GB and can take 10 to 20 minutes' ''
    $override = '--quiet --wait --norestart --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended'
    $r = Install-WithWinget -Title 'Installing Visual Studio Build Tools (C++)' -PackageId 'Microsoft.VisualStudio.2022.BuildTools' `
        -LogName '02-install-buildtools' -ExtraArgs @('--override', $override)
    $bt = Get-BuildToolsInfo
    if (-not $bt) { Stop-InstallFailed 'Visual Studio Build Tools' $r.LogFile }
    Write-Item 'ok' ('{0} {1}' -f $bt.Name, $bt.Version) 'installed'
}

# --- LLVM / libclang ---
function Get-LlvmInfo {
    $candidates = New-Object System.Collections.ArrayList
    $defaultClang = Join-Path $env:ProgramFiles 'LLVM\bin\clang.exe'
    if (Test-Path -LiteralPath $defaultClang) { [void]$candidates.Add($defaultClang) }
    $cmd = Get-Command clang.exe -ErrorAction SilentlyContinue
    if ($cmd) { [void]$candidates.Add($cmd.Source) }
    foreach ($clang in $candidates) {
        $bin = Split-Path -Parent $clang
        if (-not (Test-Path -LiteralPath (Join-Path $bin 'libclang.dll'))) { continue }
        $first = & $clang --version 2>$null | Select-Object -First 1
        $ver = ''
        if ($first -and ("$first" -match 'clang version (\S+)')) { $ver = $Matches[1] }
        return [pscustomobject]@{ Path = $clang; Bin = $bin; Version = $ver }
    }
    return $null
}

function Invoke-EnsureLlvm {
    $info = Get-LlvmInfo
    if (-not $info) {
        if (-not (Confirm-Install 'LLVM (clang and libclang)')) { return }
        $r = Install-WithWinget -Title 'Installing LLVM' -PackageId 'LLVM.LLVM' -LogName '02-install-llvm' -ExtraArgs @('--silent')
        $info = Get-LlvmInfo
        if (-not $info) { Stop-InstallFailed 'LLVM' $r.LogFile }
        Write-Item 'ok' ('LLVM {0}' -f $info.Version) 'installed'
    } else {
        Write-Item 'ok' ('LLVM {0}' -f $info.Version) $info.Bin
    }
    Add-ToSessionPath $info.Bin
    $env:LIBCLANG_PATH = $info.Bin
    $script:Deps['Llvm'] = $info
}

# --- Rust ---
function Get-RustupPath {
    $cmd = Get-Command rustup.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $p = Join-Path $env:USERPROFILE '.cargo\bin\rustup.exe'
    if (Test-Path -LiteralPath $p) { return $p }
    return $null
}

function Get-RustInfo {
    $cmd = Get-Command rustc.exe -ErrorAction SilentlyContinue
    if (-not $cmd) { return $null }
    $out = Get-ToolOutput 'rustc -vV'
    if (-not $out) { return $null }        # rustup proxy present but no toolchain installed yet
    $ver = ''; $hostTriple = ''
    if ($out -match 'release:\s*(\S+)') { $ver = $Matches[1] }
    if ($out -match 'host:\s*(\S+)')    { $hostTriple = $Matches[1] }
    if (-not $ver) { return $null }
    return [pscustomobject]@{ Version = $ver; Host = $hostTriple }
}

function Invoke-EnsureRust {
    $info = Get-RustInfo
    if (-not $info) {
        if (-not (Confirm-Install 'Rust (stable toolchain)')) { return }
        $rustup = Get-RustupPath
        if (-not $rustup) {
            $r = Install-WithWinget -Title 'Installing rustup' -PackageId 'Rustlang.Rustup' -LogName '02-install-rustup' -ExtraArgs @('--silent')
            $rustup = Get-RustupPath
            if (-not $rustup) { Stop-InstallFailed 'rustup' $r.LogFile }
        }
        [void](Invoke-Native -Title 'Setting rustup profile' -FilePath $rustup -ArgumentList @('set', 'profile', 'minimal') -LogName '02-rustup-profile')
        [void](Invoke-Native -Title 'Installing the stable Rust toolchain' -FilePath $rustup -ArgumentList @('default', 'stable') -LogName '02-rustup-default')
        Update-SessionPath
        $info = Get-RustInfo
        if (-not $info) {
            Stop-Build 'Rust was installed but rustc is still not usable.' @(
                'Open a new PowerShell window and run the script again.',
                ('Logs: {0}' -f $script:LogDir))
        }
        Write-Item 'ok' ('Rust {0}' -f $info.Version) ('installed, {0}' -f $info.Host)
    } else {
        Write-Item 'ok' ('Rust {0}' -f $info.Version) $info.Host
    }
    if ($info.Host -ne 'x86_64-pc-windows-msvc') {
        Stop-Build ('Rust is using the "{0}" toolchain; the MSVC x86_64 toolchain is required.' -f $info.Host) @(
            'Run: rustup default stable-x86_64-pc-windows-msvc')
    }
    $script:Deps['Rust'] = $info
}

# --- x64 MSVC environment ---
function Import-MsvcEnvironment {
    $bt = Get-BuildToolsInfo
    if (-not $bt) { Stop-Build 'Visual Studio Build Tools (C++) were not found.' }
    $vcvars = Join-Path $bt.Path 'VC\Auxiliary\Build\vcvars64.bat'
    if (-not (Test-Path -LiteralPath $vcvars)) {
        Stop-Build ('vcvars64.bat not found at {0}' -f $vcvars) @(
            'The C++ workload may be incomplete. Re-run the script, or add "Desktop development with C++" in the Visual Studio Installer.')
    }
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('pgbuild-vcvars-{0}.cmd' -f ([guid]::NewGuid().ToString('N')))
    try {
        Set-Content -LiteralPath $tmp -Encoding ASCII -Value @(
            '@echo off',
            ('call "{0}" >nul 2>&1' -f $vcvars),
            'if errorlevel 1 exit /b 1',
            'set')
        $lines = & cmd.exe /d /c $tmp
        if ($LASTEXITCODE -ne 0) { Stop-Build 'vcvars64.bat reported an error while setting up the x64 environment.' }
    } finally {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
    $count = 0
    foreach ($line in $lines) {
        if ($line -match '^([^=\s][^=]*)=(.*)$') {
            [Environment]::SetEnvironmentVariable($Matches[1], $Matches[2], 'Process')
            $count++
        }
    }
    Write-Log ('Imported {0} environment variables from vcvars64.bat' -f $count)

    $clOut = Get-ToolOutput 'cl.exe'
    if ((-not $clOut) -or ($clOut -notmatch 'for x64')) {
        Stop-Build 'The MSVC compiler (cl.exe) is not an x64 compiler after loading the environment.' @(
            'Run the script from a normal PowerShell window (not a 32-bit one).')
    }
    $clVer = ''
    if ($clOut -match 'Version\s+(\S+)\s+for x64') { $clVer = $Matches[1] }
    Write-Item 'ok' ('MSVC x64 compiler {0}' -f $clVer) 'environment loaded from vcvars64.bat'

    $nmake = Get-Command nmake.exe -ErrorAction SilentlyContinue
    if (-not $nmake) { Stop-Build 'nmake.exe was not found after loading the MSVC environment.' }
    $link = Get-Command link.exe -ErrorAction SilentlyContinue
    if ($link -and ($link.Source -notlike '*Microsoft Visual Studio*')) {
        Write-Item 'warn' 'link.exe resolves to a non-MSVC program' $link.Source
    }
    $sdkOk = $false
    foreach ($libDir in ($env:LIB -split ';')) {
        if ($libDir -and (Test-Path -LiteralPath (Join-Path $libDir 'kernel32.lib'))) { $sdkOk = $true; break }
    }
    if (-not $sdkOk) {
        Stop-Build 'The Windows SDK libraries (kernel32.lib) were not found.' @(
            'Add a "Windows 11 SDK" component in the Visual Studio Installer, then run the script again.')
    }
    Write-Item 'ok' 'nmake and Windows SDK libraries found'
}

# --- PostgreSQL folder ---
function Test-PgRoot {
    param([string]$Root)
    $r = [pscustomobject]@{ Root = $Root; Valid = $false; Major = 0; Version = ''; Reason = '' }
    if ((-not $Root) -or (-not (Test-Path -LiteralPath $Root))) { $r.Reason = 'folder not found'; return $r }
    $missing = @()
    foreach ($rel in @('bin\pg_config.exe', 'include\server\postgres.h', 'lib\postgres.lib')) {
        if (-not (Test-Path -LiteralPath (Join-Path $Root $rel))) { $missing += $rel }
    }
    if ($missing.Count -gt 0) { $r.Reason = 'missing ' + ($missing -join ', '); return $r }
    $text = & (Join-Path $Root 'bin\pg_config.exe') --version 2>$null
    if (($LASTEXITCODE -ne 0) -or (-not $text)) { $r.Reason = 'pg_config.exe did not run'; return $r }
    $text = ("$text").Trim()
    if ($text -match 'PostgreSQL\s+(\d+)') {
        $r.Major = [int]$Matches[1]
        $r.Version = $text
        $r.Valid = $true
    } else {
        $r.Reason = ('unexpected pg_config output: {0}' -f $text)
    }
    return $r
}

function Resolve-PostgresRoot {
    $candidates = New-Object System.Collections.ArrayList
    $explicit = ($POSTGRESQL_ROOT -ne 'auto')
    if ($explicit) {
        [void]$candidates.Add($POSTGRESQL_ROOT)
    } else {
        if ($env:PGROOT) { [void]$candidates.Add($env:PGROOT) }
        $pgc = Get-Command pg_config.exe -ErrorAction SilentlyContinue
        if ($pgc) { [void]$candidates.Add((Split-Path -Parent (Split-Path -Parent $pgc.Source))) }
        [void]$candidates.Add(('C:\pg{0}' -f $POSTGRESQL_VERSION))
        [void]$candidates.Add((Join-Path $env:ProgramFiles ('PostgreSQL\{0}' -f $POSTGRESQL_VERSION)))
        [void]$candidates.Add('C:\pgsql')
    }
    $tried = New-Object System.Collections.ArrayList
    $found = $null
    $seen = @{}
    foreach ($c in $candidates) {
        $key = ([string]$c).TrimEnd('\').ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        $t = Test-PgRoot $c
        if ($t.Valid -and ($t.Major -eq $POSTGRESQL_VERSION)) { $found = $t; break }
        if ($t.Valid) { $t.Reason = ('it is PostgreSQL {0}, not {1}' -f $t.Major, $POSTGRESQL_VERSION) }
        [void]$tried.Add(('{0}  ({1})' -f $c, $t.Reason))
        Write-Log ('PostgreSQL root rejected: {0} ({1})' -f $c, $t.Reason)
    }
    if (-not $found) {
        $hints = @('Folders checked:')
        foreach ($t in $tried) { $hints += ('  ' + $t) }
        $hints += ('Download the PostgreSQL {0} Windows x64 binaries zip (the "advanced users" download on https://www.postgresql.org/download/windows/),' -f $POSTGRESQL_VERSION)
        $hints += ('extract it, copy the "pgsql" folder to C:\pg{0}, then run the script again.' -f $POSTGRESQL_VERSION)
        $hints += 'Or set $POSTGRESQL_ROOT at the top of the script to the folder that contains bin, include and lib.'
        Stop-Build ('A PostgreSQL {0} folder with headers and postgres.lib was not found.' -f $POSTGRESQL_VERSION) $hints
    }
    $root = $found.Root
    $pgConfig = Join-Path $root 'bin\pg_config.exe'
    $env:PGROOT    = $root
    $env:PG_CONFIG = $pgConfig
    Add-ToSessionPath (Join-Path $root 'bin')
    $script:Deps['PgRoot']   = $root
    $script:Deps['PgConfig'] = $pgConfig
    Write-Item 'ok' ('{0}' -f $found.Version) $root
    Write-Item 'ok' 'Headers (include\server) and lib\postgres.lib found'
}

function Invoke-Dependencies {
    Start-Step 'Dependencies'
    Update-SessionPath
    if ($CheckOnly) { Write-Item 'info' 'Check-only mode' 'nothing will be installed' }
    Invoke-EnsureGit
    Invoke-EnsureBuildTools
    Invoke-EnsureLlvm
    Invoke-EnsureRust
    if ($script:MissingDeps.Count -gt 0) {
        Stop-Build ('Missing: {0}' -f ($script:MissingDeps -join ', ')) @(
            'Run the script again without -CheckOnly to install them.')
    }
    Import-MsvcEnvironment
    Resolve-PostgresRoot
    Complete-Step
}

# ----------------------------------------------------- resolve versions ----
$script:Versions = @{}

function ConvertTo-VersionObject {
    param([string]$Text)
    $t = ($Text -replace '^[vV]', '').Trim()
    $v = $null
    if ([version]::TryParse($t, [ref]$v)) { return $v }
    return $null
}

function Get-RemoteTags {
    # Returns plain release tags (X.Y.Z with an optional leading v), newest first.
    param([string]$Repository)
    $env:GIT_TERMINAL_PROMPT = '0'
    $out = Get-ToolOutput ('git ls-remote --tags --refs "{0}"' -f $Repository)
    if (-not $out) {
        Stop-Build ('Could not list the tags of {0}' -f $Repository) @(
            'Check the internet connection and the repository URL at the top of the script.')
    }
    $tags = New-Object System.Collections.ArrayList
    foreach ($line in ($out -split "`r?`n")) {
        if ($line -match 'refs/tags/(v?\d+\.\d+\.\d+)\s*$') {
            [void]$tags.Add([pscustomobject]@{ Tag = $Matches[1]; Ver = (ConvertTo-VersionObject $Matches[1]) })
        }
    }
    return @($tags | Where-Object { $_.Ver } | Sort-Object -Property Ver -Descending)
}

function Get-LatestReleaseTag {
    # Reads the redirect target of <repo>/releases/latest (it points at /releases/tag/<tag>).
    param([string]$LatestUrl)
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $req = [Net.HttpWebRequest]::Create($LatestUrl)
        $req.Method = 'HEAD'
        $req.AllowAutoRedirect = $false
        $req.UserAgent = 'pg-build-script'
        $req.Timeout = 20000
        $resp = $null
        try { $resp = $req.GetResponse() } catch [Net.WebException] { $resp = $_.Exception.Response }
        if (-not $resp) { return $null }
        $loc = [string]$resp.Headers['Location']
        $resp.Close()
        if ($loc -match '/releases/tag/([^/?#]+)') { return [Uri]::UnescapeDataString($Matches[1]) }
    } catch {
        Write-Log ('Release lookup failed: {0}' -f $_.Exception.Message) 'WARN'
    }
    return $null
}

function Resolve-PgvectorTag {
    $tags = Get-RemoteTags $PG_VECTOR_REPOSITORY
    if ($tags.Count -eq 0) { Stop-Build ('No release tags found in {0}' -f $PG_VECTOR_REPOSITORY) }
    if ($PG_VECTOR_VERSION -eq 'latest') { return $tags[0].Tag }
    $want = ($PG_VECTOR_VERSION -replace '^[vV]', '')
    $hit = $tags | Where-Object { ($_.Tag -replace '^[vV]', '') -eq $want } | Select-Object -First 1
    if (-not $hit) { Stop-Build ('pgvector tag "{0}" does not exist.' -f $PG_VECTOR_VERSION) @('Newest tags: ' + (($tags | Select-Object -First 5 | ForEach-Object { $_.Tag }) -join ', ')) }
    return $hit.Tag
}

function Resolve-VchordTag {
    $tags = Get-RemoteTags $VECTORCHORD_REPOSITORY
    if ($VECTORCHORD_VERSION -ne 'latest') {
        $want = ($VECTORCHORD_VERSION -replace '^[vV]', '')
        $hit = $tags | Where-Object { ($_.Tag -replace '^[vV]', '') -eq $want } | Select-Object -First 1
        if (-not $hit) { Stop-Build ('VectorChord tag "{0}" does not exist.' -f $VECTORCHORD_VERSION) @('Newest tags: ' + (($tags | Select-Object -First 5 | ForEach-Object { $_.Tag }) -join ', ')) }
        return $hit.Tag
    }
    $fromRelease = Get-LatestReleaseTag $VECTORCHORD_LATEST_URL
    if ($fromRelease) {
        $known = $tags | Where-Object { $_.Tag -eq $fromRelease } | Select-Object -First 1
        if ($known) { return $known.Tag }
        Write-Log ('Latest release tag "{0}" is not a plain X.Y.Z tag; using the newest tag instead.' -f $fromRelease) 'WARN'
    }
    if ($tags.Count -eq 0) { Stop-Build ('No release tags found in {0}' -f $VECTORCHORD_REPOSITORY) }
    return $tags[0].Tag
}

function Get-GitExe {
    $cmd = Get-Command git.exe -ErrorAction SilentlyContinue
    if (-not $cmd) { Stop-Build 'git.exe was not found.' }
    return $cmd.Source
}

function Invoke-CloneTag {
    param([string]$Title, [string]$Repository, [string]$Tag, [string]$Directory, [string]$LogName, [switch]$Reuse)
    if ($Reuse -and (Test-Path -LiteralPath (Join-Path $Directory '.git'))) {
        # keep an unchanged clone at the same tag, so earlier compiled output (cargo target folder) is reused
        $cur   = Get-ToolOutput ('git -C "{0}" describe --tags --exact-match' -f $Directory)
        $dirty = Get-ToolOutput ('git -C "{0}" status --porcelain --untracked-files=no' -f $Directory)
        if ($cur -and ($cur.Trim() -eq $Tag) -and (-not $dirty)) {
            $sha = Get-ToolOutput ('git -C "{0}" rev-parse --short HEAD' -f $Directory)
            Write-Log ('Reusing the existing clone of {0} at {1}' -f $Repository, $Tag)
            if (-not $sha) { $sha = 'unknown' }
            return $sha
        }
    }
    Remove-Safe $Directory
    [void](Invoke-Native -Title $Title -FilePath (Get-GitExe) -LogName $LogName -ArgumentList @(
        '-c', 'advice.detachedHead=false', 'clone', '--quiet', '--depth', '1', '--branch', $Tag, $Repository, $Directory))
    if (-not (Test-Path -LiteralPath $Directory)) { Stop-Build ('Clone failed: {0} was not created.' -f $Directory) }
    $sha = Get-ToolOutput ('git -C "{0}" rev-parse --short HEAD' -f $Directory)
    if (-not $sha) { $sha = 'unknown' }
    return $sha
}

function Read-VchordManifest {
    param([string]$Directory)
    $file = Join-Path $Directory 'Cargo.toml'
    if (-not (Test-Path -LiteralPath $file)) { Stop-Build ('Cargo.toml not found in {0}' -f $Directory) }
    $text = Get-Content -LiteralPath $file -Raw
    $m = [pscustomobject]@{ Version = ''; Pgrx = ''; RustVersion = ''; Features = @() }
    if ($text -match '(?m)^\s*version\s*=\s*"([^"]+)"') { $m.Version = $Matches[1] }
    if ($text -match '(?m)^\s*rust-version\s*=\s*"([^"]+)"') { $m.RustVersion = $Matches[1] }
    if ($text -match '(?m)^\s*pgrx\s*=\s*"=?([^"]+)"') { $m.Pgrx = $Matches[1] }
    elseif ($text -match '(?m)^\s*pgrx\s*=\s*\{[^}]*version\s*=\s*"=?([^"]+)"') { $m.Pgrx = $Matches[1] }
    $feat = New-Object System.Collections.ArrayList
    foreach ($fm in [regex]::Matches($text, '(?m)^\s*(pg\d+)\s*=')) { [void]$feat.Add($fm.Groups[1].Value) }
    $m.Features = @($feat | Select-Object -Unique)
    return $m
}

function Invoke-EnsureRustVersion {
    param([string]$Required)
    if (-not $Required) { return }
    $need = ConvertTo-VersionObject $Required
    $have = ConvertTo-VersionObject $script:Deps['Rust'].Version
    if ((-not $need) -or (-not $have)) { return }
    if ($have -ge $need) { Write-Item 'ok' ('Rust {0} meets the required {1}' -f $script:Deps['Rust'].Version, $Required); return }
    Write-Item 'warn' ('Rust {0} is older than the required {1}' -f $script:Deps['Rust'].Version, $Required) 'updating'
    $rustup = Get-RustupPath
    if (-not $rustup) { Stop-Build 'rustup was not found, so Rust cannot be updated.' }
    [void](Invoke-Native -Title 'Updating the stable Rust toolchain' -FilePath $rustup -ArgumentList @('update', 'stable') -LogName '03-rustup-update')
    Update-SessionPath
    $info = Get-RustInfo
    if ((-not $info) -or ((ConvertTo-VersionObject $info.Version) -lt $need)) {
        Stop-Build ('Rust is still older than {0} after updating.' -f $Required) @('Run "rustup update stable" in a new window, then run the script again.')
    }
    $script:Deps['Rust'] = $info
    Write-Item 'ok' ('Rust {0}' -f $info.Version) 'updated'
}

function Get-CargoExe {
    $cmd = Get-Command cargo.exe -ErrorAction SilentlyContinue
    if (-not $cmd) { Stop-Build 'cargo.exe was not found.' @('Open a new PowerShell window and run the script again.') }
    return $cmd.Source
}

function Invoke-EnsurePgrx {
    param([string]$Version)
    $cargo = Get-CargoExe
    $env:CARGO_BUILD_JOBS = [string]$script:CargoJobs
    $out = Get-ToolOutput 'cargo pgrx --version'
    $have = ''
    if ($out -and ($out -match '(\d+\.\d+\.\d+)')) { $have = $Matches[1] }
    if ($have -eq $Version) {
        Write-Item 'ok' ('cargo-pgrx {0}' -f $have) 'already installed'
    } else {
        if ($have) { Write-Item 'warn' ('cargo-pgrx {0} found, {1} required' -f $have, $Version) 'installing the required version' }
        Write-Item 'info' 'Compiling cargo-pgrx; this can take 5 to 15 minutes on a small VM' ''
        [void](Invoke-Native -Title ('Installing cargo-pgrx {0}' -f $Version) -FilePath $cargo -LogName '03-install-cargo-pgrx' `
            -ArgumentList @('install', '--locked', 'cargo-pgrx', '--version', ('={0}' -f $Version), '--force'))
        $out = Get-ToolOutput 'cargo pgrx --version'
        if ((-not $out) -or ($out -notmatch [regex]::Escape($Version))) {
            Stop-Build ('cargo-pgrx {0} is not usable after installing.' -f $Version) @('See the log: ' + (Join-Path $script:LogDir '03-install-cargo-pgrx.log'))
        }
        Write-Item 'ok' ('cargo-pgrx {0}' -f $Version) 'installed'
    }
    [void](Invoke-Native -Title ('Registering PostgreSQL {0} with pgrx' -f $POSTGRESQL_VERSION) -FilePath $cargo -LogName '03-pgrx-init' `
        -ArgumentList @('pgrx', 'init', ('--{0}' -f $PG_TAG), $script:Deps['PgConfig']))
    Write-Item 'ok' ('pgrx knows PostgreSQL {0}' -f $POSTGRESQL_VERSION) $script:Deps['PgConfig']
}

function Invoke-ResolveVersions {
    Start-Step 'Resolve versions'

    $pgvTag = Resolve-PgvectorTag
    Write-Item 'ok' ('pgvector {0}' -f $pgvTag) 'latest tag'
    $vcTag = Resolve-VchordTag
    Write-Item 'ok' ('VectorChord {0}' -f $vcTag) 'latest release'
    $script:Versions['PgvectorTag'] = $pgvTag
    $script:Versions['VchordTag']   = $vcTag

    if ($CheckOnly) {
        Write-Item 'info' 'Check-only mode' 'not cloning or installing cargo-pgrx'
        Complete-Step
        return
    }

    if (-not (Test-Path -LiteralPath $WorkDirFull)) { [void](New-Item -ItemType Directory -Path $WorkDirFull -Force) }
    $pgvDir = Join-Path $WorkDirFull 'pgvector'
    $vcDir  = Join-Path $WorkDirFull 'vchord'

    $pgvSha = Invoke-CloneTag -Title ('Cloning pgvector {0}' -f $pgvTag) -Repository $PG_VECTOR_REPOSITORY -Tag $pgvTag -Directory $pgvDir -LogName '03-clone-pgvector'
    Write-Item 'ok' ('pgvector source ready') ('{0} @ {1}' -f $pgvDir, $pgvSha)
    $vcSha = Invoke-CloneTag -Title ('Cloning VectorChord {0}' -f $vcTag) -Repository $VECTORCHORD_REPOSITORY -Tag $vcTag -Directory $vcDir -LogName '03-clone-vchord' -Reuse
    Write-Item 'ok' ('VectorChord source ready') ('{0} @ {1}' -f $vcDir, $vcSha)
    $script:Versions['PgvectorDir'] = $pgvDir
    $script:Versions['PgvectorSha'] = $pgvSha
    $script:Versions['VchordDir']   = $vcDir
    $script:Versions['VchordSha']   = $vcSha

    # pgvector version from its control file (the tag is normally the same)
    $ctl = Join-Path $pgvDir 'vector.control'
    if (Test-Path -LiteralPath $ctl) {
        $ctlText = Get-Content -LiteralPath $ctl -Raw
        if ($ctlText -match "default_version\s*=\s*'([^']+)'") { $script:Versions['PgvectorVersion'] = $Matches[1] }
    }

    $mf = Read-VchordManifest $vcDir
    if (-not $mf.Pgrx) {
        Stop-Build 'Could not read the pgrx version from the VectorChord Cargo.toml.' @('The file layout may have changed; the script needs updating for this release.')
    }
    $script:Versions['VchordVersion'] = $mf.Version
    $script:Versions['Pgrx']          = $mf.Pgrx
    Write-Item 'ok' ('VectorChord {0} needs pgrx {1}' -f $mf.Version, $mf.Pgrx) ('rust >= {0}' -f $mf.RustVersion)

    if ($mf.Features -notcontains $PG_TAG) {
        $have = if ($mf.Features.Count -gt 0) { $mf.Features -join ', ' } else { 'none found' }
        Stop-Build ('VectorChord {0} has no "{1}" feature, so it cannot be built for PostgreSQL {2} yet.' -f $vcTag, $PG_TAG, $POSTGRESQL_VERSION) @(
            ('Features found: {0}' -f $have),
            'Wait for a VectorChord release that supports this PostgreSQL version, or set $VECTORCHORD_VERSION to a tag that does.')
    }
    Write-Item 'ok' ('VectorChord supports PostgreSQL {0}' -f $POSTGRESQL_VERSION) ('feature "{0}" present' -f $PG_TAG)

    Invoke-EnsureRustVersion $mf.RustVersion
    Invoke-EnsurePgrx $mf.Pgrx
    Complete-Step
}

# ------------------------------------------------------- build pgvector ----
function Test-DllIsX64 {
    param([string]$Dll)
    $dumpbin = Get-Command dumpbin.exe -ErrorAction SilentlyContinue
    if (-not $dumpbin) { return $null }          # cannot tell
    $out = Get-ToolOutput ('dumpbin /headers "{0}"' -f $Dll)
    if (-not $out) { return $null }
    return ($out -match '8664 machine \(x64\)')
}

function Copy-ToFolder {
    param([string]$Source, [string]$DestinationDir)
    if (-not (Test-Path -LiteralPath $DestinationDir)) { [void](New-Item -ItemType Directory -Path $DestinationDir -Force) }
    Copy-Item -LiteralPath $Source -Destination $DestinationDir -Force
}

function Copy-LicenseFiles {
    # Copies the upstream license files to the root of the staging folder (the root of the zip),
    # renamed per project (LICENSE -> LICENSE-pgvector) so two zips extracted into one folder never overwrite each other.
    param([string]$SourceDir, [string]$StageRoot, [string]$Project)
    if (-not (Test-Path -LiteralPath $StageRoot)) { [void](New-Item -ItemType Directory -Path $StageRoot -Force) }
    $copied = New-Object System.Collections.ArrayList
    foreach ($f in @(Get-ChildItem -LiteralPath $SourceDir -File | Where-Object { $_.Name -match '^(LICENSE|LICENCE|COPYING|NOTICE)' })) {
        $newName = '{0}-{1}{2}' -f $f.BaseName, $Project, $f.Extension
        Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $StageRoot $newName) -Force
        [void]$copied.Add($newName)
    }
    if ($copied.Count -eq 0) {
        Write-Item 'warn' ('No license file found in the {0} source' -f $Project) 'add its license to the zip by hand before sharing it'
    } else {
        Write-Item 'ok' 'License files added at the zip root' ($copied -join ', ')
    }
    return @($copied)
}

function Invoke-BuildPgvector {
    Start-Step 'Build pgvector'
    $src = $script:Versions['PgvectorDir']
    if ((-not $src) -or (-not (Test-Path -LiteralPath $src))) { Stop-Build 'The pgvector source folder is missing (stage 3 did not run).' }
    if (-not (Test-Path -LiteralPath (Join-Path $src 'Makefile.win'))) {
        Stop-Build 'Makefile.win was not found in the pgvector source.' @('This pgvector release may have changed its Windows build; the script needs updating.')
    }
    $nmake = Get-Command nmake.exe -ErrorAction SilentlyContinue
    if (-not $nmake) { Stop-Build 'nmake.exe was not found.' }
    if (-not $env:PGROOT) { Stop-Build 'PGROOT is not set.' }

    [void](Invoke-Native -Title ('Compiling pgvector {0}' -f $script:Versions['PgvectorTag']) -FilePath $nmake.Source `
        -WorkingDirectory $src -LogName '04-build-pgvector' -ArgumentList @('/nologo', '/F', 'Makefile.win'))

    $dll = Join-Path $src 'vector.dll'
    if (-not (Test-Path -LiteralPath $dll)) { Stop-Build 'vector.dll was not produced.' @('See the log: ' + (Join-Path $script:LogDir '04-build-pgvector.log')) }
    $isX64 = Test-DllIsX64 $dll
    if ($isX64 -eq $false) {
        Stop-Build 'vector.dll is not a 64-bit (x64) DLL.' @('The compiler environment was not x64. Run the script again from a fresh 64-bit PowerShell window.')
    }
    $dllKb = [math]::Round((Get-Item -LiteralPath $dll).Length / 1KB)
    if ($isX64) { Write-Item 'ok' 'vector.dll built' ('{0} KB, x64' -f $dllKb) } else { Write-Item 'warn' 'vector.dll built' ('{0} KB, architecture not verified (dumpbin missing)' -f $dllKb) }

    # stage the files in the layout used inside the PostgreSQL install folder
    $stageRoot = Join-Path (Join-Path $OutputDirFull $PG_TAG) ('pg-vector-{0}' -f $PG_TAG)
    Remove-Safe $stageRoot
    $libDir = Join-Path $stageRoot 'lib'
    $extDir = Join-Path $stageRoot 'share\extension'
    $incDir = Join-Path $stageRoot 'include\server\extension\vector'
    Copy-ToFolder $dll $libDir
    Copy-ToFolder (Join-Path $src 'vector.control') $extDir
    $sqlFiles = @(Get-ChildItem -LiteralPath (Join-Path $src 'sql') -Filter 'vector--*.sql' -File)
    if ($sqlFiles.Count -eq 0) { Stop-Build 'No vector--*.sql files were found after the build.' }
    foreach ($f in $sqlFiles) { Copy-ToFolder $f.FullName $extDir }
    $headerCount = 0
    foreach ($h in @('halfvec.h', 'sparsevec.h', 'vector.h')) {
        $hp = Join-Path $src ('src\' + $h)
        if (Test-Path -LiteralPath $hp) { Copy-ToFolder $hp $incDir; $headerCount++ }
    }
    [void](Copy-LicenseFiles $src $stageRoot 'pgvector')
    $current = ''
    $ctl = Get-Content -LiteralPath (Join-Path $src 'vector.control') -Raw
    if ($ctl -match "default_version\s*=\s*'([^']+)'") { $current = $Matches[1] }
    if ($current -and (-not (Test-Path -LiteralPath (Join-Path $extDir ('vector--{0}.sql' -f $current))))) {
        Stop-Build ('vector--{0}.sql is missing, but vector.control points to it.' -f $current)
    }
    $script:Versions['PgvectorStage']   = $stageRoot
    $script:Versions['PgvectorVersion'] = $current
    Write-Item 'ok' ('Staged pgvector {0}' -f $current) ('{0} SQL scripts, {1} headers' -f $sqlFiles.Count, $headerCount)
    Write-Item 'ok' 'Staging folder' $stageRoot
    Complete-Step
}

# ---------------------------------------------------- build VectorChord ----
function Invoke-BuildVectorChord {
    Start-Step 'Build VectorChord'
    $src = $script:Versions['VchordDir']
    if ((-not $src) -or (-not (Test-Path -LiteralPath $src))) { Stop-Build 'The VectorChord source folder is missing (stage 3 did not run).' }
    $cargo = Get-CargoExe

    $env:PG_CONFIG        = $script:Deps['PgConfig']
    $env:CARGO_BUILD_JOBS = [string]$script:CargoJobs
    if ($script:Deps.ContainsKey('Llvm')) { $env:LIBCLANG_PATH = $script:Deps['Llvm'].Bin }
    Remove-Safe (Join-Path $src 'build')

    $buildArgs = @('run', '--locked', '-p', 'xtask', '--', 'build')
    $title = 'Compiling VectorChord {0}' -f $script:Versions['VchordTag']
    Write-Item 'info' 'Release build with link-time optimization' 'about 10 to 25 minutes on a small VM'
    $script:Versions['VchordProfile'] = 'release (fat LTO)'
    $r = Invoke-Native -Title $title -FilePath $cargo -WorkingDirectory $src -LogName '05-build-vchord' -ArgumentList $buildArgs -AllowFailure
    if ($r.ExitCode -ne 0) {
        Write-Item 'warn' 'The standard build failed (often a lack of memory)' 'retrying with a lighter link profile'
        Write-Log ('First attempt failed; see {0}' -f $r.LogFile) 'WARN'
        $env:CARGO_PROFILE_RELEASE_LTO            = 'thin'
        $env:CARGO_PROFILE_RELEASE_CODEGEN_UNITS  = '16'
        $script:Versions['VchordProfile'] = 'release (thin LTO, 16 codegen units)'
        try {
            $r = Invoke-Native -Title ($title + ' (light profile)') -FilePath $cargo -WorkingDirectory $src -LogName '05-build-vchord-light' -ArgumentList $buildArgs
        } finally {
            Remove-Item Env:\CARGO_PROFILE_RELEASE_LTO -ErrorAction SilentlyContinue
            Remove-Item Env:\CARGO_PROFILE_RELEASE_CODEGEN_UNITS -ErrorAction SilentlyContinue
        }
    }

    $dll    = Join-Path $src 'build\pkglibdir\vchord.dll'
    $extSrc = Join-Path $src 'build\sharedir\extension'
    if (-not (Test-Path -LiteralPath $dll)) {
        Stop-Build 'vchord.dll was not produced.' @('Expected: ' + $dll, 'See the log: ' + $r.LogFile)
    }
    if (-not (Test-Path -LiteralPath (Join-Path $extSrc 'vchord.control'))) { Stop-Build 'vchord.control was not produced.' @('Expected in: ' + $extSrc) }
    $isX64 = Test-DllIsX64 $dll
    if ($isX64 -eq $false) { Stop-Build 'vchord.dll is not a 64-bit (x64) DLL.' }
    $dllMb = [math]::Round((Get-Item -LiteralPath $dll).Length / 1MB, 1)
    if ($isX64) { Write-Item 'ok' 'vchord.dll built' ('{0} MB, x64, {1}' -f $dllMb, $script:Versions['VchordProfile']) }
    else { Write-Item 'warn' 'vchord.dll built' ('{0} MB, architecture not verified (dumpbin missing)' -f $dllMb) }

    $stageRoot = Join-Path (Join-Path $OutputDirFull $PG_TAG) ('pg-vectorchord-{0}' -f $PG_TAG)
    Remove-Safe $stageRoot
    $libDir = Join-Path $stageRoot 'lib'
    $extDir = Join-Path $stageRoot 'share\extension'
    foreach ($d in @(Get-ChildItem -LiteralPath (Join-Path $src 'build\pkglibdir') -Filter '*.dll' -File)) { Copy-ToFolder $d.FullName $libDir }
    $extFiles = @(Get-ChildItem -LiteralPath $extSrc -File)
    foreach ($f in $extFiles) { Copy-ToFolder $f.FullName $extDir }
    $sqlCount = @($extFiles | Where-Object { $_.Name -like 'vchord--*.sql' }).Count
    [void](Copy-LicenseFiles $src $stageRoot 'vectorchord')
    if ($sqlCount -eq 0) { Stop-Build 'No vchord--*.sql files were produced.' }

    $current = ''
    $ctl = Get-Content -LiteralPath (Join-Path $extSrc 'vchord.control') -Raw
    if ($ctl -match "default_version\s*=\s*'([^']+)'") { $current = $Matches[1] }
    if ($current -and (-not (Test-Path -LiteralPath (Join-Path $extDir ('vchord--{0}.sql' -f $current))))) {
        Stop-Build ('vchord--{0}.sql is missing, but vchord.control points to it.' -f $current)
    }
    $script:Versions['VchordStage']   = $stageRoot
    $script:Versions['VchordVersion'] = $current
    Write-Item 'ok' ('Staged VectorChord {0}' -f $current) ('{0} SQL scripts' -f $sqlCount)
    Write-Item 'ok' 'Staging folder' $stageRoot
    Complete-Step
}

# ----------------------------------------------------------- package ----
function New-ZipFromFolder {
    param([string]$Folder, [string]$ZipPath)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    if (Test-Path -LiteralPath $ZipPath) { Remove-Item -LiteralPath $ZipPath -Force }
    [IO.Compression.ZipFile]::CreateFromDirectory($Folder, $ZipPath, [IO.Compression.CompressionLevel]::Optimal, $false)
}

function Get-InstallText {
    $pgRoot = $script:Deps['PgRoot']
    $text = @'
Install on the PostgreSQL __VER__ server (Windows PowerShell, run as Administrator)

1. Copy pg-vector-__TAG__.zip and pg-vectorchord-__TAG__.zip to the server.

2. Stop the PostgreSQL service (the DLLs are locked while it runs):
     Stop-Service <your-postgresql-service-name>

3. Extract both zips into the PostgreSQL install folder (the one that holds bin, lib and share):
     $PG = '__ROOT__'     # change this to your folder
     Expand-Archive .\pg-vector-__TAG__.zip -DestinationPath $PG -Force
     Expand-Archive .\pg-vectorchord-__TAG__.zip -DestinationPath $PG -Force
   (The zips also place LICENSE-pgvector and LICENSE-vectorchord in that folder.)

4. Start the service. In psql, as a superuser:
     ALTER SYSTEM SET shared_preload_libraries = 'vchord';   -- keep any libraries already listed
   Restart the service once if you changed that setting.

5. In each database that should use them:
     CREATE EXTENSION IF NOT EXISTS vector;
     CREATE EXTENSION IF NOT EXISTS vchord CASCADE;
   If the extensions already exist there (an upgrade), run this instead:
     ALTER EXTENSION vector UPDATE;
     ALTER EXTENSION vchord UPDATE;
   Check the VectorChord release notes: an upgrade can call for rebuilding vchordrq indexes.
'@
    $text = $text.Replace('__VER__', [string]$POSTGRESQL_VERSION).Replace('__TAG__', $PG_TAG).Replace('__ROOT__', [string]$pgRoot)
    return $text
}

function Invoke-Package {
    Start-Step 'Package'
    $pgvStage = $script:Versions['PgvectorStage']
    $vcStage  = $script:Versions['VchordStage']
    if ((-not $pgvStage) -or (-not $vcStage)) { Stop-Build 'The staged build folders are missing.' }
    $outRoot = Join-Path $OutputDirFull $PG_TAG
    $files = New-Object System.Collections.ArrayList
    foreach ($item in @(
        @{ Stage = $pgvStage; Zip = (Join-Path $OutputDirFull ('pg-vector-{0}.zip' -f $PG_TAG)) },
        @{ Stage = $vcStage;  Zip = (Join-Path $OutputDirFull ('pg-vectorchord-{0}.zip' -f $PG_TAG)) })) {
        New-ZipFromFolder $item.Stage $item.Zip
        $fi = Get-Item -LiteralPath $item.Zip
        $hash = (Get-FileHash -LiteralPath $item.Zip -Algorithm SHA256).Hash.ToLowerInvariant()
        [void]$files.Add([ordered]@{ name = $fi.Name; bytes = $fi.Length; sha256 = $hash })
        Write-Item 'ok' $fi.Name ('{0:N1} MB' -f ($fi.Length / 1MB))
    }
    $script:Versions['Zips'] = $files

    $pgText = ''
    $pgOut = & $env:PG_CONFIG --version 2>$null
    if ($pgOut) { $pgText = ("$pgOut").Trim() }
    $info = [ordered]@{
        script_version = $SCRIPT_VERSION
        built_at       = (Get-Date).ToString('s')
        postgresql     = [ordered]@{ version = $pgText; root = $script:Deps['PgRoot'] }
        pgvector       = [ordered]@{ tag = $script:Versions['PgvectorTag']; version = $script:Versions['PgvectorVersion']; commit = $script:Versions['PgvectorSha'] }
        vectorchord    = [ordered]@{ tag = $script:Versions['VchordTag']; version = $script:Versions['VchordVersion']; commit = $script:Versions['VchordSha']
                                     pgrx = $script:Versions['Pgrx']; build_profile = $script:Versions['VchordProfile'] }
        rust           = $script:Deps['Rust'].Version
        files          = $files
    }
    $infoPath = Join-Path $outRoot 'build-info.json'
    Set-Content -LiteralPath $infoPath -Encoding ASCII -Value ($info | ConvertTo-Json -Depth 6)
    $installPath = Join-Path $outRoot ('INSTALL-{0}.txt' -f $PG_TAG)
    Set-Content -LiteralPath $installPath -Encoding ASCII -Value (Get-InstallText)
    $script:Versions['InstallFile'] = $installPath
    Write-Item 'ok' 'build-info.json and install instructions written' $outRoot
    Complete-Step
}

# -------------------------------------------------------- smoke test ----
function Wait-PgReady {
    param([string]$BinDir, [int]$Port, [int]$TimeoutSec, $Process)
    $isReady = Join-Path $BinDir 'pg_isready.exe'
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if ($Process.HasExited) { return $false }
        $null = & $isReady -h 127.0.0.1 -p $Port 2>$null
        if ($LASTEXITCODE -eq 0) { return $true }
        Start-Sleep -Seconds 1
    }
    return $false
}

function Get-FirstErrorLine {
    param([string]$LogFile)
    if (-not (Test-Path -LiteralPath $LogFile)) { return '' }
    $hit = Select-String -LiteralPath $LogFile -Pattern 'ERROR|FATAL' -SimpleMatch:$false | Select-Object -First 1
    if ($hit) { return $hit.Line.Trim() }
    return ''
}

function Invoke-SmokeTest {
    Start-Step 'Smoke test'
    if ($SkipTest) {
        Write-Item 'info' 'Skipped' '-SkipTest'
        Complete-Step
        return
    }
    $port    = $SMOKE_TEST_PORT
    $tree    = Join-Path $WorkDirFull 'pgtest'
    $data    = Join-Path $WorkDirFull 'pgtest-data'
    $bin     = Join-Path $tree 'bin'
    $serverLog = Join-Path $script:LogDir '07-smoke-server.log'
    $pgCtl     = Join-Path $bin 'pg_ctl.exe'
    $serverStarted = $false
    try {
        Remove-Safe $tree
        Remove-Safe $data
        # throw-away copy of the PostgreSQL folder, so the real install is never touched
        Write-Item 'info' 'Copying a throw-away PostgreSQL folder' 'skipping pgAdmin, docs and data; this takes a moment'
        [void](New-Item -ItemType Directory -Path $tree -Force)
        foreach ($child in @(Get-ChildItem -LiteralPath $script:Deps['PgRoot'] -Force)) {
            if ($child.Name -match '^(pgAdmin.*|doc|symbols|StackBuilder|data)$') { continue }
            Copy-Item -LiteralPath $child.FullName -Destination $tree -Recurse -Force
        }
        if (-not (Test-Path -LiteralPath (Join-Path $bin 'initdb.exe'))) { Stop-Build 'The throw-away copy has no bin\initdb.exe.' @('Source: ' + $script:Deps['PgRoot']) }
        foreach ($st in @($script:Versions['PgvectorStage'], $script:Versions['VchordStage'])) {
            Copy-Item -Path (Join-Path $st '*') -Destination $tree -Recurse -Force
        }
        Write-Item 'ok' 'Extension files overlaid on the throw-away copy' 'same layout as the real install'

        [void](Invoke-Native -Title 'Creating a throw-away database cluster' -FilePath (Join-Path $bin 'initdb.exe') -LogName '07-smoke-initdb' `
            -ArgumentList @('-D', $data, '-U', 'postgres', '-A', 'trust', '-E', 'UTF8', '--locale=C'))
        Add-Content -LiteralPath (Join-Path $data 'postgresql.conf') -Encoding ASCII -Value @(
            '', '# smoke test settings',
            ('port = {0}' -f $port), "listen_addresses = '127.0.0.1'", "shared_preload_libraries = 'vchord'", 'fsync = off')

        # pg_ctl (not postgres.exe) starts the server: it drops administrator rights, which postgres.exe refuses to run with
        if (Test-IsAdmin) { Write-Item 'info' 'Running elevated' 'the server is started through pg_ctl, which drops the administrator rights' }
        if (Test-Path -LiteralPath $serverLog) { Remove-Item -LiteralPath $serverLog -Force -ErrorAction SilentlyContinue }
        $startWatch = [Diagnostics.Stopwatch]::StartNew()
        $starter = Start-Process -FilePath $pgCtl -PassThru -WindowStyle Hidden -ArgumentList @(
            'start', '-D', ('"{0}"' -f $data), '-l', ('"{0}"' -f $serverLog), '-w', '-t', '90')
        $null = $starter.Handle
        $starter.WaitForExit()
        if ($starter.ExitCode -ne 0) {
            $hint = @('Server log: ' + $serverLog)
            if (Test-Path -LiteralPath $serverLog) { $hint += @(Get-Content -LiteralPath $serverLog -Tail 8) }
            Stop-Build 'The throw-away server did not start.' $hint
        }
        $serverStarted = $true
        Write-Item 'ok' ('Throw-away server running on port {0}' -f $port) ('vchord preloaded, started in {0}' -f (Format-Elapsed $startWatch.Elapsed))

        $coreSql = Join-Path $WorkDirFull 'smoke-core.sql'
        Set-Content -LiteralPath $coreSql -Encoding ASCII -Value @(
            'CREATE EXTENSION vector;',
            'CREATE EXTENSION vchord CASCADE;',
            "SELECT 'RESULT versions ' || (SELECT string_agg(extname || ' ' || extversion, ', ' ORDER BY extname) FROM pg_extension WHERE extname IN ('vector', 'vchord'));",
            "SELECT 'RESULT distance ' || ('[1,2,3]'::vector <-> '[4,5,6]'::vector)::text;",
            "SELECT 'RESULT preload ' || current_setting('shared_preload_libraries');")
        $psql = Join-Path $bin 'psql.exe'
        $psqlBase = @('-X', '-q', '-t', '-A', '-v', 'ON_ERROR_STOP=1', '-h', '127.0.0.1', '-p', [string]$port, '-U', 'postgres', '-d', 'postgres')
        $core = Invoke-Native -Title 'CREATE EXTENSION vector and vchord' -FilePath $psql -LogName '07-smoke-core' -ArgumentList ($psqlBase + @('-f', $coreSql))
        $res = @(Get-Content -LiteralPath $core.LogFile | Where-Object { $_ -like 'RESULT *' })
        $versions = ($res | Where-Object { $_ -like 'RESULT versions *' } | Select-Object -First 1)
        $distance = ($res | Where-Object { $_ -like 'RESULT distance *' } | Select-Object -First 1)
        $preload  = ($res | Where-Object { $_ -like 'RESULT preload *' }  | Select-Object -First 1)
        if ((-not $versions) -or ($versions -notmatch 'vchord') -or ($versions -notmatch 'vector')) { Stop-Build 'Both extensions were not found after CREATE EXTENSION.' @('Log: ' + $core.LogFile) }
        if ((-not $distance) -or ($distance -notmatch 'RESULT distance 5\.19')) { Stop-Build 'The vector distance query returned an unexpected result.' @('Expected 5.196..., got: ' + $distance, 'Log: ' + $core.LogFile) }
        Write-Item 'ok' 'Extensions created' ($versions -replace '^RESULT versions ', '')
        Write-Item 'ok' 'Vector distance query' ('[1,2,3] <-> [4,5,6] = ' + ($distance -replace '^RESULT distance ', ''))
        if ($preload -and ($preload -match 'vchord')) { Write-Item 'ok' 'shared_preload_libraries' ($preload -replace '^RESULT preload ', '') }

        $idxSql = Join-Path $WorkDirFull 'smoke-index.sql'
        Set-Content -LiteralPath $idxSql -Encoding ASCII -Value @(
            'CREATE TABLE smoke_items (id serial PRIMARY KEY, embedding vector(3));',
            'INSERT INTO smoke_items (embedding) SELECT ARRAY[random(), random(), random()]::real[]::vector FROM generate_series(1, 2000);',
            'CREATE INDEX smoke_items_idx ON smoke_items USING vchordrq (embedding vector_l2_ops);',
            'SET enable_seqscan = off;',
            "EXPLAIN SELECT id FROM smoke_items ORDER BY embedding <-> '[0.5,0.5,0.5]' LIMIT 5;")
        $idx = Invoke-Native -Title 'Building and using a vchordrq index' -FilePath $psql -LogName '07-smoke-index' -AllowFailure -ArgumentList ($psqlBase + @('-f', $idxSql))
        $idxText = ''
        if (Test-Path -LiteralPath $idx.LogFile) { $idxText = (Get-Content -LiteralPath $idx.LogFile | Out-String) }
        if (($idx.ExitCode -eq 0) -and ($idxText -match 'Index Scan using smoke_items_idx')) {
            Write-Item 'ok' 'vchordrq index created and used by the query planner'
        } else {
            $why = Get-FirstErrorLine $idx.LogFile
            if (-not $why) { $why = 'the planner did not use the index' }
            Write-Item 'warn' 'The vchordrq index test did not pass' $why
            Write-Item 'info' 'The extensions load and work; check the log' $idx.LogFile
        }
    } finally {
        if ($serverStarted) {
            try {
                $stopper = Start-Process -FilePath $pgCtl -PassThru -WindowStyle Hidden -ArgumentList @(
                    'stop', '-D', ('"{0}"' -f $data), '-m', 'fast', '-w', '-t', '30')
                $null = $stopper.Handle
                [void]$stopper.WaitForExit(40000)
            } catch { }
        }
        try {
            Remove-Safe $tree
            Remove-Safe $data
        } catch {
            Write-Item 'warn' 'Could not delete the throw-away folders' ('{0} and {1}' -f $tree, $data)
        }
    }
    Complete-Step
}

# ----------------------------------------------------------- summary ----
function Invoke-FinalSummary {
    Start-Step 'Summary'
    Write-Item 'ok' ('pgvector {0}' -f $script:Versions['PgvectorVersion']) ('tag {0}, commit {1}' -f $script:Versions['PgvectorTag'], $script:Versions['PgvectorSha'])
    Write-Item 'ok' ('VectorChord {0}' -f $script:Versions['VchordVersion']) ('tag {0}, commit {1}, {2}' -f $script:Versions['VchordTag'], $script:Versions['VchordSha'], $script:Versions['VchordProfile'])
    foreach ($z in $script:Versions['Zips']) {
        Write-Item 'ok' $z.name ('{0:N1} MB, sha256 {1}...' -f ($z.bytes / 1MB), $z.sha256.Substring(0, 12))
    }
    Write-Item 'ok' 'Output folder' $OutputDirFull
    Out-Line ''
    Out-Line ('      ' + (Paint 'Install on the real server (also saved to:' 'bold'))
    Out-Line ('      ' + (Paint $script:Versions['InstallFile'] 'dim') + (Paint ')' 'bold'))
    Out-Line ''
    foreach ($line in ((Get-InstallText) -split "`r?`n")) { Out-Line ('      ' + (Paint $line 'cyan')) }
    Complete-Step
}

# ---------------------------------------------------------------- demo ----
function Invoke-UiDemo {
    $script:StepTotal = 2
    Start-Step 'UI demo: successful command'
    [void](Invoke-Native -Title 'Running a 6-step fake build' -FilePath 'cmd.exe' -LogName 'demo-ok' -ArgumentList @(
        '/d', '/c', 'for /l %i in (1,1,6) do @(echo compiling module %i of 6 & ping -n 2 127.0.0.1 >nul)'))
    Complete-Step

    Start-Step 'UI demo: failing command'
    try {
        [void](Invoke-Native -Title 'Running a command that fails' -FilePath 'cmd.exe' -LogName 'demo-fail' -ArgumentList @(
            '/d', '/c', 'echo about to fail & echo error: something went wrong 1>&2 & exit 3'))
    } catch {
        Write-Item 'ok' 'Failure was caught and reported as expected' $_.Exception.Message
    }
    Complete-Step
}

# -------------------------------------------------------------- summary ----
function Show-Summary {
    Out-Line ''
    Out-Line (' ' + (Paint ($script:UI.Rule * 56) 'dim'))
    foreach ($r in $script:StepResults) {
        $glyph = Paint $script:UI.Ok 'green'
        if ($r.Status -ne 'ok') { $glyph = Paint $script:UI.Fail 'red' }
        Out-Line (' {0} [{1}/{2}] {3}  {4}' -f $glyph, $r.Index, $script:StepTotal, $r.Title, (Paint (Format-Elapsed $r.Elapsed) 'dim'))
    }
    if (-not $DemoUi) {
        for ($i = $script:StepResults.Count; $i -lt $script:PlannedSteps.Count; $i++) {
            $note = 'later stage'
            if ($STAGE_DONE -ge 6) { $note = 'not run' }
            Out-Line (Paint (' {0} [{1}/{2}] {3}  ({4})' -f $script:UI.Info, ($i + 1), $script:StepTotal, $script:PlannedSteps[$i], $note) 'dim')
        }
    }
    Out-Line ''
    if ($DemoUi) {
        Out-Line (' ' + (Paint 'UI demo complete.' 'green') + ' Log: ' + $script:MainLog)
    } else {
        if ($STAGE_DONE -ge 6) {
            if ($CheckOnly) { $doneText = 'Check complete. Nothing was built.' } else { $doneText = 'Build complete.' }
        } else {
            $doneText = 'Stage {0} of 6 complete.' -f $STAGE_DONE
        }
        Out-Line (' ' + (Paint $doneText 'green') + ' Log: ' + $script:MainLog)
    }
    Out-Line ''
}

function Show-Failure {
    param($ErrorRecord)
    Out-Line ''
    Out-Line (' ' + (Paint ($script:UI.Fail + ' Build stopped') 'red'))
    Out-Line ('   ' + $ErrorRecord.Exception.Message)
    $hints = @()
    if ($ErrorRecord.Exception.Data.Contains('Hints')) { $hints = @($ErrorRecord.Exception.Data['Hints']) }
    foreach ($h in $hints) { Out-Line ('   ' + (Paint $h 'yellow')) }
    if ($hints.Count -eq 0 -and $ErrorRecord.InvocationInfo) {
        Out-Line ('   ' + (Paint ($ErrorRecord.InvocationInfo.PositionMessage -replace "`r?`n", ' ') 'dim'))
    }
    if ($script:MainLog) { Out-Line ('   ' + (Paint ('Log: ' + $script:MainLog) 'dim')) }
    Write-Log ('FAILED: {0}' -f $ErrorRecord.Exception.Message) 'ERROR'
    if ($ErrorRecord.ScriptStackTrace) { Write-Log $ErrorRecord.ScriptStackTrace 'ERROR' }
    Out-Line ''
}

# ----------------------------------------------------------------- main ----
$script:CargoJobs = 1
$exitCode = 0
try {
    Initialize-Ui
    Show-Banner
    if ($DemoUi) {
        Initialize-Logging
        Invoke-UiDemo
        Show-Summary
    } else {
        Initialize-Logging
        Invoke-Preflight
        Invoke-Dependencies
        Invoke-ResolveVersions
        if (-not $CheckOnly) {
            Invoke-BuildPgvector
            Invoke-BuildVectorChord
            Invoke-Package
            Invoke-SmokeTest
            Invoke-FinalSummary
        }
        Show-Summary
    }
} catch {
    Show-Failure $_
    $exitCode = 1
} finally {
    Show-Cursor
}
exit $exitCode
