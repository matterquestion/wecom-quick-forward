param(
    [Parameter(Mandatory = $true)][string]$ServerUrl,
    [Parameter(Mandatory = $true)][string]$Token,
    [Parameter(Mandatory = $true)][string]$SidecarDir,
    [Parameter(Mandatory = $true)][string]$DataDir
)

$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms, System.Drawing

$helperPath = Join-Path $SidecarDir 'win32_helper.cs'
$helperSrc = [System.IO.File]::ReadAllText($helperPath, [System.Text.Encoding]::UTF8)
Add-Type -TypeDefinition $helperSrc -ReferencedAssemblies @(
    'System.Windows.Forms',
    'System.Drawing',
    'System.Net'
)

$stringsPath = Join-Path $SidecarDir 'strings.json'
$script:S = [System.IO.File]::ReadAllText($stringsPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json

$script:ServerUrl = $ServerUrl.TrimEnd('/')
$script:Token = $Token
$script:SidecarDir = $SidecarDir
$script:DataDir = $DataDir
$script:AttachDir = Join-Path $DataDir 'attachments'
$script:LogPath = Join-Path $DataDir 'quick_forward.log'
if (-not (Test-Path $script:AttachDir)) {
    New-Item -ItemType Directory -Path $script:AttachDir -Force | Out-Null
}

$script:IsShuttingDown = $false
$script:IsSending = $false
$script:ExitCode = 0
$script:Bootstrap = $null
$script:Prefs = $null
$script:AllConversations = @()
$script:Attachments = New-Object 'System.Collections.Generic.List[string]'
$script:HotkeyMain = 'Ctrl+Alt+G'
$script:HotkeyAppend = 'Ctrl+Alt+Shift+G'
$script:SelectedConvId = ''
$script:AutoWatchEnabled = $true
$script:LastClipFingerprint = ''
$script:PositionedOnce = $false

function Write-UiLog([string]$msg) {
    try { [Console]::WriteLine($msg) } catch {}
}

function Invoke-ApiSync([string]$method, [string]$path, [object]$bodyObj, [int]$timeoutMs = 12000) {
    $jsonBody = $null
    if ($null -ne $bodyObj) {
        $jsonBody = $bodyObj | ConvertTo-Json -Depth 8 -Compress
    }
    $res = [WeComQuickForward.HttpHelper]::Request($method, ($script:ServerUrl + $path), $script:Token, $jsonBody, $timeoutMs)
    $parsed = $null
    if ($res.Body) {
        try { $parsed = $res.Body | ConvertFrom-Json } catch {}
    }
    return [pscustomobject]@{
        Ok = [bool]$res.Ok
        Status = $res.Status
        Data = $parsed
        Error = if ($parsed -and $parsed.error) { [string]$parsed.error } elseif ($res.Error) { [string]$res.Error } else { 'HTTP ' + $res.Status }
    }
}

function Start-ApiAsync([string]$method, [string]$path, [object]$bodyObj, [int]$timeoutMs, [scriptblock]$onComplete) {
    $jsonBody = $null
    if ($null -ne $bodyObj) {
        $jsonBody = $bodyObj | ConvertTo-Json -Depth 8 -Compress
    }
    $task = [WeComQuickForward.HttpHelper]::RequestAsync($method, ($script:ServerUrl + $path), $script:Token, $jsonBody, $timeoutMs)
    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(40)
    $cb = $onComplete
    $timer.Add_Tick({
        if (-not $task.IsCompleted) { return }
        $timer.Stop()
        $res = $null
        try {
            $res = $task.Result
        } catch {
            $res = [pscustomobject]@{ Ok = $false; Status = 0; Body = ''; Error = $_.Exception.Message }
        }
        $parsed = $null
        if ($res -and $res.Body) {
            try { $parsed = $res.Body | ConvertFrom-Json } catch {}
        }
        $wrapped = [pscustomobject]@{
            Ok = [bool]($res -and $res.Ok)
            Status = if ($res) { $res.Status } else { 0 }
            Data = $parsed
            Error = if ($parsed -and $parsed.error) { [string]$parsed.error } elseif ($res -and $res.Error) { [string]$res.Error } else { 'request failed' }
        }
        & $cb $wrapped
    }.GetNewClosure())
    $timer.Start()
}

function Show-TrayToast([string]$title, [string]$body, [string]$iconType = 'Info') {
    try {
        $ti = [System.Windows.Forms.ToolTipIcon]::Info
        if ($iconType -eq 'Warning') { $ti = [System.Windows.Forms.ToolTipIcon]::Warning }
        elseif ($iconType -eq 'Error') { $ti = [System.Windows.Forms.ToolTipIcon]::Error }
        $script:NotifyIcon.ShowBalloonTip(3200, $title, $body, $ti)
    } catch {}
}

# Resolve the shared dictionary relative to each XAML file, independent of the tray working directory.
function Import-UiWindow([string]$fileName) {
    $path = Join-Path $script:SidecarDir $fileName
    $reader = [System.Xml.XmlReader]::Create($path)
    try {
        $window = [System.Windows.Markup.XamlReader]::Load($reader)
        $window.Add_SourceInitialized({
            param($sender,$eventArgs)
            $handle = (New-Object System.Windows.Interop.WindowInteropHelper($sender)).Handle
            [WeComQuickForward.WindowHelper]::UseDarkTitleBar($handle)
        })
        return $window
    }
    finally { $reader.Close() }
}

$script:Win = Import-UiWindow 'window.xaml'
$script:PendingClear = $null
$script:LoadingHistory = $false
$script:ApplyingBootstrap = $false

$c = @{}
@(
    'Workspace','Body','BodyHost','BodyScroll','AttachmentHint','EmptyIcon','HistoryRow','PinIcon','AttachmentScroll',
    'BtnUndo','BtnDismiss','BtnClearSearch','StatusDot','StatusText','BtnAutoWatch','BtnPinTop','BtnSettings',
    'RbModeNew','RbModeFollowup','BtnQuickLastConv','TxtQuickLastConv',
    'PanelNewConv','PanelFollowup','CmbProject','CmbModelNew','TxtCustomTitle','LblTitlePlaceholder',
    'TxtSearchConv','LblSearchPlaceholder','CmbFilterProject','ChkIncludeAuto','BtnRefreshConvs',
    'LstConvs','TxtConvEmpty','TxtSelectedConvInfo','CmbModelFollowup',
    'DropCard','TxtCaptureStats','BtnStripSenders','BtnAppendClip','BtnAddFile','BtnClearCapture','TxtDropTip',
    'TxtMessages','LblMessagesPlaceholder','PanelAttachments',
    'PanelPresets','TxtInstruction','LblInstPlaceholder',
    'BannerBox','TxtBanner','ChkBringFront','TxtShortcutHint','BtnCancel','BtnSend','DropOverlay'
) | ForEach-Object {
    $c[$_] = $script:Win.FindName($_)
}

$script:NoticeTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:NoticeTimer.Add_Tick({ Show-Banner '' })

function Show-Banner([string]$msg, [bool]$isInfo = $false, [bool]$canUndo = $false) {
    if ($script:PendingClear -and $isInfo -and -not $canUndo) { return }
    $script:NoticeTimer.Stop()
    if (-not $canUndo) { $script:PendingClear = $null }
    $c.BtnUndo.Visibility = if ($canUndo) { 'Visible' } else { 'Collapsed' }
    if ($isInfo -and $msg) {
        $script:NoticeTimer.Interval = [TimeSpan]::FromSeconds($(if ($canUndo) { 8 } else { 3 }))
        $script:NoticeTimer.Start()
    }
    if ([string]::IsNullOrWhiteSpace($msg)) {
        $c.BannerBox.Visibility = 'Collapsed'
        $c.TxtBanner.Text = ''
        return
    }
    $c.TxtBanner.Text = $msg
    $bc = New-Object System.Windows.Media.BrushConverter
    if ($isInfo) {
        $c.BannerBox.Background = $bc.ConvertFromString('#1C312E')
        $c.BannerBox.BorderBrush = $bc.ConvertFromString('#376459')
        $c.TxtBanner.Foreground = $bc.ConvertFromString('#A2E6CD')
    } else {
        $c.BannerBox.Background = $bc.ConvertFromString('#2B1C22')
        $c.BannerBox.BorderBrush = $bc.ConvertFromString('#80414B')
        $c.TxtBanner.Foreground = $bc.ConvertFromString('#FCA5A5')
    }
    $c.BannerBox.Visibility = 'Visible'
}

function Flash-DropCard {
    $bc = New-Object System.Windows.Media.BrushConverter
    $c.DropCard.BorderBrush = $bc.ConvertFromString('#19C37D')
    $script:CardFlashTimer.Stop()
    $script:CardFlashTimer.Start()
}

function Update-Placeholders {
    $c.LblTitlePlaceholder.Visibility = if ([string]::IsNullOrEmpty($c.TxtCustomTitle.Text)) { 'Visible' } else { 'Collapsed' }
    $c.LblSearchPlaceholder.Visibility = if ([string]::IsNullOrEmpty($c.TxtSearchConv.Text)) { 'Visible' } else { 'Collapsed' }
    $c.AttachmentHint.Visibility = if ($script:Attachments.Count -and -not $c.TxtMessages.Text -and -not $c.TxtMessages.IsKeyboardFocused) { 'Visible' } else { 'Collapsed' }
    $c.BtnClearSearch.Visibility = if ($c.TxtSearchConv.Text) { 'Visible' } else { 'Collapsed' }
    $c.LblMessagesPlaceholder.Visibility = if (-not $c.TxtMessages.Text -and -not $script:Attachments.Count -and -not $c.TxtMessages.IsKeyboardFocused) { 'Visible' } else { 'Collapsed' }
    $c.LblInstPlaceholder.Visibility = if ([string]::IsNullOrEmpty($c.TxtInstruction.Text)) { 'Visible' } else { 'Collapsed' }
}

function Update-CaptureStats {
    $txt = $c.TxtMessages.Text
    $blocks = 0
    if (-not [string]::IsNullOrWhiteSpace($txt)) {
        $blocks = @($txt -split "(?m)^---\r?$" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count
    }
    $attCount = $script:Attachments.Count
    $c.TxtCaptureStats.Text = if ($blocks -or $attCount) { [string]::Format($script:S.loadedSummary, $blocks, $attCount) } else { '' }
    $c.BtnClearCapture.IsEnabled = [bool]($txt -or $attCount)
    $c.BtnStripSenders.IsEnabled = -not [string]::IsNullOrWhiteSpace($txt)
    Update-Placeholders
}

function Update-WatchAndPinButtons {
    $c.BtnAutoWatch.IsChecked = $script:AutoWatchEnabled
    $c.TxtDropTip.Text = if ($script:AutoWatchEnabled) { $script:S.tipWatchOn } else { $script:S.tipWatchOff }
    $c.BtnPinTop.ToolTip = if ($script:Win.Topmost) { '已置顶，点击取消置顶' } else { '点击置顶窗口' }
    $c.BtnPinTop.Background = if ($script:Win.Topmost) { '#24344E' } else { 'Transparent' }
    $c.BtnPinTop.Foreground = if ($script:Win.Topmost) { '#94BEFF' } else { '#B6C0D0' }
}

function Update-BodyLayout {
    # Keep a usable editor even when the history picker and attachments are both visible.
    $compact = $c.BodyHost.ActualHeight -lt 575
    $c.HistoryRow.Height = if ($compact) { '86' } else { '120' }
    $c.TxtInstruction.Height = if ($compact) { 56 } else { 72 }
    $c.AttachmentScroll.MaxHeight = if ($compact) { 52 } else { 94 }
    $targetHeight = if ($c.RbModeFollowup.IsChecked) { 84 + $c.HistoryRow.Height.Value } else { 85 }
    $attachmentsHeight = if ($script:Attachments.Count) { $c.AttachmentScroll.MaxHeight } else { 0 }
    # Header, editor toolbar, template row and at least three lines of editable text.
    $c.Body.MinHeight = 260 + $targetHeight + $attachmentsHeight + $c.TxtInstruction.Height
}

function Sync-ClipboardListenerState {
    $shouldListen = $script:Win.IsVisible -and ($script:Win.WindowState -ne 'Minimized') -and $script:AutoWatchEnabled -and -not $script:IsSending -and -not $script:SettingsOpen
    $script:HotkeyWin.SetClipboardWatch($shouldListen) | Out-Null
}

function Render-Attachments {
    Update-BodyLayout
    $c.PanelAttachments.Children.Clear()
    if ($script:Attachments.Count -eq 0) {
        $c.PanelAttachments.Visibility = 'Collapsed'
        Update-CaptureStats
        return
    }
    $c.PanelAttachments.Visibility = 'Visible'
    $bc = New-Object System.Windows.Media.BrushConverter
    foreach ($filePath in @($script:Attachments)) {
        $fp = $filePath
        $fileName = [System.IO.Path]::GetFileName($fp)

        $border = New-Object System.Windows.Controls.Border
        $border.Background = $bc.ConvertFromString('#282F3B')
        $border.BorderBrush = $bc.ConvertFromString('#404C60')
        $border.BorderThickness = New-Object System.Windows.Thickness(1)
        $border.CornerRadius = New-Object System.Windows.CornerRadius(10)
        $border.Padding = New-Object System.Windows.Thickness(6, 4, 6, 4)
        $border.Margin = New-Object System.Windows.Thickness(0, 0, 6, 6)
        $border.ToolTip = $fp

        $sp = New-Object System.Windows.Controls.StackPanel
        $sp.Orientation = 'Horizontal'

        $isDir = [System.IO.Directory]::Exists($fp)
        $ext = if ($isDir) { '' } else { [System.IO.Path]::GetExtension($fp).ToLowerInvariant() }
        $sizeLabel = ''
        if ($isDir) {
            $sizeLabel = '文件夹'
        } elseif ([System.IO.File]::Exists($fp)) {
            try {
                $len = (New-Object System.IO.FileInfo($fp)).Length
                if ($len -ge 1048576) { $sizeLabel = ([Math]::Round($len / 1048576.0, 1)).ToString() + 'MB' }
                elseif ($len -ge 1024) { $sizeLabel = ([Math]::Round($len / 1024.0, 0)).ToString() + 'KB' }
                else { $sizeLabel = $len.ToString() + 'B' }
            } catch {}
        }

        if (-not $isDir -and $ext -in @('.png','.jpg','.jpeg','.gif','.bmp','.webp') -and [System.IO.File]::Exists($fp)) {
            try {
                $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
                $bmp.BeginInit()
                $bmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
                $bmp.DecodePixelWidth = 64
                $bmp.UriSource = New-Object System.Uri($fp)
                $bmp.EndInit()
                $bmp.Freeze()

                $imgCtrl = New-Object System.Windows.Controls.Image
                $imgCtrl.Source = $bmp
                $imgCtrl.Width = 28
                $imgCtrl.Height = 28
                $imgCtrl.Stretch = 'UniformToFill'

                $imgFrame = New-Object System.Windows.Controls.Border
                $imgFrame.CornerRadius = New-Object System.Windows.CornerRadius(4)
                $imgFrame.ClipToBounds = $true
                $imgFrame.Margin = New-Object System.Windows.Thickness(0, 0, 7, 0)
                $imgFrame.Cursor = [System.Windows.Input.Cursors]::Hand
                $imgFrame.Child = $imgCtrl
                $imgFrame.Add_MouseLeftButtonUp({
                    try { Start-Process $fp } catch {}
                }.GetNewClosure())
                $sp.Children.Add($imgFrame) | Out-Null
            } catch {}
        } else {
            $badgeText = 'FILE'
            $badgeBg = '#2E3A50'
            $badgeFg = '#CBD5E1'
            if ($isDir) { $badgeText = 'DIR'; $badgeBg = '#3B3420'; $badgeFg = '#FDE68A' }
            elseif ($ext -in @('.mp4','.mov','.mkv','.avi','.webm','.wmv','.flv','.m4v')) { $badgeText = 'VID'; $badgeBg = '#3D2247'; $badgeFg = '#E9D5FF' }
            elseif ($ext -in @('.mp3','.wav','.m4a','.aac','.ogg','.opus','.flac','.amr')) { $badgeText = 'AUD'; $badgeBg = '#1E3A4C'; $badgeFg = '#BAE6FD' }
            elseif ($ext -in @('.pdf','.doc','.docx','.xls','.xlsx','.ppt','.pptx','.csv','.md','.txt','.log','.json','.jsonl')) { $badgeText = 'DOC'; $badgeBg = '#1E3A2F'; $badgeFg = '#A7F3D0' }
            elseif ($ext -in @('.zip','.rar','.7z','.tar','.gz','.tgz')) { $badgeText = 'ZIP'; $badgeBg = '#422C1D'; $badgeFg = '#FDBA74' }

            $badge = New-Object System.Windows.Controls.Border
            $badge.Background = $bc.ConvertFromString($badgeBg)
            $badge.CornerRadius = New-Object System.Windows.CornerRadius(4)
            $badge.Padding = New-Object System.Windows.Thickness(5, 2, 5, 2)
            $badge.Margin = New-Object System.Windows.Thickness(0, 0, 6, 0)
            $badge.VerticalAlignment = 'Center'
            $bt = New-Object System.Windows.Controls.TextBlock
            $bt.Text = $badgeText
            $bt.Foreground = $bc.ConvertFromString($badgeFg)
            $bt.FontSize = 10
            $bt.FontWeight = 'SemiBold'
            $badge.Child = $bt
            $sp.Children.Add($badge) | Out-Null
        }

        $tb = New-Object System.Windows.Controls.TextBlock
        $tb.Text = if ($sizeLabel) { $fileName + ' (' + $sizeLabel + ')' } else { $fileName }
        $tb.Foreground = $bc.ConvertFromString('#D4E2FC')
        $tb.FontSize = 11.5
        $tb.MaxWidth = 116
        $tb.TextTrimming = 'CharacterEllipsis'
        $tb.VerticalAlignment = 'Center'
        $tb.Cursor = [System.Windows.Input.Cursors]::Hand
        $tb.Add_MouseLeftButtonUp({
            try { Start-Process $fp } catch {}
        }.GetNewClosure())
        $sp.Children.Add($tb) | Out-Null

        $btnDel = New-Object System.Windows.Controls.Button
        $btnDel.Style = $script:Win.FindResource('Action')
        $btnDel.Content = '×'
        $btnDel.ToolTip = '移除 ' + $fileName
        $btnDel.Tag = $fp
        $btnDel.Margin = New-Object System.Windows.Thickness(6, 0, 0, 0)
        $btnDel.Padding = New-Object System.Windows.Thickness(4, 0, 4, 0)
        $btnDel.FontSize = 15
        $btnDel.Add_Click({
            param($sender,$eventArgs)
            $script:Attachments.Remove([string]$sender.Tag) | Out-Null
            Render-Attachments
        })
        $sp.Children.Add($btnDel) | Out-Null

        $border.Child = $sp
        $c.PanelAttachments.Children.Add($border) | Out-Null
    }
    Update-CaptureStats
}

function Add-AttachmentUnique([string]$path) {
    if ([string]::IsNullOrWhiteSpace($path)) { return $false }
    foreach ($existing in $script:Attachments) {
        if ([string]::Equals($existing, $path, [StringComparison]::OrdinalIgnoreCase)) {
            return $false
        }
    }
    $script:Attachments.Add($path)
    return $true
}

function Clear-Draft {
    $c.TxtMessages.Text = ''
    $c.TxtInstruction.Text = ''
    $c.TxtCustomTitle.Text = ''
    $script:Attachments.Clear()
    Render-Attachments
    Update-Placeholders
    Show-Banner '' $false
}

function Append-SnapshotToDraft([object]$snap) {
    if ($null -eq $snap -or -not $snap.HasContent) {
        return [pscustomobject]@{ AddedText = 0; AddedFiles = 0 }
    }
    $addedText = 0
    $addedFiles = 0
    $incomingText = if ($snap.Text) { $snap.Text.Trim() } else { '' }
    if ($incomingText) {
        $incomingText = [WeComQuickForward.WeComMessageCleaner]::CollapseConsecutiveSenders($incomingText)
        $cur = $c.TxtMessages.Text
        if ([string]::IsNullOrWhiteSpace($cur)) {
            $c.TxtMessages.Text = $incomingText
            $addedText = 1
        } else {
            $existingBlocks = @($cur -split "(?m)^---\r?$" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            $alreadyExists = $false
            foreach ($blk in $existingBlocks) {
                if ($blk -eq $incomingText) {
                    $alreadyExists = $true
                    break
                }
            }
            if (-not $alreadyExists) {
                $c.TxtMessages.Text = $cur.TrimEnd() + "`n---`n" + $incomingText
                $addedText = 1
            }
        }
        $c.TxtMessages.ScrollToEnd()
    }
    foreach ($f in @($snap.Files)) {
        if (Add-AttachmentUnique $f) {
            $addedFiles += 1
        }
    }
    if ($addedText -gt 0 -or $addedFiles -gt 0) {
        Render-Attachments
        Update-Placeholders
        Flash-DropCard
    }
    return [pscustomobject]@{ AddedText = $addedText; AddedFiles = $addedFiles }
}

function Capture-ClipboardToUi([bool]$appendMode) {
    $snap = [WeComQuickForward.ClipboardExtractor]::Capture($script:AttachDir)
    $script:LastClipFingerprint = [WeComQuickForward.ClipboardExtractor]::ComputeSnapshotFingerprint($snap)
    if (-not $appendMode) {
        $c.TxtMessages.Text = $snap.Text
        $script:Attachments.Clear()
        foreach ($f in $snap.Files) {
            Add-AttachmentUnique $f | Out-Null
        }
        Render-Attachments
        Update-Placeholders
        if (-not $snap.HasContent) {
            Show-Banner $script:S.emptyClipboardHint $true
        } else {
            Show-Banner '' $false
        }
        return
    }

    $r = Append-SnapshotToDraft $snap
    if ($r.AddedText -gt 0 -or $r.AddedFiles -gt 0) {
        Show-Banner ([string]::Format($script:S.appendNotice, $r.AddedText, $r.AddedFiles)) $true
    } else {
        Show-Banner $script:S.noNewAppend $true
    }
}

function Handle-DropData([System.Windows.IDataObject]$dataObj) {
    if ($null -eq $dataObj) { return }
    $fmts = @()
    try { $fmts = @($dataObj.GetFormats()) } catch {}
    Write-UiLog ("Drop formats: " + ($fmts -join ', '))

    $addedFiles = 0
    $addedText = 0

    # 1. FileDrop (single or multiple images / videos / files / folders from WeCom or Explorer)
    if ($dataObj.GetDataPresent([System.Windows.DataFormats]::FileDrop)) {
        $files = $dataObj.GetData([System.Windows.DataFormats]::FileDrop)
        foreach ($f in @($files)) {
            if ([System.IO.File]::Exists($f) -or [System.IO.Directory]::Exists($f)) {
                $norm = [WeComQuickForward.ClipboardExtractor]::NormalizeAttachedFile($f, $script:AttachDir)
                if (Add-AttachmentUnique $norm) { $addedFiles += 1 }
            }
        }
    }

    # 1b. FileNameW / FileName / text/uri-list fallback (used by some WeCom file/video drags)
    foreach ($fnFmt in @('FileNameW', 'FileName')) {
        if ($dataObj.GetDataPresent($fnFmt)) {
            try {
                $fnVal = $dataObj.GetData($fnFmt)
                foreach ($f in @($fnVal)) {
                    $fs = [string]$f
                    if ($fs -and ([System.IO.File]::Exists($fs) -or [System.IO.Directory]::Exists($fs))) {
                        $norm = [WeComQuickForward.ClipboardExtractor]::NormalizeAttachedFile($fs, $script:AttachDir)
                        if (Add-AttachmentUnique $norm) { $addedFiles += 1 }
                    }
                }
            } catch {}
        }
    }
    foreach ($uriFmt in @('text/uri-list', 'text/x-moz-url')) {
        if ($dataObj.GetDataPresent($uriFmt)) {
            try {
                $uRaw = $dataObj.GetData($uriFmt)
                $uStr = ''
                if ($uRaw -is [System.IO.MemoryStream]) { $uStr = [System.Text.Encoding]::UTF8.GetString($uRaw.ToArray()) }
                elseif ($uRaw -is [byte[]]) { $uStr = [System.Text.Encoding]::UTF8.GetString($uRaw) }
                elseif ($uRaw -is [string]) { $uStr = $uRaw }
                if ($uStr) {
                    $uPaths = [WeComQuickForward.ClipboardExtractor]::ExtractPathsFromUriList($uStr, $script:AttachDir)
                    foreach ($p in @($uPaths)) {
                        if (Add-AttachmentUnique $p) { $addedFiles += 1 }
                    }
                }
            } catch {}
        }
    }

    # 2. Custom WeCom formats if present in drag payload
    $weWorkRawBytes = $null
    foreach ($cf in @('WeWork Message', 'WeChat_RichEdit_Format')) {
        if ($dataObj.GetDataPresent($cf)) {
            try {
                $raw = $dataObj.GetData($cf)
                $bytes = $null
                if ($raw -is [System.IO.MemoryStream]) { $bytes = $raw.ToArray() }
                elseif ($raw -is [byte[]]) { $bytes = $raw }
                elseif ($raw -is [string]) { $bytes = [System.Text.Encoding]::UTF8.GetBytes($raw) }
                if ($bytes) {
                    if ($cf -eq 'WeWork Message') { $weWorkRawBytes = $bytes }
                    $paths = [WeComQuickForward.ClipboardExtractor]::ExtractPathsFromRawBytes($bytes, $script:AttachDir)
                    foreach ($p in @($paths)) {
                        if (Add-AttachmentUnique $p) { $addedFiles += 1 }
                    }
                }
            } catch {}
        }
    }

    # 3. Raw PNG stream or WPF Bitmap drop (dragged image without FileDrop)
    if ($addedFiles -eq 0) {
        if ($dataObj.GetDataPresent('PNG')) {
            try {
                $pngObj = $dataObj.GetData('PNG')
                if ($pngObj -is [System.IO.MemoryStream]) {
                    $saved = [WeComQuickForward.ClipboardExtractor]::SavePngBytes($pngObj.ToArray(), $script:AttachDir, 'drop')
                    if (Add-AttachmentUnique $saved) { $addedFiles += 1 }
                }
            } catch {}
        } elseif ($dataObj.GetDataPresent([System.Windows.DataFormats]::Bitmap)) {
            try {
                $bmpObj = $dataObj.GetData([System.Windows.DataFormats]::Bitmap)
                if ($bmpObj -is [System.Windows.Media.Imaging.BitmapSource]) {
                    $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
                    $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($bmpObj))
                    $ms = New-Object System.IO.MemoryStream
                    $enc.Save($ms)
                    $saved = [WeComQuickForward.ClipboardExtractor]::SavePngBytes($ms.ToArray(), $script:AttachDir, 'drop')
                    $ms.Dispose()
                    if (Add-AttachmentUnique $saved) { $addedFiles += 1 }
                }
            } catch {}
        }
    }

    # 4. HTML / Text drop
    $htmlStr = ''
    $plainStr = ''
    if ($dataObj.GetDataPresent('HTML Format')) {
        try {
            $hraw = $dataObj.GetData('HTML Format')
            if ($hraw -is [System.IO.MemoryStream]) { $htmlStr = [System.Text.Encoding]::UTF8.GetString($hraw.ToArray()) }
            elseif ($hraw -is [string]) { $htmlStr = $hraw }
        } catch {}
    }
    if ($dataObj.GetDataPresent([System.Windows.DataFormats]::UnicodeText)) {
        try { $plainStr = [string]$dataObj.GetData([System.Windows.DataFormats]::UnicodeText) } catch {}
    } elseif ($dataObj.GetDataPresent([System.Windows.DataFormats]::Text)) {
        try { $plainStr = [string]$dataObj.GetData([System.Windows.DataFormats]::Text) } catch {}
    }

    # Skip redundant text when dragging a pure image/file whose UnicodeText is just its local path or URL
    if ($addedFiles -gt 0 -and $plainStr) {
        $trimPlain = $plainStr.Trim()
        if ($trimPlain -match '^(file:///|[A-Za-z]:[\\/])[^\r\n]+$' -and -not ($trimPlain -match '\s')) {
            $plainStr = ''
        }
    }

    if ($htmlStr -or $plainStr) {
        $snap = [WeComQuickForward.ClipboardExtractor]::ExtractFromHtmlAndText($htmlStr, $plainStr, $script:AttachDir)
        if ($addedFiles -gt 0 -and $snap.Text) {
            $tTrim = $snap.Text.Trim()
            if ($tTrim -match '^(file:///|[A-Za-z]:[\\/])[^\r\n]+$' -and -not ($tTrim -match '\s')) {
                $snap.Text = ''
            }
        }
        $r = Append-SnapshotToDraft $snap
        $addedText += $r.AddedText
        $addedFiles += $r.AddedFiles
    }

    # 5. Resolve "[文件: filename.ext]" references inside dropped multi-message WeCom text
    $missingWeComFiles = New-Object 'System.Collections.Generic.List[string]'
    if ($plainStr) {
        try {
            $existingList = New-Object 'System.Collections.Generic.List[string]'
            foreach ($ef in $script:Attachments) { $existingList.Add($ef) }
            $namedResolved = [WeComQuickForward.ClipboardExtractor]::ResolveNamedWeComFiles(
                $plainStr, $weWorkRawBytes, $existingList, $script:AttachDir, [ref]$missingWeComFiles
            )
            foreach ($nf in @($namedResolved)) {
                if (Add-AttachmentUnique $nf) { $addedFiles += 1 }
            }
        } catch {}
    }

    Write-UiLog ("Drop result: addedText=" + $addedText + " addedFiles=" + $addedFiles + " missingNamed=" + $missingWeComFiles.Count)
    if ($missingWeComFiles.Count -gt 0) {
        Render-Attachments
        Update-Placeholders
        Flash-DropCard
        $namesStr = ($missingWeComFiles.ToArray() -join '、')
        Show-Banner ("消息含企微未下载文件「" + $namesStr + "」：请先在企微里点开下载一次，再拖入或点「添加文件」选择。") $false
        return
    }
    if ($addedFiles -eq 0 -and [WeComQuickForward.ClipboardExtractor]::LooksLikeUndownloadedWeComMedia($weWorkRawBytes, $plainStr)) {
        Render-Attachments
        Update-Placeholders
        Show-Banner $script:S.undownloadedMediaHint $false
        return
    }
    if ($addedFiles -gt 0 -or $addedText -gt 0) {
        Render-Attachments
        Update-Placeholders
        Flash-DropCard
        Show-Banner ([string]::Format($script:S.dropNotice, $addedText, $addedFiles)) $true
    }
}

function Update-ModeUi {
    Update-BodyLayout
    $isFollow = [bool]$c.RbModeFollowup.IsChecked
    if ($isFollow) {
        $c.PanelNewConv.Visibility = 'Collapsed'
        $c.PanelFollowup.Visibility = 'Visible'
        $c.BtnSend.Content = $script:S.btnSendFollowup
        $c.BtnQuickLastConv.Visibility = 'Collapsed'
        if ($script:AllConversations.Count -eq 0 -and -not $script:LoadingHistory) {
            Load-ConversationsAsync
        } else {
            Apply-ConversationFilter
        }
    } else {
        $c.PanelNewConv.Visibility = 'Visible'
        $c.PanelFollowup.Visibility = 'Collapsed'
        $c.BtnSend.Content = $script:S.btnSendNew
        if ($script:Prefs -and $script:Prefs.lastConversationId) {
            $t = if ($script:Prefs.lastConversationTitle) { [string]$script:Prefs.lastConversationTitle } else { ([string]$script:Prefs.lastConversationId).Substring(0, 8) }
            $c.TxtQuickLastConv.Text = '继续上次 · ' + $t
            $c.BtnQuickLastConv.ToolTip = $t
            $c.BtnQuickLastConv.Visibility = 'Visible'
        } else {
            $c.BtnQuickLastConv.Visibility = 'Collapsed'
        }
    }
}

function Update-SelectedConvBanner {
    $sel = $c.LstConvs.SelectedItem
    if ($null -ne $sel) {
        $script:SelectedConvId = [string]$sel.id
        $stateTag = if ($sel.isRunning) { $script:S.runningTag } else { $script:S.idleTag }
        $c.TxtSelectedConvInfo.Text = '[' + $stateTag + '] ' + $sel.title
    } else {
        $script:SelectedConvId = ''
        $c.TxtSelectedConvInfo.Text = $script:S.errSelectConv
    }
}

function Apply-ConversationFilter {
    if ($script:LoadingHistory -or $script:ApplyingBootstrap) { return }
    $targetId = if ($script:QuickTarget) { $script:QuickTarget } elseif ($script:SelectedConvId) { $script:SelectedConvId } elseif ($script:Prefs) { [string]$script:Prefs.lastConversationId } else { '' }
    $q = $c.TxtSearchConv.Text.Trim().ToLowerInvariant()
    $projId = if ($c.CmbFilterProject.SelectedValue) { [string]$c.CmbFilterProject.SelectedValue } else { '' }

    $filtered = @()
    foreach ($item in $script:AllConversations) {
        if ($projId -and $item.projectId -ne $projId) { continue }
        if ($q) {
            $hay = ($item.title + ' ' + $item.summary + ' ' + $item.projectName + ' ' + $item.id).ToLowerInvariant()
            if (-not $hay.Contains($q)) { continue }
        }
        $filtered += $item
    }

    $c.LstConvs.ItemsSource = $filtered
    if ($filtered.Count -eq 0) {
        $c.TxtConvEmpty.Text = $script:S.convEmpty
        $c.TxtConvEmpty.Visibility = 'Visible'
        $c.LstConvs.SelectedItem = $null
    } else {
        $c.TxtConvEmpty.Visibility = 'Collapsed'
        $match = $null
        if ($targetId) {
            $match = $filtered | Where-Object { $_.id -eq $targetId } | Select-Object -First 1
        }
        if ($null -ne $match) {
            $c.LstConvs.SelectedItem = $match
            $c.LstConvs.ScrollIntoView($match)
        } elseif (-not $script:QuickTarget) {
            $c.LstConvs.SelectedIndex = 0
        }
    }
    if ($script:QuickTarget -and -not $c.LstConvs.SelectedItem) {
        Show-Banner '没有找到上次会话，请手动选择或勾选「含巡检」。'
    }
    $script:QuickTarget = ''
    Update-SelectedConvBanner
}

function Load-ConversationsAsync {
    if ($script:LoadingHistory -or $script:ApplyingBootstrap) { return }
    $script:LoadingHistory = $true
    $script:LoadIncludesAuto = [bool]$c.ChkIncludeAuto.IsChecked
    $c.LstConvs.Visibility = 'Hidden'
    $c.BtnRefreshConvs.IsEnabled = $false
    $c.TxtSelectedConvInfo.Text = ''
    $c.TxtConvEmpty.Text = $script:S.convLoading
    $c.TxtConvEmpty.Visibility = 'Visible'
    $inc = if ($c.ChkIncludeAuto.IsChecked) { '1' } else { '0' }
    Start-ApiAsync 'GET' ("/api/conversations?includeAuto=" + $inc) $null 10000 {
        param($res)
        $script:LoadingHistory = $false
        if ($script:LoadIncludesAuto -ne [bool]$c.ChkIncludeAuto.IsChecked) {
            Load-ConversationsAsync
            return
        }
        $c.LstConvs.Visibility = 'Visible'
        $c.BtnRefreshConvs.IsEnabled = $true
        if (-not $res.Ok -or -not $res.Data -or -not $res.Data.ok) {
            $script:AllConversations = @()
            $c.LstConvs.ItemsSource = $null
            $c.TxtConvEmpty.Text = $res.Error
            $c.TxtConvEmpty.Visibility = 'Visible'
            return
        }
        $rows = @()
        foreach ($cv in @($res.Data.conversations)) {
            $tDisp = if ($cv.isLastUsed) { '[' + $script:S.lastUsedTag + '] ' + $cv.title } else { [string]$cv.title }
            $rows += [pscustomobject]@{
                id = [string]$cv.id
                title = [string]$cv.title
                titleDisplay = $tDisp
                summary = [string]$cv.summary
                projectId = [string]$cv.projectId
                projectName = [string]$cv.projectName
                updateTimeShort = [string]$cv.updateTimeShort
                metaDisplay = ([string]$cv.projectName) + ' · ' + ([string]$cv.updateTimeShort)
                isRunning = [bool]$cv.isRunning
                isLastUsed = [bool]$cv.isLastUsed
                statusColor = if ($cv.isRunning) { '#3B82F6' } else { '#19C37D' }
            }
        }
        $script:AllConversations = $rows
        Apply-ConversationFilter
    }
}

function Apply-Bootstrap([object]$data) {
    if ($null -eq $data) { return }
    $script:ApplyingBootstrap = $true
    $script:Bootstrap = $data
    $script:Prefs = $data.prefs

    $bc = New-Object System.Windows.Media.BrushConverter
    if ($data.connected) {
        if ($data.isNativeSidecar) {
            $c.StatusDot.Fill = $bc.ConvertFromString('#19C37D')
            $c.StatusText.Text = $script:S.statusConnected
        } else {
            $c.StatusDot.Fill = $bc.ConvertFromString('#3B82F6')
            $c.StatusText.Text = $script:S.statusBridge
        }
    } else {
        $c.StatusDot.Fill = $bc.ConvertFromString('#EF4444')
        $c.StatusText.Text = $script:S.statusDisconnected
    }

    $projList = @($data.projects)
    $c.CmbProject.ItemsSource = $projList
    if ($script:Prefs.lastProjectId) {
        $c.CmbProject.SelectedValue = [string]$script:Prefs.lastProjectId
    }
    if ($null -eq $c.CmbProject.SelectedItem -and $projList.Count -gt 0) {
        $c.CmbProject.SelectedIndex = 0
    }

    $filterProjs = @([pscustomobject]@{ id = ''; name = $script:S.allProjects })
    foreach ($p in $projList) { $filterProjs += $p }
    $prevFilter = if ($c.CmbFilterProject.SelectedValue) { [string]$c.CmbFilterProject.SelectedValue } else { '' }
    $c.CmbFilterProject.ItemsSource = $filterProjs
    $c.CmbFilterProject.SelectedValue = $prevFilter
    if ($null -eq $c.CmbFilterProject.SelectedItem) { $c.CmbFilterProject.SelectedIndex = 0 }

    $modelsNew = @($data.models)
    $c.CmbModelNew.ItemsSource = $modelsNew
    $c.CmbModelNew.SelectedValue = [string]$script:Prefs.lastModel
    if ($null -eq $c.CmbModelNew.SelectedItem -and $modelsNew.Count -gt 0) {
        $c.CmbModelNew.SelectedIndex = 0
    }

    $modelsFollow = @([pscustomobject]@{ id = ''; label = $script:S.keepConvModel })
    foreach ($m in $modelsNew) {
        if ($m.id) { $modelsFollow += $m }
    }
    $c.CmbModelFollowup.ItemsSource = $modelsFollow
    $c.CmbModelFollowup.SelectedValue = [string]$script:Prefs.lastFollowupModel
    if ($null -eq $c.CmbModelFollowup.SelectedItem) { $c.CmbModelFollowup.SelectedIndex = 0 }

    $c.ChkBringFront.IsChecked = [bool]$script:Prefs.bringAgyToFront
    $c.ChkIncludeAuto.IsChecked = [bool]$script:Prefs.includeAutoConvs

    if ($script:Prefs.hotkey) { $script:HotkeyMain = [string]$script:Prefs.hotkey }
    if ($null -ne $script:Prefs.appendHotkey) { $script:HotkeyAppend = [string]$script:Prefs.appendHotkey }
    Update-TrayMenuLabels
    $script:ApplyingBootstrap = $false
    Update-ModeUi
}

function Refresh-BootstrapAsync([scriptblock]$after) {
    Start-ApiAsync 'GET' '/api/bootstrap' $null 8000 {
        param($res)
        if ($res.Ok -and $res.Data -and $res.Data.ok) {
            Apply-Bootstrap $res.Data
        }
        if ($after) { & $after }
    }.GetNewClosure()
}

function Position-WindowDockedRight {
    $wa = [WeComQuickForward.WindowHelper]::GetActiveScreenWorkingArea()
    $src = [System.Windows.PresentationSource]::FromVisual($script:Win)
    $dpiX = 1.0
    $dpiY = 1.0
    if ($src -and $src.CompositionTarget) {
        $dpiX = $src.CompositionTarget.TransformToDevice.M11
        $dpiY = $src.CompositionTarget.TransformToDevice.M22
    }
    $waLeft = $wa.Left / $dpiX
    $waTop = $wa.Top / $dpiY
    $waW = $wa.Width / $dpiX
    $waH = $wa.Height / $dpiY

    $targetH = [Math]::Min(820, [Math]::Max(580, $waH - 48))
    $script:Win.Height = $targetH
    $script:Win.Left = [Math]::Max($waLeft + 10, $waLeft + $waW - $script:Win.Width - 16)
    $script:Win.Top = [Math]::Max($waTop + 12, $waTop + ($waH - $script:Win.Height) / 2)
    $script:PositionedOnce = $true
}

function Hide-Popup {
    Show-Banner ''
    $script:ClipDebounceTimer.Stop()
    $script:Win.Hide()
    Sync-ClipboardListenerState
}

function Open-Popup([bool]$appendMode) {
    if ($script:IsSending -or $script:SettingsOpen) { return }
    Show-Banner '' $false
    $wasVisible = $script:Win.IsVisible
    if ($script:Win.WindowState -eq 'Minimized') { $script:Win.WindowState = 'Normal' }
    if ($appendMode) {
        Capture-ClipboardToUi $true
    } elseif (-not $wasVisible) {
        # Repeated hotkeys while editing only refocus the existing draft.
        $c.BodyScroll.ScrollToTop()
        Clear-Draft
        # Snapshot current clipboard fingerprint so only NEW copies made after opening are auto-appended
        $curSnap = [WeComQuickForward.ClipboardExtractor]::Capture($script:AttachDir)
        $script:LastClipFingerprint = [WeComQuickForward.ClipboardExtractor]::ComputeSnapshotFingerprint($curSnap)
    }

    Update-Placeholders
    Update-WatchAndPinButtons
    if (-not $wasVisible) {
        $script:Win.Show()
        if (-not $script:PositionedOnce) {
            Position-WindowDockedRight
        }
    }
    Sync-ClipboardListenerState

    $script:Win.Activate() | Out-Null
    $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper($script:Win)).Handle
    [WeComQuickForward.WindowHelper]::ForceWindowForeground($hwnd)

    if (-not $wasVisible) {
        Refresh-BootstrapAsync {
            if ($c.RbModeFollowup.IsChecked -and $script:AllConversations.Count) { Load-ConversationsAsync }
        }
    }

    $c.TxtInstruction.Focus() | Out-Null
    if (-not $wasVisible) { $c.BodyScroll.ScrollToTop() }
}

function Submit-Forward {
    if ($script:IsSending) { return }
    Show-Banner '' $false

    $isFollow = [bool]$c.RbModeFollowup.IsChecked
    $mode = if ($isFollow) { 'followup' } else { 'new' }
    $inst = $c.TxtInstruction.Text.Trim()
    $msgs = $c.TxtMessages.Text.Trim()
    $atts = $script:Attachments.ToArray()

    if (-not $inst -and -not $msgs -and $atts.Count -eq 0) {
        Show-Banner $script:S.errEmptyContent $false
        return
    }

    $convId = ''
    $convTitle = ''
    if ($isFollow) {
        if ($script:LoadingHistory) { Show-Banner '正在刷新历史会话，请稍候。' $true; return }
        $sel = $c.LstConvs.SelectedItem
        if ($null -eq $sel) {
            Show-Banner $script:S.errSelectConv $false
            return
        }
        $convId = [string]$sel.id
        $convTitle = [string]$sel.title
    }

    $payload = @{
        mode = $mode
        instruction = $inst
        messagesText = $msgs
        attachments = $atts
        projectId = if ($c.CmbProject.SelectedValue) { [string]$c.CmbProject.SelectedValue } else { '' }
        model = if ($isFollow) {
            if ($c.CmbModelFollowup.SelectedValue) { [string]$c.CmbModelFollowup.SelectedValue } else { '' }
        } else {
            if ($c.CmbModelNew.SelectedValue) { [string]$c.CmbModelNew.SelectedValue } else { '' }
        }
        title = $c.TxtCustomTitle.Text.Trim()
        conversationId = $convId
        conversationTitle = $convTitle
        bringAgyToFront = [bool]$c.ChkBringFront.IsChecked
    }

    $script:IsSending = $true
    $script:ClipDebounceTimer.Stop()
    Sync-ClipboardListenerState
    $c.Body.IsEnabled = $false
    $script:Win.AllowDrop = $false
    $c.BtnSettings.IsEnabled = $false
    $c.BtnSend.IsEnabled = $false
    $c.ChkBringFront.IsEnabled = $false
    $c.BtnSend.Content = $script:S.btnSending

    Start-ApiAsync 'POST' '/api/send' $payload 28000 {
        param($res)
        $script:IsSending = $false
        $c.BtnSend.IsEnabled = $true
        $c.ChkBringFront.IsEnabled = $true
        $c.Body.IsEnabled = $true
        $script:Win.AllowDrop = $true
        $c.BtnSettings.IsEnabled = $true
        $c.BtnSend.Content = if ($c.RbModeFollowup.IsChecked) { $script:S.btnSendFollowup } else { $script:S.btnSendNew }

        if (-not $res.Ok -or -not $res.Data -or -not $res.Data.ok) {
            if (-not $script:Win.IsVisible) { $script:Win.Show() }
            Sync-ClipboardListenerState
            Show-Banner $res.Error $false
            return
        }

        $d = $res.Data
        if ($script:Prefs) {
            $script:Prefs.lastConversationId = [string]$d.conversationId
            $script:Prefs.lastConversationTitle = [string]$d.title
        }

        $c.TxtMessages.Text = ''
        $c.TxtInstruction.Text = ''
        $c.TxtCustomTitle.Text = ''
        $script:Attachments.Clear()
        Render-Attachments
        Hide-Popup

        if ($d.mode -eq 'followup') {
            Show-TrayToast $script:S.toastFollowupOkTitle ([string]$d.title) 'Info'
        } else {
            Show-TrayToast $script:S.toastNewOkTitle ([string]$d.title) 'Info'
        }

        if ([bool]$c.ChkBringFront.IsChecked) {
            [WeComQuickForward.WindowHelper]::BringAntigravityToFront() | Out-Null
        }
    }
}

function Register-Hotkeys([bool]$showAlertOnFail) {
    $script:HotkeyWin.UnregisterAll()
    $ok1 = $script:HotkeyWin.RegisterSpec(1, $script:HotkeyMain)
    $ok2 = $script:HotkeyWin.RegisterSpec(2, $script:HotkeyAppend)
    Write-UiLog ("Hotkeys registered: main=" + $script:HotkeyMain + "(" + $ok1 + ") append=" + $script:HotkeyAppend + "(" + $ok2 + ")")
    if (-not $ok1 -and $showAlertOnFail) {
        Show-TrayToast $script:S.toastHotkeyFailTitle ([string]::Format($script:S.toastHotkeyFailBody, $script:HotkeyMain)) 'Warning'
    }
    return [pscustomobject]@{ MainOk = $ok1; AppendOk = $ok2 }
}

function Open-SettingsDialog {
    if ($script:SettingsOpen -or $script:IsSending) { return }
    $swin = Import-UiWindow 'settings_window.xaml'
    if ($script:Win.IsVisible) { $swin.Owner = $script:Win }

    $txtMain = $swin.FindName('TxtHotkeyMain')
    $txtApp = $swin.FindName('TxtHotkeyAppend')
    $txtNewInst = $swin.FindName('TxtDefaultNewInst')
    $txtFolInst = $swin.FindName('TxtDefaultFollowInst')
    $txtErr = $swin.FindName('TxtSettingsErr')
    $btnSave = $swin.FindName('BtnSettingsSave')
    if (-not $swin.Owner) { $swin.WindowStartupLocation = 'CenterScreen' }

    $txtMain.Text = $script:HotkeyMain
    $txtApp.Text = $script:HotkeyAppend
    if ($script:Prefs) {
        $txtNewInst.Text = [string]$script:Prefs.defaultNewInstruction
        $txtFolInst.Text = [string]$script:Prefs.defaultFollowupInstruction
    }

    $btnSave.Add_Click({
        $newMain = $txtMain.Text.Trim()
        $newApp = $txtApp.Text.Trim()
        $m = [uint32]0; $v = [uint32]0
        if (-not [WeComQuickForward.HotkeyWindow]::TryParseSpec($newMain, [ref]$m, [ref]$v)) {
            $txtErr.Text = '打开窗口的快捷键格式有误，例如 Ctrl+Alt+G。'
            $txtErr.Visibility = 'Visible'
            return
        }
        $mainMods = $m
        $mainKey = $v
        if ($newApp -and -not [WeComQuickForward.HotkeyWindow]::TryParseSpec($newApp, [ref]$m, [ref]$v)) {
            $txtErr.Text = '追加快捷键格式有误，例如 Ctrl+Alt+Shift+G。'
            $txtErr.Visibility = 'Visible'
            return
        }
        if ($newApp -and $m -eq $mainMods -and $v -eq $mainKey) {
            $txtErr.Text = '两个快捷键不能相同，请修改其中一个。'
            $txtErr.Visibility = 'Visible'
            return
        }
        $oldMain = $script:HotkeyMain
        $oldApp = $script:HotkeyAppend
        $script:HotkeyMain = $newMain
        $script:HotkeyAppend = $newApp
        $reg = Register-Hotkeys $false
        if (-not $reg.MainOk -or ($newApp -and -not $reg.AppendOk)) {
            $script:HotkeyMain = $oldMain
            $script:HotkeyAppend = $oldApp
            Register-Hotkeys $false | Out-Null
            $failedKey = if (-not $reg.MainOk) { $newMain } else { $newApp }
            $txtErr.Text = [string]::Format($script:S.toastHotkeyFailBody, $failedKey)
            $txtErr.Visibility = 'Visible'
            return
        }
        $saveRes = Invoke-ApiSync 'POST' '/api/prefs' @{
            hotkey = $newMain
            appendHotkey = $newApp
            defaultNewInstruction = $txtNewInst.Text.Trim()
            defaultFollowupInstruction = $txtFolInst.Text.Trim()
        } 8000
        if ($saveRes.Ok -and $saveRes.Data -and $saveRes.Data.prefs) {
            $script:Prefs = $saveRes.Data.prefs
        } else {
            $script:HotkeyMain = $oldMain
            $script:HotkeyAppend = $oldApp
            Register-Hotkeys $false | Out-Null
            $txtErr.Text = '设置未保存，请检查插件连接后重试。'
            $txtErr.Visibility = 'Visible'
            return
        }
        Update-TrayMenuLabels
        $swin.Close()
    })

    $script:SettingsOpen = $true
    $script:ClipDebounceTimer.Stop()
    Sync-ClipboardListenerState
    try { $swin.ShowDialog() | Out-Null }
    finally {
        $script:SettingsOpen = $false
        Sync-ClipboardListenerState
    }
}

# Build Preset Chips
$chipStyle = $script:Win.FindResource('ChipButton')
foreach ($preset in @($script:S.presets)) {
    $pLabel = [string]$preset.label
    $pText = [string]$preset.text
    $btn = New-Object System.Windows.Controls.Button
    $btn.Content = $pLabel
    $btn.Style = $chipStyle
    $btn.ToolTip = $pText
    $btn.Tag = $pText
    $btn.Add_Click({
        param($sender,$eventArgs)
        $editor = $c.TxtInstruction
        $presetText = [string]$sender.Tag
        $current = $editor.Text.TrimEnd()
        $isPreset = $current -in $script:S.presets.text
        if (-not $current -or $isPreset) {
            $editor.Text = $presetText
        } elseif (-not $current.Contains($presetText)) {
            $editor.AppendText([Environment]::NewLine + $presetText)
        }
        $editor.Focus() | Out-Null
        $editor.CaretIndex = $editor.Text.Length
        $editor.ScrollToEnd()
    })
    $c.PanelPresets.Children.Add($btn) | Out-Null
}

# Wire up Window events
$c.BodyHost.Add_SizeChanged({ Update-BodyLayout })
$c.TxtMessages.Add_SizeChanged({
    $c.EmptyIcon.Visibility = if ($c.TxtMessages.ActualHeight -ge 142) { 'Visible' } else { 'Collapsed' }
})
$c.TxtMessages.Add_GotKeyboardFocus({ Update-Placeholders })
$c.TxtMessages.Add_LostKeyboardFocus({ Update-Placeholders })
$c.BtnClearSearch.Add_Click({ $c.TxtSearchConv.Clear(); $c.TxtSearchConv.Focus() | Out-Null })
$c.BtnDismiss.Add_Click({ Show-Banner '' })
$c.BtnUndo.Add_Click({
    $old = $script:PendingClear
    if ($null -eq $old) { return }
    if ($old.Mode -eq 'replace') {
        $c.TxtMessages.Text = [string]$old.Text
        Update-CaptureStats
        Show-Banner ''
        return
    }
    $current = $c.TxtMessages.Text
    if ($old.Text) {
        $c.TxtMessages.Text = if ($current) { $old.Text + [Environment]::NewLine + '---' + [Environment]::NewLine + $current } else { $old.Text }
    }
    foreach ($path in $old.Files) { Add-AttachmentUnique $path | Out-Null }
    Render-Attachments
    Show-Banner ''
})
$script:Win.Add_StateChanged({
    Sync-ClipboardListenerState
})
$script:Win.Add_Closing({
    param($s, $e)
    if (-not $script:IsShuttingDown) {
        $e.Cancel = $true
        Hide-Popup
    }
})

$script:Win.Add_PreviewKeyDown({
    param($s, $e)
    if ($e.Key -eq [System.Windows.Input.Key]::Escape) {
        if ($c.CmbProject.IsDropDownOpen -or $c.CmbModelNew.IsDropDownOpen -or $c.CmbFilterProject.IsDropDownOpen -or $c.CmbModelFollowup.IsDropDownOpen) { return }
        if ($c.TxtSearchConv.IsKeyboardFocused -and $c.TxtSearchConv.Text) {
            $c.TxtSearchConv.Clear()
            $e.Handled = $true
            return
        }
        $e.Handled = $true
        Hide-Popup
    }
})

$script:Win.Add_PreviewDragEnter({
    param($s, $e)
    $c.DropOverlay.Visibility = 'Visible'
    $e.Effects = [System.Windows.DragDropEffects]::Copy
    $e.Handled = $true
})

$script:Win.Add_PreviewDragOver({
    param($s, $e)
    $c.DropOverlay.Visibility = 'Visible'
    $e.Effects = [System.Windows.DragDropEffects]::Copy
    $e.Handled = $true
})

$script:Win.Add_PreviewDragLeave({
    param($s, $e)
    $pos = $e.GetPosition($script:Win)
    if ($pos.X -le 2 -or $pos.Y -le 2 -or $pos.X -ge ($script:Win.ActualWidth - 2) -or $pos.Y -ge ($script:Win.ActualHeight - 2)) {
        $c.DropOverlay.Visibility = 'Collapsed'
    }
})

$script:Win.Add_PreviewDrop({
    param($s, $e)
    $c.DropOverlay.Visibility = 'Collapsed'
    Handle-DropData $e.Data
    $e.Handled = $true
})

$c.TxtCustomTitle.Add_TextChanged({ Update-Placeholders })
$c.TxtMessages.Add_TextChanged({ Update-Placeholders; Update-CaptureStats })
$c.TxtInstruction.Add_TextChanged({ Update-Placeholders })
$c.TxtSearchConv.Add_TextChanged({ Update-Placeholders; Apply-ConversationFilter })

$c.TxtMessages.Add_PreviewKeyDown({
    param($s, $e)
    $mods = [System.Windows.Input.Keyboard]::Modifiers
    if ($e.Key -eq [System.Windows.Input.Key]::V -and ($mods -band [System.Windows.Input.ModifierKeys]::Control)) {
        $snap = [WeComQuickForward.ClipboardExtractor]::Capture($script:AttachDir)
        if ($snap.Files.Count -gt 0) {
            foreach ($f in $snap.Files) { Add-AttachmentUnique $f | Out-Null }
            Render-Attachments
            if ([string]::IsNullOrWhiteSpace($snap.Text)) {
                $e.Handled = $true
            }
        }
    }
})

$c.TxtInstruction.Add_PreviewKeyDown({
    param($s, $e)
    if ($e.Key -eq [System.Windows.Input.Key]::Enter) {
        $mods = [System.Windows.Input.Keyboard]::Modifiers
        if (-not ($mods -band [System.Windows.Input.ModifierKeys]::Shift)) {
            $e.Handled = $true
            Submit-Forward
        }
    }
})

$c.RbModeNew.Add_Checked({ Update-ModeUi })
$c.RbModeFollowup.Add_Checked({ Update-ModeUi })
$c.BtnQuickLastConv.Add_Click({
    $c.TxtSearchConv.Clear()
    $c.CmbFilterProject.SelectedIndex = 0
    $script:QuickTarget = [string]$script:Prefs.lastConversationId
    $c.RbModeFollowup.IsChecked = $true
    $c.TxtInstruction.Focus() | Out-Null
})
$c.TxtSearchConv.Add_PreviewKeyDown({
    param($sender,$e)
    if ($e.Key -eq 'Down' -and $c.LstConvs.Items.Count) {
        $e.Handled = $true
        $c.LstConvs.Focus() | Out-Null
    }
    if ($e.Key -eq 'Enter' -and $c.LstConvs.SelectedItem) {
        $e.Handled = $true
        $c.TxtInstruction.Focus() | Out-Null
    }
})
$c.LstConvs.Add_PreviewKeyDown({
    param($sender,$e)
    if ($e.Key -eq 'Enter' -and $c.LstConvs.SelectedItem) {
        $e.Handled = $true
        $c.TxtInstruction.Focus() | Out-Null
    }
})

$c.CmbFilterProject.Add_SelectionChanged({ Apply-ConversationFilter })
$c.ChkIncludeAuto.Add_Checked({ Load-ConversationsAsync })
$c.ChkIncludeAuto.Add_Unchecked({ Load-ConversationsAsync })
$c.BtnRefreshConvs.Add_Click({ Load-ConversationsAsync })
$c.LstConvs.Add_SelectionChanged({ Update-SelectedConvBanner })
$c.LstConvs.Add_MouseDoubleClick({ $c.TxtInstruction.Focus() | Out-Null })

$c.BtnAutoWatch.Add_Click({
    $script:AutoWatchEnabled = [bool]$c.BtnAutoWatch.IsChecked
    if ($script:AutoWatchEnabled) {
        $curSnap = [WeComQuickForward.ClipboardExtractor]::Capture($script:AttachDir)
        $script:LastClipFingerprint = [WeComQuickForward.ClipboardExtractor]::ComputeSnapshotFingerprint($curSnap)
    }
    Update-WatchAndPinButtons
    Sync-ClipboardListenerState
})

$c.BtnPinTop.Add_Click({
    $script:Win.Topmost = -not $script:Win.Topmost
    Update-WatchAndPinButtons
})

$c.BtnStripSenders.Add_Click({
    $orig = $c.TxtMessages.Text
    if ([string]::IsNullOrWhiteSpace($orig)) { return }
    $removed = 0
    $cleaned = [WeComQuickForward.WeComMessageCleaner]::StripAllSenders($orig, [ref]$removed)
    if ($removed -le 0) {
        Show-Banner '未检测到企微发送人与时间行。' $true
        return
    }
    $script:PendingClear = @{ Mode = 'replace'; Text = $orig; Files = @() }
    $c.TxtMessages.Text = $cleaned
    Update-CaptureStats
    Show-Banner ('已洗掉 ' + $removed + ' 条发送人/时间行') $true $true
})
$c.BtnAppendClip.Add_Click({ Capture-ClipboardToUi $true })
$c.BtnSettings.Add_Click({ Open-SettingsDialog })
$c.BtnClearCapture.Add_Click({
    $script:PendingClear = @{ Mode = 'clear'; Text = $c.TxtMessages.Text; Files = $script:Attachments.ToArray() }
    $c.TxtMessages.Text = ''
    $script:Attachments.Clear()
    $script:LastClipFingerprint = ''
    Render-Attachments
    Update-Placeholders
    Show-Banner '已清空消息和附件' $true $true
})
$c.BtnAddFile.Add_Click({
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Multiselect = $true
    if ($dlg.ShowDialog($script:Win) -eq $true) {
        foreach ($f in $dlg.FileNames) {
            $norm = [WeComQuickForward.ClipboardExtractor]::NormalizeAttachedFile($f, $script:AttachDir)
            Add-AttachmentUnique $norm | Out-Null
        }
        Render-Attachments
    }
})
$c.BtnCancel.Add_Click({ Hide-Popup })
$c.BtnSend.Add_Click({ Submit-Forward })

# Setup Tray Icon & Context Menu
$script:NotifyIcon = New-Object System.Windows.Forms.NotifyIcon
$script:NotifyIcon.Icon = [WeComQuickForward.IconFactory]::CreateTrayIcon()
$script:NotifyIcon.Text = $script:S.trayTooltip
$script:NotifyIcon.Visible = $true

$script:TrayMenu = New-Object System.Windows.Forms.ContextMenuStrip
$script:MiOpen = $script:TrayMenu.Items.Add($script:S.menuOpen)
$script:MiAppend = $script:TrayMenu.Items.Add($script:S.menuAppend)
$script:TrayMenu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null
$script:MiSettings = $script:TrayMenu.Items.Add($script:S.menuSettings)
$script:MiAttach = $script:TrayMenu.Items.Add($script:S.menuOpenAttach)
$script:MiLog = $script:TrayMenu.Items.Add($script:S.menuOpenLog)
$script:MiRefresh = $script:TrayMenu.Items.Add($script:S.menuRefresh)
$script:TrayMenu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator)) | Out-Null
$script:MiExit = $script:TrayMenu.Items.Add($script:S.menuExit)
$script:NotifyIcon.ContextMenuStrip = $script:TrayMenu

