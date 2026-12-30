---
name: wecom-quick-forward
description: Manage and troubleshoot the WeCom Quick Forward Windows global hotkey & tray plugin (check status, restart tray, change hotkeys/templates, inspect logs and forwarded attachments).
---

# WeCom Quick Forward Management

Plugin root: `%USERPROFILE%\.gemini\config\plugins\wecom-quick-forward\`
Runtime data & prefs: `%USERPROFILE%\.gemini\antigravity\plugin_data\wecom-quick-forward\`

## Common Operations

1. **Check status / start / restart standalone tray** (Windows PowerShell):
   ```powershell
   $s = "$env:USERPROFILE\.gemini\config\plugins\wecom-quick-forward\sidecars\quick_forward\start_tray.ps1"
   powershell -NoProfile -ExecutionPolicy Bypass -File $s -Status
   powershell -NoProfile -ExecutionPolicy Bypass -File $s -Restart
   ```
2. **Modify hotkeys or default templates**:
   - Prefer the tray right-click menu → **快捷键与默认指令** (hot-reloads Win32 hotkeys immediately).
   - Or edit `%USERPROFILE%\.gemini\antigravity\plugin_data\wecom-quick-forward\prefs.json` and restart the tray.
3. **Inspect logs**:
   - `%USERPROFILE%\.gemini\antigravity\plugin_data\wecom-quick-forward\quick_forward.log`
4. **Forwarded attachments**:
   - `%USERPROFILE%\.gemini\antigravity\plugin_data\wecom-quick-forward\attachments\`
   - Auto-cleaned after 7 days.
