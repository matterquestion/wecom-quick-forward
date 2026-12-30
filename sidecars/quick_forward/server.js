"use strict";
/**
 * WeCom Quick Forward Sidecar & Standalone Backend (zero external npm deps).
 *
 * Capabilities:
 * - Auto-discovers Antigravity LS endpoint from Sidecar env vars (ANTIGRAVITY_LS_ADDRESS /
 *   ANTIGRAVITY_CSRF_TOKEN / ANTIGRAVITY_AGENTAPI_EXE).
 * - Exposes a loopback-only Bearer-authenticated JSON API for the Windows WPF Tray UI:
 *     GET  /api/ping
 *     GET  /api/bootstrap
 *     GET  /api/conversations?q=&projectId=&includeAuto=0
 *     POST /api/send
 *     POST /api/prefs
 *     POST /api/show-popup
 *     POST /api/shutdown
 * - Supports both creating new conversations (ConversationService/CreateConversation)
 *   and native in-place follow-up on existing conversations via official sidecar
 *   `agentapi send-message --as-user`.
 * - Manages the single-instance Windows WPF Tray/Hotkey helper process cleanly.
 */

const fs = require("fs");
const path = require("path");
const http = require("http");
const crypto = require("crypto");
const os = require("os");
const { spawn, execFile } = require("child_process");

const HOME_DIR = process.env.USERPROFILE || process.env.HOME || os.homedir();
const GEMINI_DIR = path.join(HOME_DIR, ".gemini");
const PROJECTS_DIR = path.join(GEMINI_DIR, "config", "projects");
const DATA_DIR = path.join(GEMINI_DIR, "antigravity", "plugin_data", "wecom-quick-forward");
const ATTACHMENTS_DIR = path.join(DATA_DIR, "attachments");
const PREFS_PATH = path.join(DATA_DIR, "prefs.json");
const MODELS_CACHE_PATH = path.join(DATA_DIR, "models_cache.json");
const RUNTIME_PATH = path.join(DATA_DIR, "runtime.json");
const LOG_PATH = path.join(DATA_DIR, "quick_forward.log");
const DEFAULT_AGY_EXE = path.join(process.env.LOCALAPPDATA || "", "agy", "bin", "agy.exe");

const SIDECAR_DIR = __dirname;
const UI_SCRIPT_PATH = path.join(SIDECAR_DIR, "ui_tray.ps1");
const AUTH_TOKEN = crypto.randomBytes(24).toString("hex");
const NO_UI = process.argv.includes("--no-ui");
const IS_MANAGED_SIDECAR = process.argv.includes("--managed-sidecar");
const IS_SIDECAR = IS_MANAGED_SIDECAR && Boolean(
  String(process.env.ANTIGRAVITY_LS_ADDRESS || "").trim() &&
  String(process.env.ANTIGRAVITY_CSRF_TOKEN || "").trim()
);

const DEFAULT_PREFS = {
  hotkey: "Ctrl+Alt+G",
  appendHotkey: "Ctrl+Alt+Shift+G",
  lastMode: "new",
  lastProjectId: "",
  lastModel: "",
  lastFollowupModel: "",
  lastConversationId: "",
  lastConversationTitle: "",
  bringAgyToFront: true,
  includeAutoConvs: false,
  defaultNewInstruction: "请结合以上转发的企业微信聊天记录（及附带图片/文件）理解问题，给出排查思路、结论或可直接回复对方的建议。",
  defaultFollowupInstruction: "对方在企业微信补充了以上消息，请结合前面上下文继续分析并给出处理建议。",
};

const FALLBACK_MODELS = [
  { id: "", label: "客户端默认" },
  { id: "flash", label: "Flash (快速)" },
  { id: "pro", label: "Pro (标准)" },
];

let cachedModels = null;
let cachedModelsAt = 0;
let fetchingModels = false;
let uiProcess = null;
let shuttingDown = false;
let httpServer = null;
let boundPort = 0;
let uiRestartCount = 0;
let uiRestartTimer = null;

function ensureDirs() {
  fs.mkdirSync(DATA_DIR, { recursive: true });
  fs.mkdirSync(ATTACHMENTS_DIR, { recursive: true });
}

function pad2(n) {
  return n < 10 ? "0" + n : "" + n;
}

function nowCstFull() {
  const cst = new Date(Date.now() + 8 * 3600 * 1000);
  return (
    cst.getUTCFullYear() + "-" + pad2(cst.getUTCMonth() + 1) + "-" + pad2(cst.getUTCDate()) + " " +
    pad2(cst.getUTCHours()) + ":" + pad2(cst.getUTCMinutes()) + ":" + pad2(cst.getUTCSeconds())
  );
}

