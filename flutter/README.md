# pokechat（Flutter 版）

PokeChat 的 Flutter 移植：在任意 Flutter 应用上叠一层**组件点选反馈浮窗**，
点元素 → 写备注 → 落本地收件箱 → AI 监控脚本读走处理 → 结论回到浮窗里的对话面板。

和 JS 版的差别：不依赖 `server.py` 与浏览器，直接把反馈写成 `data/inbox/*.json`；
`watch.py` 负责「有新反馈就打印 JSON 并退出」，AI 会话据此被唤醒。想接 HTTP 后端，
实现 `PokeStorage` 接口替换 `PokeStore` 即可。

## 接入

```yaml
dependencies:
  pokechat:
    path: path/to/PokeChat/flutter
```

```dart
import 'package:pokechat/pokechat.dart';

MaterialApp(
  builder: (context, child) => PokeChatHost(
    store: PokeStore(dataDir: PokeStore.resolveDefaultDataDir()),
    routeNameProvider: () => currentPageTitle, // 可选
    child: child!,
  ),
  home: HomePage(),
);
```

`resolveDefaultDataDir()` 依次尝试：显式参数 → `POKECHAT_DIR`（环境变量或
`--dart-define`）→ 从当前目录向上找 `flutter/watch.py` → 当前目录下的 `.pokechat/`。

## 交互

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
python flutter/watch.py            # 等到新反馈，打印 JSON，退出（退出即通知）
python flutter/watch.py --once     # 只看当前 pending
```

处理流程：读 `note / route / selector / text` → 改代码 → 给同一条 JSON 写
`conclusion`（完整回复）→ 可选挪到 `data/done/`。面板 2 秒内轮询到回复。

## 目录

```
flutter/
├── lib/                 # package:pokechat
│   ├── pokechat.dart
│   └── src/
│       ├── pokechat_host.dart   # 浮窗：点选/备注/对话面板
│       ├── poke_store.dart      # 文件收件箱与对话记录（PokeStorage 实现）
│       ├── poke_models.dart
│       └── poke_theme.dart
├── example/             # 可直接 flutter run 的示例应用
├── test/                # flutter test（10 条：存储协议 5 + 浮窗行为 5）
├── watch.py             # 反馈监听脚本
└── data/                # 运行时目录（git 忽略）
```

## 跑测试 / 示例

```bash
cd flutter
flutter test
cd example && flutter run -d windows
```
