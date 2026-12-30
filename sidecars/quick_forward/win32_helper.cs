using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Net;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;

namespace WeComQuickForward {
    public class HotkeyWindow : NativeWindow, IDisposable {
        private const int WM_HOTKEY = 0x0312;
        private const int WM_CLIPBOARDUPDATE = 0x031D;
        private const uint MOD_ALT = 0x0001;
        private const uint MOD_CONTROL = 0x0002;
        private const uint MOD_SHIFT = 0x0004;
        private const uint MOD_WIN = 0x0008;
        private const uint MOD_NOREPEAT = 0x4000;

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool UnregisterHotKey(IntPtr hWnd, int id);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool AddClipboardFormatListener(IntPtr hwnd);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool RemoveClipboardFormatListener(IntPtr hwnd);

        private readonly List<int> registeredIds = new List<int>();
        private bool clipboardListening = false;
        public event Action<int> HotkeyPressed;
        public event Action ClipboardUpdated;

        public HotkeyWindow() {
            CreateHandle(new CreateParams());
        }

        public static bool TryParseSpec(string spec, out uint modifiers, out uint vk) {
            modifiers = 0;
            vk = 0;
            if (string.IsNullOrWhiteSpace(spec)) return false;

            string[] parts = spec.Split(new[] { '+' }, StringSplitOptions.RemoveEmptyEntries);
            string keyPart = null;
            foreach (string raw in parts) {
                string p = raw.Trim().ToLowerInvariant();
                if (p == "ctrl" || p == "control") {
                    modifiers |= MOD_CONTROL;
                } else if (p == "alt") {
                    modifiers |= MOD_ALT;
                } else if (p == "shift") {
                    modifiers |= MOD_SHIFT;
                } else if (p == "win" || p == "meta") {
                    modifiers |= MOD_WIN;
                } else {
                    keyPart = raw.Trim();
                }
            }
            if (string.IsNullOrEmpty(keyPart)) return false;

            if (keyPart.Length == 1) {
                char ch = char.ToUpperInvariant(keyPart[0]);
                if ((ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9')) {
                    vk = (uint)ch;
                    return true;
                }
            }

            Keys parsed;
            if (Enum.TryParse<Keys>(keyPart, true, out parsed) && parsed != Keys.None) {
                vk = (uint)(parsed & Keys.KeyCode);
                return vk != 0;
            }
            return false;
        }

        public bool RegisterSpec(int id, string spec) {
            uint mod, vk;
            if (!TryParseSpec(spec, out mod, out vk)) return false;
            UnregisterHotKey(this.Handle, id);
            registeredIds.Remove(id);
            bool ok = RegisterHotKey(this.Handle, id, mod | MOD_NOREPEAT, vk);
            if (ok) {
                registeredIds.Add(id);
            }
            return ok;
        }

        public void UnregisterAll() {
            foreach (int id in registeredIds.ToArray()) {
                try { UnregisterHotKey(this.Handle, id); } catch { }
            }
            registeredIds.Clear();
        }

        public bool SetClipboardWatch(bool enabled) {
            if (enabled == clipboardListening) return true;
            if (enabled) {
                clipboardListening = AddClipboardFormatListener(this.Handle);
                return clipboardListening;
            } else {
                try { RemoveClipboardFormatListener(this.Handle); } catch { }
                clipboardListening = false;
                return true;
            }
        }

        protected override void WndProc(ref Message m) {
            if (m.Msg == WM_HOTKEY) {
                int id = m.WParam.ToInt32();
                Action<int> handler = HotkeyPressed;
                if (handler != null) {
                    handler(id);
                }
            } else if (m.Msg == WM_CLIPBOARDUPDATE && clipboardListening) {
                Action handler = ClipboardUpdated;
                if (handler != null) {
                    handler();
                }
            }
            base.WndProc(ref m);
        }

        public void Dispose() {
            SetClipboardWatch(false);
            UnregisterAll();
            try { DestroyHandle(); } catch { }
        }
    }

    public class ClipboardSnapshot {
        public string Text { get; set; }
        public List<string> Files { get; set; }
        public bool HasContent {
            get {
                return !string.IsNullOrWhiteSpace(Text) || (Files != null && Files.Count > 0);
            }
        }
        public ClipboardSnapshot() {
            Text = "";
            Files = new List<string>();
        }
    }