function formatDateCstShort(isoStr) {
  if (!isoStr) return "-";
  const d = new Date(isoStr);
  if (isNaN(d.getTime())) return "-";
  const cst = new Date(d.getTime() + 8 * 3600 * 1000);
  return (
    pad2(cst.getUTCMonth() + 1) + "-" + pad2(cst.getUTCDate()) + " " +
    pad2(cst.getUTCHours()) + ":" + pad2(cst.getUTCMinutes())
  );
}

function log(level, msg) {
  const line = "[" + nowCstFull() + "] [" + level + "] " + msg;
  try {
    ensureDirs();
    fs.appendFileSync(LOG_PATH, line + "\n", "utf8");
  } catch (_) {}
  if (level === "ERROR") {
    console.error(line);
  } else {
    console.log(line);
  }
}

function stripBom(text) {
  if (!text) return "";
  return text.charCodeAt(0) === 0xfeff ? text.slice(1) : text;
}

function readJsonFile(filePath, fallback) {
  try {
    if (!fs.existsSync(filePath)) return fallback;
    return JSON.parse(stripBom(fs.readFileSync(filePath, "utf8")));
  } catch (_) {
    return fallback;
  }
}

function writeJsonAtomic(filePath, obj) {
  ensureDirs();
  const tmp = filePath + ".tmp." + process.pid + "." + Date.now();
  const content = JSON.stringify(obj, null, 2);
  fs.writeFileSync(tmp, content, { encoding: "utf8", mode: 0o600 });
  try {
    fs.renameSync(tmp, filePath);
  } catch (_) {
    try {
      fs.writeFileSync(filePath, content, { encoding: "utf8", mode: 0o600 });
    } finally {
      try { fs.unlinkSync(tmp); } catch (_) {}
    }
  }
}

function loadPrefs() {
  const saved = readJsonFile(PREFS_PATH, {});
  return Object.assign({}, DEFAULT_PREFS, saved || {});
}

function savePrefs(patch) {
  const next = Object.assign(loadPrefs(), patch || {});
  writeJsonAtomic(PREFS_PATH, next);
  return next;
}

function normalizeHost(host) {
  const h = String(host || "").trim().toLowerCase();
  if (!h || h === "localhost" || h === "::1" || h === "[::1]") return "127.0.0.1";
  return host;
}

