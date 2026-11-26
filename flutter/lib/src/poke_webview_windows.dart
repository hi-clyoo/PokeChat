import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:webview_flutter_windows/webview_flutter_windows.dart';

import 'poke_webview.dart';

/// Windows 版 WebView 实现：WebView2（`webview_flutter_windows` 插件）。
///
/// 选型理由（详见交付报告）：
/// - 官方 `webview_flutter` 不支持 Windows；
/// - `webview_windows` 0.4.0 的 SDK 约束是 `<3.0.0`，Dart 3 下不可用；
/// - `webview_flutter_windows` 1.3.1 是 `webview_windows` 的维护分支，
///   WebView2 以 Flutter `Texture` 合成进 widget 树（无 airspace 问题），
///   能直接放进 `Positioned.fromRect` 做「面板化 WebView」，
///   且 Dart/Flutter 约束与当前工具链（Flutter 3.50 / Dart 3.14）兼容。
///
/// 桥通道映射：
/// - JS → 宿主：页面调 `window.chrome.webview.postMessage(obj)` →
///   [WebviewController.webMessage]（插件已 JSON 解码）；
/// - 宿主 → JS：`executeScript('window.PokeChat.receive({...})')`；
///   `sendExpression` 就是 `window.chrome.webview.postMessage(msg)`。
class PokeWindowsWebViewPort implements PokeWebViewPort {
  PokeWindowsWebViewPort({
    required this.page,
    this.backgroundColor = const Color(0x00000000),
    this.loadTimeout = const Duration(seconds: 20),
  });

  final PokeWebPage page;
  final Color backgroundColor;
  final Duration loadTimeout;

  final WebviewController _controller = WebviewController();
  final StreamController<Object?> _messages =
      StreamController<Object?>.broadcast();

  StreamSubscription<dynamic>? _webMessageSubscription;
  StreamSubscription<LoadingState>? _loadingSubscription;
  StreamSubscription<WebErrorStatus>? _errorSubscription;
  bool _initialized = false;
  bool _disposed = false;

  /// WebView2 运行时是否可用（Windows 11 自带；老机器可能需要装）。
  static Future<bool> isRuntimeAvailable() async {
    try {
      return await WebviewController.getWebViewVersion() != null;
    } catch (_) {
      return false;
    }
  }

  /// 当前 WebView2 版本，便于诊断。
  static Future<String?> runtimeVersion() async {
    try {
      return await WebviewController.getWebViewVersion();
    } catch (_) {
      return null;
    }
  }

  @override
  Stream<Object?> get messages => _messages.stream;

  @override
  String get sendExpression => 'window.chrome.webview.postMessage(msg)';

  @override
  Future<void> load() async {
    if (_disposed) return;
    await _controller.initialize();
    _initialized = true;
    await _controller.setBackgroundColor(backgroundColor);
    // PoC 是开发期工具：不要浏览器右键菜单/弹窗，把页面当 UI 壳。
    await _controller.setDefaultContextMenusEnabled(false);
    await _controller.setPopupWindowPolicy(WebviewPopupWindowPolicy.deny);

    _webMessageSubscription = _controller.webMessage.listen(
      (message) {
        if (!_messages.isClosed) _messages.add(message);
      },
      onError: (Object error) => debugPrint('pokechat: WebView2 消息解析失败：$error'),
    );

    final loaded = Completer<void>();
    _loadingSubscription = _controller.loadingState.listen((state) {
      if (state == LoadingState.navigationCompleted && !loaded.isCompleted) {
        loaded.complete();
      }
    });
    _errorSubscription = _controller.onLoadError.listen((status) {
      debugPrint('pokechat: WebView2 加载出错：$status');
      if (!loaded.isCompleted) loaded.completeError(status);
    });

    try {
      switch (page) {
        case PokeUrlPage(:final url):
          await _controller.loadUrl(url.toString());
        case PokeHtmlPage(:final html):
          await _controller.loadStringContent(html);
      }
      await loaded.future.timeout(loadTimeout);
    } on TimeoutException {
      // 超时也继续：JS 可能已经可用，attachHost 是 if 保护的空操作。
      debugPrint('pokechat: WebView2 页面加载超时（${loadTimeout.inSeconds}s）');
    } catch (error) {
      debugPrint('pokechat: WebView2 页面加载失败：$error');
    } finally {
      await _loadingSubscription?.cancel();
      _loadingSubscription = null;
      await _errorSubscription?.cancel();
      _errorSubscription = null;
    }
  }

  @override
  Future<void> runJavaScript(String script) async {
    if (_disposed || !_initialized) return;
    await _controller.executeScript(script);
  }

  @override
  Future<void> requestFocus() async {
    if (_disposed || !_initialized) return;
    await _controller.focus();
  }

  @override
  Widget build(BuildContext context) {
    if (!_initialized || _disposed) return const SizedBox.expand();
    return Webview(_controller);
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _webMessageSubscription?.cancel();
    _webMessageSubscription = null;
    await _loadingSubscription?.cancel();
    _loadingSubscription = null;
    await _errorSubscription?.cancel();
    _errorSubscription = null;
    await _controller.dispose();
    await _messages.close();
  }
}