function Update-TrayMenuLabels {
    $script:MiOpen.Text = $script:S.menuOpen + ' (' + $script:HotkeyMain + ')'
    $script:MiAppend.Text = if ($script:HotkeyAppend) { $script:S.menuAppend + ' (' + $script:HotkeyAppend + ')' } else { $script:S.menuAppend }
    $tip = $script:S.trayTooltip + ' [' + $script:HotkeyMain + ']'
    $script:NotifyIcon.Text = $tip.Substring(0, [Math]::Min(63, $tip.Length))
}

$script:MiOpen.Add_Click({ Open-Popup $false })
$script:MiAppend.Add_Click({ Open-Popup $true })
$script:MiSettings.Add_Click({ Open-SettingsDialog })
$script:MiAttach.Add_Click({ Start-Process explorer.exe $script:AttachDir })
$script:MiLog.Add_Click({ if (Test-Path $script:LogPath) { Start-Process notepad.exe $script:LogPath } })
$script:MiRefresh.Add_Click({ Refresh-BootstrapAsync $null })
$script:MiExit.Add_Click({
    $script:ExitCode = 42
    Shutdown-App
})
$script:NotifyIcon.Add_MouseClick({
    param($s, $e)
    if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
        Open-Popup $false
    }
})

# Timers for card flash and 180ms clipboard auto-receive debounce
$script:CardFlashTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:CardFlashTimer.Interval = [TimeSpan]::FromMilliseconds(600)
$script:CardFlashTimer.Add_Tick({
    $script:CardFlashTimer.Stop()
    $c.DropCard.ClearValue([Windows.Controls.Border]::BorderBrushProperty)
})

