param(
    [switch]$Remove
)

$ErrorActionPreference = "Stop"
$widgetRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$widgetScript = Join-Path $widgetRoot "CodexStatusWidget.ps1"
$watchdogScript = Join-Path $widgetRoot "CodexStatusWidget.Watchdog.ps1"
$startupFolder = [Environment]::GetFolderPath("Startup")
$shortcutPath = Join-Path $startupFolder "Codex Status Widget.lnk"

if ($Remove) {
    if (Test-Path -LiteralPath $shortcutPath) {
        Remove-Item -LiteralPath $shortcutPath -Force
    }
    Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" |
        Where-Object { $_.CommandLine -match 'CodexStatusWidget\.Watchdog\.ps1' } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
    Write-Output "Removed: $shortcutPath"
    exit 0
}

if (-not (Test-Path -LiteralPath $widgetScript)) {
    throw "Widget script was not found: $widgetScript"
}
if (-not (Test-Path -LiteralPath $watchdogScript)) {
    throw "Watchdog script was not found: $watchdogScript"
}

$powershell = (Get-Command powershell.exe -ErrorAction Stop).Source
$shell = New-Object -ComObject WScript.Shell
$shortcut = $shell.CreateShortcut($shortcutPath)
$shortcut.TargetPath = $powershell
$shortcut.Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$watchdogScript`""
$shortcut.WorkingDirectory = $widgetRoot
$shortcut.IconLocation = "$powershell,0"
$shortcut.Description = "Keep the Codex status widget available when Codex starts."
$shortcut.Save()

$watchdogRunning = Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" |
    Where-Object { $_.CommandLine -match 'CodexStatusWidget\.Watchdog\.ps1' } |
    Select-Object -First 1
if ($null -eq $watchdogRunning) {
    Start-Process $powershell -ArgumentList @(
        "-NoProfile",
        "-ExecutionPolicy", "Bypass",
        "-WindowStyle", "Hidden",
        "-File", "`"$watchdogScript`""
    ) -WindowStyle Hidden -WorkingDirectory $widgetRoot | Out-Null
}

Write-Output "Installed: $shortcutPath"
