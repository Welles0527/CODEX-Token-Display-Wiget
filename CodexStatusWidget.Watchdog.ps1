param(
    [switch]$Once
)

$ErrorActionPreference = "Stop"
$script:WidgetRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:WidgetScript = Join-Path $script:WidgetRoot "CodexStatusWidget.ps1"
$script:CheckIntervalSeconds = 5

$createdNew = $false
$mutex = New-Object System.Threading.Mutex($true, "Local\CodexStatusWidgetWatchdog", [ref]$createdNew)
if (-not $createdNew) {
    exit 0
}

function Test-CodexWindowExists {
    $codex = Get-Process -Name "Codex" -ErrorAction SilentlyContinue |
        Where-Object { $_.MainWindowHandle -ne 0 } |
        Select-Object -First 1

    return $null -ne $codex
}

function Test-WidgetIsRunning {
    $widget = Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" |
        Where-Object { $_.CommandLine -match 'CodexStatusWidget\.ps1' -and $_.CommandLine -notmatch 'Watchdog' } |
        Select-Object -First 1

    return $null -ne $widget
}

function Start-Widget {
    if (-not (Test-Path -LiteralPath $script:WidgetScript)) {
        return
    }

    $shell = New-Object -ComObject WScript.Shell
    $shell.CurrentDirectory = $script:WidgetRoot
    $command = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -STA -File `"$script:WidgetScript`""
    $shell.Run($command, 0, $false) | Out-Null
}

try {
    do {
        if ((Test-CodexWindowExists) -and -not (Test-WidgetIsRunning)) {
            Start-Widget
        }

        if ($Once) {
            break
        }

        Start-Sleep -Seconds $script:CheckIntervalSeconds
    } while ($true)
}
finally {
    if ($mutex) {
        $mutex.ReleaseMutex()
        $mutex.Dispose()
    }
}
