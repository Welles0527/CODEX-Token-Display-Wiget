param(
    [switch]$SnapshotOnly
)

$ErrorActionPreference = "Stop"
$script:WidgetRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:CodexHome = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $HOME ".codex" }
$script:SessionsRoot = Join-Path $script:CodexHome "sessions"

function Get-WidgetSettings {
    $settings = @{
        refreshSeconds = 2
        rightMargin = 18
        bottomMargin = 18
        codexProcessName = "Codex"
        codexWindowTitle = "Codex"
        environmentPanelName = ([string][char]0x73AF + [char]0x5883 + [char]0x4FE1 + [char]0x606F)
        environmentPanelLeftRatio = 0.55
        environmentGap = 12
        yieldBehindEnvironmentPanel = $true
        rightPanelLeftRatio = 0.35
        rightPanelMinWidth = 220
        rightPanelMinHeight = 300
        opacity = 0.98
        standaloneWidth = 300
    }

    $configPath = Join-Path $script:WidgetRoot "widget.config.json"
    if (Test-Path -LiteralPath $configPath) {
        $config = Get-Content -Raw -LiteralPath $configPath | ConvertFrom-Json
        foreach ($property in $config.PSObject.Properties) {
            $settings[$property.Name] = $property.Value
        }
    }

    return $settings
}

function Get-SessionIdFromFile {
    param([System.IO.FileInfo]$File)

    if ($File.BaseName -match "([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$") {
        return $Matches[1]
    }

    return $File.BaseName
}

function Get-LatestTokenEvent {
    param([System.IO.FileInfo]$File)

    $lines = @(Get-Content -LiteralPath $File.FullName -Tail 500 -ErrorAction Stop)
    for ($index = $lines.Count - 1; $index -ge 0; $index--) {
        if ($lines[$index] -notmatch '"type":"token_count"') {
            continue
        }

        try {
            $event = $lines[$index] | ConvertFrom-Json
            if ($event.type -eq "event_msg" -and $event.payload.type -eq "token_count") {
                return $event
            }
        }
        catch {
            continue
        }
    }

    return $null
}

function Convert-ResetTimestamp {
    param($Value)

    if ($null -eq $Value) {
        return $null
    }

    return [DateTimeOffset]::FromUnixTimeSeconds([int64]$Value).LocalDateTime
}

function Get-CodexSnapshot {
    if (-not (Test-Path -LiteralPath $script:SessionsRoot)) {
        return [pscustomobject]@{
            hasData = $false
            error = "Sessions directory was not found."
        }
    }

    $files = @(Get-ChildItem -LiteralPath $script:SessionsRoot -Recurse -File -Filter "*.jsonl" -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 8)

    foreach ($file in $files) {
        $event = Get-LatestTokenEvent -File $file
        if ($null -eq $event) {
            continue
        }

        $info = $event.payload.info
        $limits = $event.payload.rate_limits
        $contextTotal = [int64]$info.model_context_window
        $contextUsed = [int64]$info.last_token_usage.total_tokens
        $contextRemaining = if ($contextTotal -gt 0) {
            [math]::Max(0, [math]::Min(100, [math]::Round((1 - ($contextUsed / $contextTotal)) * 100)))
        }
        else {
            0
        }

        $primaryUsed = if ($null -ne $limits.primary.used_percent) { [double]$limits.primary.used_percent } else { 0 }
        $secondaryUsed = if ($null -ne $limits.secondary.used_percent) { [double]$limits.secondary.used_percent } else { 0 }

        return [pscustomobject]@{
            hasData = $true
            sessionId = Get-SessionIdFromFile -File $file
            sessionPath = $file.FullName
            updatedAt = [DateTime]::Parse($event.timestamp).ToLocalTime()
            contextUsed = $contextUsed
            contextTotal = $contextTotal
            contextRemainingPercent = $contextRemaining
            primaryRemainingPercent = [math]::Max(0, [math]::Round(100 - $primaryUsed))
            primaryWindowMinutes = [int]$limits.primary.window_minutes
            primaryResetAt = Convert-ResetTimestamp -Value $limits.primary.resets_at
            secondaryRemainingPercent = [math]::Max(0, [math]::Round(100 - $secondaryUsed))
            secondaryWindowMinutes = [int]$limits.secondary.window_minutes
            secondaryResetAt = Convert-ResetTimestamp -Value $limits.secondary.resets_at
            planType = $limits.plan_type
        }
    }

    return [pscustomobject]@{
        hasData = $false
        error = "No Codex token event is available yet."
    }
}