function parseAddress(addr) {
  const s = String(addr || "").trim().replace(/^https?:\/\//i, "").replace(/\/.*$/, "");
  const idx = s.lastIndexOf(":");
  if (idx <= 0) return { host: normalizeHost(s), port: 80 };
  return {
    host: normalizeHost(s.slice(0, idx)),
    port: parseInt(s.slice(idx + 1), 10) || 80,
  };
}

function formatErr(err) {
  if (!err) return "unknown error";
  if (typeof err === "string") return err;
  if (Array.isArray(err.errors) && err.errors.length > 0) {
    return err.errors.map((e) => (e && (e.code || e.message)) || String(e)).filter(Boolean).join("; ");
  }
  return String(err.message || err.code || err);
}

function httpJsonRequest({ host, port, reqPath, method, headers, bodyObj, timeoutMs }) {
  const bodyBuf = bodyObj !== undefined ? Buffer.from(JSON.stringify(bodyObj), "utf8") : null;
  const reqHeaders = Object.assign({}, headers || {});
  if (bodyBuf) {
    reqHeaders["Content-Type"] = reqHeaders["Content-Type"] || "application/json";
    reqHeaders["Content-Length"] = bodyBuf.length;
  }

  return new Promise((resolve) => {
    let settled = false;
    function done(res) {
      if (settled) return;
      settled = true;
      resolve(res);
    }

    const req = http.request(
      {
        host: normalizeHost(host),
        port: Number(port) || 80,
        path: reqPath,
        method: method || "POST",
        headers: reqHeaders,
        timeout: timeoutMs || 10000,
      },
      (res) => {
        const chunks = [];
        res.on("data", (c) => chunks.push(c));
        res.on("end", () => {
          const text = Buffer.concat(chunks).toString("utf8");
          if (res.statusCode >= 200 && res.statusCode < 300) {
            try {
              done({ ok: true, status: res.statusCode, data: text ? JSON.parse(text) : {} });
            } catch (err) {
              done({ ok: false, status: res.statusCode, error: "JSON parse failed: " + formatErr(err) });
            }
          } else {
            done({ ok: false, status: res.statusCode, error: "HTTP " + res.statusCode + ": " + text.slice(0, 240) });
          }
        });
        res.on("error", (err) => done({ ok: false, error: formatErr(err) }));
      }
    );
    req.on("timeout", () => {
      req.destroy(new Error("request timeout"));
      done({ ok: false, error: "timeout" });
    });
    req.on("error", (err) => done({ ok: false, error: formatErr(err) }));
    if (bodyBuf) req.write(bodyBuf);
    req.end();
  });
}

function getLiveEndpoint() {
  const envAddr = String(process.env.ANTIGRAVITY_LS_ADDRESS || "").trim();
  const envCsrf = String(process.env.ANTIGRAVITY_CSRF_TOKEN || "").trim();
  const envAgentApi = String(process.env.ANTIGRAVITY_AGENTAPI_EXE || "").trim();

  if (envAddr && envCsrf && IS_MANAGED_SIDECAR) {
    return {
      source: "sidecar-env",
      address: envAddr,
      csrfToken: envCsrf,
      agentApiExe: envAgentApi,
      projectId: String(process.env.ANTIGRAVITY_PROJECT_ID || "").trim(),
      isNativeSidecar: true,
    };
  }

  if (envAddr && envCsrf) {
    return {
      source: "env-fallback",
      address: envAddr,
      csrfToken: envCsrf,
      agentApiExe: envAgentApi,
      projectId: String(process.env.ANTIGRAVITY_PROJECT_ID || "").trim(),
      isNativeSidecar: false,
    };
  }

  return null;
}

function resolveAgentApiExec(ep) {
  const candidates = [];
  if (ep && ep.agentApiExe) candidates.push(ep.agentApiExe);
  if (process.env.ANTIGRAVITY_AGENTAPI_EXE) candidates.push(process.env.ANTIGRAVITY_AGENTAPI_EXE);
  for (const c of candidates) {
    if (c && fs.existsSync(c)) {
      return { command: c, prefixArgs: ["agentapi"] };
    }
  }
  const bat = path.join(GEMINI_DIR, "antigravity", "bin", "agentapi.bat");
  if (fs.existsSync(bat)) {
    try {
      const txt = fs.readFileSync(bat, "utf8");
      const m = txt.match(/"([^"]+language_server[^"]*)"/i);
      if (m && m[1] && fs.existsSync(m[1])) {
        return { command: m[1], prefixArgs: ["agentapi"] };
      }
    } catch (_) {}
  }
  return null;
}

function runAgentApi(ep, args, extraEnv, timeoutMs) {
  const execInfo = resolveAgentApiExec(ep);
  if (!execInfo) {
    return Promise.resolve({ ok: false, error: "agentapi executable not found" });
  }
  return new Promise((resolve) => {
    let settled = false;
    let stdout = "";
    let stderr = "";
    function done(res) {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve(res);
    }
    const env = Object.assign({}, process.env, {
      ANTIGRAVITY_LS_ADDRESS: ep.address,
      ANTIGRAVITY_CSRF_TOKEN: ep.csrfToken,
    }, extraEnv || {});
    const child = spawn(execInfo.command, execInfo.prefixArgs.concat(args), {
      env,
      windowsHide: true,
      shell: false,
      stdio: ["ignore", "pipe", "pipe"],
    });
    const timer = setTimeout(() => {
      try { child.kill(); } catch (_) {}
      done({ ok: false, error: "agentapi timeout" });
    }, timeoutMs || 20000);
    child.stdout.on("data", (d) => { stdout += d.toString("utf8"); });
    child.stderr.on("data", (d) => { stderr += d.toString("utf8"); });
    child.on("error", (err) => done({ ok: false, error: formatErr(err) }));
    child.on("close", (code) => {
      let data = null;
      try { data = JSON.parse(stdout.trim()); } catch (_) {}
      if (code === 0) {
        done({ ok: true, stdout: stdout.trim(), stderr: stderr.trim(), data });
      } else {
        done({
          ok: false,
          error: (stderr || stdout || ("exit code " + code)).trim().slice(0, 320),
          stdout: stdout.trim(),
          stderr: stderr.trim(),
        });
      }
    });
  });
}

function callConversationService(ep, method, payload, timeoutMs) {
  if (!ep || !ep.address || !ep.csrfToken) {
    return Promise.resolve({ ok: false, error: "Antigravity endpoint not available" });
  }
  const { host, port } = parseAddress(ep.address);
  return httpJsonRequest({
    host,
    port,
    reqPath: "/product.v1.ConversationService/" + method,
    method: "POST",
    headers: {
      "Connect-Protocol-Version": "1",
      "x-antigravity-csrf-token": ep.csrfToken,
    },
    bodyObj: payload || {},
    timeoutMs: timeoutMs || 10000,
  });
}

function loadProjectsCatalog() {
  const projects = [];
  const byId = new Map();
  try {
    if (fs.existsSync(PROJECTS_DIR)) {
      const files = fs.readdirSync(PROJECTS_DIR).filter((f) => f.endsWith(".json"));
      for (const f of files) {
        const j = readJsonFile(path.join(PROJECTS_DIR, f), null);
        if (!j || !j.id) continue;
        const isSidecar = Boolean(j.sidecar && j.sidecar.sidecarId) || j.id === "default-cli-project";
        const item = {
          id: String(j.id),
          name: String(j.name || j.id),
          isSidecar,
        };
        projects.push(item);
        byId.set(item.id, item);
      }
    }
  } catch (err) {
    log("WARN", "Failed to scan projects dir: " + formatErr(err));
  }

  // List user projects before sidecar projects.
  projects.sort((a, b) => {
    if (a.isSidecar !== b.isSidecar) return a.isSidecar ? 1 : -1;
    return a.name.localeCompare(b.name);
  });

  return { projects, byId };
}

function loadDiskCachedModels() {
  if (cachedModels && cachedModels.length > 2) return cachedModels;
  const saved = readJsonFile(MODELS_CACHE_PATH, null);
  if (saved && Array.isArray(saved.models) && saved.models.length > 2) {
    cachedModels = saved.models;
    cachedModelsAt = Number(saved.updatedAt) || 0;
    return cachedModels;
  }
  return FALLBACK_MODELS;
}

function refreshModelsInBackground() {
  if (fetchingModels) return;
  if (!fs.existsSync(DEFAULT_AGY_EXE)) return;
  const now = Date.now();
  if (cachedModels && cachedModelsAt && now - cachedModelsAt < 30 * 60 * 1000) return;

  fetchingModels = true;
  execFile(DEFAULT_AGY_EXE, ["models"], { timeout: 25000, windowsHide: true }, (err, stdout) => {
    fetchingModels = false;
    if (!err && stdout) {
      const list = [{ id: "", label: "客户端默认" }];
      const seen = new Set([""]);
      for (const raw of String(stdout).split(/\r?\n/)) {
        const parts = raw.trim().split("\t");
        if (parts.length >= 2 && parts[0] && !seen.has(parts[0])) {
          seen.add(parts[0]);
          list.push({ id: parts[0].trim(), label: parts[1].trim() });
        }
      }
      if (list.length > 2) {
        cachedModels = list;
        cachedModelsAt = Date.now();
        try {
          writeJsonAtomic(MODELS_CACHE_PATH, { updatedAt: cachedModelsAt, models: list });
        } catch (_) {}
      }
    }
  });
}

function getModelsFast() {
  const list = loadDiskCachedModels();
  refreshModelsInBackground();
  return list;
}

function clipText(str, maxLen) {
  const s = String(str || "").replace(/\s+/g, " ").trim();
  const chars = Array.from(s);
  if (chars.length <= maxLen) return s;
  return chars.slice(0, Math.max(1, maxLen - 1)).join("") + "…";
}

function buildFinalPrompt({ mode, instruction, messagesText, attachments, prefs }) {
  const cleanInst = String(instruction || "").trim();
  const cleanMsg = String(messagesText || "").trim();
  const files = Array.isArray(attachments)
    ? attachments.map((x) => String(x || "").trim()).filter(Boolean)
    : [];

  const parts = [];
  if (mode === "followup") {
    parts.push("[来自企业微信补充转发 - 继续追问]");
    parts.push(cleanInst || prefs.defaultFollowupInstruction || DEFAULT_PREFS.defaultFollowupInstruction);
  } else {
    parts.push("[来自企业微信快捷转发]");
    parts.push(cleanInst || prefs.defaultNewInstruction || DEFAULT_PREFS.defaultNewInstruction);
  }

  if (cleanMsg) {
    parts.push("### 转发的企业微信消息\n" + cleanMsg);
  }

  if (files.length > 0) {
    const fileLines = files.map((f) => "- `" + f + "`");
    parts.push(
      "### 附带图片/视频/文件（请优先使用 read_file 查看以下本地文件；若为目录请先列出内容）\n" +
      fileLines.join("\n")
    );
  }

  return parts.join("\n\n");
}

function autoBuildTitle(instruction, messagesText) {
  const src = String(instruction || "").trim() || String(messagesText || "").trim();
  if (!src) return "企微转发问题";
  const firstLine = src.split(/\r?\n/).map((s) => s.trim()).find(Boolean) || "企微转发问题";
  return "企微：" + clipText(firstLine, 26);
}

async function handleSend(body) {
  const ep = getLiveEndpoint();
  if (!ep) {
    return { ok: false, error: "未检测到运行中的 Antigravity 服务，请确认 Antigravity 桌面端已打开。" };
  }

  const prefs = loadPrefs();
  const mode = body.mode === "followup" ? "followup" : "new";
  const instruction = String(body.instruction || "").trim();
  const messagesText = String(body.messagesText || "").trim();
  const attachments = Array.isArray(body.attachments) ? body.attachments.filter(Boolean) : [];
  const model = String(body.model || "").trim();
  const customTitle = String(body.title || "").trim();
  const projectId = String(body.projectId || "").trim();
  const conversationId = String(body.conversationId || "").trim();
  const conversationTitle = String(body.conversationTitle || "").trim();

  if (!instruction && !messagesText && attachments.length === 0) {
    return { ok: false, error: "消息内容、补充指令和附件不能同时为空。" };
  }

  const finalPrompt = buildFinalPrompt({ mode, instruction, messagesText, attachments, prefs });

  if (mode === "followup") {
    if (!conversationId) {
      return { ok: false, error: "请先选择一条要追问的历史会话。" };
    }

    let result = null;
    // 1. If we are running directly as an official Antigravity sidecar, call agentapi --as-user directly
    if (ep.isNativeSidecar) {
      const args = ["send-message", "--as-user"];
      if (model) args.push("--model=" + model);
      args.push(conversationId, finalPrompt);
      const r = await runAgentApi(ep, args, null, 22000);
      if (r.ok) {
        result = { ok: true, via: "sidecar-agentapi", deliveredAsUser: true };
      } else {
        log("WARN", "Direct sidecar send-message --as-user failed: " + r.error);
      }
    }

    // 2. Fallback: agentapi send-message --title=...
    if (!result || !result.ok) {
      const fb = await runAgentApi(
        ep,
        ["send-message", "--title=企微快捷转发追问", conversationId, finalPrompt],
        null,
        22000
      );
      if (fb.ok) {
        result = { ok: true, via: "agentapi-title-fallback", deliveredAsUser: false };
      } else {
        return {
          ok: false,
          error: "历史会话追问失败：" + fb.error + "（请确认 WeCom Quick Forward 插件已在 Antigravity 中启用）",
        };
      }
    }

    savePrefs({
      lastMode: "followup",
      lastFollowupModel: model,
      lastConversationId: conversationId,
      lastConversationTitle: conversationTitle || conversationId,
      bringAgyToFront: body.bringAgyToFront !== undefined ? Boolean(body.bringAgyToFront) : prefs.bringAgyToFront,
    });

    log("INFO", "Sent follow-up to conv=" + conversationId + " via=" + result.via + " asUser=" + result.deliveredAsUser);
    return {
      ok: true,
      mode: "followup",
      conversationId,
      title: conversationTitle || conversationId,
      via: result.via,
      deliveredAsUser: result.deliveredAsUser,
    };
  }

  // mode === "new"
  const createPayload = {
    tags: ["wecom-forward"],
    prompt: [{ text: finalPrompt }],
  };
  if (projectId) createPayload.projectId = projectId;
  if (model) createPayload.model = model;
  if (customTitle) {
    createPayload.title = customTitle;
  } else {
    createPayload.title = autoBuildTitle(instruction, messagesText);
  }

  const res = await callConversationService(ep, "CreateConversation", createPayload, 15000);
  if (res.ok && res.data && res.data.conversation) {
    const conv = res.data.conversation;
    const convTitle = (conv.annotations && conv.annotations.title) || createPayload.title;
    savePrefs({
      lastMode: "new",
      lastProjectId: projectId || prefs.lastProjectId,
      lastModel: model,
      lastConversationId: conv.id,
      lastConversationTitle: convTitle,
      bringAgyToFront: body.bringAgyToFront !== undefined ? Boolean(body.bringAgyToFront) : prefs.bringAgyToFront,
    });
    log("INFO", "Created new conversation id=" + conv.id + " project=" + projectId + " model=" + (model || "default"));
    return {
      ok: true,
      mode: "new",
      conversationId: conv.id,
      title: convTitle,
      via: "ConversationService",
    };
  }

  // Fallback to agentapi new-conversation
  log("WARN", "CreateConversation failed (" + res.error + "), falling back to agentapi new-conversation");
  const args = ["new-conversation"];
  if (model) args.push("--model=" + model);
  if (createPayload.title) args.push("--title=" + createPayload.title.slice(0, 80));
  args.push("--", finalPrompt);
  const extraEnv = projectId ? { ANTIGRAVITY_PROJECT_ID: projectId } : null;
  const fb = await runAgentApi(ep, args, extraEnv, 20000);
  if (fb.ok) {
    const cid = (fb.data && (fb.data.conversationId || fb.data.id)) || "";
    savePrefs({
      lastMode: "new",
      lastProjectId: projectId || prefs.lastProjectId,
      lastModel: model,
      lastConversationId: cid || prefs.lastConversationId,
      lastConversationTitle: createPayload.title,
      bringAgyToFront: body.bringAgyToFront !== undefined ? Boolean(body.bringAgyToFront) : prefs.bringAgyToFront,
    });
    return {
      ok: true,
      mode: "new",
      conversationId: cid,
      title: createPayload.title,
      via: "agentapi-new-conversation",
    };
  }

  return { ok: false, error: "新建会话失败：" + (res.error || fb.error) };
}

async function handleListConversations(queryObj) {
  const ep = getLiveEndpoint();
  if (!ep) {
    return { ok: false, error: "未检测到运行中的 Antigravity 服务", conversations: [] };
  }

  const q = String(queryObj.get("q") || "").trim().toLowerCase();
  const projectFilter = String(queryObj.get("projectId") || "").trim();
  const includeAuto = queryObj.get("includeAuto") === "1" || queryObj.get("includeAuto") === "true";

  const payload = { pageSize: 100, includeArchived: false };
  if (projectFilter) payload.projectId = projectFilter;

  const res = await callConversationService(ep, "ListConversations", payload, 10000);
  if (!res.ok) {
    return { ok: false, error: res.error, conversations: [] };
  }

  const { byId } = loadProjectsCatalog();
  const rawList = Array.isArray(res.data && res.data.conversations) ? res.data.conversations : [];
  const prefs = loadPrefs();
  const out = [];

  for (const c of rawList) {
    if (!c || !c.id) continue;
    const meta = c.metadata || {};
    const ann = c.annotations || {};
    const st = c.state || {};
    if (meta.parentConversationId) continue;

    const pid = String(meta.projectId || "");
    const proj = byId.get(pid);
    const projectName = proj ? proj.name : (pid ? pid.slice(0, 8) : "全局");
    const isAuto = Boolean(proj && proj.isSidecar);
    if (!includeAuto && isAuto) continue;

    const title = String(ann.title || "").trim() || clipText(st.summary || "", 40) || ("会话 " + c.id.slice(0, 8));
    const summary = clipText(st.summary || "", 90);
    const updateTime = st.updateTime || meta.createTime || "";
    const runState = String(st.runState || "RUN_STATE_IDLE");

    if (q) {
      const hay = (title + " " + summary + " " + projectName + " " + c.id).toLowerCase();
      if (!hay.includes(q)) continue;
    }

    out.push({
      id: c.id,
      title,
      summary,
      projectId: pid,
      projectName,
      isAuto,
      runState,
      isRunning: runState === "RUN_STATE_RUNNING",
      updateTime,
      updateTimeShort: formatDateCstShort(updateTime),
      isLastUsed: c.id === prefs.lastConversationId,
    });
  }

  return { ok: true, conversations: out, total: out.length };
}

function cleanupOldAttachments() {
  try {
    ensureDirs();
    const cutoff = Date.now() - 7 * 24 * 3600 * 1000;
    for (const f of fs.readdirSync(ATTACHMENTS_DIR)) {
      const full = path.join(ATTACHMENTS_DIR, f);
      try {
        const st = fs.statSync(full);
        if (st.isFile() && st.mtimeMs < cutoff) {
          fs.unlinkSync(full);
        }
      } catch (_) {}
    }
  } catch (_) {}
}

function readJsonBody(req, maxBytes) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let total = 0;
    req.on("data", (c) => {
      total += c.length;
      if (total > (maxBytes || 2 * 1024 * 1024)) {
        req.destroy();
        reject(new Error("payload too large"));
        return;
      }
      chunks.push(c);
    });
    req.on("end", () => {
      const raw = Buffer.concat(chunks).toString("utf8").trim();
      if (!raw) return resolve({});
      try {
        resolve(JSON.parse(raw));
      } catch (err) {
        reject(new Error("invalid json"));
      }
    });
    req.on("error", reject);
  });
}

