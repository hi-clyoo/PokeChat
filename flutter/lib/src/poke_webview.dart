import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';

/// WebView 里要加载的 UI 页面来源。
///
/// P0 有两条真实路径：
/// - [PokeUrlPage]：控制面（`pokechat.py serve`）上的 JS UI，例如
///   `http://127.0.0.1:8123/index.html`；生产默认走这条（JS 只有一份）；
/// - [PokeHtmlPage]：内联 HTML（本地 PoC / 断网兜底 / 测试）。
sealed class PokeWebPage {
  const PokeWebPage();
}

class PokeUrlPage extends PokeWebPage {
  const PokeUrlPage(this.url);

  final Uri url;
}

class PokeHtmlPage extends PokeWebPage {
  const PokeHtmlPage(this.html);

  final String html;
}

/// 宿主侧的 WebView 抽象：真实实现（Windows WebView2 / 移动端
/// `webview_flutter`）和测试假宿主都实现这个接口，[PokeOverlay] 只依赖它。
///
/// 约定（P0 PoC 的单容器模式）：
/// - **一个 port 是一个 WebView 实例**，页面加载一份 JS UI；
/// - JS 用 `ui.rect` 告诉宿主自己该占哪块矩形（含 surface 名），宿主移动
///   这个 WebView 即可（§3.2 的「一个由宿主按需移动到目标矩形的容器」）；
/// - 点选态宿主把 WebView 藏起来，鼠标交给原生；拾取完再恢复。
abstract class PokeWebViewPort {
  /// 加载页面（实现自己决定是 URL 还是 HTML），
  /// future 完成表示页面已可执行脚本。
  Future<void> load();

  /// 执行一段 JS（宿主 → JS 的注入都走这里）。
  Future<void> runJavaScript(String script);

  /// 让 WebView 拿键盘焦点（`ui.focus` 消息）。
  Future<void> requestFocus();

  /// 宿主注入 `window.PokeChat.attachHost({send: function(msg){ ... }})` 时，
  /// `send` 内部要执行的表达式；里面可用变量名 `msg`。
  ///
  /// Windows WebView2：`window.chrome.webview.postMessage(msg)`；
  /// 移动端 `webview_flutter`：注入的 `JavaScriptChannel` 名字 + `msg`。
  String get sendExpression;

  /// JS → 宿主的原始消息（JSON 字符串或已解码对象），由
  /// `PokeBridgeEvent.parse` 统一解析。
  Stream<Object?> get messages;

  /// WebView 的 widget；宿主把它摆进 JS 上报的矩形里。
  Widget build(BuildContext context);

  /// 释放原生 WebView。
  Future<void> dispose();
}

/// 测试用的假 WebView：记录宿主注入的脚本，测试可以直接 `emit` 模拟 JS。
///
/// 也用于「抽象接口 + 假宿主」形态的集成测试（不需要真实 WebView2）。
class PokeFakeWebViewPort implements PokeWebViewPort {
  PokeFakeWebViewPort({
    this.page = const PokeHtmlPage('<html><body>fake</body></html>'),
    this.debugLabel = 'fake',
  });

  final PokeWebPage page;
  final String debugLabel;

  final List<String> executedScripts = [];
  // sync: true：测试里 emit 立刻触发宿主回调 + setState，省掉额外 pump。
  final StreamController<Object?> _messages =
      StreamController<Object?>.broadcast(sync: true);

  bool loaded = false;
  bool focused = false;
  bool disposed = false;

  /// 模拟 JS → 宿主的一条消息（JSON 字符串或 Map 均可）。
  void emit(Object? message) {
    if (_messages.isClosed) return;
    _messages.add(message);
  }

  /// 从宿主注入的 JS 里取出 `PokeChat.receive(...)` 的 JSON，方便断言。
  List<Map<String, Object?>> get receivedMessages {
    const marker = 'PokeChat.receive(';
    final out = <Map<String, Object?>>[];
    for (final script in executedScripts) {
      final start = script.indexOf(marker);
      if (start < 0) continue;
      final jsonStart = start + marker.length;
      // receive( 后面就是 JSON，最后以 `);` 结尾。
      var jsonEnd = script.lastIndexOf(')');
      if (jsonEnd <= jsonStart) continue;
      while (jsonEnd > jsonStart &&
          (script[jsonEnd - 1] == ' ' || script[jsonEnd - 1] == ';')) {
        jsonEnd--;
      }
      try {
        final decoded = jsonDecode(script.substring(jsonStart, jsonEnd));
        if (decoded is Map) out.add(decoded.cast<String, Object?>());
      } catch (_) {
        // 不是我们注入的消息，忽略。
      }
    }
    return out;
  }

  @override
  Stream<Object?> get messages => _messages.stream;

  @override
  String get sendExpression => 'window.__pokechatFakeSend(msg)';

  @override
  Future<void> load() async {
    loaded = true;
  }

  @override
  Future<void> runJavaScript(String script) async {
    if (disposed) return;
    executedScripts.add(script);
  }

  @override
  Future<void> requestFocus() async {
    focused = true;
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    await _messages.close();
  }

  @override
  Widget build(BuildContext context) =>
      SizedBox.expand(key: ValueKey<String>('poke-fake-webview-$debugLabel'));
}