if ($SnapshotOnly) {
    Get-CodexSnapshot | ConvertTo-Json -Depth 5
    exit 0
}

$createdNew = $false
$mutex = New-Object System.Threading.Mutex($true, "Local\CodexStatusWidget", [ref]$createdNew)
if (-not $createdNew) {
    exit 0
}

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes

Add-Type @"
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

public static class CodexWidgetNative {
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    public sealed class WindowInfo {
        public IntPtr Handle;
        public string Title;
        public string ProcessName;
        public RECT Rect;
        public RECT ClientRect;
        public bool IsMinimized;
    }

    [DllImport("user32.dll")]
    private static extern bool EnumWindows(EnumWindowsProc callback, IntPtr lParam);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowText(IntPtr hWnd, StringBuilder text, int count);

    [DllImport("user32.dll")]
    private static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);

    [DllImport("user32.dll")]
    private static extern bool GetClientRect(IntPtr hWnd, out RECT rect);

    [DllImport("user32.dll")]
    private static extern bool ClientToScreen(IntPtr hWnd, ref POINT point);

    [DllImport("user32.dll")]
    private static extern bool IsIconic(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);

    [DllImport("user32.dll")]
    public static extern bool SetProcessDpiAwarenessContext(IntPtr value);

    [DllImport("user32.dll")]
    private static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    private static extern bool SetWindowPos(
        IntPtr hWnd,
        IntPtr hWndInsertAfter,
        int X,
        int Y,
        int cx,
        int cy,
        uint uFlags
    );

    private static readonly IntPtr HWND_BOTTOM = new IntPtr(1);
    private static readonly IntPtr HWND_TOPMOST = new IntPtr(-1);
    private const uint SWP_NOMOVE = 0x0002;
    private const uint SWP_NOSIZE = 0x0001;
    private const uint SWP_NOACTIVATE = 0x0010;

    [StructLayout(LayoutKind.Sequential)]
    public struct POINT {
        public int X;
        public int Y;
    }

    public static bool IsProcessForeground(string processName) {
        var foregroundWindow = GetForegroundWindow();
        if (foregroundWindow == IntPtr.Zero) return false;

        uint processId;
        GetWindowThreadProcessId(foregroundWindow, out processId);
        try {
            return string.Equals(
                Process.GetProcessById((int)processId).ProcessName,
                processName,
                StringComparison.OrdinalIgnoreCase
            );
        } catch {
            return false;
        }
    }

    public static WindowInfo GetForegroundWindowInfo() {
        var foregroundWindow = GetForegroundWindow();
        if (foregroundWindow == IntPtr.Zero) return null;
        if (!IsWindowVisible(foregroundWindow)) return null;

        RECT rect;
        if (!GetWindowRect(foregroundWindow, out rect)) return null;
        if (rect.Right <= rect.Left || rect.Bottom <= rect.Top) return null;

        RECT clientRect;
        if (!GetClientRect(foregroundWindow, out clientRect)) return null;
        var clientTopLeft = new POINT { X = clientRect.Left, Y = clientRect.Top };
        var clientBottomRight = new POINT { X = clientRect.Right, Y = clientRect.Bottom };
        if (!ClientToScreen(foregroundWindow, ref clientTopLeft)) return null;
        if (!ClientToScreen(foregroundWindow, ref clientBottomRight)) return null;

        uint processId;
        GetWindowThreadProcessId(foregroundWindow, out processId);
        string processName = "";
        try {
            processName = Process.GetProcessById((int)processId).ProcessName;
        } catch {
            return null;
        }

        var title = new StringBuilder(512);
        GetWindowText(foregroundWindow, title, title.Capacity);
        return new WindowInfo {
            Handle = foregroundWindow,
            Title = title.ToString(),
            ProcessName = processName,
            Rect = rect,
            ClientRect = new RECT {
                Left = clientTopLeft.X,
                Top = clientTopLeft.Y,
                Right = clientBottomRight.X,
                Bottom = clientBottomRight.Y
            },
            IsMinimized = IsIconic(foregroundWindow)
        };
    }

    public static List<WindowInfo> GetVisibleWindows() {
        var windows = new List<WindowInfo>();
        EnumWindows(delegate(IntPtr hWnd, IntPtr lParam) {
            if (!IsWindowVisible(hWnd)) return true;

            RECT rect;
            if (!GetWindowRect(hWnd, out rect)) return true;
            if (rect.Right <= rect.Left || rect.Bottom <= rect.Top) return true;

            RECT clientRect;
            if (!GetClientRect(hWnd, out clientRect)) return true;
            var clientTopLeft = new POINT { X = clientRect.Left, Y = clientRect.Top };
            var clientBottomRight = new POINT { X = clientRect.Right, Y = clientRect.Bottom };
            if (!ClientToScreen(hWnd, ref clientTopLeft)) return true;
            if (!ClientToScreen(hWnd, ref clientBottomRight)) return true;

            uint processId;
            GetWindowThreadProcessId(hWnd, out processId);
            string processName = "";
            try {
                processName = Process.GetProcessById((int)processId).ProcessName;
            } catch {
                return true;
            }

            var title = new StringBuilder(512);
            GetWindowText(hWnd, title, title.Capacity);
            windows.Add(new WindowInfo {
                Handle = hWnd,
                Title = title.ToString(),
                ProcessName = processName,
                Rect = rect,
                ClientRect = new RECT {
                    Left = clientTopLeft.X,
                    Top = clientTopLeft.Y,
                    Right = clientBottomRight.X,
                    Bottom = clientBottomRight.Y
                },
                IsMinimized = IsIconic(hWnd)
            });
            return true;
        }, IntPtr.Zero);
        return windows;
    }

    public static bool SendWindowToBottom(IntPtr hWnd) {
        return SetWindowPos(hWnd, HWND_BOTTOM, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    }

    public static bool SendWindowToTopmost(IntPtr hWnd) {
        return SetWindowPos(hWnd, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    }
}
"@

try {
    [CodexWidgetNative]::SetProcessDpiAwarenessContext([IntPtr](-4)) | Out-Null
}
catch {
}

$settings = Get-WidgetSettings
$script:BaseWidth = 300.0
$script:BaseHeight = 270.0
$script:MetricBarHeight = 112.0
$script:AspectRatio = $script:BaseWidth / $script:BaseHeight
$initialWidth = [double]$settings.standaloneWidth
$initialHeight = $initialWidth / $script:AspectRatio
$xaml = @"
<Window
    xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
    xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
    Title="Codex Live Status"
    Width="$initialWidth"
    Height="$initialHeight"
    WindowStyle="None"
    ResizeMode="NoResize"
    AllowsTransparency="True"
    Background="Transparent"
    ShowInTaskbar="False"
    ShowActivated="False"
    Topmost="True"
    Opacity="$($settings.opacity)"
    SnapsToDevicePixels="True">
    <Window.Resources>
        <Style x:Key="Caption" TargetType="TextBlock">
            <Setter Property="FontFamily" Value="Microsoft YaHei UI"/>
            <Setter Property="FontSize" Value="12"/>
            <Setter Property="Foreground" Value="#818895"/>
        </Style>
        <Style x:Key="Mono" TargetType="TextBlock">
            <Setter Property="FontFamily" Value="Cascadia Mono"/>
            <Setter Property="Foreground" Value="#D8DCE3"/>
        </Style>
    </Window.Resources>

    <Viewbox Stretch="Uniform">
    <Border Width="$($script:BaseWidth)" Height="$($script:BaseHeight)" CornerRadius="20" BorderThickness="1" BorderBrush="#35E6B450">
        <Border.Effect>
            <DropShadowEffect BlurRadius="30" ShadowDepth="7" Opacity="0.55" Color="#000000"/>
        </Border.Effect>
        <Border.Background>
            <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
                <GradientStop Color="#FB10141A" Offset="0"/>
                <GradientStop Color="#FB151A21" Offset="1"/>
            </LinearGradientBrush>
        </Border.Background>

        <Grid Margin="20,17,20,18">
            <Grid.RowDefinitions>
                <RowDefinition Height="40"/>
                <RowDefinition Height="*"/>
            </Grid.RowDefinitions>

            <Grid Grid.Row="0">
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="35"/>
                    <ColumnDefinition Width="*"/>
                </Grid.ColumnDefinitions>
                <Canvas Width="27" Height="24" HorizontalAlignment="Left" VerticalAlignment="Center">
                    <Rectangle Fill="#E6B450" Width="6" Height="12" Canvas.Left="1" Canvas.Top="10" RadiusX="2" RadiusY="2"/>
                    <Rectangle Fill="#E6B450" Width="6" Height="21" Canvas.Left="10" Canvas.Top="1" RadiusX="2" RadiusY="2"/>
                    <Rectangle Fill="#E6B450" Width="6" Height="16" Canvas.Left="19" Canvas.Top="6" RadiusX="2" RadiusY="2"/>
                </Canvas>
                <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
                    <TextBlock Text="CODEX" FontFamily="Bahnschrift" FontWeight="SemiBold" FontSize="19" Foreground="#F1F3F6"/>
                    <TextBlock Text=" / STATUS" FontFamily="Cascadia Mono" FontSize="12.5" Foreground="#7C838E" Margin="6,4,0,0"/>
                </StackPanel>
            </Grid>

            <Grid Grid.Row="1" Margin="0,8,0,0">
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="1"/>
                    <ColumnDefinition Width="*"/>
                </Grid.ColumnDefinitions>

                <StackPanel Grid.Column="0" HorizontalAlignment="Center">
                    <TextBlock Text="5 &#x5C0F;&#x65F6;&#x9650;&#x989D;" Style="{StaticResource Caption}" FontSize="16" FontWeight="SemiBold" HorizontalAlignment="Center"/>
                    <Grid Margin="0,10,0,8">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="38"/>
                            <ColumnDefinition Width="67"/>
                        </Grid.ColumnDefinitions>
                        <Border Width="30" Height="112" Background="#252A32" CornerRadius="9" HorizontalAlignment="Left">
                            <Grid ClipToBounds="True">
                                <Border x:Name="PrimaryBar" Width="30" Height="0" Background="#7FD962" CornerRadius="9" VerticalAlignment="Bottom"/>
                            </Grid>
                        </Border>
                        <StackPanel Grid.Column="1" VerticalAlignment="Center">
                            <TextBlock Text="&#x5269;&#x4F59;" Style="{StaticResource Caption}" FontSize="14"/>
                            <TextBlock x:Name="PrimaryPercent" Text="--%" Style="{StaticResource Mono}" FontSize="27" FontWeight="SemiBold" Foreground="#7FD962"/>
                        </StackPanel>
                    </Grid>
                    <TextBlock Text="&#x91CD;&#x7F6E;&#x65F6;&#x95F4;" Style="{StaticResource Caption}" FontSize="13.5" HorizontalAlignment="Center"/>
                    <TextBlock x:Name="PrimaryReset" Text="--" Style="{StaticResource Mono}" FontSize="14" FontWeight="SemiBold" HorizontalAlignment="Center" Margin="0,2,0,0"/>
                </StackPanel>

                <Border Grid.Column="1" Background="#303640" Margin="0,8,0,6"/>

                <StackPanel Grid.Column="2" HorizontalAlignment="Center">
                    <TextBlock Text="7 &#x5929;&#x9650;&#x989D;" Style="{StaticResource Caption}" FontSize="16" FontWeight="SemiBold" HorizontalAlignment="Center"/>
                    <Grid Margin="0,10,0,8">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="38"/>
                            <ColumnDefinition Width="67"/>
                        </Grid.ColumnDefinitions>
                        <Border Width="30" Height="112" Background="#252A32" CornerRadius="9" HorizontalAlignment="Left">
                            <Grid ClipToBounds="True">
                                <Border x:Name="SecondaryBar" Width="30" Height="0" Background="#78A9FF" CornerRadius="9" VerticalAlignment="Bottom"/>
                            </Grid>
                        </Border>
                        <StackPanel Grid.Column="1" VerticalAlignment="Center">
                            <TextBlock Text="&#x5269;&#x4F59;" Style="{StaticResource Caption}" FontSize="14"/>
                            <TextBlock x:Name="SecondaryPercent" Text="--%" Style="{StaticResource Mono}" FontSize="27" FontWeight="SemiBold" Foreground="#78A9FF"/>
                        </StackPanel>
                    </Grid>
                    <TextBlock Text="&#x91CD;&#x7F6E;&#x65F6;&#x95F4;" Style="{StaticResource Caption}" FontSize="13.5" HorizontalAlignment="Center"/>
                    <TextBlock x:Name="SecondaryReset" Text="--" Style="{StaticResource Mono}" FontSize="14" FontWeight="SemiBold" HorizontalAlignment="Center" Margin="0,2,0,0"/>
                </StackPanel>
            </Grid>
        </Grid>
    </Border>
    </Viewbox>
</Window>
"@

$xmlReader = New-Object System.Xml.XmlNodeReader ([xml]$xaml)
$window = [Windows.Markup.XamlReader]::Load($xmlReader)
$script:WidgetHandle = [IntPtr]::Zero

$controls = @{}
@(
    "PrimaryPercent", "PrimaryBar", "PrimaryReset",
    "SecondaryPercent", "SecondaryBar", "SecondaryReset"
) | ForEach-Object {
    $controls[$_] = $window.FindName($_)
}

function Format-TokenCount {
    param([int64]$Value)

    if ($Value -ge 1000000) {
        return "{0:N1}M" -f ($Value / 1000000)
    }
    if ($Value -ge 1000) {
        return "{0:N0}K" -f ($Value / 1000)
    }
    return "{0:N0}" -f $Value
}

function Format-ResetTime {
    param($Value)

    if ($null -eq $Value) {
        return "--"
    }

    $date = [DateTime]$Value
    if ($date.Date -eq [DateTime]::Today) {
        return $date.ToString("HH:mm")
    }

    return $date.ToString("MM-dd HH:mm")
}

function Get-CodexWindow {
    $foregroundWindow = [CodexWidgetNative]::GetForegroundWindowInfo()
    if (
        $null -ne $foregroundWindow -and
        $foregroundWindow.ProcessName -eq $settings.codexProcessName -and
        -not $foregroundWindow.IsMinimized
    ) {
        return $foregroundWindow
    }

    return $null
}

function Get-EnvironmentAnchor {
    param($CodexWindow)

    try {
        $root = [System.Windows.Automation.AutomationElement]::FromHandle($CodexWindow.Handle)
        if ($null -eq $root) {
            return $null
        }

        $rootRect = $root.Current.BoundingRectangle
        $minLeft = $rootRect.Left + ($rootRect.Width * [double]$settings.environmentPanelLeftRatio)
        $condition = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::NameProperty,
            [string]$settings.environmentPanelName
        )
        $headings = $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $condition)
        $walker = [System.Windows.Automation.TreeWalker]::RawViewWalker
        $candidates = New-Object System.Collections.Generic.List[object]

        for ($i = 0; $i -lt $headings.Count; $i++) {
            $heading = $headings.Item($i)
            $headingRect = $heading.Current.BoundingRectangle
            if ($headingRect.Left -lt $minLeft) {
                continue
            }

            $candidate = $heading
            for ($level = 0; $level -lt 7 -and $null -ne $candidate; $level++) {
                $candidateRect = $candidate.Current.BoundingRectangle
                if (
                    $candidateRect.Left -ge ($minLeft - 24) -and
                    $candidateRect.Top -ge ($rootRect.Top - 24) -and
                    $candidateRect.Width -ge ($headingRect.Width * 2) -and
                    $candidateRect.Height -ge ($candidateRect.Width * 0.45) -and
                    $candidateRect.Width -le ($rootRect.Width * 0.35) -and
                    $candidateRect.Height -le ($rootRect.Height * 0.75)
                ) {
                    $candidates.Add([pscustomobject]@{
                        Rect = $candidateRect
                        Area = $candidateRect.Width * $candidateRect.Height
                    }) | Out-Null
                    break
                }
                $candidate = $walker.GetParent($candidate)
            }
        }

        if ($candidates.Count -eq 0) {
            return $null
        }

        $panelRect = ($candidates | Sort-Object Area -Descending | Select-Object -First 1).Rect
        $nativeWidth = $CodexWindow.Rect.Right - $CodexWindow.Rect.Left
        $nativeHeight = $CodexWindow.Rect.Bottom - $CodexWindow.Rect.Top
        if ($rootRect.Width -le 0 -or $rootRect.Height -le 0 -or $nativeWidth -le 0 -or $nativeHeight -le 0) {
            return $null
        }

        $uiScaleX = $rootRect.Width / $nativeWidth
        $uiScaleY = $rootRect.Height / $nativeHeight
        return [pscustomobject]@{
            Left = $CodexWindow.Rect.Left + (($panelRect.Left - $rootRect.Left) / $uiScaleX)
            Top = $CodexWindow.Rect.Top + (($panelRect.Top - $rootRect.Top) / $uiScaleY)
            Width = $panelRect.Width / $uiScaleX
            Height = $panelRect.Height / $uiScaleY
        }
    }
    catch {
        return $null
    }
}