function sendJson(res, status, obj) {
  const buf = Buffer.from(JSON.stringify(obj), "utf8");
  res.writeHead(status, {
    "Content-Type": "application/json; charset=utf-8",
    "Content-Length": buf.length,
  });
  res.end(buf);
}

function signalUiEvent(eventName) {
  return new Promise((resolve) => {
    const ps = spawn(
      "powershell.exe",
      [
        "-NoProfile",
        "-NonInteractive",
        "-WindowStyle",
        "Hidden",
        "-Command",
        "try { $e = [System.Threading.EventWaitHandle]::OpenExisting('" + eventName + "'); $e.Set() | Out-Null; $e.Dispose() } catch {}",
      ],
      { windowsHide: true, stdio: "ignore" }
    );
    ps.on("close", () => resolve());
    ps.on("error", () => resolve());
  });
}

function spawnUiTray() {
  if (NO_UI || shuttingDown) return;
  if (!fs.existsSync(UI_SCRIPT_PATH)) {
    log("ERROR", "UI script missing: " + UI_SCRIPT_PATH);
    return;
  }

  const args = [
    "-NoProfile",
    "-ExecutionPolicy",
    "Bypass",
    "-STA",
    "-WindowStyle",
    "Hidden",
    "-File",
    UI_SCRIPT_PATH,
    "-ServerUrl",
    "http://127.0.0.1:" + boundPort,
    "-Token",
    AUTH_TOKEN,
    "-SidecarDir",
    SIDECAR_DIR,
    "-DataDir",
    DATA_DIR,
  ];

  log("INFO", "Launching Windows Tray UI helper...");
  const child = spawn("powershell.exe", args, {
    windowsHide: true,
    stdio: ["ignore", "pipe", "pipe"],
  });
  uiProcess = child;

  child.stdout.on("data", (d) => {
    const t = d.toString("utf8").trim();
    if (t) log("UI", t);
  });
  child.stderr.on("data", (d) => {
    const t = d.toString("utf8").trim();
    if (t) log("UI_ERR", t);
  });
  child.on("close", (code) => {
    uiProcess = null;
    log("INFO", "Tray UI exited with code=" + code);
    if (shuttingDown) return;
    // Exit code 42 = user explicitly clicked "退出托盘"
    if (code === 42) {
      log("INFO", "User exited tray explicitly; stopping server.");
      shutdown(0);
      return;
    }
    if (uiRestartCount < 5) {
      uiRestartCount += 1;
      uiRestartTimer = setTimeout(() => {
        spawnUiTray();
      }, 2500);
      if (uiRestartTimer.unref) uiRestartTimer.unref();
    } else {
      log("ERROR", "Tray UI crashed repeatedly; not restarting further.");
    }
  });
}

