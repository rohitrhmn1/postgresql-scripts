#Requires -Version 5.1
<#
.SYNOPSIS
    Builds pgvector and VectorChord for PostgreSQL 19 on Windows x64 and packages the result.

.DESCRIPTION
    STAGE 1 of 6: configuration, console UI, logging and preflight checks.
    Later stages add dependency installation, version resolution, the two builds,
    packaging and a smoke test.

    Run with -DemoUi first to preview the spinner and the failure output.

.PARAMETER SkipTest
    Skip the smoke test (used by a later stage).
.PARAMETER Clean
    Remove this script's earlier work and output folders before starting.
.PARAMETER NoColor
    Disable ANSI colors.
.PARAMETER Ascii
    Use ASCII-only symbols (for terminals that cannot render the default glyphs).
.PARAMETER DemoUi
    Show a short demo of the progress display, then exit.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\build-pg-vector-vectorchord-pg19.ps1

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\build-pg-vector-vectorchord-pg19.ps1 -DemoUi
#>
[CmdletBinding()]
param(
    [switch]$SkipTest,
    [switch]$Clean,
    [switch]$NoColor,
    [switch]$Ascii,
    [switch]$DemoUi
)

# ============================================================================
#  CONFIGURATION  (edit this block; keep the rest of the file as is)
# ============================================================================
$POSTGRESQL_VERSION      = 19                  # PostgreSQL major version to build for

$PG_VECTOR_REPOSITORY    = 'https://github.com/pgvector/pgvector.git'
$PG_VECTOR_VERSION       = 'latest'            # 'latest' or a tag such as 'v0.8.7'

$VECTORCHORD_REPOSITORY  = 'https://github.com/pgsty/vchord.git'
$VECTORCHORD_LATEST_URL  = 'https://github.com/pgsty/vchord/releases/latest'
$VECTORCHORD_VERSION     = 'latest'            # 'latest' or a tag such as '1.4.0'

$POSTGRESQL_ROOT         = 'auto'              # 'auto' or a folder like 'C:\pg19'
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
$SCRIPT_VERSION = '0.1.1 (stage 1 of 6)'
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
            if ($clean.Length -gt 0) { return $clean }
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
                Out-Line ('      ... {0}  {1}' -f $Title, (Format-Elapsed $watch.Elapsed))
                $lastBeat = [DateTime]::UtcNow
            }
            $frame++
            Start-Sleep -Milliseconds 120
        }
        $proc.WaitForExit()
        $exitCode = $proc.ExitCode
    } finally {
        if ($proc -and -not $proc.HasExited) {
            & taskkill.exe /T /F /PID $proc.Id 2>&1 | Out-Null
        }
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
            Out-Line (Paint (' {0} [{1}/{2}] {3}  (later stage)' -f $script:UI.Info, ($i + 1), $script:StepTotal, $script:PlannedSteps[$i]) 'dim')
        }
    }
    Out-Line ''
    if ($DemoUi) {
        Out-Line (' ' + (Paint 'UI demo complete.' 'green') + ' Log: ' + $script:MainLog)
    } else {
        Out-Line (' ' + (Paint 'Stage 1 of 6 complete.' 'green') + ' Log: ' + $script:MainLog)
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
        Show-Summary
    }
} catch {
    Show-Failure $_
    $exitCode = 1
} finally {
    Show-Cursor
}
exit $exitCode
