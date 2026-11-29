/// pokechat：组件点选反馈浮窗（Flutter 侧只做 WebView 容器 + 原生拾取 + 桥）。
///
/// ```dart
/// MaterialApp(
///   builder: (context, child) => PokeOverlay.shared(
///     // 原版 pokechat.js UI（由 python pokechat.py up 提供；不自动 init，等宿主 attachHost）
///     port: PokeWindowsWebViewPort(
///       page: PokeUrlPage(Uri.parse('http://127.0.0.1:8123/embed.html')),
///     ),
///     store: PokeStore(dataDir: PokeStore.resolveDefaultDataDir()),
///     child: child!,
///   ),
///   home: HomePage(),
/// );
/// ```
///
/// 原生自绘 UI（旧 `PokeChatHost`）已删除（2026-11-29，已拍板「UI 只有 JS 一份」）；
/// 数据层 `PokeStore` 与拾取 `PokeElementPicker` 继续复用。
library;

export 'src/poke_bridge.dart';
export 'src/poke_models.dart';
export 'src/poke_overlay.dart';
export 'src/poke_picker.dart';
export 'src/poke_store.dart';
export 'src/poke_theme.dart';
export 'src/poke_webview.dart';
export 'src/poke_webview_windows.dart';
