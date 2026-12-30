# WeCom Quick Forward (企微快捷转发 → Antigravity)

Windows 版 Antigravity 插件。把企业微信中的消息、截图和文件整理成一份可编辑的草稿，再发送到新会话或已有会话。

## 安装

在已安装 Git 和 Node.js 的 Windows 电脑上，用 PowerShell 将仓库克隆到 Antigravity 的插件目录。若已有同名插件，请先备份，避免覆盖本机改动。

```powershell
git clone https://github.com/matterquestion/wecom-quick-forward.git "$env:USERPROFILE\.gemini\config\plugins\wecom-quick-forward"
```

重新启动 Antigravity，确认插件已启用。插件由 Antigravity 启动本地服务，无需安装额外的 npm 依赖。

## 日常使用流程

1. 按全局快捷键 **`Ctrl+Alt+G`**（或左键点托盘图标），在屏幕**右侧**打开转发窗口（不遮挡左侧企业微信）。
2. 在窗口打开期间，随时往里面投入多条消息与附件：
   - **直接拖入**：把企业微信里的图片、视频、文件、文件夹或划选文字直接拖进窗口任意位置（支持多次连续拖入、自动解析多选消息中的 `[文件: ...]` 引用，展示缩略图/类型徽章与文件大小，大于 20 MB 的大文件原位引用不重复拷贝）。
   - **企微专属自动收集**：默认开启。转发窗口打开且未最小化时，仅自动追加企业微信内复制的内容，自动忽略 IDE、浏览器、密码管理器等其他应用的 `Ctrl+C`；收起或最小化窗口后自动暂停。
   - **发送人清理**：连续多条同一人消息自动折叠重复发送人行，并提供一键「去发送人」按钮（支持撤销）。
3. 选择目标方式：
   - **新建会话**：选择目标工程、模型（支持本地缓存秒开与后台刷新）与可选标题。
   - **历史会话追问**：实时搜索历史会话（按标题/摘要/工程/ID），默认过滤定时巡检（可勾选「含巡检」），自动记住上次追问的会话，点击顶部快捷标签即可一键续聊同一问题；底层通过官方 Sidecar `agentapi send-message --as-user` 原位投递到原会话。
4. 在「补充指令」框可点击快捷模板或输入一句要求，直接按 **`Enter`** 立即发送（`Shift+Enter` 换行，`Esc` 关闭）。

## 快捷键与设置

- 默认主转发快捷键：`Ctrl+Alt+G`
- 默认追加剪贴板快捷键：`Ctrl+Alt+Shift+G`
- 右键系统托盘图标 → **快捷键与默认指令**，修改后立即热生效，无需重启。

## 目录与数据

- 插件目录：`%USERPROFILE%\.gemini\config\plugins\wecom-quick-forward\`
- 配置与附件缓存：`%USERPROFILE%\.gemini\antigravity\plugin_data\wecom-quick-forward\`（超过 7 天的旧附件自动清理）
- 手动启动/状态检查：
  ```powershell
  powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.gemini\config\plugins\wecom-quick-forward\sidecars\quick_forward\start_tray.ps1" -Status
  ```
