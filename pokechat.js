/* PokeChat —— 组件选择反馈对话（零依赖，原生 JS）
 * 与 Vibe-Astock 项目版 100% 对齐的功能 + 玻璃风 UI
 *
 * 用法：<script src="pokechat.js"></script>
 *       PokeChat.init();                                    // 零参：自动探测后端，探不到 = 本地模式
 *       PokeChat.init({ endpoint: "http://127.0.0.1:8123" }); // 固定后端
 *       PokeChat.init({ endpoint: "...", directSend: false }); // 旧的队列模式
 *       PokeChat.init({ enabled: true });                   // 生产域名强制挂载（默认 dev-only）
 *
 * 原生宿主（Flutter / Rust / 任意 WebView 容器）：
 *       PokeChat.attachHost({ send: function (msg) { ... } });  // send 由宿主提供，把 msg 交给原生
 *       PokeChat.receive({ type: "pick.selected", payload: {} });  // 宿主 → JS
 *       宿主模式：UI 仍由本文件绘制，拾取交给原生（详见 docs/integration-web.md）
 *
 * 功能（对齐项目版）：
 *   1. 🎯 选择模式：悬停层级高亮（上级虚线 / 最内层实线）→ 点击 → 备注弹窗
 *   2. 备注弹窗：directSend 默认 true —— Enter/Ctrl+Enter 立即发送 / Shift+Enter 换行；
 *      传 directSend:false 恢复旧模式（Enter 加入队列 / Ctrl+Enter 直接发送）；
 *      Home-End 行级 / Ctrl+Home-End 文档级 / IME 输入法保护
 *   3. 队列：常驻悬浮（localStorage 持久化），条目可编辑，批量发送（directSend:false 时启用）
 *   4. 对话面板：IM（左 AI 回复/右用户消息 + 状态标签），左侧索引（直接/组件分组），
 *      底部直接发消息，自动滚动到最新，完整回复展示
 *   5. 任务状态：发送后 等待调度/处理中/已完成 三态
 */