$script:ClipDebounceTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:ClipDebounceTimer.Interval = [TimeSpan]::FromMilliseconds(180)
$script:ClipDebounceTimer.Add_Tick({
    $script:ClipDebounceTimer.Stop()
    if ($script:IsSending -or $script:SettingsOpen -or -not $script:Win.IsVisible -or ($script:Win.WindowState -eq 'Minimized') -or -not $script:AutoWatchEnabled) { return }
    # Ignore copies initiated while user is editing inside our own window
    if ($script:Win.IsActive) { return }
    # Strictly ignore copies from non-WeCom applications (e.g. IDE, browser, terminal, password managers)
    if (-not [WeComQuickForward.WindowHelper]::IsClipboardFromWeCom()) { return }
    try {
        $snap = [WeComQuickForward.ClipboardExtractor]::Capture($script:AttachDir)
        if (-not $snap.HasContent) { return }
        $fp = [WeComQuickForward.ClipboardExtractor]::ComputeSnapshotFingerprint($snap)
        if ($fp -and $fp -eq $script:LastClipFingerprint) { return }
        $script:LastClipFingerprint = $fp
        $r = Append-SnapshotToDraft $snap
        if ($r.AddedText -gt 0 -or $r.AddedFiles -gt 0) {
            # The count and border flash already confirm the copy without resizing the editor.
            Write-UiLog ("Live-captured clip: text=" + $r.AddedText + " files=" + $r.AddedFiles)
        }
    } catch {
        Write-UiLog ("Live-capture error: " + $_.Exception.Message)
    }
})

