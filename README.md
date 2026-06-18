# Codex Status Widget

Windows 右下角常驻状态小窗，读取本机 `~/.codex/sessions` 中最近活动的 Codex 会话。

显示内容：

- 5 小时额度与重置时间
- 7 天额度与重置时间

窗口每 2 秒刷新一次，并使用 Codex 的“环境信息”面板作为 UI 锚点。状态卡与环境信息面板同宽，显示在其正下方；5 小时和 7 天额度使用并排竖向柱状图。Windows 登录后会启动一个 watchdog；它发现 Codex 正在运行但卡片进程不存在时，会自动补拉卡片。卡片不再绑定 Codex 的窗口生命周期；Codex 位于前台时显示，最小化、关闭或切换到其他软件时隐藏，再次打开或切回 Codex 后自动恢复。

## 使用

双击 `Start-CodexStatusWidget.cmd` 启动 watchdog。窗口右上角横线会隐藏到系统托盘，双击托盘图标可恢复。

安装开机启动：

```powershell
powershell -ExecutionPolicy Bypass -File .\Install-Startup.ps1
```

取消开机启动：

```powershell
powershell -ExecutionPolicy Bypass -File .\Install-Startup.ps1 -Remove
```

调整 `widget.config.json` 可以修改刷新频率、边距、与 Clash 的间距和透明度。