    public static class ClipboardExtractor {
        [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern uint RegisterClipboardFormat(string lpszFormat);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool OpenClipboard(IntPtr hWndNewOwner);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool CloseClipboard();

        [DllImport("user32.dll", SetLastError = true)]
        private static extern IntPtr GetClipboardData(uint uFormat);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr GlobalLock(IntPtr hMem);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GlobalUnlock(IntPtr hMem);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern UIntPtr GlobalSize(IntPtr hMem);

        private static readonly Regex ImgSrcRegex = new Regex(
            @"<img\b[^>]*?\bsrc\s*=\s*[""']([^""']+)[""']",
            RegexOptions.IgnoreCase | RegexOptions.Compiled
        );
        private static readonly Regex FilePathAttrRegex = new Regex(
            @"\bfilepath\s*=\s*[""']([^""']+)[""']",
            RegexOptions.IgnoreCase | RegexOptions.Compiled
        );
        private static readonly Regex WinFilePathRegex = new Regex(
            @"[A-Za-z]:[\\/][^<>:""|?*\x00-\x1f\r\n]{2,260}?\.(?:png|jpe?g|gif|webp|bmp|svg|heic|heif|ico|mp4|mov|mkv|avi|webm|wmv|flv|m4v|mp3|wav|m4a|aac|ogg|opus|flac|amr|pdf|docx?|xlsx?|pptx?|odt|odp|ods|csv|tsv|txt|log|jsonl?|xml|yaml|yml|ini|conf|cfg|md|html?|css|js|ts|jsx|tsx|java|kt|groovy|py|go|rs|cpp|cc|cxx|hpp|c|h|cs|lua|sql|proto|sh|bat|ps1|cmd|zip|rar|7z|tar|gz|tgz|bz2|xz|apk|ipa|exe|msi|dmg|eml|msg)",
            RegexOptions.IgnoreCase | RegexOptions.Compiled
        );
        private static readonly Regex GenericWinPathRegex = new Regex(
            @"[A-Za-z]:[\\/][^<>:""|?*\x00-\x1f\r\n]{2,260}?\.[A-Za-z0-9]{1,10}",
            RegexOptions.Compiled
        );
        private static readonly Regex DataUriRegex = new Regex(
            @"^data:image/([a-zA-Z0-9+.-]+);base64,(.+)$",
            RegexOptions.IgnoreCase | RegexOptions.Singleline | RegexOptions.Compiled
        );
        private static readonly Regex FileTagNameRegex = new Regex(
            @"\[文件[:：]\s*([^\]\r\n]+?)\]",
            RegexOptions.Compiled
        );
        private static readonly Regex WxWorkCacheRootRegex = new Regex(
            @"([A-Za-z]:[\\/][^<>:""|?*\x00-\x1f\r\n]*?[\\/]WXWork[\\/][^\\/]+[\\/]Cache)[\\/]",
            RegexOptions.IgnoreCase | RegexOptions.Compiled
        );
        private const long MAX_COPY_BYTES = 20L * 1024L * 1024L;

        private static byte[] GetRawClipboardFormatBytes(string formatName) {
            uint fmt = RegisterClipboardFormat(formatName);
            if (fmt == 0) return null;
            for (int i = 0; i < 6; i++) {
                if (!OpenClipboard(IntPtr.Zero)) {
                    Thread.Sleep(25);
                    continue;
                }
                try {
                    IntPtr hData = GetClipboardData(fmt);
                    if (hData == IntPtr.Zero) return null;
                    ulong size = GlobalSize(hData).ToUInt64();
                    if (size == 0 || size > 50 * 1024 * 1024) return null;
                    IntPtr ptr = GlobalLock(hData);
                    if (ptr == IntPtr.Zero) return null;
                    try {
                        byte[] buf = new byte[(int)size];
                        Marshal.Copy(ptr, buf, 0, (int)size);
                        int len = buf.Length;
                        while (len > 0 && buf[len - 1] == 0) len--;
                        if (len == buf.Length) return buf;
                        byte[] trimmed = new byte[len];
                        Buffer.BlockCopy(buf, 0, trimmed, 0, len);
                        return trimmed;
                    } finally {
                        GlobalUnlock(hData);
                    }
                } finally {
                    CloseClipboard();
                }
            }
            return null;
        }

        private static string ComputeShortHash(byte[] bytes) {
            using (SHA256 sha = SHA256.Create()) {
                byte[] hash = sha.ComputeHash(bytes);
                StringBuilder sb = new StringBuilder(16);
                for (int i = 0; i < 6 && i < hash.Length; i++) {
                    sb.Append(hash[i].ToString("x2"));
                }
                return sb.ToString();
            }
        }

        private static string ComputeFileShortHash(string filePath) {
            using (SHA256 sha = SHA256.Create())
            using (FileStream fs = File.OpenRead(filePath)) {
                byte[] hash = sha.ComputeHash(fs);
                StringBuilder sb = new StringBuilder(16);
                for (int i = 0; i < 6 && i < hash.Length; i++) {
                    sb.Append(hash[i].ToString("x2"));
                }
                return sb.ToString();
            }
        }

        private static string SanitizeFileName(string name) {
            string invalid = new string(Path.GetInvalidFileNameChars());
            StringBuilder sb = new StringBuilder();
            foreach (char c in name) {
                if (invalid.IndexOf(c) >= 0) sb.Append('_');
                else sb.Append(c);
            }
            string res = sb.ToString().Trim();
            return string.IsNullOrEmpty(res) ? "attachment" : res;
        }

        private static bool IsTransientCachePath(string fullPath) {
            if (string.IsNullOrEmpty(fullPath)) return false;
            string low = fullPath.ToLowerInvariant();
            return low.Contains(@"\wxwork\") ||
                   low.Contains(@"\wechat files\") ||
                   low.Contains(@"\xwechat_files\") ||
                   low.Contains(@"\temp\") ||
                   low.Contains(@"\appdata\local\temp\") ||
                   low.Contains(@"\appdata\roaming\tencent\");
        }

        private static string ResolveExistingPathWithTrim(string candidate) {
            if (string.IsNullOrWhiteSpace(candidate)) return null;
            string s = candidate.Trim();
            if (File.Exists(s)) return s;
            // In binary protobuf payloads like "WeWork Message", a tag byte (e.g. 'J') can immediately follow the extension.
            int dot = s.LastIndexOf('.');
            if (dot > 0) {
                for (int trim = 1; trim <= 4 && (s.Length - trim) > (dot + 1); trim++) {
                    string sub = s.Substring(0, s.Length - trim);
                    if (File.Exists(sub)) return sub;
                }
            }
            return null;
        }

        private static string PersistFileToAttachments(string srcPath, string attachDir, bool forceCopy) {
            if (string.IsNullOrWhiteSpace(srcPath)) return null;
            if (Directory.Exists(srcPath)) return srcPath;
            if (!File.Exists(srcPath)) return null;

            // Avoid blocking the UI thread or duplicating large videos/archives (> 20 MB); reference in-place.
            try {
                FileInfo fi = new FileInfo(srcPath);
                if (fi.Length > MAX_COPY_BYTES) {
                    return srcPath;
                }
            } catch { }

            if (!forceCopy && !IsTransientCachePath(srcPath)) {
                return srcPath;
            }
            Directory.CreateDirectory(attachDir);
            string ext = Path.GetExtension(srcPath);
            if (string.IsNullOrEmpty(ext)) ext = ".bin";
            string hash = ComputeFileShortHash(srcPath);
            string baseName = SanitizeFileName(Path.GetFileNameWithoutExtension(srcPath));
            if (baseName.Length > 24) baseName = baseName.Substring(0, 24);
            string destName = string.Format("wecom_{0}_{1}{2}", hash, baseName, ext);
            string destPath = Path.Combine(attachDir, destName);
            if (!File.Exists(destPath)) {
                File.Copy(srcPath, destPath, false);
            }
            return destPath;
        }

        private static string SaveBytesAsImage(byte[] bytes, string ext, string attachDir, string prefix) {
            if (bytes == null || bytes.Length == 0) return null;
            Directory.CreateDirectory(attachDir);
            string cleanExt = string.IsNullOrEmpty(ext) ? "png" : ext.ToLowerInvariant().Replace("jpeg", "jpg");
            if (cleanExt.StartsWith(".")) cleanExt = cleanExt.Substring(1);
            string hash = ComputeShortHash(bytes);
            string pattern = string.Format("{0}_*_{1}.{2}", prefix, hash, cleanExt);
            string[] existing = Directory.GetFiles(attachDir, pattern);
            if (existing.Length > 0) return existing[0];

            string stamp = DateTime.Now.ToString("yyyyMMdd_HHmmss");
            string filePath = Path.Combine(attachDir, string.Format("{0}_{1}_{2}.{3}", prefix, stamp, hash, cleanExt));
            File.WriteAllBytes(filePath, bytes);
            return filePath;
        }

        private static string ReadHtmlFormatUtf8(IDataObject dataObj) {
            // Read raw Win32 CF_HTML bytes directly as UTF-8 to avoid .NET 4.x WinForms GBK corruption on Chinese paths.
            try {
                byte[] rawBytes = GetRawClipboardFormatBytes("HTML Format");
                if (rawBytes != null && rawBytes.Length > 0) {
                    return Encoding.UTF8.GetString(rawBytes);
                }
            } catch { }

            if (dataObj == null || !dataObj.GetDataPresent("HTML Format")) return null;
            object raw = dataObj.GetData("HTML Format");
            if (raw is MemoryStream) {
                MemoryStream ms = (MemoryStream)raw;
                return Encoding.UTF8.GetString(ms.ToArray());
            }
            if (raw is byte[]) {
                return Encoding.UTF8.GetString((byte[])raw);
            }
            if (raw is string) {
                return (string)raw;
            }
            return null;
        }

        private static void ExtractPathsFromCustomWeComFormats(string attachDir, List<string> outFiles) {
            string[] customFormats = new[] { "WeWork Message", "WeChat_RichEdit_Format" };
            foreach (string fmt in customFormats) {
                try {
                    byte[] rawBytes = GetRawClipboardFormatBytes(fmt);
                    if (rawBytes == null || rawBytes.Length == 0) continue;

                    string utf8 = Encoding.UTF8.GetString(rawBytes);
                    foreach (Match m in FilePathAttrRegex.Matches(utf8)) {
                        string fp = ResolveExistingPathWithTrim(WebUtility.HtmlDecode(m.Groups[1].Value.Trim()));
                        if (fp != null) {
                            string saved = PersistFileToAttachments(fp, attachDir, true);
                            AddUnique(outFiles, saved);
                        }
                    }
                    foreach (Match m in WinFilePathRegex.Matches(utf8)) {
                        string fp = ResolveExistingPathWithTrim(m.Value.Trim());
                        if (fp != null) {
                            string saved = PersistFileToAttachments(fp, attachDir, true);
                            AddUnique(outFiles, saved);
                        }
                    }
                    foreach (Match m in GenericWinPathRegex.Matches(utf8)) {
                        string fp = ResolveExistingPathWithTrim(m.Value.Trim());
                        if (fp != null) {
                            string saved = PersistFileToAttachments(fp, attachDir, true);
                            AddUnique(outFiles, saved);
                        }
                    }
                } catch { }
            }
        }

        private static string ExtractPlainTextFromHtmlFragment(string html) {
            if (string.IsNullOrEmpty(html)) return "";
            string body = html;
            int s = html.IndexOf("<!--StartFragment-->", StringComparison.OrdinalIgnoreCase);
            int e = html.IndexOf("<!--EndFragment-->", StringComparison.OrdinalIgnoreCase);
            if (s >= 0 && e > s) {
                body = html.Substring(s + 20, e - s - 20);
            }
            body = Regex.Replace(body, @"<br\s*/?>", "\n", RegexOptions.IgnoreCase);
            body = Regex.Replace(body, @"</(div|p|li|tr)>", "\n", RegexOptions.IgnoreCase);
            body = Regex.Replace(body, @"<[^>]+>", "");
            body = WebUtility.HtmlDecode(body);
            body = body.Replace("\r\n", "\n").Replace("\r", "\n");
            body = Regex.Replace(body, @"\n{3,}", "\n\n");
            return body.Trim();
        }

        private static void AddUnique(List<string> list, string item) {
            if (string.IsNullOrWhiteSpace(item)) return;
            foreach (string existing in list) {
                if (string.Equals(existing, item, StringComparison.OrdinalIgnoreCase)) return;
            }
            list.Add(item);
        }

        private static List<string> DiscoverWeComFileSearchDirs(byte[] rawBytes, List<string> existingFiles) {
            List<string> dirs = new List<string>();
            HashSet<string> seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            Action<string> addDir = (d) => {
                if (!string.IsNullOrWhiteSpace(d) && Directory.Exists(d) && seen.Add(d)) {
                    dirs.Add(d);
                }
            };

            DateTime now = DateTime.Now;
            string ymCur = now.ToString("yyyy-MM");
            string ymPrev = now.AddMonths(-1).ToString("yyyy-MM");

            Action<string> addWxCacheRoot = (cacheRoot) => {
                if (string.IsNullOrWhiteSpace(cacheRoot)) return;
                string fileRoot = Path.Combine(cacheRoot, "File");
                addDir(Path.Combine(fileRoot, ymCur));
                addDir(Path.Combine(fileRoot, ymPrev));
                addDir(fileRoot);
                string vidRoot = Path.Combine(cacheRoot, "Video");
                addDir(Path.Combine(vidRoot, ymCur));
                addDir(Path.Combine(vidRoot, ymPrev));
                string zipRoot = Path.Combine(cacheRoot, "Zip");
                addDir(Path.Combine(zipRoot, ymCur));
                addDir(zipRoot);
            };

            // 1. Discover exact WXWork\<uid>\Cache root from rawBytes or already-extracted paths
            if (rawBytes != null && rawBytes.Length > 0) {
                try {
                    string utf8 = Encoding.UTF8.GetString(rawBytes);
                    foreach (Match m in WxWorkCacheRootRegex.Matches(utf8)) {
                        addWxCacheRoot(m.Groups[1].Value.Replace('/', '\\'));
                    }
                } catch { }
            }
            if (existingFiles != null) {
                foreach (string f in existingFiles) {
                    if (string.IsNullOrEmpty(f)) continue;
                    Match m = WxWorkCacheRootRegex.Match(f);
                    if (m.Success) addWxCacheRoot(m.Groups[1].Value.Replace('/', '\\'));
                }
            }

            // 2. Scan standard WXWork locations (Documents\WXWork and top-level <Drive>:\WXWork)
            List<string> wxBases = new List<string>();
            try { wxBases.Add(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments), "WXWork")); } catch { }
            foreach (string drive in new[] { "D:\\WXWork", "C:\\WXWork", "E:\\WXWork" }) {
                wxBases.Add(drive);
            }
            foreach (string wxBase in wxBases) {
                try {
                    if (!Directory.Exists(wxBase)) continue;
                    foreach (string sub in Directory.GetDirectories(wxBase)) {
                        string cacheDir = Path.Combine(sub, "Cache");
                        if (Directory.Exists(cacheDir)) addWxCacheRoot(cacheDir);
                    }
                } catch { }
            }

            // 3. Common user directories for self-sent files (Desktop & Downloads)
            try { addDir(Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory)); } catch { }
            try {
                string userProf = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
                if (!string.IsNullOrEmpty(userProf)) addDir(Path.Combine(userProf, "Downloads"));
            } catch { }

            return dirs;
        }

        public static List<string> ResolveNamedWeComFiles(string plainText, byte[] rawBytes, List<string> existingFiles, string attachDir, out List<string> missingNames) {
            List<string> resolved = new List<string>();
            missingNames = new List<string>();
            if (string.IsNullOrWhiteSpace(plainText)) return resolved;

            MatchCollection matches = FileTagNameRegex.Matches(plainText);
            if (matches.Count == 0) return resolved;

            HashSet<string> alreadyHaveNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            if (existingFiles != null) {
                foreach (string ef in existingFiles) {
                    if (!string.IsNullOrEmpty(ef)) alreadyHaveNames.Add(Path.GetFileName(ef));
                }
            }

            List<string> searchDirs = DiscoverWeComFileSearchDirs(rawBytes, existingFiles);
            HashSet<string> processedNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

            foreach (Match m in matches) {
                string fname = m.Groups[1].Value.Trim();
                if (string.IsNullOrEmpty(fname) || !processedNames.Add(fname)) continue;
                if (alreadyHaveNames.Contains(fname)) continue;

                // Direct check if filename already looks like a full path
                if (File.Exists(fname)) {
                    string savedDirect = PersistFileToAttachments(fname, attachDir, false);
                    AddUnique(resolved, savedDirect);
                    continue;
                }

                string foundPath = null;
                DateTime bestTime = DateTime.MinValue;
                foreach (string dir in searchDirs) {
                    try {
                        string direct = Path.Combine(dir, fname);
                        if (File.Exists(direct)) {
                            DateTime mt = File.GetLastWriteTimeUtc(direct);
                            if (foundPath == null || mt > bestTime) {
                                foundPath = direct;
                                bestTime = mt;
                            }
                            continue;
                        }
                        // Check one level of subdirectories inside Cache\File\YYYY-MM\<hash>\<fname>
                        if (dir.IndexOf("\\WXWork\\", StringComparison.OrdinalIgnoreCase) >= 0) {
                            foreach (string sub in Directory.GetDirectories(dir)) {
                                string nested = Path.Combine(sub, fname);
                                if (File.Exists(nested)) {
                                    DateTime mt = File.GetLastWriteTimeUtc(nested);
                                    if (foundPath == null || mt > bestTime) {
                                        foundPath = nested;
                                        bestTime = mt;
                                    }
                                }
                            }
                        }
                    } catch { }
                }

                if (foundPath != null) {
                    string saved = PersistFileToAttachments(foundPath, attachDir, false);
                    AddUnique(resolved, saved);
                } else {
                    missingNames.Add(fname);
                }
            }
            return resolved;
        }

        public static ClipboardSnapshot Capture(string attachDir) {
            ClipboardSnapshot snap = new ClipboardSnapshot();
            for (int attempt = 0; attempt < 6; attempt++) {
                try {
                    IDataObject dataObj = Clipboard.GetDataObject();
                    if (dataObj == null) return snap;

                    // 1. Plain Unicode text
                    if (Clipboard.ContainsText(TextDataFormat.UnicodeText)) {
                        string txt = Clipboard.GetText(TextDataFormat.UnicodeText) ?? "";
                        snap.Text = txt.Replace("\r\n", "\n").Replace("\r", "\n").TrimEnd();
                    }

                    // 2. HTML Format (WeCom mixed text + screenshots)
                    string html = ReadHtmlFormatUtf8(dataObj);
                    if (!string.IsNullOrEmpty(html)) {
                        MatchCollection matches = ImgSrcRegex.Matches(html);
                        foreach (Match m in matches) {
                            string src = WebUtility.HtmlDecode(m.Groups[1].Value.Trim());
                            if (string.IsNullOrEmpty(src)) continue;
                            try {
                                Match dm = DataUriRegex.Match(src);
                                if (dm.Success) {
                                    string ext = dm.Groups[1].Value;
                                    byte[] rawBytes = Convert.FromBase64String(dm.Groups[2].Value.Trim());
                                    string saved = SaveBytesAsImage(rawBytes, ext, attachDir, "wecom_img");
                                    AddUnique(snap.Files, saved);
                                } else if (src.StartsWith("file://", StringComparison.OrdinalIgnoreCase)) {
                                    string localPath = "";
                                    try {
                                        localPath = new Uri(src).LocalPath;
                                    } catch {
                                        localPath = Uri.UnescapeDataString(src.Substring(7)).TrimStart('/').Replace('/', '\\');
                                    }
                                    string saved = PersistFileToAttachments(localPath, attachDir, true);
                                    AddUnique(snap.Files, saved);
                                } else {
                                    string cand = Uri.UnescapeDataString(src).Replace('/', '\\');
                                    if (File.Exists(cand)) {
                                        string saved = PersistFileToAttachments(cand, attachDir, true);
                                        AddUnique(snap.Files, saved);
                                    }
                                }
                            } catch { }
                        }
                        if (string.IsNullOrWhiteSpace(snap.Text)) {
                            snap.Text = ExtractPlainTextFromHtmlFragment(html);
                        }
                    }

                    // 2b. WeCom native binary/RichEdit formats ("WeWork Message" / "WeChat_RichEdit_Format")
                    byte[] weWorkBytes = GetRawClipboardFormatBytes("WeWork Message");
                    ExtractPathsFromCustomWeComFormats(attachDir, snap.Files);

                    // 2c. Resolve "[文件: filename.ext]" references in WeCom multi-message text
                    if (!string.IsNullOrWhiteSpace(snap.Text)) {
                        List<string> missingNames;
                        List<string> namedFiles = ResolveNamedWeComFiles(snap.Text, weWorkBytes, snap.Files, attachDir, out missingNames);
                        foreach (string nf in namedFiles) {
                            AddUnique(snap.Files, nf);
                        }
                    }

                    // 3. Direct clipboard image / screenshot (or raw PNG stream)
                    if (Clipboard.ContainsImage()) {
                        using (Image img = Clipboard.GetImage()) {
                            if (img != null) {
                                using (MemoryStream ms = new MemoryStream()) {
                                    img.Save(ms, ImageFormat.Png);
                                    string saved = SaveBytesAsImage(ms.ToArray(), "png", attachDir, "clip");
                                    AddUnique(snap.Files, saved);
                                }
                            }
                        }
                    } else {
                        byte[] rawPng = GetRawClipboardFormatBytes("PNG");
                        if (rawPng != null && rawPng.Length > 16) {
                            string saved = SaveBytesAsImage(rawPng, "png", attachDir, "clip");
                            AddUnique(snap.Files, saved);
                        }
                    }

                    // 4. File drop list (copied files/videos/folders from WeCom or Explorer)
                    if (Clipboard.ContainsFileDropList()) {
                        var dropList = Clipboard.GetFileDropList();
                        if (dropList != null) {
                            foreach (string f in dropList) {
                                try {
                                    if (File.Exists(f) || Directory.Exists(f)) {
                                        string saved = PersistFileToAttachments(f, attachDir, false);
                                        AddUnique(snap.Files, saved);
                                    }
                                } catch { }
                            }
                        }
                    }

                    return snap;
                } catch (ExternalException) {
                    Thread.Sleep(35);
                } catch {
                    return snap;
                }
            }
            return snap;
        }

        public static string NormalizeAttachedFile(string filePath, string attachDir) {
            try {
                return PersistFileToAttachments(filePath, attachDir, false);
            } catch {
                return filePath;
            }
        }

        public static string ComputeSnapshotFingerprint(ClipboardSnapshot snap) {
            if (snap == null) return "";
            StringBuilder sb = new StringBuilder();
            sb.Append((snap.Text ?? "").Trim());
            sb.Append("||");
            if (snap.Files != null) {
                foreach (string f in snap.Files) {
                    sb.Append(f ?? "");
                    sb.Append("|");
                }
            }
            return ComputeShortHash(Encoding.UTF8.GetBytes(sb.ToString()));
        }

        public static string SavePngBytes(byte[] bytes, string attachDir, string prefix) {
            try {
                return SaveBytesAsImage(bytes, "png", attachDir, string.IsNullOrEmpty(prefix) ? "drop" : prefix);
            } catch {
                return null;
            }
        }

        public static List<string> ExtractPathsFromRawBytes(byte[] rawBytes, string attachDir) {
            List<string> results = new List<string>();
            if (rawBytes == null || rawBytes.Length == 0) return results;
            try {
                string utf8 = Encoding.UTF8.GetString(rawBytes);
                foreach (Match m in FilePathAttrRegex.Matches(utf8)) {
                    string fp = ResolveExistingPathWithTrim(WebUtility.HtmlDecode(m.Groups[1].Value.Trim()));
                    if (fp != null) {
                        string saved = PersistFileToAttachments(fp, attachDir, true);
                        AddUnique(results, saved);
                    }
                }
                foreach (Match m in WinFilePathRegex.Matches(utf8)) {
                    string fp = ResolveExistingPathWithTrim(m.Value.Trim());
                    if (fp != null) {
                        string saved = PersistFileToAttachments(fp, attachDir, true);
                        AddUnique(results, saved);
                    }
                }
                foreach (Match m in GenericWinPathRegex.Matches(utf8)) {
                    string fp = ResolveExistingPathWithTrim(m.Value.Trim());
                    if (fp != null) {
                        string saved = PersistFileToAttachments(fp, attachDir, true);
                        AddUnique(results, saved);
                    }
                }
            } catch { }
            return results;
        }

        public static List<string> ExtractPathsFromUriList(string uriListText, string attachDir) {
            List<string> results = new List<string>();
            if (string.IsNullOrWhiteSpace(uriListText)) return results;
            string[] lines = uriListText.Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
            foreach (string raw in lines) {
                string s = raw.Trim();
                if (string.IsNullOrEmpty(s) || s.StartsWith("#")) continue;
                try {
                    string localPath = s;
                    if (s.StartsWith("file://", StringComparison.OrdinalIgnoreCase)) {
                        try { localPath = new Uri(s).LocalPath; }
                        catch { localPath = Uri.UnescapeDataString(s.Substring(7)).TrimStart('/').Replace('/', '\\'); }
                    }
                    if (File.Exists(localPath) || Directory.Exists(localPath)) {
                        string saved = PersistFileToAttachments(localPath, attachDir, false);
                        AddUnique(results, saved);
                    }
                } catch { }
            }
            return results;
        }

        public static bool LooksLikeUndownloadedWeComMedia(byte[] rawBytes, string plainText) {
            if (!string.IsNullOrWhiteSpace(plainText)) {
                string t = plainText.Trim();
                if (t.Contains("[视频]") || t.Contains("[文件]") || t.Contains("[语音]")) return true;
            }
            if (rawBytes != null && rawBytes.Length > 0) {
                try {
                    string utf8 = Encoding.UTF8.GetString(rawBytes);
                    if (utf8.Contains("\\Cache\\File\\") || utf8.Contains("\\Cache\\Video\\") || utf8.Contains("\\Cache\\Voice\\") ||
                        utf8.Contains("/Cache/File/") || utf8.Contains("/Cache/Video/") || utf8.Contains("/Cache/Voice/")) {
                        return true;
                    }
                } catch { }
            }
            return false;
        }

        public static ClipboardSnapshot ExtractFromHtmlAndText(string html, string plainText, string attachDir) {
            ClipboardSnapshot snap = new ClipboardSnapshot();
            snap.Text = (plainText ?? "").Replace("\r\n", "\n").Replace("\r", "\n").TrimEnd();
            if (!string.IsNullOrEmpty(html)) {
                foreach (Match m in ImgSrcRegex.Matches(html)) {
                    string src = WebUtility.HtmlDecode(m.Groups[1].Value.Trim());
                    if (string.IsNullOrEmpty(src)) continue;
                    try {
                        Match dm = DataUriRegex.Match(src);
                        if (dm.Success) {
                            string ext = dm.Groups[1].Value;
                            byte[] rawBytes = Convert.FromBase64String(dm.Groups[2].Value.Trim());
                            string saved = SaveBytesAsImage(rawBytes, ext, attachDir, "wecom_img");
                            AddUnique(snap.Files, saved);
                        } else if (src.StartsWith("file://", StringComparison.OrdinalIgnoreCase)) {
                            string localPath = "";
                            try { localPath = new Uri(src).LocalPath; }
                            catch { localPath = Uri.UnescapeDataString(src.Substring(7)).TrimStart('/').Replace('/', '\\'); }
                            string saved = PersistFileToAttachments(localPath, attachDir, true);
                            AddUnique(snap.Files, saved);
                        } else {
                            string cand = Uri.UnescapeDataString(src).Replace('/', '\\');
                            if (File.Exists(cand)) {
                                string saved = PersistFileToAttachments(cand, attachDir, true);
                                AddUnique(snap.Files, saved);
                            }
                        }
                    } catch { }
                }
                if (string.IsNullOrWhiteSpace(snap.Text)) {
                    snap.Text = ExtractPlainTextFromHtmlFragment(html);
                }
            }
            return snap;
        }
    }

    public static class WeComMessageCleaner {
        // Matches WeCom multi-message header lines like:
        //   "alice(示例用户) 12/30 16:39:27"
        //   "张三 2026-12-30 15:21:31"
        //   "张三 昨天 15:21"
        //   "张三 15:21:31"
        private static readonly Regex HeaderRegex = new Regex(
            @"^(?!\[)(?!\d{4}[-/]\d{1,2}[-/]\d{1,2}\b)(?!\d{1,2}:\d{2}\b)(?<sender>[^，。！？；：,!?\t\r\n]{1,48}?)\s+(?:(?:(?:\d{4}[-/])?\d{1,2}[-/]\d{1,2}|昨天|前天)\s+)?(?<time>\d{1,2}:\d{2}(?::\d{2})?)[:：]?\s*$",
            RegexOptions.Compiled
        );

        private static string TryMatchSender(string line) {
            if (string.IsNullOrWhiteSpace(line)) return null;
            string trimmed = line.Trim();
            Match m = HeaderRegex.Match(trimmed);
            if (!m.Success) return null;
            string sender = m.Groups["sender"].Value.Trim();
            if (string.IsNullOrEmpty(sender)) return null;
            // Reject obvious prose/code lines that just happen to end in HH:mm
            if (sender.Contains("=") || sender.Contains("http://") || sender.Contains("https://")) return null;
            return sender;
        }

        private static bool[] DetectHeaderLines(string[] lines) {
            bool[] isHeader = new bool[lines.Length];
            for (int i = 0; i < lines.Length; i++) {
                string sender = TryMatchSender(lines[i]);
                if (sender == null) continue;

                // Must be at start of text, after a blank line, after a '---' divider, or right after a non-header body line.
                bool prevIsHeader = (i > 0 && isHeader[i - 1]);
                if (prevIsHeader) continue;

                // Must have at least one non-empty body line immediately following before next blank line or end.
                bool hasNextBody = (i + 1 < lines.Length && !string.IsNullOrWhiteSpace(lines[i + 1]) && lines[i + 1].Trim() != "---");
                if (!hasNextBody) continue;

                // Extra safety when there's no date token (only HH:mm): require start-of-block (prev empty or start) and short sender.
                bool hasDate = Regex.IsMatch(lines[i].Trim(), @"(?:(?:\d{4}[-/])?\d{1,2}[-/]\d{1,2}|昨天|前天)\s+\d{1,2}:\d{2}");
                if (!hasDate) {
                    bool atBlockStart = (i == 0 || string.IsNullOrWhiteSpace(lines[i - 1]) || lines[i - 1].Trim() == "---");
                    if (!atBlockStart || sender.Length > 24) continue;
                }

                isHeader[i] = true;
            }
            return isHeader;
        }

        public static string CollapseConsecutiveSenders(string text) {
            if (string.IsNullOrWhiteSpace(text)) return text ?? "";
            string norm = text.Replace("\r\n", "\n").Replace("\r", "\n");
            string[] lines = norm.Split('\n');
            bool[] isHeader = DetectHeaderLines(lines);

            int headerCount = 0;
            foreach (bool b in isHeader) if (b) headerCount++;
            if (headerCount < 2) return norm;

            List<string> result = new List<string>(lines.Length);
            string lastSender = null;

            for (int i = 0; i < lines.Length; i++) {
                string trimmed = lines[i].Trim();
                if (trimmed == "---") {
                    lastSender = null;
                    result.Add(lines[i]);
                    continue;
                }
                if (isHeader[i]) {
                    string sender = TryMatchSender(lines[i]);
                    if (lastSender != null && string.Equals(sender, lastSender, StringComparison.OrdinalIgnoreCase)) {
                        // Collapse redundant blank lines right before the skipped duplicate sender header
                        while (result.Count > 0 && string.IsNullOrWhiteSpace(result[result.Count - 1])) {
                            result.RemoveAt(result.Count - 1);
                        }
                        continue;
                    }
                    lastSender = sender;
                    result.Add(lines[i]);
                } else {
                    result.Add(lines[i]);
                }
            }
            return string.Join("\n", result).TrimEnd();
        }

        public static string StripAllSenders(string text, out int removedCount) {
            removedCount = 0;
            if (string.IsNullOrWhiteSpace(text)) return text ?? "";
            string norm = text.Replace("\r\n", "\n").Replace("\r", "\n");
            string[] lines = norm.Split('\n');
            bool[] isHeader = DetectHeaderLines(lines);

            List<string> result = new List<string>(lines.Length);
            for (int i = 0; i < lines.Length; i++) {
                if (isHeader[i]) {
                    removedCount++;
                    continue;
                }
                result.Add(lines[i]);
            }
            if (removedCount == 0) return norm;

            // Normalize excessive consecutive blank lines left after removing headers
            string joined = string.Join("\n", result);
            joined = Regex.Replace(joined, @"\n{3,}", "\n\n").Trim();
            return joined;
        }
    }

    public static class IconFactory {
        [DllImport("user32.dll", CharSet = CharSet.Auto)]
        private static extern bool DestroyIcon(IntPtr handle);

        private static GraphicsPath RoundedRect(Rectangle bounds, int radius) {
            int d = radius * 2;
            GraphicsPath path = new GraphicsPath();
            path.AddArc(bounds.X, bounds.Y, d, d, 180, 90);
            path.AddArc(bounds.Right - d, bounds.Y, d, d, 270, 90);
            path.AddArc(bounds.Right - d, bounds.Bottom - d, d, d, 0, 90);
            path.AddArc(bounds.X, bounds.Bottom - d, d, d, 90, 90);
            path.CloseFigure();
            return path;
        }

        public static Icon CreateTrayIcon() {
            using (Bitmap bmp = new Bitmap(32, 32))
            using (Graphics g = Graphics.FromImage(bmp)) {
                g.SmoothingMode = SmoothingMode.AntiAlias;
                g.Clear(Color.Transparent);

                using (GraphicsPath bg = RoundedRect(new Rectangle(2, 2, 28, 28), 7))
                using (LinearGradientBrush brush = new LinearGradientBrush(
                    new Point(2, 2), new Point(30, 30),
                    Color.FromArgb(25, 195, 125),
                    Color.FromArgb(59, 130, 246))) {
                    g.FillPath(brush, bg);
                }

                using (GraphicsPath bubble = RoundedRect(new Rectangle(6, 7, 16, 12), 4))
                using (SolidBrush white = new SolidBrush(Color.White)) {
                    g.FillPath(white, bubble);
                }

                using (Pen arrow = new Pen(Color.White, 2.8f)) {
                    arrow.StartCap = LineCap.Round;
                    arrow.EndCap = LineCap.Round;
                    arrow.LineJoin = LineJoin.Round;
                    g.DrawLine(arrow, 15, 22, 25, 22);
                    g.DrawLine(arrow, 21, 18, 25, 22);
                    g.DrawLine(arrow, 21, 26, 25, 22);
                }

                IntPtr hIcon = bmp.GetHicon();
                try {
                    using (Icon temp = Icon.FromHandle(hIcon)) {
                        return (Icon)temp.Clone();
                    }
                } finally {
                    DestroyIcon(hIcon);
                }
            }
        }
    }

    public static class WindowHelper {
        [DllImport("dwmapi.dll")]
        private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attribute, ref int value, int size);

        public static void UseDarkTitleBar(IntPtr hwnd) {
            try {
                int enabled = 1;
                // DWMWA_USE_IMMERSIVE_DARK_MODE. Older systems keep their native frame.
                DwmSetWindowAttribute(hwnd, 20, ref enabled, sizeof(int));
            } catch (DllNotFoundException) { }
              catch (EntryPointNotFoundException) { }
        }

        private const int SW_RESTORE = 9;
        private const int SW_SHOW = 5;

        private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

        [DllImport("user32.dll")]
        private static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

        [DllImport("user32.dll")]
        private static extern bool IsWindowVisible(IntPtr hWnd);

        [DllImport("user32.dll")]
        private static extern bool IsIconic(IntPtr hWnd);

        [DllImport("user32.dll")]
        private static extern int GetWindowTextLength(IntPtr hWnd);

        [DllImport("user32.dll")]
        private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

        [DllImport("user32.dll")]
        private static extern IntPtr GetForegroundWindow();

        [DllImport("user32.dll")]
        private static extern bool SetForegroundWindow(IntPtr hWnd);

        [DllImport("user32.dll")]
        private static extern bool BringWindowToTop(IntPtr hWnd);

        [DllImport("user32.dll")]
        private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

        [DllImport("user32.dll")]
        private static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);

        [DllImport("kernel32.dll")]
        private static extern uint GetCurrentThreadId();

        [DllImport("user32.dll")]
        private static extern IntPtr GetClipboardOwner();

        [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern uint RegisterClipboardFormat(string lpszFormat);

        [DllImport("user32.dll")]
        private static extern bool IsClipboardFormatAvailable(uint format);

        private static bool IsWeComWindow(IntPtr hwnd) {
            if (hwnd == IntPtr.Zero) return false;
            try {
                uint pid;
                GetWindowThreadProcessId(hwnd, out pid);
                if (pid == 0) return false;
                using (Process p = Process.GetProcessById((int)pid)) {
                    string name = (p.ProcessName ?? "").ToLowerInvariant();
                    return name.StartsWith("wxwork") || name.StartsWith("wework");
                }
            } catch {
                return false;
            }
        }

        public static bool IsClipboardFromWeCom() {
            try {
                if (IsWeComWindow(GetClipboardOwner())) return true;
                if (IsWeComWindow(GetForegroundWindow())) return true;
                uint fmtWeWork = RegisterClipboardFormat("WeWork Message");
                if (fmtWeWork != 0 && IsClipboardFormatAvailable(fmtWeWork)) return true;
                uint fmtRich = RegisterClipboardFormat("WeChat_RichEdit_Format");
                if (fmtRich != 0 && IsClipboardFormatAvailable(fmtRich)) return true;
            } catch { }
            return false;
        }

        public static void ForceWindowForeground(IntPtr hwnd) {
            if (hwnd == IntPtr.Zero) return;
            try {
                IntPtr fg = GetForegroundWindow();
                uint fgPid;
                uint fgTid = fg != IntPtr.Zero ? GetWindowThreadProcessId(fg, out fgPid) : 0;
                uint curTid = GetCurrentThreadId();
                bool attached = false;
                if (fgTid != 0 && fgTid != curTid) {
                    attached = AttachThreadInput(curTid, fgTid, true);
                }
                if (IsIconic(hwnd)) {
                    ShowWindow(hwnd, SW_RESTORE);
                } else {
                    ShowWindow(hwnd, SW_SHOW);
                }
                BringWindowToTop(hwnd);
                SetForegroundWindow(hwnd);
                if (attached) {
                    AttachThreadInput(curTid, fgTid, false);
                }
            } catch { }
        }

        public static bool BringAntigravityToFront() {
            IntPtr found = IntPtr.Zero;
            HashSet<uint> agyPids = new HashSet<uint>();
            try {
                foreach (Process p in Process.GetProcessesByName("Antigravity")) {
                    agyPids.Add((uint)p.Id);
                }
            } catch { }
            if (agyPids.Count == 0) return false;

            EnumWindows((hWnd, lParam) => {
                if (!IsWindowVisible(hWnd)) return true;
                if (GetWindowTextLength(hWnd) <= 0) return true;
                uint pid;
                GetWindowThreadProcessId(hWnd, out pid);
                if (agyPids.Contains(pid)) {
                    found = hWnd;
                    return false;
                }
                return true;
            }, IntPtr.Zero);

            if (found != IntPtr.Zero) {
                ForceWindowForeground(found);
                return true;
            }
            return false;
        }

        public static Rectangle GetActiveScreenWorkingArea() {
            try {
                Screen s = Screen.FromPoint(Cursor.Position);
                return s.WorkingArea;
            } catch {
                return Screen.PrimaryScreen.WorkingArea;
            }
        }
    }

    public class HttpResult {
        public bool Ok { get; set; }
        public int Status { get; set; }
        public string Body { get; set; }
        public string Error { get; set; }
    }

    public static class HttpHelper {
        public static Task<HttpResult> RequestAsync(string method, string url, string bearerToken, string jsonBody, int timeoutMs) {
            return Task.Run(() => Request(method, url, bearerToken, jsonBody, timeoutMs));
        }

        public static HttpResult Request(string method, string url, string bearerToken, string jsonBody, int timeoutMs) {
            HttpResult res = new HttpResult();
            try {
                HttpWebRequest req = (HttpWebRequest)WebRequest.Create(url);
                req.Method = method;
                req.Timeout = timeoutMs > 0 ? timeoutMs : 15000;
                req.ReadWriteTimeout = req.Timeout;
                req.Proxy = null;
                if (!string.IsNullOrEmpty(bearerToken)) {
                    req.Headers["Authorization"] = "Bearer " + bearerToken;
                }
                if (jsonBody != null && method != "GET") {
                    byte[] bytes = Encoding.UTF8.GetBytes(jsonBody);
                    req.ContentType = "application/json; charset=utf-8";
                    req.ContentLength = bytes.Length;
                    using (Stream reqStream = req.GetRequestStream()) {
                        reqStream.Write(bytes, 0, bytes.Length);
                    }
                }
                using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
                using (Stream respStream = resp.GetResponseStream())
                using (StreamReader reader = new StreamReader(respStream, Encoding.UTF8)) {
                    res.Status = (int)resp.StatusCode;
                    res.Body = reader.ReadToEnd();
                    res.Ok = res.Status >= 200 && res.Status < 300;
                }
            } catch (WebException wex) {
                if (wex.Response is HttpWebResponse) {
                    HttpWebResponse errResp = (HttpWebResponse)wex.Response;
                    res.Status = (int)errResp.StatusCode;
                    try {
                        using (Stream es = errResp.GetResponseStream())
                        using (StreamReader er = new StreamReader(es, Encoding.UTF8)) {
                            res.Body = er.ReadToEnd();
                        }
                    } catch { }
                }
                res.Ok = false;
                res.Error = wex.Message;
            } catch (Exception ex) {
                res.Ok = false;
                res.Error = ex.Message;
            }
            return res;
        }
    }
}
