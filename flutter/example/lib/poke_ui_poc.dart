/// PoC 用的极简 JS UI（内联 HTML，不经控制面也能跑通桥 + 拾取）。
///
/// 真实产品里这份 UI 是仓库根目录的 `pokechat.js`（由 `pokechat.py serve`
/// 提供，宿主用 [PokeUrlPage] 加载）。这里手写一个最小实现，用来验证：
/// - 宿主注入 `window.PokeChat.attachHost({send})` 后 JS 能回 `ui.ready`；
/// - JS 用 `ui.rect` 把 launcher / note / panel 三个 surface 的矩形告诉宿主；
/// - 🎯 → `pick.start` → 宿主原生拾取 → `pick.selected` → 备注卡；
/// - 发送 → `submit` → 宿主写收件箱 → `reply.sync` 回到面板。
///
/// 它与协议 v1 的差异只有宿主额外下发的 `config.payload.viewport` /
/// `devicePixelRatio`（见报告）：JS 在 WebView 里拿不到宿主窗口尺寸，
/// 而 `ui.rect` 又必须用宿主窗口坐标。
library;

const String pokeUiPocHtml = r'''
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<style>
  :root { color-scheme: dark; }
  html, body {
    margin: 0; width: 100%; height: 100%; overflow: hidden;
    background: transparent; color: #f5f5f7;
    font-family: system-ui, -apple-system, "Segoe UI", "Microsoft YaHei", sans-serif;
    -webkit-font-smoothing: antialiased; user-select: none;
  }
  #root { position: fixed; inset: 0; }
  .fill { position: absolute; inset: 0; display: flex; }
  .bubbles { display: flex; flex-direction: column; gap: 8px; width: 100%; }
  .bubble {
    flex: 1; display: flex; align-items: center; justify-content: center;
    background: #1c1c1e; border: 1px solid #3a3a40; border-radius: 12px;
    font-size: 20px; cursor: pointer; box-shadow: 0 6px 24px rgba(0,0,0,.35);
  }
  .bubble:hover { border-color: #0a84ff; }
  .card {
    position: absolute; inset: 0; box-sizing: border-box; display: flex;
    flex-direction: column; gap: 8px; padding: 12px;
    background: #1c1c1e; border: 1px solid #3a3a40; border-radius: 12px;
    box-shadow: 0 12px 40px rgba(0,0,0,.5);
  }
  .head { display: flex; align-items: center; gap: 6px; font-size: 13px; font-weight: 600; }
  .head .grow { flex: 1; }
  .tag {
    font-size: 9px; letter-spacing: .04em; padding: 1px 5px; border-radius: 4px;
    background: rgba(10,132,255,.18); color: #0a84ff;
  }
  .muted { color: #9a9aa2; font-size: 11px; line-height: 1.4;
    white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .mono { font-family: ui-monospace, Consolas, monospace; font-size: 10px; }
  textarea {
    width: 100%; box-sizing: border-box; resize: none; flex: 1; min-height: 56px;
    background: #2a2a2e; color: #f5f5f7; border: 1px solid #3a3a40;
    border-radius: 8px; padding: 8px; font: inherit; font-size: 12px; outline: none;
    user-select: text;
  }
  textarea:focus { border-color: #0a84ff; }
  .row { display: flex; gap: 8px; align-items: center; }
  .grow { flex: 1; }
  button {
    font: inherit; font-size: 12px; border-radius: 8px; border: 1px solid #3a3a40;
    background: #2a2a2e; color: #f5f5f7; padding: 5px 10px; cursor: pointer;
  }
  button.primary { background: #0a84ff; border-color: #0a84ff; color: #fff; }
  button.link { background: none; border: none; color: #9a9aa2; padding: 2px 4px; font-size: 13px; }
  button:disabled { opacity: .5; cursor: default; }
  .list { flex: 1; overflow: auto; display: flex; flex-direction: column; gap: 6px; }
  .msg {
    background: #2a2a2e; border-radius: 8px; padding: 6px 8px; font-size: 12px;
    align-self: flex-end; max-width: 90%; word-break: break-word;
  }
  .msg.ai { background: #14283f; align-self: flex-start; }
  .msg .meta { color: #9a9aa2; font-size: 10px; margin-bottom: 2px; }
  .empty { margin: auto; color: #9a9aa2; font-size: 12px; }
  #toast {
    position: absolute; left: 50%; bottom: 10px; transform: translateX(-50%);
    background: rgba(42,42,46,.95); border-radius: 8px; padding: 4px 10px;
    font-size: 11px; color: #f5f5f7; white-space: nowrap;
  }
</style>
</head>
<body>
<div id="root"></div>
<script>
(function () {
  "use strict";

  var host = null;
  var state = {
    surface: "launcher",
    viewport: { w: window.innerWidth || 800, h: window.innerHeight || 600 },
    picked: null,
    items: [],
    noteText: "",
    sent: false,
    toast: ""
  };
  var root = document.getElementById("root");

  function send(msg) { if (host) host.send(msg); }
  function report(surface, rect, visible) {
    send({ type: "ui.rect", surface: surface, rect: rect, visible: visible !== false });
  }

  function launcherRect() {
    var w = 48, h = 96;
    return [state.viewport.w - w - 16, state.viewport.h - h - 16, w, h];
  }
  function noteRect() {
    var w = 340, h = 220;
    return [Math.max(16, (state.viewport.w - w) / 2),
            Math.max(16, (state.viewport.h - h) / 2), w, h];
  }
  function panelRect() {
    var w = 340, h = 420;
    return [Math.max(16, state.viewport.w - w - 24),
            Math.max(16, state.viewport.h - h - 96), w, h];
  }

  function setSurface(surface, rect, visible) {
    state.surface = surface;
    report(surface, rect, visible);
    render();
  }

  function toast(text) {
    state.toast = text;
    render();
    setTimeout(function () { state.toast = ""; render(); }, 1400);
  }

  function el(tag, className, text) {
    var node = document.createElement(tag);
    if (className) node.className = className;
    if (text !== undefined) node.textContent = text;
    return node;
  }

  function render() {
    root.innerHTML = "";
    if (state.surface === "launcher") renderLauncher();
    else if (state.surface === "note") renderNote();
    else renderPanel();
    if (state.toast) {
      root.appendChild(el("div", "", state.toast)).id = "toast";
    }
  }

  /* ------------------------------------------------------------- launcher */
  function renderLauncher() {
    var wrap = el("div", "fill");
    var stack = el("div", "bubbles");

    var pick = el("div", "bubble", "🎯");
    pick.title = "点选元素（Ctrl+Shift+F）";
    pick.onclick = function () {
      send({ type: "pick.start" });
    };

    var chat = el("div", "bubble", "💬");
    chat.title = "PokeChat 对话";
    chat.onclick = function () {
      render(); // 先保留 DOM，再切面板
      setSurface("panel", panelRect(), true);
    };

    stack.appendChild(pick);
    stack.appendChild(chat);
    wrap.appendChild(stack);
    root.appendChild(wrap);
  }

  /* ----------------------------------------------------------------- note */
  function renderNote() {
    var card = el("div", "card");

    var head = el("div", "head");
    head.appendChild(el("span", "", "🎯"));
    head.appendChild(el("span", "", "PokeChat"));
    head.appendChild(el("span", "tag", "DEV"));
    var close = el("button", "link", "×");
    close.onclick = function () {
      setSurface("launcher", launcherRect(), false);
    };
    head.appendChild(el("span", "grow"));
    head.appendChild(close);
    card.appendChild(head);

    var picked = state.picked || {};
    card.appendChild(el("div", "muted mono", "组件：" + (picked.selector || "—")));
    card.appendChild(el("div", "muted", "文案：" + (picked.text || "—")));

    var input = document.createElement("textarea");
    input.placeholder = "这里哪里不对？期望是什么？";
    input.value = state.noteText;
    input.oninput = function () { state.noteText = input.value; };
    input.onkeydown = function (event) {
      if (event.key === "Enter" && !event.shiftKey) {
        event.preventDefault();
        submit();
      }
    };
    card.appendChild(input);

    var row = el("div", "row");
    row.appendChild(el("div", "muted grow", state.sent ? "已提交，等 AI 读走" : "发给：本地收件箱 · 当前会话"));
    var cancel = el("button", "", "取消");
    cancel.onclick = function () {
      setSurface("launcher", launcherRect(), false);
    };
    var sendBtn = el("button", "primary", "发送");
    sendBtn.onclick = submit;
    row.appendChild(cancel);
    row.appendChild(sendBtn);
    card.appendChild(row);

    root.appendChild(card);
    setTimeout(function () { input.focus(); }, 30);

    function submit() {
      if (state.sent) return;
      var note = state.noteText.trim();
      if (!note) { toast("写一句备注再发送"); return; }
      var pickedInfo = state.picked || {};
      var id = stamp();
      var item = {
        ts: id,
        id: id,
        path: "PokeChat demo",
        selector: pickedInfo.selector || null,
        name: pickedInfo.name || null,
        text: pickedInfo.text || null,
        note: note,
        rect: pickedInfo.rect || null
      };
      send({ type: "submit", items: [item] });
      state.sent = true;
      state.items.push({ id: id, note: note, route: item.path, conclusion: "" });
      toast("已提交到收件箱");
      setTimeout(function () {
        state.noteText = "";
        setSurface("launcher", launcherRect(), false);
      }, 500);
    }
  }

  /* ---------------------------------------------------------------- panel */
  function renderPanel() {
    var card = el("div", "card");

    var head = el("div", "head");
    head.appendChild(el("span", "", "💬"));
    head.appendChild(el("span", "", "PokeChat 对话"));
    head.appendChild(el("span", "tag", "DEV"));
    var close = el("button", "link", "×");
    close.onclick = function () {
      setSurface("launcher", launcherRect(), false);
    };
    head.appendChild(el("span", "grow"));
    head.appendChild(close);
    card.appendChild(head);

    var list = el("div", "list");
    if (!state.items.length) {
      list.appendChild(el("div", "empty", "还没有反馈，点 🎯 选一个元素试试"));
    } else {
      state.items.forEach(function (item) {
        var msg = el("div", "msg");
        var meta = el("div", "meta",
          item.selector || item.text || item.route || "反馈");
        msg.appendChild(meta);
        msg.appendChild(el("div", "", item.note || ""));
        list.appendChild(msg);
        var answered = (item.conclusion || "").trim().length > 0;
        var reply = el("div", "msg ai");
        reply.appendChild(el("div", "meta", answered ? "AI 回复" : "等待 AI 处理…"));
        if (answered) reply.appendChild(el("div", "", item.conclusion));
        list.appendChild(reply);
      });
    }
    card.appendChild(list);
    root.appendChild(card);
  }

  /* ------------------------------------------------------------------ 桥 */
  function stamp() {
    var now = new Date();
    function two(value) { return String(value).padStart(2, "0"); }
    return String(now.getFullYear()) + two(now.getMonth() + 1) + two(now.getDate()) +
      "-" + two(now.getHours()) + two(now.getMinutes()) + two(now.getSeconds()) +
      "-" + String(now.getMilliseconds()).padStart(3, "0");
  }

  window.PokeChat = {
    attachHost: function (bridge) {
      host = bridge;
      send({ type: "ui.ready" });
    },
    receive: function (msg) {
      if (!msg || !msg.type) return;
      if (msg.type === "config") {
        var payload = msg.payload || {};
        if (payload.viewport && payload.viewport.length === 2) {
          state.viewport = { w: payload.viewport[0], h: payload.viewport[1] };
        }
        report("launcher", launcherRect(), true);
        render();
        return;
      }
      if (msg.type === "pick.selected") {
        state.picked = msg.payload || {};
        state.sent = false;
        state.noteText = "";
        setSurface("note", noteRect(), true);
        send({ type: "ui.focus", surface: "note" });
        return;
      }
      if (msg.type === "reply.sync") {
        var items = (msg.payload && msg.payload.items) || [];
        state.items = items;
        if (state.surface === "panel") render();
        return;
      }
    }
  };

  render();
})();
</script>
</body>
</html>
''';