function Convert-UiaRectToNative {
    param(
        $CodexWindow,
        $RootRect,
        $PanelRect
    )

    $nativeWidth = $CodexWindow.Rect.Right - $CodexWindow.Rect.Left
    $nativeHeight = $CodexWindow.Rect.Bottom - $CodexWindow.Rect.Top
    if ($RootRect.Width -le 0 -or $RootRect.Height -le 0 -or $nativeWidth -le 0 -or $nativeHeight -le 0) {
        return $null
    }

    $uiScaleX = $RootRect.Width / $nativeWidth
    $uiScaleY = $RootRect.Height / $nativeHeight
    return [pscustomobject]@{
        Left = $CodexWindow.Rect.Left + (($PanelRect.Left - $RootRect.Left) / $uiScaleX)
        Top = $CodexWindow.Rect.Top + (($PanelRect.Top - $RootRect.Top) / $uiScaleY)
        Width = $PanelRect.Width / $uiScaleX
        Height = $PanelRect.Height / $uiScaleY
    }
}

function Get-RightSidePanelAnchor {
    param($CodexWindow)

    try {
        $root = [System.Windows.Automation.AutomationElement]::FromHandle($CodexWindow.Handle)
        if ($null -eq $root) {
            return $null
        }

        $rootRect = $root.Current.BoundingRectangle
        $minLeft = $rootRect.Left + ($rootRect.Width * [double]$settings.rightPanelLeftRatio)
        $maxWidth = $rootRect.Width * 0.65
        $all = $root.FindAll(
            [System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition
        )
        $candidates = New-Object System.Collections.Generic.List[object]

        for ($i = 0; $i -lt $all.Count; $i++) {
            $element = $all.Item($i)
            $rect = $element.Current.BoundingRectangle
            $type = $element.Current.ControlType.ProgrammaticName
            $name = [string]$element.Current.Name

            if ($type -notin @("ControlType.Pane", "ControlType.Document", "ControlType.Group")) {
                continue
            }
            if ($rect.Left -lt $minLeft) {
                continue
            }
            if ($rect.Width -lt [double]$settings.rightPanelMinWidth -or $rect.Height -lt [double]$settings.rightPanelMinHeight) {
                continue
            }
            if ($rect.Width -gt $maxWidth) {
                continue
            }
            if (($rect.Top + $rect.Height) -lt ($rootRect.Top + 40) -or $rect.Top -gt ($rootRect.Top + $rootRect.Height - 40)) {
                continue
            }

            $candidates.Add([pscustomobject]@{
                Rect = $rect
                Area = $rect.Width * $rect.Height
            }) | Out-Null
        }

        if ($candidates.Count -eq 0) {
            return $null
        }

        $panelRect = ($candidates | Sort-Object Area -Descending | Select-Object -First 1).Rect
        return Convert-UiaRectToNative -CodexWindow $CodexWindow -RootRect $rootRect -PanelRect $panelRect
    }
    catch {
        return $null
    }
}

function Test-RectOverlap {
    param(
        [double]$LeftA,
        [double]$TopA,
        [double]$RightA,
        [double]$BottomA,
        [double]$LeftB,
        [double]$TopB,
        [double]$RightB,
        [double]$BottomB
    )

    return $LeftA -lt $RightB -and $RightA -gt $LeftB -and $TopA -lt $BottomB -and $BottomA -gt $TopB
}

function Set-WidgetLayer {
    param([bool]$YieldBehindPanel)

    if ($null -eq $script:WidgetHandle -or $script:WidgetHandle -eq [IntPtr]::Zero) {
        return
    }

    if ($YieldBehindPanel) {
        if ($window.Topmost) {
            $window.Topmost = $false
        }
        [CodexWidgetNative]::SendWindowToBottom($script:WidgetHandle) | Out-Null
        return
    }

    if (-not $window.Topmost) {
        $window.Topmost = $true
    }
    [CodexWidgetNative]::SendWindowToTopmost($script:WidgetHandle) | Out-Null
}

function Set-WidgetPosition {
    $codexWindow = Get-CodexWindow
    if ($null -eq $codexWindow) {
        if ($window.IsVisible) {
            $window.Hide()
        }
        Set-WidgetLayer -YieldBehindPanel $false
        return
    }

    $dpi = [System.Windows.Media.VisualTreeHelper]::GetDpi($window)
    $scaleX = if ($dpi.DpiScaleX -gt 0) { $dpi.DpiScaleX } else { 1 }
    $scaleY = if ($dpi.DpiScaleY -gt 0) { $dpi.DpiScaleY } else { 1 }
    $clientLeft = $codexWindow.ClientRect.Left / $scaleX
    $clientTop = $codexWindow.ClientRect.Top / $scaleY
    $clientRight = $codexWindow.ClientRect.Right / $scaleX
    $clientBottom = $codexWindow.ClientRect.Bottom / $scaleY
    $anchor = Get-EnvironmentAnchor -CodexWindow $codexWindow
    $yieldAnchor = if ([bool]$settings.yieldBehindEnvironmentPanel) {
        Get-RightSidePanelAnchor -CodexWindow $codexWindow
    }
    else {
        $null
    }
    $panelLeft = $null
    $panelTop = $null
    $panelRight = $null
    $panelBottom = $null

    if ($null -ne $anchor -and $anchor.Width -gt 200) {
        $anchorLeft = $anchor.Left / $scaleX
        $anchorTop = $anchor.Top / $scaleY
        $anchorBottom = ($anchor.Top + $anchor.Height) / $scaleY
        $anchorWidth = $anchor.Width / $scaleX
        $window.Width = [math]::Min($anchorWidth, $clientRight - $clientLeft - 36)
        $window.Left = [math]::Max(
            $clientLeft + 18,
            [math]::Min($clientRight - 18 - $window.Width, $anchorLeft)
        )
        $window.Height = $window.Width / $script:AspectRatio
        $window.Top = [math]::Min(
            $clientBottom - [double]$settings.bottomMargin - $window.Height,
            $anchorBottom + [double]$settings.environmentGap
        )
    }
    else {
        $window.Width = [math]::Min([double]$settings.standaloneWidth, $clientRight - $clientLeft - 36)
        $window.Height = $window.Width / $script:AspectRatio
        $window.Left = $clientRight - [double]$settings.rightMargin - $window.Width
        $window.Top = $clientTop + 340
    }

    if ($null -ne $yieldAnchor -and $yieldAnchor.Width -gt 200) {
        $panelLeft = $yieldAnchor.Left / $scaleX
        $panelTop = $yieldAnchor.Top / $scaleY
        $panelRight = ($yieldAnchor.Left + $yieldAnchor.Width) / $scaleX
        $panelBottom = ($yieldAnchor.Top + $yieldAnchor.Height) / $scaleY
    }

    $window.Top = [math]::Max($clientTop + 18, $window.Top)
    $shouldYieldBehindPanel = $false
    if ([bool]$settings.yieldBehindEnvironmentPanel -and $null -ne $panelLeft) {
        $shouldYieldBehindPanel = Test-RectOverlap `
            -LeftA $window.Left `
            -TopA $window.Top `
            -RightA ($window.Left + $window.Width) `
            -BottomA ($window.Top + $window.Height) `
            -LeftB $panelLeft `
            -TopB $panelTop `
            -RightB $panelRight `
            -BottomB $panelBottom
    }

    if ($shouldYieldBehindPanel) {
        Set-WidgetLayer -YieldBehindPanel $true
        if ($window.IsVisible) {
            $window.Hide()
        }
        return
    }

    if (-not $window.IsVisible) {
        $window.Show()
    }
    Set-WidgetLayer -YieldBehindPanel $false
}

function Update-Widget {
    Set-WidgetPosition

    function Set-MetricBarValue {
        param($Bar, [double]$Value)

        $clampedValue = [math]::Max(0, [math]::Min(100, $Value))
        $Bar.Height = $script:MetricBarHeight * ($clampedValue / 100)
    }

    try {
        $snapshot = Get-CodexSnapshot
        if (-not $snapshot.hasData) {
            $controls.PrimaryPercent.Text = "--%"
            Set-MetricBarValue $controls.PrimaryBar 0
            $controls.PrimaryReset.Text = "--"
            $controls.SecondaryPercent.Text = "--%"
            Set-MetricBarValue $controls.SecondaryBar 0
            $controls.SecondaryReset.Text = "--"
            return
        }

        $controls.PrimaryPercent.Text = "{0}%" -f $snapshot.primaryRemainingPercent
        Set-MetricBarValue $controls.PrimaryBar $snapshot.primaryRemainingPercent
        $controls.PrimaryReset.Text = Format-ResetTime $snapshot.primaryResetAt

        $controls.SecondaryPercent.Text = "{0}%" -f $snapshot.secondaryRemainingPercent
        Set-MetricBarValue $controls.SecondaryBar $snapshot.secondaryRemainingPercent
        $controls.SecondaryReset.Text = Format-ResetTime $snapshot.secondaryResetAt
    }
    catch {
        $controls.PrimaryPercent.Text = "--%"
        Set-MetricBarValue $controls.PrimaryBar 0
        $controls.PrimaryReset.Text = "--"
        $controls.SecondaryPercent.Text = "--%"
        Set-MetricBarValue $controls.SecondaryBar 0
        $controls.SecondaryReset.Text = "--"
    }
}

$notifyIcon = New-Object System.Windows.Forms.NotifyIcon
$notifyIcon.Icon = [System.Drawing.SystemIcons]::Information
$notifyIcon.Text = "Codex Status Widget"
$notifyIcon.Visible = $true

$trayMenu = New-Object System.Windows.Forms.ContextMenuStrip
$showItem = $trayMenu.Items.Add("Show / Hide")
$refreshItem = $trayMenu.Items.Add("Refresh")
$sessionsItem = $trayMenu.Items.Add("Open sessions folder")
$null = $trayMenu.Items.Add("-")
$exitItem = $trayMenu.Items.Add("Exit")
$notifyIcon.ContextMenuStrip = $trayMenu

$toggleWindow = {
    if ($window.IsVisible) {
        $window.Hide()
    }
    else {
        Update-Widget
        $window.Show()
    }
}

$showItem.Add_Click($toggleWindow)
$notifyIcon.Add_DoubleClick($toggleWindow)
$refreshItem.Add_Click({ Update-Widget })
$sessionsItem.Add_Click({ Start-Process explorer.exe -ArgumentList "`"$script:SessionsRoot`"" })
$exitItem.Add_Click({
    $notifyIcon.Visible = $false
    $notifyIcon.Dispose()
    $window.Close()
})

$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromSeconds([double]$settings.refreshSeconds)
$timer.Add_Tick({ Update-Widget })

$window.Add_SourceInitialized({
    $helper = New-Object System.Windows.Interop.WindowInteropHelper($window)
    $script:WidgetHandle = $helper.Handle
})

$window.Add_Loaded({
    Update-Widget
    $timer.Start()
})

$window.Add_Closed({
    $timer.Stop()
    if ($notifyIcon) {
        $notifyIcon.Visible = $false
        $notifyIcon.Dispose()
    }
    if ($mutex) {
        $mutex.ReleaseMutex()
        $mutex.Dispose()
    }
})

$application = New-Object System.Windows.Application
$application.ShutdownMode = [System.Windows.ShutdownMode]::OnExplicitShutdown
$window.Add_Closed({ $application.Shutdown() })
$null = $application.Run($window)