(function (global) {
  "use strict";

  var DEFAULT_ENDPOINT = "";
  var DEFAULT_API_PREFIX = "/api/feedback";
  var QUEUE_KEY = "pokechat-queue";
  var STATUS_KEY = "pokechat-status";
  var ENDPOINT_KEY = "pokechat-endpoint";

  // API 前缀可配：开源 pokechat.py / server.py 用 /api/feedback；
  // 接入其他本地后端（如 /api/ui-feedback 系）时传 apiPrefix。
  // directSend 默认 true：点发送/Enter 立即 POST，不再进入待发送队列。
  // mode: "browser"（默认，DOM 拾取）| "host"（WebView 宿主模式，拾取交给宿主，见 attachHost）
  // transport: "auto"（有后端走 HTTP，没有则交给宿主）| "http" | "host"
  var cfg = {
    endpoint: DEFAULT_ENDPOINT,
    apiPrefix: DEFAULT_API_PREFIX,
    directSend: true,
    mode: "browser",
    transport: "auto"
  };
  // 是否真的配了后端（2026-11-26 修坑 A）：
  // 旧版 hasBackend() = !!(cfg.endpoint || cfg.apiPrefix) 而 apiPrefix 默认非空 → 恒真，
  // 结果「不配后端」也会去 POST 同源 /api/feedback → 失败且不落本地。
  // 现在只有显式配置 / 自动探测成功 / 宿主下发 config 才算有后端，否则老老实实走本地模式。
  var backend = { configured: false, detected: false, probing: false };
  var hostBridge = null;      // 宿主注入的 { send: function(msg){} }
  var hostPicking = false;    // 宿主模式下是否正在原生拾取
  var hostViewport = null;    // 宿主窗口尺寸 {w,h}（宿主 config 下发；单容器模式用来算宿主坐标）
  var hostDevicePixelRatio = 1;
  var surfaceMode = false;    // 宿主单容器模式：容器里只渲染当前 surface（见 setSurface）
  var activeSurface = "launcher";
  var SURFACE_ORDER = ["launcher", "note", "panel"];
  var uiWrap = null;          // 浮窗容器（宿主模式下上报矩形用）
  var rectTimer = null;

  function isDirectSend() { return cfg.directSend !== false; }
  function isHostMode() { return cfg.mode === "host" || !!hostBridge; }
  // 2026-08-22 修复：去掉多余斜杠——api("/") 曾拼出 /api/ui-feedback/ 尾斜杠 → POST 405 发送失败
  function api(path) {
    var p = (path || "").replace(/^\/+/, "").replace(/\/+$/, "");
    return (cfg.endpoint + cfg.apiPrefix).replace(/\/+$/, "") + (p ? "/" + p : "");
  }
  function hasBackend() { return backend.configured; }
  function setBackend(endpoint, apiPrefix) {
    cfg.endpoint = endpoint || "";
    cfg.apiPrefix = apiPrefix || DEFAULT_API_PREFIX;
    backend.configured = true;
    backend.detected = true;
  }
  function clearBackend() { backend.configured = false; }
  function loadSavedEndpoint() {
    try { return localStorage.getItem(ENDPOINT_KEY) || ""; } catch (e) { return ""; }
  }
  function saveEndpoint(endpoint) {
    try {
      if (endpoint) localStorage.setItem(ENDPOINT_KEY, endpoint);
      else localStorage.removeItem(ENDPOINT_KEY);
    } catch (e) {}
  }
  var queue = [];
  var picking = false;
  var picked = null;
  var note = "";
  var directMsg = "";
  var status = { pending: [], processing: [], done: [] };
  var qOpen = false;      // 队列面板（大弹窗）
  var editing = null;     // 正在编辑的队列条目
  var selectedEl = null;
  var sub = {};

  /* ================= 工具 ================= */
  function $(sel, root) { return (root || document).querySelector(sel); }
  function el(tag, cls, html) {
    var n = document.createElement(tag);
    if (cls) n.className = cls;
    if (html != null) n.innerHTML = html;
    return n;
  }
  function esc(s) {
    return String(s == null ? "" : s).replace(/[&<>"']/g, function (c) {
      return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c];
    });
  }
  function loadQueue() {
    try { queue = JSON.parse(localStorage.getItem(QUEUE_KEY) || "[]") || []; } catch (e) { queue = []; }
    // 可选：从后端恢复队列（配 queueApi 时，如 vibe-astock 的 /api/ui-feedback/queue，2026-08-22）
    if (cfg.queueApi && hasBackend()) {
      fetch(cfg.endpoint + cfg.queueApi).then(function (r) { return r.json(); })
        .then(function (d) {
          if (d && Array.isArray(d.items) && d.items.length) { queue = d.items; saveQueue(); renderFloating(); }
        }).catch(function () {});
    }
  }
  function saveQueue() {
    localStorage.setItem(QUEUE_KEY, JSON.stringify(queue));
    // 可选：后端持久化（配 queueApi 时）
    if (cfg.queueApi && hasBackend()) {
      fetch(cfg.endpoint + cfg.queueApi, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ items: queue }) })
        .catch(function () {});
    }
  }
  function post(url, body, cb, errCb) {
    fetch(url, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) })
      .then(function (r) {
        if (!r.ok) throw new Error("HTTP " + r.status);
        return r.json();
      })
      .then(cb)
      .catch(function (e) { if (errCb) errCb(e); });
  }

  /* ================= 玻璃风样式（100% 对齐项目 index.css token，2026-08-22） ================= */
  // 项目暗色主题：背景 hsl(222 47% 6%)、卡 hsl(222 40% 9%)、主色暖橙红 hsl(15 89% 56%)≈#F35D2B、
  // glass 渐变 + 发丝边框 + 内高光 + blur(14px) + 圆角 1rem
  var GLASS_CSS = [
    ":root { --pc-bg:hsl(222 47% 6%); --pc-card:hsl(222 40% 9%); --pc-card-2:rgba(255,255,255,.09);",
    "  --pc-border:rgba(255,232,214,.16); --pc-primary:hsl(15 89% 56%);",
    "  --pc-text:hsl(210 30% 94%); --pc-muted:hsl(215 20% 76%); --pc-muted-2:hsla(215,20%,76%,.6);",
    "  --pc-danger:hsl(0 74% 60%); --pc-warn:hsl(38 92% 55%); --pc-green:hsl(152 55% 46%);",
    "  --pc-hi:rgba(255,255,255,.08); --pc-radius:1rem; }",
    // 2026-08-22 主题内容区不透明方案（用户要求）：内容区（列表逐条/气泡/按钮底）
    // 文字小需更好阅读 → 用更实的半透明白；标题/玻璃层保持低透明度
    "[data-pokechat] { --pc-content:rgba(255,255,255,.13); --pc-content-strong:rgba(255,255,255,.18);",
    "  --pc-content-border:rgba(255,255,255,.24); }",
    // 2026-08-22 整体可读性优化：glass 底色加深（白色叠加 .10/.05）+ 保留毛玻璃 blur + 发丝边框；
    // muted 色提亮（62%→76%）——之前文字在透底上对比度不足看不清
    "[data-pokechat] { font-family: system-ui, sans-serif; color: var(--pc-text); }",
    "[data-pokechat] .pc-glass { background-image: linear-gradient(162deg, rgba(255,255,255,.10), rgba(255,255,255,.05));",
    "  border:1px solid var(--pc-border); border-radius:var(--pc-radius);",
    "  box-shadow: 0 12px 30px rgba(0,0,0,.35), inset 0 1px 0 var(--pc-hi);",
    "  backdrop-filter: blur(14px); -webkit-backdrop-filter: blur(14px); }",
    "[data-pokechat] .pc-btn { background: var(--pc-card-2); color: var(--pc-text); border:1px solid var(--pc-border);",
    "  border-radius:9px; padding:6px 12px; cursor:pointer; font-size:13px; transition: all .15s; }",
    "[data-pokechat] .pc-btn:hover { background: rgba(255,255,255,.14); }",
    "[data-pokechat] .pc-btn-primary { background: var(--pc-primary); color:hsl(222 47% 6%); font-weight:600; border-color:transparent; }",
    "[data-pokechat] .pc-btn-primary:hover { opacity:.9; }",
    "[data-pokechat] .pc-input, [data-pokechat] .pc-textarea { background: rgba(255,255,255,.08); color: var(--pc-text);",
    "  border:1px solid var(--pc-border); border-radius:9px; padding:8px 10px; font-size:13px; width:100%;",
    "  box-sizing:border-box; outline:none; }",
    "[data-pokechat] .pc-input:focus, [data-pokechat] .pc-textarea:focus { border-color: var(--pc-primary); }",
    "[data-pokechat] .pc-modal { position:fixed; inset:0; z-index:2147483000; background:rgba(0,0,0,.55);",
    "  display:flex; align-items:center; justify-content:center; padding:20px; }",
    // ⚠️ 2026-08-22 修复：弹窗的 hidden 加在自身（如 data-pokechat='queue' 元素），
    // 原选择器 [data-pokechat] .hidden 是后代选择器不匹配自身 + 弹窗内联 display:flex 覆盖 → 关不掉
    "[data-pokechat].hidden, [data-pokechat] .hidden { display:none !important; }",
    // 2026-08-22 修复：badge 文字太暗看不清 → 亮色纯文字 + 稍实背景
    "[data-pokechat] .pc-badge { border-radius:6px; padding:1px 6px; font-size:10px; font-weight:700; }",
    "[data-pokechat] .pc-badge-done { background:rgba(52,211,153,.25); color:#6ee7b7; }",
    "[data-pokechat] .pc-badge-proc { background:rgba(251,191,36,.25); color:#fcd34d; }",
    "[data-pokechat] .pc-badge-wait { background:rgba(148,163,184,.25); color:#cbd5e1; }",
    ".pokechat-picking, .pokechat-picking * { cursor: crosshair !important; }",
    ".pokechat-picking *:hover { outline:1px dashed var(--pc-primary) !important; outline-offset:1px; }",
    ".pokechat-picking *:hover:not(:has(*:hover)) { outline:2px solid var(--pc-primary) !important; outline-offset:1px; }",
    // 2026-08-22（155346/160136/162645）：canvas 在部分 WebKit 下 outline/box-shadow 都不渲染，
    // 改在其**父容器**上画实线（:has(> canvas:hover)），canvas 自身规则保留兜底
    ".pokechat-picking canvas:hover { outline:2px solid var(--pc-primary) !important; outline-offset:1px; }",
    ".pokechat-picking div:has(> canvas:hover) { outline:2px solid var(--pc-primary) !important; outline-offset:1px; }",
  ].join("\n");

  /* ================= 选择模式（层级高亮） ================= */
  // 2026-08-23（1105xx）：向上找最近的 data-name 属性（组件标识，反馈里可见）
  function pickName(node) {
    var el = node;
    while (el && el.getAttribute) {
      var dn = el.getAttribute("data-name");
      if (dn) return dn;
      el = el.parentElement;
    }
    return "";
  }
  function pickInfo(node) {
    var cls = Array.prototype.slice.call(node.classList || []).slice(0, 3).join(".");
    var txt = (node.textContent || "").replace(/\s+/g, " ").trim().slice(0, 60);
    return {
      tag: node.tagName.toLowerCase(),
      selector: node.tagName.toLowerCase() + (node.id ? "#" + node.id : "") + (cls ? "." + cls : ""),
      text: txt,
      name: pickName(node),
    };
  }
  function clearOutline() {
    if (selectedEl) { selectedEl.style.outline = ""; selectedEl.style.outlineOffset = ""; selectedEl = null; }
  }
  function startPicking() {
    if (picking) return;
    picking = true;
    if (isHostMode()) {
      // 宿主模式：不做 DOM 拾取（宿主应用不是 DOM），请宿主进入原生拾取态，
      // 宿主收到 pick.start 后会收起 WebView 并自己画高亮。
      hostPicking = true;
      hostSend({ v: 1, type: "pick.start" });
      if (window.__pcRenderPickIcon) window.__pcRenderPickIcon();
      toast("拾取中：在应用里点选控件（右键 / Esc 取消）");
      return;
    }
    document.body.classList.add("pokechat-picking");
    document.addEventListener("mouseover", onOver, true);
    document.addEventListener("click", onClick, true);
    document.addEventListener("contextmenu", onCtx, true);
    document.addEventListener("keydown", onPickKey, true);
    if (window.__pcRenderPickIcon) window.__pcRenderPickIcon();  // 图标切换 X
  }
  function stopPicking() {
    if (!picking) return;
    picking = false;
    if (isHostMode()) {
      if (hostPicking) hostSend({ v: 1, type: "pick.cancel" });
      hostPicking = false;
      renderFloating();
      if (window.__pcRenderPickIcon) window.__pcRenderPickIcon();
      return;
    }
    document.body.classList.remove("pokechat-picking");
    document.removeEventListener("mouseover", onOver, true);
    document.removeEventListener("click", onClick, true);
    document.removeEventListener("contextmenu", onCtx, true);
    document.removeEventListener("keydown", onPickKey, true);
    clearOutline();
    renderFloating();
    if (window.__pcRenderPickIcon) window.__pcRenderPickIcon();  // 图标切回鼠标指针
  }
  // 2026-08-22：PokeChat 自己的 UI（对话窗口/弹窗/悬浮区/控制按钮）都可以被选择反馈，
  // 不做排除——任何元素都可点选
  function onOver(e) {
    var t = e.target;
    if (!t) return;
    clearOutline();
    selectedEl = t;
    // 2026-08-22（183848）：内联样式必须带 !important——否则被 CSS 的
    // .pokechat-picking *:hover 虚线（!important）覆盖，canvas 永远只有虚线。
    // 颜色用主题主色 var(--pc-primary)（跟随 IM 主题）。
    t.style.outline = "2px solid var(--pc-primary) !important";
    t.style.outlineOffset = "1px !important";
  }
  function onClick(e) {
    var t = e.target;
    if (!t) return;
    e.preventDefault(); e.stopPropagation(); e.stopImmediatePropagation();
    var info = pickInfo(t);
    stopPicking();
    selectedEl = t;
    t.style.outline = "2px solid #22c55e";
    openNoteDialog(info);
  }
  function onCtx(e) { e.preventDefault(); stopPicking(); }
  function onPickKey(e) {
    if (e.key === "Escape") stopPicking();
  }
  // 全局 Ctrl+F 启动/退出选择模式（对齐项目版；拦截浏览器查找，2026-08-22）
  document.addEventListener("keydown", function (e) {
    if (isHostMode()) return;  // 宿主模式：快捷键由宿主负责（否则两边互相抵消）
    if (e.key === "f" && (e.ctrlKey || e.metaKey) && !e.shiftKey) {
      e.preventDefault();
      if (picking) stopPicking(); else startPicking();
    }
  }, true);

  /* ================= 备注弹窗（对齐项目版） ================= */
  // 弹窗互斥（2026-08-22）：React 原版是条件渲染天然互斥，PokeChat 常驻 DOM + hidden
  // 切换必须手动互斥——打开任一弹窗先关掉其他弹窗，避免叠开
  function closeAllDialogs(except) {
    [["note", "note"], ["edit", "edit"], ["queue", "queue"]].forEach(function (pair) {
      if (pair[1] !== except) {
        var m = $("[data-pokechat='" + pair[0] + "']");
        if (m) m.classList.add("hidden");
      }
    });
  }
  function currentPath() {
    if (picked && (picked.path || picked.route)) return picked.path || picked.route;
    return location.pathname + location.search;
  }
  function openNoteDialog(info) {
    picked = info;
    note = "";
    // 2026-08-22 修复：IM 窗口开着时使用组件反馈，弹窗会自动消失——不能再 closeAllDialogs("note")
    // 关掉 queue（IM 窗口）。只关编辑弹窗，note 叠加在 IM 之上（z-index 3002）
    var editDlg = $("[data-pokechat='edit']");
    if (editDlg) editDlg.classList.add("hidden");
    var m = $("[data-pokechat='note']");
    $("[data-pc-path]", m).textContent = info.path || info.route || (location.pathname + location.search);
    $("[data-pc-sel]", m).textContent = info.selector;
    // 2026-08-23（1105xx）：弹窗显示组件 data-name（无则隐藏该行）
    var nmEl = $("[data-pc-name]", m);
    if (nmEl) { nmEl.textContent = info.name || ""; nmEl.closest("div").style.display = info.name ? "" : "none"; }
    $("[data-pc-txt]", m).textContent = info.text || "（无文本）";
    var ta = $("[data-pc-note]", m);
    ta.value = "";
    note = "";
    m.classList.remove("hidden");
    scheduleRects();
    // 打开时同步按钮 disabled（备注为空禁用提交）；按钮集合随 directSend 模式不同
    ["[data-pc-sendnow]", "[data-pc-sendd]", "[data-pc-add]"].forEach(function (sel) {
      var b = $(sel, m);
      if (b) { b.disabled = true; b.style.opacity = ".5"; }
    });
    ta.focus();
    hostSend({ v: 1, type: "ui.focus", surface: "note" });
  }
  function closeNoteDialog() { $("[data-pokechat='note']").classList.add("hidden"); picked = null; clearOutline(); scheduleRects(); if (surfaceMode) setSurface("launcher"); }
  function addToQueue() {
    // 2026-08-22（143013）：从备注弹窗 DOM 读值，不依赖共享全局 note 变量
    var ta = $("[data-pokechat='note'] [data-pc-note]");
    var v = ta ? (ta.value || "") : (note || "");
    if (!picked || !v.trim()) return;
    queue.push({ path: currentPath(), selector: picked.selector, text: picked.text, note: v, name: picked.name, image: picked.image || "", ts: Date.now() });
    saveQueue(); renderFloating();
    closeNoteDialog();
    toast("已加入反馈队列（共 " + queue.length + " 条），Ctrl+F 可再次选择");
  }
  function sendDirectFromDialog() {
    var ta = $("[data-pokechat='note'] [data-pc-note]");
    var v = ta ? (ta.value || "") : (note || "");
    if (!picked || !v.trim()) return;
    // directSend：发送成功才关闭弹窗；失败保留输入，避免用户丢内容
    sendFeedback([{ path: currentPath(), selector: picked.selector, text: picked.text, note: v, name: picked.name, image: picked.image || "" }], {
      onSuccess: closeNoteDialog
    });
  }
  function sendFeedback(items, callbacks) {
    var cbs = callbacks || {};
    if (hasBackend()) {
      post(api("/"), { items: items }, function () {
        refreshStatus();
        toast("已发送，等待 AI 处理");
        if (cbs.onSuccess) cbs.onSuccess();
      }, function () {
        // 修坑 A：发送失败不丢内容——转存本地队列，并提示可稍后重试
        items.forEach(function (it) { queue.push({ path: it.path, selector: it.selector, text: it.text, note: it.note, name: it.name, image: it.image || "", ts: Date.now(), local: true }); });
        saveQueue(); renderFloating(); renderConnectHint();
        toast("发送失败：已存本地队列，检查反馈服务后可重试");
        if (cbs.onError) cbs.onError();
      });
      return;
    }
    if (isHostSubmit()) {
      // 宿主模式且没有 HTTP 后端：交给宿主落盘（Flutter/Rust 自己的 Store）
      hostSend({ v: 1, type: "submit", items: items });
      toast("已发送给宿主，等待处理");
      if (cbs.onSuccess) cbs.onSuccess();
      return;
    }
    items.forEach(function (it) { queue.push({ path: it.path, selector: it.selector, text: it.text, note: it.note, name: it.name, image: it.image || "", ts: Date.now(), local: true }); });
    saveQueue(); renderFloating(); renderConnectHint();
    toast("本地模式：已记录在浏览器（未连接服务）");
    if (cbs.onSuccess) cbs.onSuccess();
  }
  function isHostSubmit() { return isHostMode() && !hasBackend(); }

  /* ================= 队列编辑 ================= */
  function openEdit(it, readonly) {
    editing = it; note = it.note || "";  // 2026-08-22：无 note 字段时防空（note.trim 崩溃/保存空）
    // 2026-08-22 修复：编辑弹窗要**叠加**在 IM 窗口之上（React 原版两层同显）。
    // 只关备注弹窗，保留 IM 窗口；z-index 由 buildEditDialog 的 2147483001 保证在上层
    var noteDlg = $("[data-pokechat='note']");
    if (noteDlg) noteDlg.classList.add("hidden");
    // 仅 pending 可编辑：打开编辑时标记 editing=true，AI 循环跳过（2026-08-22 用户要求）
    if (!readonly && it.ts && !it.local) {
      fetch(api("/") + "/" + it.ts, { method: "PUT", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ editing: true }) })
        .catch(function () {});
    }
    var m = $("[data-pokechat='edit']");
    $("[data-pc-path]", m).textContent = it.path;
    $("[data-pc-sel]", m).textContent = it.selector;
    // 2026-08-23（1105xx）：编辑/查看弹窗也显示组件名称
    var nmEl = $("[data-pc-name]", m);
    if (nmEl) { nmEl.textContent = it.name || ""; nmEl.closest("div").style.display = it.name ? "" : "none"; }
    $("[data-pc-txt]", m).textContent = it.text || "（无文本）";
    var ta = $("[data-pc-note]", m);
    ta.value = it.note;
    // 2026-08-22 用户要求：处理中/已完成点开=只读（能看不能发送）
    ta.readOnly = !!readonly;
    ta.style.background = readonly ? "rgba(255,255,255,.35)" : "rgba(255,255,255,.75)";
    var save = $("[data-pc-save]", m);
    var title = $("[data-pc-edit-title]", m);
    if (title) title.textContent = readonly ? "查看反馈" : "编辑队列条目";
    if (save) {
      save.style.display = readonly ? "none" : "";
      save.disabled = !it.note.trim(); save.style.opacity = it.note.trim() ? "1" : ".5";
    }
    m.classList.remove("hidden");
  }
  function closeEdit(skipPut) {
    $("[data-pokechat='edit']").classList.add("hidden");
    // 2026-08-22 修复（143013「保存后数据没了」）：saveEdit 已在一个 PUT 里
    // 带 note + editing:false，这里再发一个**无 note** 的 PUT 会与其竞态；
    // saveEdit 传 skipPut=true 跳过，避免覆盖/丢失备注
    if (!skipPut && editing && editing.ts && !editing.local) {
      fetch(api("/") + "/" + editing.ts, { method: "PUT", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ editing: false }) })
        .catch(function () {});
    }
    editing = null;
  }
  function updateStatusItem(ts, newNote) {
    // 2026-08-22（143013）：保存后本地立即更新列表，不等 PUT 响应/refreshStatus 竞态
    status.pending = (status.pending || []).map(function (x) { return x.ts === ts ? Object.assign({}, x, { note: newNote }) : x; });
    renderQueueDialog();
  }
  function saveEdit() {
    if (!editing) return;
    userScrolledAway = false;  // 2026-08-22：编辑保存后自动到底部
    // ⚠️ 2026-08-22（143013「保存后数据没了」）：**从 textarea DOM 读值**做事实来源——
    // 全局 note 变量可能因弹窗切换/重置与输入框不同步（保存空/旧值），DOM 永远是当前输入
    var ta = $("[data-pc-note]");
    var newNote = ta ? (ta.value || "") : (note || "");
    if (editing.ts && !editing.local) {
      // 已提交反馈：一次 PUT 带 note + 清除 editing 标记（AI 恢复处理）
      var ts = editing.ts;
      fetch(api("/") + "/" + ts, { method: "PUT", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ note: newNote, editing: false }) })
        .then(function () { updateStatusItem(ts, newNote); refreshStatus(); toast("已更新，AI 将按新备注处理"); })
        .catch(function () { toast("更新失败，稍后重试"); });
      closeEdit(true);
    } else {
      queue = queue.map(function (x) { return x.ts === editing.ts ? Object.assign({}, x, { note: newNote }) : x; });
      saveQueue(); renderFloating(); renderQueueDialog(); closeEdit(true);  // 2026-08-22：本地队列保存后同步刷新 IM 列表
    }
  }
  function removeQueueItem(ts) { queue = queue.filter(function (x) { return x.ts !== ts; }); saveQueue(); renderFloating(); }
  function clearQueue() { queue = []; saveQueue(); renderFloating(); }
  function sendQueue() {
    if (!queue.length) return;
    var items = queue.map(function (q) { return { path: q.path, selector: q.selector, text: q.text, note: q.note, name: q.name, image: q.image || "" }; });
    userScrolledAway = false;  // 2026-08-22：批量发送后自动到底部
    if (hasBackend()) {
      post(api("/"), { items: items }, function () { queue = []; saveQueue(); renderFloating(); refreshStatus(); toast("已发送 " + items.length + " 条反馈，等待 AI 处理"); }, function () { toast("发送失败：队列已保留，可稍后重试"); });
      return;
    }
    if (isHostSubmit()) {
      hostSend({ v: 1, type: "submit", items: items });
      queue = [];
      saveQueue();
      renderFloating();
      toast("已发送给宿主，等待处理");
      qOpen = false;
      renderQueueDialog();
      scheduleRects();
      return;
    }
    renderConnectHint();
    toast("本地模式：未连接服务，队列保留在浏览器");
  }

  /* ================= 状态轮询 ================= */
  function refreshStatus() {
    if (!hasBackend()) return;
    fetch(api("/status")).then(function (r) { return r.json(); })
      .then(function (d) {
        status = d;
        renderQueueDialog();
        renderFloating();  // 2026-08-22 修复：状态变化同步悬浮按钮（数字 + 处理中 ping 点）
      }).catch(function () {});
  }

  /* ================= UI：悬浮区（任务上 / 队列+🎯 下，对齐项目版） ================= */
  function buildUI() {
    var css = document.createElement("style");
    css.textContent = GLASS_CSS;
    document.head.appendChild(css);

    var wrap = el("div", null);
    wrap.setAttribute("data-pokechat", "");
    // 2026-08-22：浮窗 z-index 降到 2000——之前 2147483000 会盖住任务队列悬浮窗
    // （TaskFloating 面板 z-3000）；弹窗（modal）仍保持 2147483000+ 永远最上
    wrap.style.cssText = "position:fixed;bottom:80px;left:16px;z-index:2000;display:flex;flex-direction:column;align-items:flex-start;gap:8px;";

    // 队列 + 🎯（下）—— 对齐项目版：队列按钮带处理中 ping 点；🎯 用 lucide MousePointerClick SVG 图标
    var row = el("div", null);
    row.style.cssText = "display:flex;align-items:center;gap:8px;";
    var queueBtn = el("button", "pc-btn pc-btn-primary pc-glass", null);
    queueBtn.innerHTML = "<span data-pc-flabel>" + (isDirectSend() ? "反馈对话" : "反馈队列") + "</span>";  // 2026-08-22：固定 label 节点，渲染只改文本不重建
    queueBtn.style.cssText = "background:var(--pc-primary);color:#fff;border-radius:999px;padding:8px 14px;font-weight:700;font-size:12px;";
    queueBtn.onclick = function () {
      if (surfaceMode) { setSurface("panel"); return; }
      qOpen = !qOpen;
      if (qOpen) closeAllDialogs("queue");  // 打开对话时关闭其他弹窗（2026-08-22 互斥）
      renderQueueDialog();
      scheduleRects();
    };
    var qDot = el("span", null);
    qDot.style.cssText = "display:none;width:8px;height:8px;border-radius:50%;background:#fbbf24;box-shadow:0 0 0 0 rgba(251,191,36,.5);animation:pc-ping 1.5s cubic-bezier(0,0,.2,1) infinite;margin-left:4px;";
    qDot.setAttribute("data-pc-qdot", "");
    queueBtn.appendChild(qDot);
    var pickBtn = el("button", "pc-glass", null);
    pickBtn.setAttribute("data-pc-pickbtn", "");
    pickBtn.style.cssText = "position:relative;width:32px;height:32px;display:flex;align-items:center;justify-content:center;border-radius:12px;box-shadow:0 8px 20px rgba(0,0,0,.4);transition:transform .15s;";
    // 2026-08-22 用户要求：100% 对齐 trade 项目代码
    //   {picking ? <X className="h-5 w-5 text-primary" /> : <MousePointerClick className="h-5 w-5 text-primary" />}
    // 选择模式激活时显示 X（20px），未激活显示 MousePointerClick（20px）
    var MPC_PATHS = '<path d="M14 4.1 12 6"/><path d="m5.1 8-2.9-.8"/><path d="m6 12-1.9 2"/><path d="M7.2 2.2 8 5.1"/><path d="M9.037 9.69a.498.498 0 0 1 .653-.653l11 4.5a.5.5 0 0 1-.074.949l-4.349 1.041a1 1 0 0 0-.74.739l-1.04 4.35a.5.5 0 0 1-.95.074z"/>';
    var X_PATHS = '<path d="M18 6 6 18"/><path d="m6 6 12 12"/>';
    function renderPickIcon() {
      pickBtn.innerHTML = '<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">' + (picking ? X_PATHS : MPC_PATHS) + '</svg>';
      pickBtn.querySelector("svg").style.color = "var(--pc-primary)";
    }
    renderPickIcon();
    window.__pcRenderPickIcon = renderPickIcon;  // startPicking/stopPicking 里同步图标
    pickBtn.title = "选择组件（Ctrl+F）";
    pickBtn.onclick = function () { picking ? stopPicking() : startPicking(); renderPickIcon(); };
    pickBtn.onmouseenter = function () { pickBtn.style.transform = "scale(1.05)"; };
    pickBtn.onmouseleave = function () { pickBtn.style.transform = ""; };
    row.appendChild(queueBtn); row.appendChild(pickBtn);
    wrap.appendChild(row);

    // 本地模式引导（坑 A）：没连上服务时显示，点开可填地址连接
    var connectBtn = el("button", "pc-btn pc-glass hidden", "未连接服务 · 点此连接");
    connectBtn.setAttribute("data-pc-connect", "");
    connectBtn.style.cssText = "font-size:11px;padding:4px 10px;border-radius:999px;";
    connectBtn.onclick = openConnectDialog;
    wrap.appendChild(connectBtn);

    document.body.appendChild(wrap);
    uiWrap = wrap;
    window.addEventListener("resize", scheduleRects);
    if (window.ResizeObserver) {
      try {
        var rectObserver = new ResizeObserver(function () { scheduleRects(); });
        rectObserver.observe(wrap);
      } catch (e) {}
    }
    if (!document.getElementById("pc-ping-kf")) {
      var pk = document.createElement("style");
      pk.id = "pc-ping-kf";
      pk.textContent = "@keyframes pc-ping { 75%,100% { box-shadow:0 0 0 6px rgba(251,191,36,0); } }";
      document.head.appendChild(pk);
    }

    // 2026-08-22 修复：任务提示条从右下角移到**左下角悬浮区、反馈队列上方**（对齐本地项目布局，
    // 之前右下角显示被悬浮按钮挡住）
    var taskBar = el("div", "pc-glass hidden");
    taskBar.setAttribute("data-pokechat", "taskbar");
    taskBar.style.cssText = "display:none;padding:6px 12px;font-size:11px;color:#fbbf24;align-items:center;gap:6px;";
    taskBar.innerHTML = '<span class="pc-spin" style="display:inline-block;width:10px;height:10px;border:2px solid rgba(251,191,36,.3);border-top-color:#fbbf24;border-radius:50%;animation:pc-spin 1s linear infinite;"></span><span data-pc-task-text>任务处理中…</span>';
    wrap.insertBefore(taskBar, wrap.firstChild);
    if (!document.getElementById("pc-spin-kf")) {
      var kf = document.createElement("style");
      kf.id = "pc-spin-kf";
      kf.textContent = "@keyframes pc-spin { to { transform: rotate(360deg); } }";
      document.head.appendChild(kf);
    }

    // 备注弹窗
    buildNoteDialog();
    // 编辑弹窗
    buildEditDialog();
    // 队列对话大弹窗
    buildQueueDialog();
    // 滚动智能跟随：「回到底部」按钮（2026-08-22 用户要求）
    setupScrollBtn(document.querySelector("[data-pokechat='queue']"));

    // 宿主模式：备注卡 / 对话面板尺寸变化时上报矩形（宿主据此摆放 WebView）
    if (window.ResizeObserver) {
      try {
        var panelObserver = new ResizeObserver(function () { scheduleRects(); });
        ["[data-pokechat='note']", "[data-pokechat='queue']"].forEach(function (sel) {
          var node = document.querySelector(sel);
          if (node) panelObserver.observe(node);
        });
      } catch (e) {}
    }
  }

  function buildNoteDialog() {
    var m = el("div", "pc-modal hidden");
    m.setAttribute("data-pokechat", "note");
    // z-index 3002：高于 edit(3001) 和 queue(3000)——IM 窗口开着时组件反馈弹窗叠加在其上（2026-08-22）
    m.style.cssText = "position:fixed;inset:0;z-index:2147483002;background:rgba(0,0,0,.5);display:flex;align-items:center;justify-content:center;padding:24px;";
    m.onclick = function (e) { if (e.target === m) closeNoteDialog(); };
    // 组件反馈弹窗：白底深字（2026-08-22 用户反馈看不清；与编辑弹窗同款，保持玻璃圆角风格）
    m.innerHTML =
      '<div style="width:672px;max-width:94vw;padding:20px;border-radius:16px;' +
      '  background:linear-gradient(162deg, rgba(255,255,255,.20), rgba(255,255,255,.10));' +
      '  border:1px solid rgba(255,255,255,.25); box-shadow:0 12px 30px rgba(0,0,0,.35);' +
      '  backdrop-filter:blur(14px); -webkit-backdrop-filter:blur(14px); color:hsl(222 47% 8%);">' +
      '  <div style="display:flex;align-items:center;justify-content:space-between;margin-bottom:8px;">' +
      '    <span style="font-weight:700;font-size:14px;color:hsl(222 47% 10%);">组件反馈</span>' +
      '    <button data-pc-close style="background:none;border:none;color:hsl(222 20% 35%);cursor:pointer;padding:4px;display:flex;" title="取消">' +
      '      <svg xmlns="http://www.w3.org/2000/svg" width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="m15 18-6-6 6-6"/></svg>' +
      '    </button>' +
      '  </div>' +
      '  <div style="margin-bottom:8px;background:rgba(255,255,255,.55);border-radius:9px;padding:8px 10px;font-size:11px;color:hsl(222 25% 30%);line-height:1.6;">' +
      '    <div>页面：<span style="font-family:monospace;color:hsl(222 45% 12%);font-weight:600;" data-pc-path></span></div>' +
      '    <div>组件：<span style="font-family:monospace;color:hsl(222 45% 12%);font-weight:600;" data-pc-sel></span></div>' +
      '    <div>名称：<span style="font-family:monospace;color:hsl(222 45% 12%);font-weight:600;" data-pc-name></span></div>' +
      '    <div style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap;" title=""><span>内容：</span><span data-pc-txt></span></div>' +
      '  </div>' +
      '  <textarea data-pc-note rows="6" placeholder="备注：想怎么改？（如：把这里改成红色、加个筛选按钮…）' + (isDirectSend() ? 'Enter 发送，Shift+Enter 换行' : 'Enter 加入队列，Shift+Enter 换行') + '" style="margin-bottom:8px;resize:none;width:100%;box-sizing:border-box;' +
      '    background:rgba(255,255,255,.75); color:hsl(222 45% 12%); border:1px solid rgba(0,0,0,.15); border-radius:9px; padding:8px 10px; font-size:13px; outline:none;"></textarea>' +
      '  <div style="display:flex;justify-content:flex-end;gap:8px;">' +
      '    <button data-pc-cancel style="background:none;border:none;color:hsl(222 20% 35%);cursor:pointer;padding:6px 12px;font-size:13px;">取消</button>' +
      (isDirectSend()
        ? '    <button data-pc-sendnow style="background:var(--pc-primary);color:#fff;font-weight:600;border:none;border-radius:9px;padding:6px 14px;cursor:pointer;font-size:13px;" title="Enter">发送（Enter）</button>'
        : '    <button data-pc-sendd style="border:1px solid var(--pc-primary);color:var(--pc-primary);background:rgba(255,255,255,.5);border-radius:9px;padding:6px 12px;cursor:pointer;font-size:13px;" title="Ctrl+Enter">直接发送（Ctrl+Enter）</button>' +
          '    <button data-pc-add style="background:var(--pc-primary);color:#fff;font-weight:600;border:none;border-radius:9px;padding:6px 14px;cursor:pointer;font-size:13px;" title="Enter">加入队列（Enter）</button>') +
      '  </div>' +
      '</div>';
    $("[data-pc-cancel]", m).onclick = closeNoteDialog;
    $("[data-pc-close]", m).onclick = closeNoteDialog;
    var addBtn = $("[data-pc-add]", m);
    if (addBtn) addBtn.onclick = addToQueue;
    var senddBtn = $("[data-pc-sendd]", m);
    if (senddBtn) senddBtn.onclick = sendDirectFromDialog;
    var sendNowBtn = $("[data-pc-sendnow]", m);
    if (sendNowBtn) sendNowBtn.onclick = sendDirectFromDialog;
    function syncBtns() {  // 备注为空时禁用提交按钮（两种模式按钮集合不同）
      var has = note.trim().length > 0;
      ["[data-pc-sendnow]", "[data-pc-sendd]", "[data-pc-add]"].forEach(function (sel) {
        var b = $(sel, m);
        if (b) { b.disabled = !has; b.style.opacity = has ? "1" : ".5"; }
      });
    }
    var ta = $("[data-pc-note]", m);
    ta.addEventListener("input", function () { note = ta.value; syncBtns(); });
    ta.addEventListener("keydown", function (e) {
      // ⚠️ 2026-08-22 修复：原生 JS 用 e.isComposing（e.nativeEvent 是 React 合成事件属性，
      // 在原生事件里恒为 undefined，导致 IME 输入法按 Enter 确认候选词时误触发"加入队列"→弹窗消失）
      if (e.isComposing || e.keyCode === 229) return;
      var elNode = ta;
      if (e.key === "Home") {
        e.preventDefault();
        if (e.ctrlKey || e.metaKey) elNode.selectionStart = elNode.selectionEnd = 0;
        else { var ls = elNode.value.lastIndexOf("\n", elNode.selectionStart - 1) + 1; elNode.selectionStart = elNode.selectionEnd = ls; }
      } else if (e.key === "End") {
        e.preventDefault();
        if (e.ctrlKey || e.metaKey) elNode.selectionStart = elNode.selectionEnd = elNode.value.length;
        else { var nl = elNode.value.indexOf("\n", elNode.selectionStart); elNode.selectionStart = elNode.selectionEnd = nl === -1 ? elNode.value.length : nl; }
      } else if (e.key === "Enter" && (e.ctrlKey || (isDirectSend() && !e.shiftKey))) {
        e.preventDefault(); if (note.trim()) sendDirectFromDialog();
      }
      else if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); if (note.trim()) addToQueue(); }
    });
    document.body.appendChild(m);
  }

  function buildEditDialog() {
    var m = el("div", "pc-modal hidden");
    m.setAttribute("data-pokechat", "edit");
    // z-index 比 IM 窗口高 1（2026-08-22）：编辑弹窗叠加在 IM 窗口之上
    m.style.cssText = "position:fixed;inset:0;z-index:2147483001;background:rgba(0,0,0,.5);display:flex;align-items:center;justify-content:center;padding:24px;";
    m.onclick = function (e) { if (e.target === m) closeEdit(); };
    // 编辑弹窗卡片：稍白背景 + 深色字体（2026-08-22 用户反馈看不清；保持玻璃圆角风格不变）
    m.innerHTML =
      '<div style="width:672px;max-width:94vw;padding:20px;border-radius:16px;' +
      '  background:linear-gradient(162deg, rgba(255,255,255,.20), rgba(255,255,255,.10));' +
      '  border:1px solid rgba(255,255,255,.25); box-shadow:0 12px 30px rgba(0,0,0,.35);' +
      '  backdrop-filter:blur(14px); -webkit-backdrop-filter:blur(14px); color:hsl(222 47% 8%);">' +
      '  <div style="display:flex;align-items:center;justify-content:space-between;margin-bottom:8px;">' +
      '    <span data-pc-edit-title style="font-weight:700;font-size:14px;color:hsl(222 47% 10%);">编辑队列条目</span>' +
      '    <button data-pc-close style="background:none;border:none;color:hsl(222 20% 35%);cursor:pointer;padding:4px;display:flex;" title="取消">' +
      '      <svg xmlns="http://www.w3.org/2000/svg" width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="m15 18-6-6 6-6"/></svg>' +
      '    </button>' +
      '  </div>' +
      '  <div style="margin-bottom:8px;background:rgba(255,255,255,.55);border-radius:9px;padding:8px 10px;font-size:11px;color:hsl(222 25% 30%);line-height:1.6;">' +
      '    <div>页面：<span style="font-family:monospace;color:hsl(222 45% 12%);font-weight:600;" data-pc-path></span></div>' +
      '    <div>组件：<span style="font-family:monospace;color:hsl(222 45% 12%);font-weight:600;" data-pc-sel></span></div>' +
      '    <div>名称：<span style="font-family:monospace;color:hsl(222 45% 12%);font-weight:600;" data-pc-name></span></div>' +
      '    <div style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap;" title=""><span>内容：</span><span data-pc-txt></span></div>' +
      '  </div>' +
      '  <textarea data-pc-note rows="6" placeholder="备注：想怎么改？Enter 保存 · Shift+Enter 换行" style="margin-bottom:8px;resize:none;width:100%;box-sizing:border-box;' +
      '    background:rgba(255,255,255,.75); color:hsl(222 45% 12%); border:1px solid rgba(0,0,0,.15); border-radius:9px; padding:8px 10px; font-size:13px; outline:none;"></textarea>' +
      '  <div style="display:flex;justify-content:flex-end;gap:8px;">' +
      '    <button data-pc-cancel style="background:none;border:none;color:hsl(222 20% 35%);cursor:pointer;padding:6px 12px;font-size:13px;">取消</button>' +
      '    <button data-pc-save style="background:var(--pc-primary);color:#fff;font-weight:600;border:none;border-radius:9px;padding:6px 14px;cursor:pointer;font-size:13px;" title="Enter">保存（Enter）</button>' +
      '  </div>' +
      '</div>';
    $("[data-pc-cancel]", m).onclick = closeEdit;
    $("[data-pc-close]", m).onclick = closeEdit;
    $("[data-pc-save]", m).onclick = saveEdit;
    var ta = $("[data-pc-note]", m);
    function syncSave() {
      var has = note.trim().length > 0;
      var save = $("[data-pc-save]", m);
      if (save) { save.disabled = !has; save.style.opacity = has ? "1" : ".5"; }
    }
    ta.addEventListener("input", function () { note = ta.value; syncSave(); });
    ta.addEventListener("keydown", function (e) {
      // 2026-08-22 修复：原生 JS 用 e.isComposing（同备注弹窗）
      if (e.isComposing || e.keyCode === 229) return;
      var elNode = ta;
      if (e.key === "Home") {
        e.preventDefault();
        if (e.ctrlKey || e.metaKey) elNode.selectionStart = elNode.selectionEnd = 0;
        else { var ls = elNode.value.lastIndexOf("\n", elNode.selectionStart - 1) + 1; elNode.selectionStart = elNode.selectionEnd = ls; }
      } else if (e.key === "End") {
        e.preventDefault();
        if (e.ctrlKey || e.metaKey) elNode.selectionStart = elNode.selectionEnd = elNode.value.length;
        else { var nl = elNode.value.indexOf("\n", elNode.selectionStart); elNode.selectionStart = elNode.selectionEnd = nl === -1 ? elNode.value.length : nl; }
      } else if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); if (note.trim()) saveEdit(); }
    });
    document.body.appendChild(m);
  }

  function buildQueueDialog() {
    var d = el("div", "pc-modal hidden");
    d.setAttribute("data-pokechat", "queue");
    d.style.cssText = "position:fixed;inset:0;z-index:2147483000;background:rgba(0,0,0,.5);display:flex;align-items:center;justify-content:center;padding:24px;";
    d.onclick = function (e) { if (e.target === d) { qOpen = false; d.classList.add("hidden"); scheduleRects(); if (surfaceMode) setSurface("launcher"); } };
    // 100% 对齐项目版 IM 窗口：glass rounded-2xl h-[75vh] max-w-3xl +
    // 顶部计数 + 左索引（直接/组件分组）+ 右对话（用户右/AI 左）+ 待发送区 + 直接发送
    d.innerHTML =
      '<div class="pc-glass" style="width:883px;max-width:96vw;height:75vh;display:flex;flex-direction:column;overflow:hidden;border-radius:16px;position:relative;">' +
      '  <div style="padding:10px 16px;border-bottom:1px solid var(--pc-border);display:flex;justify-content:space-between;align-items:center;">' +
      '    <b style="font-size:14px;">反馈对话</b>' +
      '    <div style="font-size:12px;font-weight:600;color:var(--pc-text);display:flex;gap:14px;align-items:center;">' +
      '      <span>等待 <b data-pc-n-pending style="color:#fcd34d">0</b></span>' +
      '      <span>处理中 <b data-pc-n-processing style="color:#fcd34d">0</b></span>' +
      '      <span>已完成 <b data-pc-n-done style="color:#6ee7b7">0</b></span>' +
      '      <button data-pc-theme-btn style="background:none;border:none;color:var(--pc-muted);cursor:pointer;padding:2px 6px;font-size:14px;line-height:1;" title="主题设置（橙/蓝/紫 × 亮/暗）">🎨</button>' +
      '      <button data-pc-dlg-close style="background:var(--pc-content);border:1px solid var(--pc-content-border);color:var(--pc-text);cursor:pointer;width:28px;height:28px;border-radius:50%;display:flex;align-items:center;justify-content:center;font-size:14px;line-height:1;transition:background .15s;" title="关闭">✕</button>' +
      '    </div>' +
      '  </div>' +
      '  <div style="display:flex;flex:1;min-height:0;">' +
      // 2026-08-22 内容区方案：索引区 + 对话列表容器也套内容区背景（列表整体有底色，
      // 逐条 wrap 再叠一层，层次清晰）——用户反馈「反馈列表没应用主项目内容区」
      '    <div data-pc-index style="width:176px;border-right:1px solid var(--pc-content-border);overflow-y:auto;padding:8px;flex-shrink:0;background:rgba(255,255,255,.07);"></div>' +
      '    <div style="flex:1;display:flex;flex-direction:column;min-width:0;">' +
      '      <div data-pc-body style="flex:1;overflow-y:auto;padding:12px 16px;background:rgba(255,255,255,.05);"></div>' +
      '      <div data-pc-pend style="border-top:1px solid var(--pc-border);padding:8px 12px 0;display:none;"></div>' +
      '      <button data-pc-scrollbtn style="display:none;position:absolute;right:24px;bottom:120px;z-index:20;background:var(--pc-primary);color:#fff;border:none;border-radius:999px;padding:6px 14px;font-size:11px;font-weight:600;cursor:pointer;box-shadow:0 4px 12px rgba(0,0,0,.35);">回到底部</button>' +
      '      <div style="padding:12px 16px;border-top:1px solid var(--pc-border);display:flex;gap:8px;">' +
      '        <input class="pc-input" data-pc-dmsg placeholder="直接发消息给 AI（Enter 发送）" style="flex:1;min-width:0;">' +
      '        <button class="pc-btn pc-btn-primary" data-pc-send style="padding:8px 14px;">发送</button>' +
      '      </div>' +
      '    </div>' +
      '  </div>' +
      '</div>';
    $("[data-pc-dlg-close]", d).onclick = function () { qOpen = false; d.classList.add("hidden"); scheduleRects(); if (surfaceMode) setSurface("launcher"); };
    $("[data-pc-theme-btn]", d).onclick = function () { openThemeDialog(); };
    $("[data-pc-send]", d).onclick = function () { sendDirectMsg(); };
    $("[data-pc-dmsg]", d).addEventListener("keydown", function (e) { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); sendDirectMsg(); } });
    $("[data-pc-dmsg]", d).addEventListener("input", function (e) { directMsg = e.target.value; });
    document.body.appendChild(d);
  }

  function sendDirectMsg() {
    var m = directMsg.trim();
    if (!m) return;
    userScrolledAway = false;  // 2026-08-22：发消息后自动到底部
    sendFeedback([{ path: location.pathname + location.search, selector: "", text: "", note: m }], {
      onSuccess: function () {
        directMsg = "";
        var input = $("[data-pc-dmsg]");
        if (input) input.value = "";
      }
    });
  }

  /* ================= 主题设置（2026-08-22 用户纠正：**IM 自己的主题**） ================= */
  // ⚠️ 只作用于 PokeChat 自己（[data-pokechat] 容器的 --pc-* 变量），
  // **完全不碰主应用**（不改 html .light/.dark/data-color，不读写 vr-* 键）——
  // 独立存储键 pc-theme。颜色主题控制主色/AI 气泡；明暗控制玻璃底与文字基色。
  var THEMES = {
    // 2026-08-22（评审优化）：每主题只存 primary，亮暗/透明度派生用 color-mix 生成——
    // 加主题只需一行，不再手抄 10 个色值
    orange: { label: "橙色", css: "#F35D2B", primary: "hsl(15 89% 56%)" },
    blue: { label: "蓝色", css: "#3B82F6", primary: "hsl(217 91% 60%)" },
    purple: { label: "紫色", css: "#8B5CF6", primary: "hsl(258 90% 66%)" },
  };
  function pcMix(pct, toward) { return "color-mix(in srgb, var(--pc-primary) " + pct + "%, " + toward + ")"; }

  function getTheme() {
    var dark = localStorage.getItem("pc-theme-dark") !== "0";
    var color = localStorage.getItem("pc-theme-color");
    if (color !== "blue" && color !== "purple") color = "orange";
    return { dark: dark, color: color };
  }
  function applyTheme(t) {
    localStorage.setItem("pc-theme-dark", t.dark ? "1" : "0");
    localStorage.setItem("pc-theme-color", t.color);
    var th = THEMES[t.color];
    // 2026-08-22（用户反馈「只影响浮窗」）：变量必须设在 documentElement（:root）——
    // IM 弹窗/备注弹窗是 body 直接子级，不继承浮窗容器上的变量；--pc-* 是 PokeChat
    // 专用命名空间，主应用（--primary 等）完全不受影响
    var root = document.documentElement;
    // 颜色主题：主色 + 用户/AI 气泡（亮/暗各一套，color-mix 从 primary 派生）
    root.style.setProperty("--pc-primary", th.primary);
    root.style.setProperty("--pc-ai-bg", t.dark ? pcMix(20, "transparent") : pcMix(14, "transparent"));
    root.style.setProperty("--pc-ai-border", t.dark ? pcMix(35, "transparent") : pcMix(28, "transparent"));
    root.style.setProperty("--pc-ai-text", t.dark ? pcMix(65, "white") : pcMix(60, "black"));
    root.style.setProperty("--pc-ub-bg", t.dark ? pcMix(22, "transparent") : pcMix(16, "transparent"));
    root.style.setProperty("--pc-ub-border", t.dark ? pcMix(38, "transparent") : pcMix(30, "transparent"));
    // 明暗：玻璃底色 + 文字基色（亮色 = 更实白底 + 深色文字）
    if (t.dark) {
      root.style.setProperty("--pc-content", "rgba(255,255,255,.13)");
      root.style.setProperty("--pc-content-strong", "rgba(255,255,255,.18)");
      root.style.setProperty("--pc-content-border", "rgba(255,255,255,.24)");
      root.style.setProperty("--pc-text", "hsl(210 30% 94%)");
      root.style.setProperty("--pc-muted", "hsl(215 20% 76%)");
      root.style.setProperty("--pc-border", "rgba(255,232,214,.16)");
      root.style.setProperty("--pc-card-2", "rgba(255,255,255,.09)");
    } else {
      root.style.setProperty("--pc-content", "rgba(255,255,255,.55)");
      root.style.setProperty("--pc-content-strong", "rgba(255,255,255,.62)");
      root.style.setProperty("--pc-content-border", "rgba(15,40,70,.20)");
      root.style.setProperty("--pc-text", "hsl(222 40% 14%)");
      root.style.setProperty("--pc-muted", "hsl(215 18% 42%)");
      root.style.setProperty("--pc-border", "rgba(15,40,70,.16)");
      root.style.setProperty("--pc-card-2", "rgba(255,255,255,.6)");
    }
  }
  function buildThemeDialog() {
    var d = el("div", "pc-modal hidden");
    d.setAttribute("data-pokechat", "theme");
    d.style.cssText = "position:fixed;inset:0;z-index:2147483000;background:rgba(0,0,0,.55);display:flex;align-items:center;justify-content:center;padding:20px;";
    d.onclick = function (e) { if (e.target === d) d.classList.add("hidden"); };
    d.innerHTML =
      '<div class="pc-glass" style="width:320px;padding:20px;border-radius:16px;">' +
      '  <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:12px;">' +
      '    <b style="font-size:14px;">主题设置</b>' +
      '    <button data-pc-theme-close style="background:none;border:none;color:var(--pc-text);cursor:pointer;padding:2px 6px;font-size:15px;" title="关闭">✕</button>' +
      '  </div>' +
      '  <div style="font-size:11px;font-weight:600;color:var(--pc-muted);margin-bottom:8px;">颜色主题</div>' +
      '  <div data-pc-theme-colors style="display:flex;gap:8px;margin-bottom:16px;"></div>' +
      '  <div style="font-size:11px;font-weight:600;color:var(--pc-muted);margin-bottom:8px;">明暗</div>' +
      '  <div data-pc-theme-modes style="display:flex;gap:8px;"></div>' +
      '  <div data-pc-theme-hint style="margin-top:12px;font-size:10px;color:var(--pc-muted-2);"></div>' +
      '</div>';
    $("[data-pc-theme-close]", d).onclick = function () { d.classList.add("hidden"); };
    document.body.appendChild(d);
  }
  function renderThemeDialog() {
    var d = document.querySelector("[data-pokechat='theme']");
    if (!d) return;
    var t = getTheme();
    var box = $("[data-pc-theme-colors]", d);
    box.innerHTML = Object.keys(THEMES).map(function (k) {
      var th = THEMES[k];
      return "<button data-pc-tc='" + k + "' style='flex:1;border-radius:10px;padding:8px 0;font-size:12px;font-weight:500;cursor:pointer;text-align:center;border:1px solid " +
        (t.color === k ? "var(--pc-primary);box-shadow:0 0 0 2px var(--pc-primary);" : "var(--pc-border);") + "background:rgba(255,255,255,.04);color:var(--pc-text);'>" +
        "<span style='display:block;width:20px;height:20px;border-radius:50%;background:" + th.css + ";margin:0 auto 4px;'></span>" + th.label + "</button>";
    }).join("");
    Object.keys(THEMES).forEach(function (k) {
      var b = box.querySelector("[data-pc-tc='" + k + "']");
      if (b) b.onclick = function () { applyTheme({ dark: getTheme().dark, color: k }); renderThemeDialog(); };
    });
    var mb = $("[data-pc-theme-modes]", d);
    mb.innerHTML = ["light", "dark"].map(function (m) {
      var on = t.dark === (m === "dark");
      return "<button data-pc-tm='" + m + "' style='flex:1;border-radius:10px;padding:8px 0;font-size:12px;font-weight:500;cursor:pointer;border:1px solid " +
        (on ? "var(--pc-primary);box-shadow:0 0 0 2px var(--pc-primary);" : "var(--pc-border);") + "background:rgba(255,255,255,.04);color:var(--pc-text);'>" +
        (m === "light" ? "☀️ 亮色" : "🌙 暗色") + "</button>";
    }).join("");
    mb.querySelector("[data-pc-tm='light']").onclick = function () { applyTheme({ dark: false, color: getTheme().color }); renderThemeDialog(); };
    mb.querySelector("[data-pc-tm='dark']").onclick = function () { applyTheme({ dark: true, color: getTheme().color }); renderThemeDialog(); };
    $("[data-pc-theme-hint]", d).textContent = "当前：" + THEMES[t.color].label + " · " + (t.dark ? "暗色" : "亮色") + "（选择即时生效并保存）";
  }
  function openThemeDialog() {
    renderThemeDialog();
    var d = document.querySelector("[data-pokechat='theme']");
    if (d) d.classList.remove("hidden");
  }

  function renderFloating() {
    var qb = document.querySelector("[data-pokechat] .pc-btn-primary");
    if (!qb) return;
    // 2026-08-22（评审优化）：固定 label 节点只改文本，不再摘/放 ping 点
    var label = qb.querySelector("[data-pc-flabel]");
    if (label) label.textContent = isDirectSend() ? "反馈对话" : (queue.length ? "反馈队列（" + queue.length + "）" : "反馈队列");
    var dot = qb.querySelector("[data-pc-qdot]");
    var running = (status.pending ? status.pending.length : 0) + (status.processing ? status.processing.length : 0);
    if (dot) dot.style.display = running > 0 ? "inline-block" : "none";
  }

  function renderQueueDialog() {
    var d = document.querySelector("[data-pokechat='queue']");
    if (!d) return;
    if (!qOpen) { d.classList.add("hidden"); return; }
    d.classList.remove("hidden");
    var p = status.pending.length, pr = status.processing.length, dn = status.done.length;
    $("[data-pc-n-pending]", d).textContent = p;
    $("[data-pc-n-processing]", d).textContent = pr;
    $("[data-pc-n-done]", d).textContent = dn;

    // 索引（直接对话 / 组件对话，新在上）
    var idx = $("[data-pc-index]", d);
    idx.innerHTML = "";
    var convo = status.done.concat(status.processing, status.pending).sort(function (a, b) { return String(b.ts).localeCompare(String(a.ts)); });
    var direct = convo.filter(function (x) { return !x.selector; });
    var comp = convo.filter(function (x) { return !!x.selector; });
    function renderIdx(title, list) {
      // 2026-08-22 用户要求：分组标题显示实时数量（直接对话 N / 组件对话 N）
      idx.appendChild(el("div", null, "<div style='font-size:10px;font-weight:700;color:var(--pc-text);margin:8px 0 4px;text-transform:uppercase;'>" + title + " <span style='color:#fcd34d;font-size:10px;'>(" + list.length + ")</span></div>"));
      if (!list.length) idx.appendChild(el("p", null, "<span style='font-size:11px;color:rgba(148,163,184,.4)'>无</span>"));
      list.forEach(function (it) {
        var b = el("button", "pc-btn", null);
        // 2026-08-22 主题内容区方案：索引条目用内容区不透明背景 + 圆角
        b.style.cssText = "display:block;width:100%;text-align:left;font-size:11px;padding:5px 8px;margin-bottom:3px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;background:var(--pc-content);border:1px solid var(--pc-content-border);border-radius:8px;";
        var st = it.conclusion ? "done" : (status.processing.indexOf(it) >= 0 ? "processing" : "pending");
        // 2026-08-22 修复：组件反馈条目索引始终显示组件信息（selector），note 作为次要附注——
        // 之前 note 优先导致有 note 时组件选择器信息被吞
        // 2026-08-23（1105xx）：有 data-name 时优先显示名称
        var idxLabel = it.selector ? ((it.name || it.selector) + (it.note ? "：" + it.note : ""))
          : (it.note || it.text || it.path);
        b.innerHTML = "<span style='display:inline-block;width:6px;height:6px;border-radius:50%;background:" +
          (st === "done" ? "var(--pc-green)" : st === "processing" ? "var(--pc-amber)" : "var(--pc-muted)") + ";margin-right:5px;'></span>" + esc(idxLabel);
        b.onclick = function () { var bd = $("[data-pc-body]", d); var t = bd.querySelector('[data-msg="' + it.ts + '"]'); if (t) t.scrollIntoView({ behavior: "smooth", block: "center" }); };
        idx.appendChild(b);
      });
    }
    renderIdx("直接对话", direct);
    renderIdx("组件对话", comp);

    // 对话体（用户右 / AI 左，自动滚底）——100% 对齐项目版：
    // 用户消息右侧带状态徽标；AI 回复左侧带 AI 徽标 + 时间戳；待发送区独立在输入框上方
    var body = $("[data-pc-body]", d);
    body.innerHTML = "";
    var convo2 = status.done.concat(status.processing, status.pending).sort(function (a, b) { return String(a.ts).localeCompare(String(b.ts)); });
    if (!convo2.length && (isDirectSend() || !queue.length)) {
      body.innerHTML = "<p style='text-align:center;color:var(--pc-muted);padding:50px 0;font-size:13px'>暂无记录，点 🎯 选个组件试试</p>";
    }
    // 待发送区（独立条，在发送框上方）；directSend 模式不显示队列，也不再出现「待发送（0）」
    var pend = $("[data-pc-pend]", d);
    if (!isDirectSend() && queue.length) {
      pend.style.display = "block";
      pend.innerHTML =
        "<div style='font-size:11px;font-weight:700;color:var(--pc-muted);margin-bottom:4px;display:flex;justify-content:space-between;align-items:center;'>" +
        "  <span>待发送（" + queue.length + "）</span>" +
        "  <span><button class='pc-btn' data-pc-clear style='font-size:10px;padding:2px 10px;background:none;color:var(--pc-muted);'>清空</button>" +
        "  <button class='pc-btn pc-btn-primary' data-pc-sendq style='font-size:10px;padding:2px 10px;'>发送给 AI（" + queue.length + "）</button></span>" +
        "</div>" +
        "<div style='display:flex;flex-wrap:wrap;gap:6px;padding-bottom:8px;'>" +
        queue.map(function (q) {
          return "<button data-pc-qchip='" + q.ts + "' style='max-width:220px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;background:var(--pc-content);border:1px solid var(--pc-content-border);border-radius:999px;padding:3px 10px;font-size:11px;cursor:pointer;color:var(--pc-text);'>" + esc(q.note || q.selector || q.path) + "</button>";
        }).join("") +
        "</div>";
      $("[data-pc-clear]", pend).onclick = clearQueue;
      $("[data-pc-sendq]", pend).onclick = sendQueue;
      queue.forEach(function (q) {
        var chip = $("[data-pc-qchip='" + q.ts + "']", pend);
        if (chip) chip.onclick = function () { openEdit(q); };
      });
    } else {
      pend.style.display = "none";
      pend.innerHTML = "";
    }
    convo2.forEach(function (it) {
      var st = it.conclusion ? "done" : (status.processing.indexOf(it) >= 0 ? "processing" : "pending");
      var wrap = el("div", null);
      wrap.setAttribute("data-msg", it.ts);
      // 2026-08-22 主题内容区方案：对话逐条 = 内容区背景卡片（气泡在其内，层次更清晰）
      wrap.style.cssText = "margin-bottom:10px;background:var(--pc-content);border:1px solid var(--pc-content-border);border-radius:12px;padding:8px 10px;";
      var stLabel = st === "done" ? "已完成" : st === "processing" ? "处理中" : "等待";
      var stCls = st === "done" ? "pc-badge-done" : st === "processing" ? "pc-badge-proc" : "pc-badge-wait";
      var tsStr = String(it.ts || "");
      var time = tsStr.length >= 12 ? tsStr.slice(8, 10) + ":" + tsStr.slice(10, 12) : "";
      // 用户（右，圆角右上小）——对齐项目版 bg-secondary/25 + 状态徽标
      // 2026-08-22 用户要求：等待/处理中的消息可点击再编辑（pending/processing 可编辑，done 不可）
      // 2026-08-22 用户要求：只有「等待」（pending）可编辑；处理中/已完成不可编辑（AI 正在处理）
      var editable = st === "pending";
      // 2026-08-22 整套信息层级方案（不再逐个改）：
      // 组件选择器=橙红等宽 chip · 组件文本=橙红粗体 · 备注=亮白正文 · 页面路径=深底 chip
      // 气泡背景提实（.10 + 边框），保证所有文字有底可读
      // 2026-08-22（152028）：气泡配色对齐 IM 惯例——**我方=主色系底色**，
      // AI 回复=带点透明度的白（组件反馈页风格）。原来正好反了，已交换。
      wrap.innerHTML =
        "<div style='display:flex;justify-content:flex-end;'>" +
        "  <div data-pc-ub='" + esc(it.ts) + "' style='max-width:78%;background:var(--pc-ub-bg);border:1px solid var(--pc-ub-border);border-radius:16px 16px 2px 16px;padding:8px 12px;font-size:12px;" + (editable ? "cursor:pointer;border:1px dashed var(--pc-ub-border);" : "") + "'>" +
        (it.selector ? "    <div style='display:inline-block;font-family:monospace;font-size:10px;color:#fcd34d;background:rgba(252,211,77,.12);border:1px solid rgba(252,211,77,.3);border-radius:4px;padding:0 5px;margin-bottom:3px;'>" + esc(it.selector) + "</div>" : "") +
        (it.text ? "    <div style='font-weight:700;font-size:12px;color:#fff;'>" + esc(it.text) + "</div>" : "") +
        "    <div style='margin-top:2px;color:var(--pc-text);'>" + esc(it.note) + "</div>" +
        (it.path ? "    <div style='margin-top:3px;font-size:9px;color:#cbd5e1;background:rgba(15,23,42,.6);border-radius:4px;padding:1px 5px;display:inline-block;max-width:100%;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;'>" + esc(it.path) + "</div>" : "") +
        "    <div style='margin-top:5px;'><span class='pc-badge " + stCls + "' style='display:inline-block;'>" + stLabel + "</span>" +
        (st !== "done" ? " <span style='font-size:9px;color:var(--pc-muted);margin-left:4px;'>" + (editable ? "点击编辑" : "点击查看") + "</span>" : "") + "</div>" +
        "  </div>" +
        "</div>" +
        // AI（左，主色淡橙 + AI 徽标 + 时间戳）——整体方案：背景提实 + 边框（2026-08-22）
        "<div style='display:flex;justify-content:flex-start;margin-top:5px;'>" +
        "  <div style='max-width:78%;background:rgba(255,255,255,.10);border:1px solid var(--pc-content-border);border-radius:16px 16px 16px 2px;padding:8px 12px;font-size:12px;color:var(--pc-text);white-space:pre-wrap;word-break:break-word;'>" +
        "    <div style='margin-bottom:3px;display:flex;align-items:center;gap:6px;'>" +
        "      <span style='background:var(--pc-ai-bg);border-radius:4px;padding:1px 5px;font-size:9px;font-weight:700;color:var(--pc-ai-text);'>AI</span>" +
        "      <span style='font-family:monospace;font-size:10px;color:var(--pc-muted-2);'>" + time + "</span>" +
        "    </div>" +
        (st === "done" ? esc(it.conclusion || "已处理完成") : st === "processing" ? "处理中…" : "等待调度，1 分钟内开始处理") +
        "  </div>" +
        "</div>";
      body.appendChild(wrap);
      // 2026-08-22 用户要求：等待=可编辑；处理中/已完成=可点开但**只读**（能看不能发送）
      var ub = wrap.querySelector("[data-pc-ub='" + String(it.ts) + "']");
      if (ub) ub.onclick = function () { openEdit(it, st !== "pending"); };
    });
    // 2026-08-22 用户要求：只有**主动滚动离开底部**（userScrolledAway）才不自动跳底；
    // 发消息/编辑历史等主动操作会重置标志 → 自动到底部
    if (!userScrolledAway || nearBottom(body)) {
      body.scrollTop = body.scrollHeight;
      var sb = $("[data-pc-scrollbtn]", d);
      if (sb) sb.style.display = "none";
      userScrolledAway = false;
    } else {
      var sb2 = $("[data-pc-scrollbtn]", d);
      if (sb2) sb2.style.display = "block";
    }
  }

  var userScrolledAway = false;  // 2026-08-22：用户主动滚动离开底部时才不自动跳底
  function nearBottom(body) {
    return body.scrollHeight - body.scrollTop - body.clientHeight < 60;
  }
  function setupScrollBtn(d) {
    var body = $("[data-pc-body]", d);
    var btn = $("[data-pc-scrollbtn]", d);
    if (!body || !btn) return;
    body.addEventListener("scroll", function () {
      var nb = nearBottom(body);
      // 只有用户**手动**滚动且离开底部 → 标记；回到底部自动清除
      userScrolledAway = !nb;
      btn.style.display = nb ? "none" : "block";
    });
    btn.onclick = function () {
      body.scrollTo({ top: body.scrollHeight, behavior: "smooth" });
      btn.style.display = "none";
      userScrolledAway = false;
    };
  }

  function toast(msg) {
    var t = el("div", "pc-glass", null);
    t.setAttribute("data-pokechat", "");
    // z-index 高于弹窗（2147483002）：发送失败时弹窗保持打开，提示也必须可见
    t.style.cssText = "position:fixed;bottom:140px;left:50%;transform:translateX(-50%);z-index:2147483003;padding:8px 16px;font-size:13px;background:rgba(17,28,46,.92);";
    t.textContent = msg;
    document.body.appendChild(t);
    setTimeout(function () { t.remove(); }, 2500);
  }

  /* ================= 任务提示（轮询后端时显示） ================= */
  var taskTimer = null;
  function startTaskPolling() {
    if (!hasBackend() || taskTimer) return;
    taskTimer = setInterval(function () {
      fetch(api("/status")).then(function (r) { return r.json(); })
        .then(function (d) {
          var running = d.pending.length + d.processing.length;
          var bar = document.querySelector("[data-pokechat='taskbar']");
          if (bar) {
            if (running > 0) { bar.style.display = "flex"; $("[data-pc-task-text]", bar).textContent = "任务处理中（等待 " + d.pending.length + " · 处理中 " + d.processing.length + "）"; }
            else bar.style.display = "none";
          }
          if (JSON.stringify(d) !== JSON.stringify(status)) { status = d; renderQueueDialog(); }
        }).catch(function () {});
    }, 5000);
  }

  /* ================= 后端自动探测 / 本地模式引导（坑 A） ================= */
  function probeBackend(endpoint, apiPrefix, timeoutMs) {
    return new Promise(function (resolve) {
      var url = (endpoint + (apiPrefix || DEFAULT_API_PREFIX)).replace(/\/+$/, "") + "/status";
      var done = false;
      var timer = setTimeout(function () { if (!done) { done = true; resolve(false); } }, timeoutMs || 900);
      function finish(ok) { if (done) return; done = true; clearTimeout(timer); resolve(ok); }
      try {
        fetch(url, { method: "GET" })
          .then(function (r) { return r.json(); })
          .then(function (d) { finish(!!(d && d.pending && d.processing && d.done)); })
          .catch(function () { finish(false); });
      } catch (e) { finish(false); }
    });
  }
  function autoDetectBackend() {
    if (backend.probing || backend.detected) return;
    backend.probing = true;
    var candidates = [];
    var saved = loadSavedEndpoint();
    if (saved) candidates.push({ endpoint: saved.replace(/\/+$/, ""), apiPrefix: DEFAULT_API_PREFIX });
    candidates.push({ endpoint: "", apiPrefix: DEFAULT_API_PREFIX });            // 同源（被 pokechat.py 服务时）
    candidates.push({ endpoint: "http://127.0.0.1:8123", apiPrefix: DEFAULT_API_PREFIX });  // 本机默认端口
    (function next(i) {
      if (i >= candidates.length) {
        backend.probing = false;
        backend.detected = true;
        renderConnectHint();
        return;
      }
      var candidate = candidates[i];
      probeBackend(candidate.endpoint, candidate.apiPrefix).then(function (ok) {
        if (ok) {
          setBackend(candidate.endpoint, candidate.apiPrefix);
          backend.probing = false;
          onBackendReady();
        } else {
          next(i + 1);
        }
      });
    })(0);
  }
  function onBackendReady() {
    renderConnectHint();
    refreshStatus();
    startTaskPolling();
  }

  /* ================= 宿主模式（WebView 承载 JS UI，拾取交给原生） ================= */
  function hostSend(msg) {
    if (!hostBridge || typeof hostBridge.send !== "function") return false;
    try { hostBridge.send(msg); return true; } catch (e) { return false; }
  }
  function sendRects() {
    if (!isHostMode() || !hostBridge) return;
    if (surfaceMode) { sendSurfaceRects(); return; }
    function rectOf(selector, surface) {
      var node = selector ? document.querySelector(selector) : uiWrap;
      if (!node || node.classList.contains("hidden")) {
        hostSend({ v: 1, type: "ui.rect", surface: surface, rect: [0, 0, 0, 0], visible: false });
        return;
      }
      var r = node.getBoundingClientRect();
      hostSend({
        v: 1, type: "ui.rect", surface: surface,
        rect: [Math.round(r.left), Math.round(r.top), Math.round(r.width), Math.round(r.height)],
        visible: r.width > 0 && r.height > 0
      });
    }
    rectOf(null, "launcher");
    rectOf("[data-pokechat='note']", "note");
    rectOf("[data-pokechat='queue']", "panel");
  }
  function scheduleRects() {
    if (!isHostMode()) return;
    clearTimeout(rectTimer);
    rectTimer = setTimeout(sendRects, 50);
  }

  /* ============ 单容器 surface 模式（P1：同一份 pokechat.js 跑在可移动 WebView 里）============ */
  // 宿主窗口里同一时刻只显示一个 surface；容器 WebView 会被摆到该 surface 的「宿坐标矩形」，
  // 容器内部只渲染当前 surface（CSS 100% 填充）。这是把原版 UI 复用进单容器 WebView 的关键：
  // 不依赖 window.innerWidth（容器很小），坐标一律按宿主下发的 viewport 计算。
  function viewportSize() {
    if (hostViewport && hostViewport.w && hostViewport.h) return { w: hostViewport.w, h: hostViewport.h };
    return { w: window.innerWidth || 800, h: window.innerHeight || 600 };
  }
  function surfaceRect(surface) {
    var vp = viewportSize();
    var W = vp.w, H = vp.h;
    if (surface === "launcher") {
      // 与 Web 版一致：左下角、离底 80px
      return [16, Math.max(0, H - 80 - 40), 164, 40];
    }
    if (surface === "note") {
      var w = Math.min(672, Math.max(320, W - 48));
      var h = Math.min(460, Math.max(260, H - 48));
      return [Math.round((W - w) / 2), Math.round((H - h) / 2), w, h];
    }
    var pw = Math.min(883, Math.max(320, W - 48));
    var ph = Math.min(Math.round(H * 0.75), Math.max(260, H - 48));
    return [Math.round((W - pw) / 2), Math.round((H - ph) / 2), pw, ph];
  }
  function ensureSurfaceCss() {
    if (document.getElementById("pc-surface-css")) return;
    var style = document.createElement("style");
    style.id = "pc-surface-css";
    style.textContent = [
      "html.pc-surface-mode, html.pc-surface-mode body { margin:0 !important; padding:0 !important;",
      "  width:100% !important; height:100% !important; overflow:hidden !important; background:transparent !important; }",
      "html.pc-surface-mode [data-pokechat='note'], html.pc-surface-mode [data-pokechat='queue'] {",
      "  position:absolute !important; inset:0 !important; background:transparent !important; padding:0 !important;",
      "  box-sizing:border-box !important; z-index:1 !important; }",
      // 弹窗（备注卡）在宿主容器里：**实心不透明 + 贴满容器**。
      // 宿主 WebView 的背景（Rust/WebView2 不支持透明）不再露出来；
      // 也避免玻璃半透明导致的"半透明弹窗"观感。
      "html.pc-surface-mode [data-pokechat='note'] > div {",
      "  width:100% !important; max-width:100% !important; height:100% !important; box-sizing:border-box !important;",
      "  overflow:auto !important; background:#f6f7fb !important; background-image:none !important;",
      "  border:1px solid #c9ccd6 !important; border-radius:0 !important; box-shadow:none !important;",
      "  backdrop-filter:none !important; -webkit-backdrop-filter:none !important; color:hsl(222 47% 8%) !important; }",
      "html.pc-surface-mode [data-pokechat='note'] [style*='rgba(255,255,255,.55)'] {",
      "  background:#eceef4 !important; }",
      "html.pc-surface-mode [data-pokechat='note'] textarea { min-height:96px;",
      "  background:#ffffff !important; color:hsl(222 45% 12%) !important; }",
      // 对话面板同理：实心深底、贴满容器，不依赖宿主透明。
      "html.pc-surface-mode [data-pokechat='queue'] > div {",
      "  width:100% !important; max-width:100% !important; height:100% !important; box-sizing:border-box !important;",
      "  overflow:auto !important; background:#0f1524 !important; background-image:none !important;",
      "  border:1px solid rgba(255,255,255,.16) !important; border-radius:0 !important; box-shadow:none !important;",
      "  backdrop-filter:none !important; -webkit-backdrop-filter:none !important; }",
      "html.pc-surface-mode [data-pokechat='edit'], html.pc-surface-mode [data-pokechat='theme'] { display:none !important; }"
    ].join("\n");
    document.head.appendChild(style);
  }
  function setSurface(surface) {
    activeSurface = surface;
    if (!surfaceMode) return;
    var wrap = document.querySelector("[data-pokechat]");
    var note = document.querySelector("[data-pokechat='note']");
    var queue = document.querySelector("[data-pokechat='queue']");
    if (wrap) wrap.style.display = surface === "launcher" ? "flex" : "none";
    if (note) note.classList.toggle("hidden", surface !== "note");
    if (queue) queue.classList.toggle("hidden", surface !== "panel");
    qOpen = surface === "panel";
    if (qOpen) renderQueueDialog();
    if (surface === "note") {
      var ta = document.querySelector("[data-pc-note]");
      if (ta) { try { ta.focus(); } catch (e) {} }
      hostSend({ v: 1, type: "ui.focus", surface: "note" });
    }
    scheduleRects();
  }
  function enableSurfaceMode() {
    if (surfaceMode) { setSurface(activeSurface); return; }
    surfaceMode = true;
    ensureSurfaceCss();
    document.documentElement.classList.add("pc-surface-mode");
    var wrap = document.querySelector("[data-pokechat]");
    if (wrap) {
      wrap.style.position = "absolute";
      wrap.style.left = "0";
      wrap.style.top = "0";
      wrap.style.right = "0";
      wrap.style.bottom = "0";
      wrap.style.display = "flex";
      wrap.style.alignItems = "center";
      wrap.style.justifyContent = "center";
      wrap.style.padding = "0";
      wrap.style.zIndex = "1";
      var taskbar = wrap.querySelector("[data-pokechat='taskbar']");
      if (taskbar) taskbar.style.display = "none";
      var connect = wrap.querySelector("[data-pc-connect]");
      if (connect) connect.style.display = "none";
    }
    setSurface("launcher");
  }
  function sendSurfaceRects() {
    SURFACE_ORDER.forEach(function (surface) {
      var visible = surface === activeSurface;
      hostSend({
        v: 1, type: "ui.rect", surface: surface,
        rect: visible ? surfaceRect(surface) : [0, 0, 0, 0],
        visible: visible
      });
    });
  }
  function onHostMessage(raw) {
    var msg = raw;
    if (typeof raw === "string") { try { msg = JSON.parse(raw); } catch (e) { return; } }
    if (!msg || !msg.type) return;
    if (msg.type === "pick.selected") {
      var p = msg.payload || {};
      hostPicking = false;
      picking = false;
      if (window.__pcRenderPickIcon) window.__pcRenderPickIcon();
      openNoteDialog({ selector: p.selector || "", name: p.name || "", text: p.text || "", path: p.route || p.path || "", rect: p.rect, image: p.image || "" });
      if (surfaceMode) setSurface("note");
      return;
    }
    if (msg.type === "pick.cancel") {
      hostPicking = false;
      picking = false;
      renderFloating();
      if (window.__pcRenderPickIcon) window.__pcRenderPickIcon();
      if (surfaceMode) setSurface("launcher");
      return;
    }
    if (msg.type === "config") {
      var c = msg.payload || {};
      // 宿主窗口尺寸 / DPR：单容器 WebView 模式下 JS 拿不到宿主窗口大小，
      // 由宿主下发（Flutter PoC 的 ui.rect 用宿主窗口坐标，见 docs/upgrade-plan.md §13）
      if (c.viewport) {
        if (c.viewport.length >= 2) {
          hostViewport = { w: Number(c.viewport[0]) || 0, h: Number(c.viewport[1]) || 0 };
        } else if (c.viewport.w && c.viewport.h) {
          hostViewport = { w: Number(c.viewport.w), h: Number(c.viewport.h) };
        }
      }
      if (c.devicePixelRatio) hostDevicePixelRatio = Number(c.devicePixelRatio) || 1;
      if (c.directSend !== undefined) cfg.directSend = c.directSend !== false;
      if (c.endpoint !== undefined || c.apiPrefix !== undefined) {
        setBackend(c.endpoint, c.apiPrefix);
        onBackendReady();
      }
      // 有宿主窗口尺寸 → 切单容器 surface 模式（原版 UI 在可移动 WebView 里正确布局）
      if (c.viewport && isHostMode()) enableSurfaceMode();
      renderFloating();
      renderConnectHint();
      return;
    }
    if (msg.type === "status" || msg.type === "reply.sync") {
      var payload = msg.payload || {};
      // Flutter 宿主回传的是消息数组（PokeMessage JSON + ts/path 别名）：
      // 有 conclusion 的进 done，其余进 pending
      if (Array.isArray(payload.items)) {
        var next = { pending: [], processing: [], done: [] };
        payload.items.forEach(function (raw) {
          var rec = Object.assign({}, raw || {});
          rec.ts = rec.ts || rec.id || "";
          rec.path = rec.path || rec.route || "";
          if (rec.conclusion) { next.done.push(rec); } else { next.pending.push(rec); }
        });
        status = next;
        renderQueueDialog();
        renderFloating();
        return;
      }
      var st = payload.status || (msg.type === "status" ? payload : null);
      if (st && st.pending && st.processing && st.done) {
        status = st;
        renderQueueDialog();
        renderFloating();
      }
      return;
    }
  }
  function setupHostMode() {
    cfg.mode = "host";
    hostSend({ v: 1, type: "ui.ready", version: 1 });
    scheduleRects();
    renderConnectHint();
  }
  function attachHost(bridge) {
    if (!bridge || typeof bridge.send !== "function") return;
    hostBridge = bridge;
    cfg.mode = "host";
    if (!inited) {
      // ⚠️ 不要把模块默认的 endpoint/apiPrefix 带进 doInit——那会被 doInit 当成
      // 「用户显式配了 HTTP 后端」（hasBackend()=true），于是 submit 会 POST 到控制面
      // 而不是交给宿主（2026-11-26 Rust PoC 验证发现）。宿主想走 HTTP 时会在
      // config 消息里下发 endpoint，届时再 setBackend。
      doInit({ bridge: bridge });
      return;
    }
    setupHostMode();
  }

  /* ================= 本地模式：连接引导弹窗 ================= */
  function buildConnectDialog() {
    if (document.querySelector("[data-pokechat='connect']")) return;
    var m = el("div", "pc-modal hidden");
    m.setAttribute("data-pokechat", "connect");
    m.style.cssText = "position:fixed;inset:0;z-index:2147483004;background:rgba(0,0,0,.5);display:flex;align-items:center;justify-content:center;padding:24px;";
    m.onclick = function (e) { if (e.target === m) { m.classList.add("hidden"); renderConnectHint(); scheduleRects(); } };
    m.innerHTML =
      '<div style="width:460px;max-width:94vw;padding:18px;border-radius:16px;' +
      '  background:linear-gradient(162deg, rgba(255,255,255,.20), rgba(255,255,255,.10));' +
      '  border:1px solid rgba(255,255,255,.25); color:hsl(222 47% 8%); box-shadow:0 12px 30px rgba(0,0,0,.35);">' +
      '  <div style="font-weight:700;font-size:14px;margin-bottom:6px;">连接反馈服务</div>' +
      '  <div style="font-size:12px;line-height:1.6;color:hsl(222 25% 30%);margin-bottom:10px;">' +
      '    未检测到本地服务。先运行 <code>python pokechat.py up</code>，再点「检测并连接」。' +
      '    不连接也能用：反馈只记录在浏览器本地。' +
      '  </div>' +
      '  <input data-pc-endpoint style="width:100%;box-sizing:border-box;background:rgba(255,255,255,.75);' +
      '    color:hsl(222 45% 12%);border:1px solid rgba(0,0,0,.15);border-radius:9px;padding:8px 10px;font-size:13px;outline:none;" />' +
      '  <div data-pc-msg style="font-size:11px;color:hsl(0 60% 35%);min-height:16px;margin:6px 0;"></div>' +
      '  <div style="display:flex;justify-content:flex-end;gap:8px;">' +
      '    <button data-pc-local style="background:none;border:none;color:hsl(222 20% 35%);cursor:pointer;padding:6px 12px;font-size:13px;">仅本地使用</button>' +
      '    <button data-pc-connect-go style="background:var(--pc-primary);color:#fff;font-weight:600;border:none;border-radius:9px;padding:6px 14px;cursor:pointer;font-size:13px;">检测并连接</button>' +
      '  </div>' +
      '</div>';
    var input = $("[data-pc-endpoint]", m);
    var msgEl = $("[data-pc-msg]", m);
    $("[data-pc-endpoint]", m).addEventListener("keydown", function (e) {
      if (e.key === "Enter") $("[data-pc-connect-go]", m).click();
    });
    $("[data-pc-local]", m).onclick = function () {
      m.classList.add("hidden");
      renderConnectHint();
      scheduleRects();
    };
    $("[data-pc-connect-go]", m).onclick = function () {
      var endpoint = (input.value || "").trim().replace(/\/+$/, "");
      if (!endpoint) { msgEl.style.color = "hsl(0 60% 35%)"; msgEl.textContent = "请填写服务地址"; return; }
      msgEl.style.color = "hsl(222 25% 30%)";
      msgEl.textContent = "检测中…";
      probeBackend(endpoint, DEFAULT_API_PREFIX, 1500).then(function (ok) {
        if (!ok) {
          msgEl.style.color = "hsl(0 60% 35%)";
          msgEl.textContent = "连不上：确认 python pokechat.py up 已启动、地址/端口一致";
          return;
        }
        setBackend(endpoint, DEFAULT_API_PREFIX);
        saveEndpoint(endpoint);
        m.classList.add("hidden");
        onBackendReady();
        toast("已连接反馈服务");
      });
    };
    document.body.appendChild(m);
  }
  function openConnectDialog() {
    buildConnectDialog();
    var m = document.querySelector("[data-pokechat='connect']");
    var input = $("[data-pc-endpoint]", m);
    var saved = loadSavedEndpoint();
    if (input) input.value = saved || "http://127.0.0.1:8123";
    m.classList.remove("hidden");
    scheduleRects();
  }
  function renderConnectHint() {
    var btn = document.querySelector("[data-pc-connect]");
    if (!btn) return;
    btn.classList.toggle("hidden", hasBackend() || isHostMode());
  }

  /* ================= 初始化（兼容第三方项目：DOM 未就绪时等待，2026-08-22） ================= */
  var inited = false;  // 2026-08-22（评审优化）：幂等 guard，重复 init 不重复建 UI
  function isDevHost() {
    try {
      if (location.protocol === "file:") return true;
      var h = location.hostname;
      return h === "" || h === "localhost" || h === "127.0.0.1" || h === "::1" || h === "[::1]";
    } catch (e) { return true; }
  }
  function isForceEnabled() {
    try {
      if (localStorage.getItem("pokechat-force") === "1") return true;
      if (/(?:[?&])pokechat=1(?:&|$)/.test(location.search)) {
        localStorage.setItem("pokechat-force", "1");
        return true;
      }
    } catch (e) {}
    return false;
  }

  function doInit(config) {
    if (inited) return;
    var userCfg = config || {};
    // dev-only（已拍板）：生产域名默认不挂载；宿主模式 / init({enabled:true}) /
    // ?pokechat=1 / localStorage['pokechat-force']='1' 可显式开启；enabled:"off" 可显式关闭。
    var hostCapable = !!(userCfg.bridge && typeof userCfg.bridge.send === "function") ||
      !!(window.pokechatBridge && typeof window.pokechatBridge.send === "function");
    // enabled 语义：undefined/"dev" = 本地开发才挂；true/"force" = 强制；false/"off" = 关闭
    var enabledFlag = userCfg.enabled;
    var allowed;
    if (enabledFlag === false || enabledFlag === "off") allowed = false;
    else if (enabledFlag === true || enabledFlag === "force") allowed = true;
    else if (hostCapable) allowed = true;  // 宿主模式：由宿主自己决定 dev/release
    else allowed = isForceEnabled() || isDevHost();  // 默认 dev-only
    if (!allowed) {
      if (window.console && console.info) {
        console.info("[pokechat] 生产环境默认不挂载；需要时加 ?pokechat=1 或 PokeChat.init({enabled:true})");
      }
      return;  // 不置 inited：之后显式开启仍可 init
    }
    inited = true;
    var has = Object.prototype.hasOwnProperty;
    // 只有显式传了 endpoint / apiPrefix 才算「用户配了后端」；
    // 无参 init() 不再默认带 apiPrefix（否则 hasBackend 恒真 → 坑 A）
    var explicitBackend = false;
    if (has.call(userCfg, "endpoint") || has.call(userCfg, "apiPrefix")) {
      explicitBackend = !!(userCfg.endpoint || userCfg.apiPrefix);
    }
    cfg = Object.assign({
      endpoint: DEFAULT_ENDPOINT,
      apiPrefix: DEFAULT_API_PREFIX,
      directSend: true,
      mode: "browser",
      transport: "auto"
    }, userCfg);
    backend.configured = explicitBackend;
    hostBridge = (userCfg.bridge && typeof userCfg.bridge.send === "function")
      ? userCfg.bridge
      : (window.pokechatBridge && typeof window.pokechatBridge.send === "function" ? window.pokechatBridge : null);
    if (hostBridge) cfg.mode = "host";

    loadQueue();
    buildUI();
    buildThemeDialog();
    applyTheme(getTheme());  // 2026-08-22：初始化应用 IM 自己的主题（不碰主应用）
    renderFloating();
    renderConnectHint();

    if (hostBridge) {
      // 宿主模式：UI 由 JS 画，拾取交给原生；若宿主同时下发了后端地址则照常走 HTTP
      setupHostMode();
      if (backend.configured) { refreshStatus(); startTaskPolling(); }
    } else if (backend.configured) {
      refreshStatus();
      startTaskPolling();
    } else if (/(?:[?&])autodetect=0(?:&|$)/.test(location.search)) {
      // 调试/测试用：禁用自动探测，强制本地模式（冒烟测试隔离外部后端）
      backend.detected = true;
      renderConnectHint();
    } else {
      // 零参 init：自动探测（同源 → 127.0.0.1:8123 → 本地存储里保存的地址）
      autoDetectBackend();
    }
    setInterval(function () { refreshStatus(); }, 10000);
  }
  global.PokeChat = {
    init: function (config) {
      if (document.readyState === "loading") {
        document.addEventListener("DOMContentLoaded", function () { doInit(config); });
      } else {
        doInit(config);
      }
    },
    open: function () { qOpen = true; renderQueueDialog(); scheduleRects(); },
    /** 宿主（Flutter/Rust/WebView）接入入口：bridge = { send: function(msg){} } */
    attachHost: function (bridge) { attachHost(bridge); },
    /** 宿主 → JS 消息入口：PokeChat.receive({type:"pick.selected", payload:{...}}) */
    receive: function (msg) { onHostMessage(msg); },
    /** 运行时连接后端（连接引导弹窗 / 宿主调试用） */
    connect: function (endpoint) {
      var value = (endpoint || "").trim().replace(/\/+$/, "");
      if (!value) return false;
      setBackend(value, DEFAULT_API_PREFIX);
      saveEndpoint(value);
      onBackendReady();
      return true;
    },
    state: function () {
      return {
        mode: cfg.mode,
        hasBackend: hasBackend(),
        endpoint: cfg.endpoint,
        apiPrefix: cfg.apiPrefix,
        queue: queue.length
      };
    }
  };
})(window);
