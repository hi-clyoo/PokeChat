# pokechat（Flutter 版）

PokeChat 的 Flutter 移植：在任意 Flutter 应用上叠一层**组件点选反馈浮窗**——
UI 是仓库根目录的原版 `pokechat.js`（控制面提供 `/embed.html`），Flutter 只做
**WebView 容器 + 原生拾取 + 桥**。点元素 → 写备注（JS 备注卡）→ 落本地收件箱 →
AI 处理 → 结论回到 JS 对话面板。

> **已拍板：UI 只有 JS 一份。** 旧的原生自绘 UI（`PokeChatHost`）已删除（2026-11-29）；
> 数据层 `PokeStore` 与拾取逻辑 `PokeElementPicker` 继续复用。
> 当前已验证的平台：**Windows**（`webview_flutter_windows`，WebView2）；移动端 / macOS
> 的 WebView 后端尚未接入。

## 接入

```yaml
dependencies:
  pokechat:
    path: path/to/PokeChat/flutter
```

### WebView UI + 原生拾取（Windows，已验证）

```dart
import 'package:pokechat/pokechat.dart';

MaterialApp(
  builder: (context, child) => PokeOverlay.shared(
    // 原版 pokechat.js UI（由 python pokechat.py up 提供；不自动 init，等宿主 attachHost）
    port: PokeWindowsWebViewPort(
      page: PokeUrlPage(Uri.parse('http://127.0.0.1:8123/embed.html')),
    ),
    store: PokeStore(dataDir: PokeStore.resolveDefaultDataDir()),
    child: child!,
  ),
  home: HomePage(),
);
```

- **端口可配**：默认 8123，可用 `POKECHAT_PORT` 覆盖（example 已支持）；8123 可能被
  同机其它 PokeChat 实例占用。
- **连不上控制面时不会退回手写 UI**：example 只显示"未连接控制面"提示 + 「重新连接」，
  起好控制面后再加载原版 UI——保证 UI 始终只有 JS 这一份。
- 桥协议 v1（`docs/upgrade-plan.md` §3.3）由 `PokeBridgeEvent` / `pokeConfigMessage` /
  `pokePickSelectedMessage` / `pokeReplySyncMessage` 编解码；测试可用
  `PokeFakeWebViewPort` 直接喂 JS 消息，不需要真实 WebView。
- `PokeOverlay.defaultEnabled` = `kDebugMode || --dart-define=POKECHAT_ENABLED=true`（dev-only）。
- 环境要求：Flutter >= 3.47 / Dart SDK ^3.13（`material_ui` 迁移），Windows 硬依赖
  `webview_flutter_windows`（P1 计划改注入式）。

### `resolveDefaultDataDir()` 解析顺序（与 `watch.py` / 控制面对齐）

1. 显式 `override` 参数；
2. `POKECHAT_DIR`（先 `--dart-define`，再进程环境变量）；
3. 从 `startDir`（默认当前目录）向上最多 8 层找 `.pokechat.json`，读它的
   `dataDir`（相对配置文件所在目录解析；缺省 `./data`）；
4. 兼容旧布局标记 `devtools/pokechat/watch.py` → `<dir>/devtools/pokechat/data`；
5. 本仓库布局标记 `flutter/watch.py` → `<dir>/flutter/data`；
6. 回落 `<startDir>/.pokechat`。

## 交互（全在 JS 里，原生只做拾取）

- 右下角浮钮是 JS 画的（launcher surface）；点 🎯 → JS 发 `pick.start`；
- 宿主藏起 WebView、原生接管鼠标（悬停虚线高亮）→ 点击命中 → 宿主发 `pick.selected`；
- JS 弹备注卡（note surface）→ 发送走 `submit` → 宿主写收件箱；
- 轮询到结论后 `reply.sync` 推回 JS 面板（panel surface）；
- `Ctrl+Shift+F` / `Esc` 由宿主兜底（JS 侧也可以发 `pick.start` / `pick.cancel`）。

## AI 处理端

```bash
python flutter/watch.py                 # 等到新反馈，stdout 打 NDJSON，退出即通知
python flutter/watch.py --once          # 只看当前 pending
python flutter/watch.py --dir ../data   # 显式指定数据目录

# 或统一控制面（条目格式相同，支持完整 CLI 契约）：
python pokechat.py watch --dir data/inbox --json
```

数据目录与 `PokeStore.resolveDefaultDataDir` 对齐：`--dir` > `POKECHAT_DIR` >
向上找 `.pokechat.json` 的 `dataDir` > `<脚本目录>/data`（启动时打一行
`# 数据目录：…` 到 stderr 便于排查）。

处理流程：读 `note / route / selector / text` → 改代码 → 给同一条 JSON 写
`conclusion`（完整回复）→ 可选挪到 `data/done/`。面板 2 秒内轮询到回复。
AI 用法（CLI 契约、无 MCP）见 [AGENTS.md](../AGENTS.md)。

## 目录

```
flutter/
├── lib/                 # package:pokechat
│   ├── pokechat.dart
│   └── src/
│       ├── poke_overlay.dart          # WebView 容器 + 拾取桥（PokeOverlay）
│       ├── poke_bridge.dart           # 桥协议 v1 编解码（§3.3）
│       ├── poke_webview.dart          # WebView 抽象 + PokeFakeWebViewPort（测试假宿主）
│       ├── poke_webview_windows.dart  # Windows WebView2 实现（webview_flutter_windows）
│       ├── poke_picker.dart           # 原生拾取（PokeElementPicker）+ 高亮绘制
│       ├── poke_store.dart            # 文件收件箱与对话记录（PokeStorage 实现）+ 目录解析
│       ├── poke_models.dart
│       └── poke_theme.dart
├── example/             # Windows demo（WebView UI + 拾取；离线只显示提示+重连）
├── test/                # flutter test（25 条：存储 5 + 目录分辨率 10 + 桥/容器 10）
├── watch.py             # 反馈监听脚本
└── data/                # 运行时目录（git 忽略）
```

## 跑测试 / 示例

```bash
cd flutter
flutter test
cd example && flutter run -d windows   # WebView2 里跑原版 JS UI，原生拾取
```