async function checkAndHandoffExistingInstance() {
  const prev = readJsonFile(RUNTIME_PATH, null);
  if (!prev || !prev.port || !prev.token) return "proceed";

  const ping = await httpJsonRequest({
    host: "127.0.0.1",
    port: prev.port,
    reqPath: "/api/ping",
    method: "GET",
    headers: { Authorization: "Bearer " + prev.token },
    timeoutMs: 1200,
  });

  if (!ping.ok || !ping.data || !ping.data.ok) {
    return "proceed";
  }

  const prevIsSidecar = Boolean(ping.data.isSidecar);
  const prevLsAddr = String(ping.data.lsAddress || "");
  const myLsAddr = String(process.env.ANTIGRAVITY_LS_ADDRESS || "");

  // If this is a standalone launch and an instance is already alive, just pop up its window and exit!
  if (!IS_SIDECAR) {
    log("INFO", "Existing instance is active on port " + prev.port + "; triggering popup and exiting.");
    await httpJsonRequest({
      host: "127.0.0.1",
      port: prev.port,
      reqPath: "/api/show-popup",
      method: "POST",
      headers: { Authorization: "Bearer " + prev.token },
      bodyObj: {},
      timeoutMs: 2000,
    });
    return "exit";
  }

  // If we ARE a managed Antigravity Sidecar, always take over cleanly from any older instance
  // so Antigravity's sidecar manager stays the sole process owner without restart loops.
  if (IS_MANAGED_SIDECAR) {
    log("INFO", "Managed sidecar taking over from previous instance pid=" + prev.pid + " (prevSidecar=" + prevIsSidecar + ")");
    await httpJsonRequest({
      host: "127.0.0.1",
      port: prev.port,
      reqPath: "/api/shutdown",
      method: "POST",
      headers: { Authorization: "Bearer " + prev.token },
      bodyObj: {},
      timeoutMs: 2000,
    });
    await new Promise((r) => setTimeout(r, 900));
    return "proceed";
  }

  log("INFO", "Another instance already running on port " + prev.port + "; exiting duplicate.");
  return "exit";
}