# Setup Global Hotkey & Clipboard Listener Window
$script:HotkeyWin = New-Object WeComQuickForward.HotkeyWindow
$script:HotkeyWin.Add_HotkeyPressed({
    param($id)
    if ($id -eq 1) {
        Open-Popup $false
    } elseif ($id -eq 2) {
        Open-Popup $true
    }
})
$script:HotkeyWin.Add_ClipboardUpdated({
    if ($script:Win.IsVisible -and $script:AutoWatchEnabled) {
        $script:ClipDebounceTimer.Stop()
        $script:ClipDebounceTimer.Start()
    }
})

# Setup Named Signal Events for single-instance show & graceful shutdown
$script:EvtShow = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::AutoReset, 'Local\WeComQuickForward_ShowPopup')
$script:EvtStop = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::AutoReset, 'Local\WeComQuickForward_Shutdown')

function Shutdown-App {
    if ($script:IsShuttingDown) { return }
    $script:IsShuttingDown = $true
    try { $script:NoticeTimer.Stop() } catch {}
    try { $script:SignalTimer.Stop() } catch {}
    try { $script:HealthTimer.Stop() } catch {}
    try { $script:ClipDebounceTimer.Stop() } catch {}
    try { $script:CardFlashTimer.Stop() } catch {}
    try { $script:HotkeyWin.Dispose() } catch {}
    try { $script:NotifyIcon.Visible = $false; $script:NotifyIcon.Dispose() } catch {}
    try { $script:EvtShow.Dispose() } catch {}
    try { $script:EvtStop.Dispose() } catch {}
    try { $script:Win.Close() } catch {}
    try { [System.Windows.Application]::Current.Shutdown($script:ExitCode) } catch {}
}

