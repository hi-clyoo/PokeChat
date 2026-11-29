# 60 秒接入 Flutter：PokeChat（P0 完成；UI 只有 JS 一份）

> 目标形态：Flutter 不再维护自己的 UI，**用 WebView 承载同一份 `pokechat.js`**；
> Flutter 只做三件事：WebView 容器、原生拾取、桥。
> 当前状态：**Windows WebView 容器已实测通过**（`flutter build windows` + WebView2 运行时冒烟）；
> 真实 `pokechat.js` 的「surface 模式」联调是 P1 项。

## 0. 前置

- Flutter **>= 3.47** / Dart SDK **^3.13**（因 `flutter/material.dart` 迁移到 `material_ui`）
- Windows 需要 WebView2 Runtime（Win10/11 一般自带；CI 机器可能要装）
- 控制面：`python pokechat.py up`（可选；没有后端也能用宿主写文件的记录模式）

## 1. 加依赖

```yaml
dependencies:
  pokechat:
    path: path/to/PokeChat/flutter
```

## 2. 包一层（两行）

```dart
import 'package:pokechat/pokechat.dart';

MaterialApp(
  builder: (context, child) => PokeOverlay.shared(
    // 原版 pokechat.js UI：由控制面提供（不自动 init，等宿主 attachHost）
    port: PokeWindowsWebViewPort(
      page: PokeUrlPage(Uri.parse('http://127.0.0.1:8123/embed.html')),
    ),
    store: PokeStore(dataDir: PokeStore.resolveDefaultDataDir()),
    child: child!,
  ),
  home: HomePage(),
);
```

- 先起控制面：`python pokechat.py up`（提供 `/embed.html` + `/pokechat.js`）
- **端口可配**：默认 8123；若被别的 PokeChat 实例占用，起
  `python pokechat.py up --port 8127`，并给 Flutter 进程设置环境变量
  `POKECHAT_PORT=8127`（example 用它拼 embed/health URL）
- `example` 会自动探测控制面：连不上时显示「未连接控制面」提示 + 「重新连接」（不再退回手写 PoC UI）
- `PokeOverlay.shared(...)` = **单容器模式**（一个 WebView 在 launcher/note/panel 之间移动，P0 默认）
- 多 WebView 常驻（三面板同时可见）：`PokeOverlay(ports: {PokeSurface.launcher: portA, ...})`——P1
- 想接 HTTP 后端：`store` 传 HTTP 实现（P1 的 `PokeHttpStore`）或不传，由 `PokeOverlay` 只做桥转发

**surface 模式已实现**：宿主下发 `config.viewport` 后，`pokechat.js` 自动切换为
「容器里只渲染当前 surface、按宿主窗口算 `ui.rect`」，因此原版 UI 能直接跑在单容器 WebView 里。

## 3. dev-only（默认）

```dart
PokeOverlay.shared(
  enabled: PokeOverlay.defaultEnabled,  // kDebugMode || --dart-define=POKECHAT_ENABLED=true
  ...
)
```

生产包默认不挂载；内测/QA 包用 `--dart-define=POKECHAT_ENABLED=true` 或显式 `enabled: true`。

## 4. 数据目录与处理端（坑 C 已修）

Dart 侧解析顺序（`PokeStore.resolveDefaultDataDir()`）：

1. 显式 `dataDir` 参数
2. `POKECHAT_DIR`（`--dart-define` 或环境变量）
3. 从 `Directory.current` 向上 8 层找 `.pokechat.json` → 其 `dataDir`（相对配置目录；容忍 BOM）
4. 旧布局标记 `devtools/pokechat/watch.py` → `<dir>/devtools/pokechat/data`
5. 本仓库布局标记 `flutter/watch.py` → `<dir>/flutter/data`
6. 回落 `<cwd>/.pokechat`

Python 侧 `flutter/watch.py` 用同一顺序，另有 `--dir` 显式覆盖：