function shutdown(exitCode) {
  if (shuttingDown) return;
  shuttingDown = true;
  if (uiRestartTimer) clearTimeout(uiRestartTimer);

  const finalize = () => {
    try {
      const cur = readJsonFile(RUNTIME_PATH, null);
      if (cur && cur.pid === process.pid) {
        fs.unlinkSync(RUNTIME_PATH);
      }
    } catch (_) {}
    try {
      if (httpServer) httpServer.close();
    } catch (_) {}
    process.exit(exitCode || 0);
  };

  if (uiProcess) {
    signalUiEvent("Local\\WeComQuickForward_Shutdown").then(() => {
      setTimeout(() => {
        try {
          if (uiProcess && !uiProcess.killed) uiProcess.kill();
        } catch (_) {}
        finalize();
      }, 400);
    });
  } else {
    finalize();
  }
}

async function main() {
  ensureDirs();
  cleanupOldAttachments();

  const handoff = await checkAndHandoffExistingInstance();
  if (handoff === "exit") {
    process.exit(0);
    return;
  }

  httpServer = http.createServer(async (req, res) => {
    const auth = String(req.headers["authorization"] || "");
    if (auth !== "Bearer " + AUTH_TOKEN) {
      sendJson(res, 401, { ok: false, error: "unauthorized" });
      return;
    }

    const url = new URL(req.url || "/", "http://127.0.0.1");

    if (req.method === "GET" && url.pathname === "/api/ping") {
      const ep = getLiveEndpoint();
      sendJson(res, 200, {
        ok: true,
        pid: process.pid,
        isSidecar: IS_SIDECAR,
        lsAddress: ep ? ep.address : "",
        source: ep ? ep.source : "none",
      });
      return;
    }

    if (req.method === "GET" && url.pathname === "/api/bootstrap") {
      const ep = getLiveEndpoint();
      const prefs = loadPrefs();
      const { projects } = loadProjectsCatalog();
      const models = getModelsFast();
      const userProjects = projects.filter((p) => !p.isSidecar);
      let defaultProjectId = prefs.lastProjectId;
      if (!defaultProjectId || !projects.some((p) => p.id === defaultProjectId)) {
        defaultProjectId = (ep && ep.projectId) || (userProjects[0] && userProjects[0].id) || "";
      }
      sendJson(res, 200, {
        ok: true,
        connected: Boolean(ep),
        endpointSource: ep ? ep.source : "none",
        isNativeSidecar: Boolean(ep && ep.isNativeSidecar),
        attachmentsDir: ATTACHMENTS_DIR,
        logPath: LOG_PATH,
        prefs: Object.assign({}, prefs, { lastProjectId: defaultProjectId }),
        projects: userProjects,
        allProjects: projects,
        models,
      });
      return;
    }

    if (req.method === "GET" && url.pathname === "/api/conversations") {
      const result = await handleListConversations(url.searchParams);
      sendJson(res, result.ok ? 200 : 503, result);
      return;
    }

    if (req.method === "POST" && url.pathname === "/api/send") {
      try {
        const body = await readJsonBody(req);
        const result = await handleSend(body);
        sendJson(res, result.ok ? 200 : 500, result);
      } catch (err) {
        sendJson(res, 400, { ok: false, error: formatErr(err) });
      }
      return;
    }

    if (req.method === "POST" && url.pathname === "/api/prefs") {
      try {
        const body = await readJsonBody(req);
        const next = savePrefs(body);
        sendJson(res, 200, { ok: true, prefs: next });
      } catch (err) {
        sendJson(res, 400, { ok: false, error: formatErr(err) });
      }
      return;
    }

    if (req.method === "POST" && url.pathname === "/api/show-popup") {
      await signalUiEvent("Local\\WeComQuickForward_ShowPopup");
      sendJson(res, 200, { ok: true });
      return;
    }

    if (req.method === "POST" && url.pathname === "/api/shutdown") {
      sendJson(res, 200, { ok: true });
      setTimeout(() => shutdown(0), 100);
      return;
    }

    sendJson(res, 404, { ok: false, error: "not found" });
  });

  httpServer.listen(0, "127.0.0.1", () => {
    boundPort = httpServer.address().port;
    writeJsonAtomic(RUNTIME_PATH, {
      pid: process.pid,
      port: boundPort,
      token: AUTH_TOKEN,
      isSidecar: IS_SIDECAR,
      startedAt: nowCstFull(),
    });
    log("INFO", "Backend listening on 127.0.0.1:" + boundPort + " | isSidecar=" + IS_SIDECAR);
    refreshModelsInBackground();
    spawnUiTray();
  });

  process.on("SIGINT", () => shutdown(0));
  process.on("SIGTERM", () => shutdown(0));
}

process.on("uncaughtException", (err) => {
  if (err && err.code === "EPIPE") return;
  log("ERROR", "uncaughtException: " + formatErr(err));
});
process.on("unhandledRejection", (err) => {
  log("ERROR", "unhandledRejection: " + formatErr(err));
});

main().catch((err) => {
  log("ERROR", "fatal startup error: " + formatErr(err));
  process.exit(1);
});