$script:SignalTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:SignalTimer.Interval = [TimeSpan]::FromMilliseconds(200)
$script:SignalTimer.Add_Tick({
    try {
        if ($script:EvtStop.WaitOne(0)) {
            $script:ExitCode = 0
            Shutdown-App
            return
        }
        if ($script:EvtShow.WaitOne(0)) {
            Open-Popup $false
        }
    } catch {}
})
$script:SignalTimer.Start()

$script:HealthFailCount = 0
$script:HealthTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:HealthTimer.Interval = [TimeSpan]::FromSeconds(15)
$script:HealthTimer.Add_Tick({
    Start-ApiAsync 'GET' '/api/ping' $null 3000 {
        param($res)
        if ($res.Ok) {
            $script:HealthFailCount = 0
        } else {
            $script:HealthFailCount += 1
            if ($script:HealthFailCount -ge 2) {
                Write-UiLog 'Backend server unreachable; shutting down tray UI.'
                $script:ExitCode = 0
                Shutdown-App
            }
        }
    }
})
$script:HealthTimer.Start()

# Initial bootstrap sync
$bootRes = Invoke-ApiSync 'GET' '/api/bootstrap' $null 8000
if ($bootRes.Ok -and $bootRes.Data -and $bootRes.Data.ok) {
    Apply-Bootstrap $bootRes.Data
}
Update-WatchAndPinButtons
$reg = Register-Hotkeys $true
Update-TrayMenuLabels
if ($reg.MainOk) {
    Show-TrayToast $script:S.toastStartedTitle ([string]::Format($script:S.toastStartedBody, $script:HotkeyMain)) 'Info'
}

Write-UiLog 'Tray UI ready.'
$app = [System.Windows.Application]::Current
if ($null -eq $app) {
    $app = New-Object System.Windows.Application
}
$app.ShutdownMode = [System.Windows.ShutdownMode]::OnExplicitShutdown
$app.Run() | Out-Null
[Environment]::Exit($script:ExitCode)