```bash
python flutter/watch.py            # 等新反馈 → stdout 打 NDJSON → 退出（通知信号）
python flutter/watch.py --once     # 只看当前 pending，不动基线
python flutter/watch.py --dir data # 显式指定收件箱
```

> **AI 用法（CLI 契约，无 MCP）**：Flutter 版收件箱是 `data/inbox/`，所以处理端用
> `python flutter/watch.py`（stdout 纯 NDJSON，人类描述在 stderr）；或者用统一控制面
> `python pokechat.py watch --dir data/inbox --json`（同样拿 NDJSON、支持 `--timeout`）。
> 命令规格见 `python pokechat.py schema --json`，最短说明见 [AGENTS.md](../AGENTS.md)。

## 5. 桥协议（与 §3.3 的差异，联调时按这个）

- JS → 宿主：`ui.ready` / `ui.rect {surface, rect:[x,y,w,h], visible}` / `pick.start` /
  `pick.cancel` / `ui.focus {surface}` / `submit {items}`
- 宿主 → JS：`PokeChat.receive(...)` 注入 `pick.selected`（额外带 `route`）/ `config` / `reply.sync`
- `config.payload` 额外带 `viewport:[w,h]`、`devicePixelRatio`：**单容器模式下 JS 拿不到宿主窗口尺寸，
  而 `ui.rect` 必须用宿主窗口坐标**
- `reply.sync.payload.items` 是消息数组（`PokeMessage` JSON + `ts`/`path` 别名），有 `conclusion` 即已完成
- 宿主自己响应 `Ctrl+Shift+F` / `Esc`；JS 在宿主模式已禁用自身快捷键（否则互相抵消）
- 单容器模式下宿主按 `note > panel > launcher` 优先级摆放可见 surface

## 6. 验证命令与结果（本仓库实测）

```bash
cd flutter
D:\tools\flutter\bin\flutter.bat analyze   # No issues found! exit 0
D:\tools\flutter\bin\flutter.bat test      # 30 tests all passed（存储 15 + 原生浮窗 5 + 桥 10）
cd example
D:\tools\flutter\bin\flutter.bat build windows --debug   # 成功；产物含 webview_flutter_windows_plugin.dll
```

- Windows 插件选型：`webview_flutter_windows 1.3.1`（WebView2 离屏合成进 Flutter 纹理，无 airspace 问题）；
  `webview_windows 0.4` 不支持 Dart 3；官方 `webview_flutter` 不含 Windows。
- 运行时冒烟：启动 exe 10s，`msedgewebview2` 进程随页面拉起/销毁（证明真的跑了 WebView2）。

## 7. 已知限制（P0 范围）

- **真实 `pokechat.js` 已接上**：通过 `http://127.0.0.1:8123/embed.html` + `surface` 模式，
  Flutter 窗口里显示的就是原版 UI（浮钮 / 备注卡 / 对话面板），不是重写的 Flutter UI。
  验证图：[launcher](p0-flutter-real-js-launcher.png) / [备注卡](p0-flutter-real-js-note.png)。
- 单容器一次只显示一个 surface；三面板常驻（多 WebView）是 P1。
- 拖拽 / 窗口 resize 后的 viewport 重发未在 PoC 实现（JS 已支持 config.viewport，宿主侧 P1 补推送）。
- 移动端（Android/iOS）与 macOS 后端未接（本机无 Android SDK，未验证）。
- 截图未接：`pick.selected.image` 目前为 `null`。
- 输入/点击的人工验收：拾取 → 备注卡切换已用窗口截图验证；**键盘输入验收未做**
  （自动化会话注入键盘焦点不可靠，容易落到别的窗口）。
- `pokechat` 包当前把 `webview_flutter_windows` 作为硬依赖、并抬高最低 Flutter 版本（P1 建议改注入式，
  移动端接官方 `webview_flutter`）。
