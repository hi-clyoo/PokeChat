# pokechat（Flutter 版）

PokeChat 的 Flutter 移植：在任意 Flutter 应用上叠一层**组件点选反馈浮窗**，
点元素 → 写备注 → 落本地收件箱 → AI 监控脚本读走处理 → 结论回到浮窗里的对话面板。

> **P0 起 UI 统一为一份 JS 实现（仓库根目录 `pokechat.js`）**：Flutter 不再自己画
> 浮窗/备注卡/IM 面板，只保留「WebView 容器 + 原生拾取 + 桥」三件事；
> 新的入口是 `PokeOverlay`（见下）。旧的 `PokeChatHost` 原生 UI 是过渡形态，
> 保留到 P1 删除；它的数据层（`PokeStore`）和拾取逻辑（`PokeElementPicker`）继续复用。

和 JS 版的差别：不依赖 `server.py` 与浏览器，直接把反馈写成 `data/inbox/*.json`；
`watch.py` 负责「有新反馈就打印 JSON 并退出」，AI 会话据此被唤醒。想接 HTTP 后端，
实现 `PokeStorage` 接口替换 `PokeStore` 即可。

## 接入

```yaml
dependencies:
  pokechat:
    path: path/to/PokeChat/flutter
```

### 新形态：WebView UI + 原生拾取（P0 PoC）

```dart
import 'package:pokechat/pokechat.dart';

MaterialApp(
  builder: (context, child) => PokeOverlay.shared(
    // Windows：WebView2 容器（webview_flutter_windows，纹理合成进 widget 树）。
    // page 换成 PokeUrlPage(Uri.parse('http://127.0.0.1:8123/')) 就是控制面提供的
    // 那份 pokechat.js UI；PoC 阶段先用内联 HTML（example/lib/poke_ui_poc.dart）。
    port: PokeWindowsWebViewPort(page: const PokeHtmlPage(myHtml)),
    store: PokeStore(dataDir: PokeStore.resolveDefaultDataDir()),
    child: child!,
  ),
  home: HomePage(),
);
```

桥协议 v1（`docs/upgrade-plan.md` §3.3）在 Dart 侧由 `PokeBridgeEvent` /
`pokeConfigMessage` / `pokePickSelectedMessage` / `pokeReplySyncMessage` 编解码；
测试可以用 `PokeFakeWebViewPort` 直接喂 JS 消息，不需要真实 WebView。

### 旧形态：原生 UI（过渡期，P1 删除）

```dart
MaterialApp(
  builder: (context, child) => PokeChatHost(
    store: PokeStore(dataDir: PokeStore.resolveDefaultDataDir()),
    routeNameProvider: () => currentPageTitle, // 可选
    child: child!,
  ),
  home: HomePage(),
);
```

`resolveDefaultDataDir()` 的解析顺序（与 `watch.py` / Web 控制面对齐）：

1. 显式 `override` 参数；
2. `POKECHAT_DIR`（先 `--dart-define`，再进程环境变量）；
3. 从 `startDir`（默认当前目录）向上最多 8 层找 `.pokechat.json`，读它的
   `dataDir`（相对配置文件所在目录解析；缺省 `./data`）；
4. 兼容旧布局标记 `devtools/pokechat/watch.py` → `<dir>/devtools/pokechat/data`；
5. 本仓库布局标记 `flutter/watch.py` → `<dir>/flutter/data`；
6. 回落 `<startDir>/.pokechat`。

## 交互

**PokeOverlay（WebView UI，P0）**：右下角浮钮是 JS 画的（launcher surface）；
点 🎯 → JS 发 `pick.start` → 宿主藏起 WebView、原生接管鼠标（悬停虚线高亮）→
点击命中 → 宿主发 `pick.selected` → JS 弹备注卡（note surface）→ 发送走
`submit` → 宿主写收件箱 → 轮询到结论后 `reply.sync` 推回 JS 面板（panel surface）。
`Ctrl+Shift+F` / `Esc` 由宿主兜底（JS 侧也可以发 `pick.start` / `pick.cancel`）。

**PokeChatHost（旧原生 UI，过渡期）**：

| 操作 | 结果 |
|------|------|
| 右下角 🎯 / `Ctrl+Shift+F` | 进入点选态：悬停虚线高亮 + 元素文案，单击选中 |
| 点选态右键 / `Esc` | 退出点选 |
| 备注框 `Enter` / `Shift+Enter` | 发送 / 换行 |
| 「发送」 | 写 `data/inbox/<id>.json`，截图写 `data/shots/<id>.png` |
| 右下角 💬 | 打开/收起对话面板；有未读结论时带角标 |
| 拖动浮卡 | 记位置（拖动标题栏/整卡） |

## AI 处理端

```bash
python flutter/watch.py                 # 等到新反馈，打印 JSON，退出（退出即通知）
python flutter/watch.py --once          # 只看当前 pending
python flutter/watch.py --dir ../data   # 显式指定数据目录
```

数据目录与 `PokeStore.resolveDefaultDataDir` 对齐：`--dir` > `POKECHAT_DIR` >
向上找 `.pokechat.json` 的 `dataDir` > `<脚本目录>/data`（启动时打一行
`# 数据目录：…` 到 stderr 便于排查）。

处理流程：读 `note / route / selector / text` → 改代码 → 给同一条 JSON 写
`conclusion`（完整回复）→ 可选挪到 `data/done/`。面板 2 秒内轮询到回复。

## 目录

```
flutter/
├── lib/                 # package:pokechat
│   ├── pokechat.dart
│   └── src/
│       ├── poke_overlay.dart    # P0：WebView 容器 + 拾取桥（PokeOverlay）
│       ├── poke_bridge.dart     # 桥协议 v1 编解码（§3.3）
│       ├── poke_webview.dart    # WebView 抽象 + PokeFakeWebViewPort（测试假宿主）
│       ├── poke_webview_windows.dart  # Windows WebView2 实现（webview_flutter_windows）
│       ├── poke_picker.dart     # 原生拾取（PokeElementPicker）+ 高亮绘制
│       ├── pokechat_host.dart   # 旧原生 UI（过渡期，P1 删除）
│       ├── poke_store.dart      # 文件收件箱与对话记录（PokeStorage 实现）+ 目录解析
│       ├── poke_models.dart
│       └── poke_theme.dart
├── example/             # Windows demo（WebView UI + 拾取）；windows/ 由 flutter create 生成
├── test/                # flutter test（30 条：存储 5 + 目录分辨率 10 + 原生浮窗 5 + 桥 10）
├── watch.py             # 反馈监听脚本
└── data/                # 运行时目录（git 忽略）
```

## 跑测试 / 示例

```bash
cd flutter
flutter test
cd example && flutter run -d windows   # P0：WebView2 里跑 JS UI，原生拾取
```
