/// pokechat：组件点选反馈浮窗。
///
/// ```dart
/// PokeChatHost(
///   store: PokeStore(dataDir: PokeStore.resolveDefaultDataDir()),
///   child: myApp,
/// );
/// ```
///
/// P0 起 UI 统一到一份 JS 实现，Flutter 侧改用 `PokeOverlay`（WebView 容器 +
/// 拾取桥）；`PokeChatHost` 的原生 UI 是过渡形态（P1 删除）。
library;

export 'src/poke_bridge.dart';
export 'src/poke_models.dart';
export 'src/poke_overlay.dart';
export 'src/poke_picker.dart';
export 'src/poke_store.dart';
export 'src/poke_theme.dart';
export 'src/poke_webview.dart';
export 'src/poke_webview_windows.dart';
export 'src/pokechat_host.dart';
