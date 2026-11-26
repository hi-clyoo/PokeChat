import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'poke_bridge.dart';
import 'poke_models.dart';
import 'poke_picker.dart';
import 'poke_store.dart';
import 'poke_theme.dart';
import 'poke_webview.dart';

/// submit 条目的宿主回调（写库之外的自定义处理，例如转发 HTTP）。
typedef PokeSubmitCallback = Future<void> Function(List<PokeMessage> messages);

/// PokeChat 的 WebView 容器 + 拾取桥（P0 PoC，§3 架构 / §6.2）。
///
/// 职责只有三件事（UI 不在这里画，统一由 `pokechat.js` 提供）：
/// 1. **WebView 容器**：按 JS 上报的 `ui.rect` 把 WebView 摆到
///    launcher / note / panel 对应的矩形（[PokeSurface]）；
/// 2. **桥**：页面加载后注入 `window.PokeChat.attachHost({send})`，把 JS 发来的
///    `ui.ready / ui.rect / pick.start / pick.cancel / ui.focus / submit` 分发给宿主；
///    反向用 `window.PokeChat.receive(...)` 注入
///    `pick.selected / config / reply.sync`；
/// 3. **拾取**：`pick.start` 时藏起 WebView、原生全屏接管鼠标，用
///    [PokeElementPicker] 在渲染树上命中，回传 `pick.selected` 后再恢复 WebView。
///
/// 用法（Windows PoC）：
/// ```dart
/// PokeOverlay.shared(
///   port: PokeWindowsWebViewPort(page: PokeUrlPage(uri)),
///   store: PokeStore(dataDir: PokeStore.resolveDefaultDataDir()),
///   child: child,
/// );
/// ```
///
/// [ports] 把 surface 映射到 port：同一个 port 实例可以映射多个 surface，
/// 表示「一个可移动的 WebView 容器」（P0 默认）；不同 port 则是多 WebView 模式
/// （P1 的常驻三面板）。
class PokeOverlay extends StatefulWidget {
  const PokeOverlay({
    super.key,
    required this.child,
    required this.ports,
    this.store,
    this.config = const PokeHostConfig(),
    this.enabled = true,
    this.theme = PokeTheme.darkTheme,
    this.routeNameProvider,
    this.onSubmit,
    this.onEvent,
    this.handleShortcuts = true,
  });

  /// 单容器模式：一个 WebView 承载全部 surface（§3.2 的备选方案）。
  PokeOverlay.shared({
    super.key,
    required this.child,
    required PokeWebViewPort port,
    this.store,
    this.config = const PokeHostConfig(),
    this.enabled = true,
    this.theme = PokeTheme.darkTheme,
    this.routeNameProvider,
    this.onSubmit,
    this.onEvent,
    this.handleShortcuts = true,
  }) : ports = {for (final surface in PokeSurface.values) surface: port};

  /// 宿主应用（WebView 浮在它上面）。
  final Widget child;

  /// surface → WebView port。同一个实例出现多次表示共享容器。
  final Map<PokeSurface, PokeWebViewPort> ports;

  /// 可选：宿主侧文件存储。用于 `submit` 落盘 + 轮询结论推 `reply.sync`。
  final PokeStorage? store;

  /// 下发给 JS 的连接配置（端点 / 主题 / directSend）。
  final PokeHostConfig config;

  /// 是否挂载。默认 true；包本身不做环境判断（§4.3 的 auto 由接入方决定，
  /// 可用 [defaultEnabled]）。
  final bool enabled;

  /// 原生拾取高亮配色。
  final PokeTheme theme;

  /// 当前页面名，随 `pick.selected` 的 route 字段带给 JS。
  final String? Function()? routeNameProvider;

  /// `submit` 消息里每条消息同时回调给宿主（写库之外的自定义处理）。
  final PokeSubmitCallback? onSubmit;

  /// 所有桥事件的旁路回调（诊断 / 测试用）。
  final void Function(PokeBridgeEvent event)? onEvent;

  /// 是否响应 Ctrl+Shift+F / Esc 快捷键（JS 侧也会发 pick.start）。
  final bool handleShortcuts;

  /// dev-only 默认（§4.3）：`kDebugMode` 或
  /// `--dart-define=POKECHAT_ENABLED=true`。
  static bool get defaultEnabled =>
      kDebugMode || const bool.fromEnvironment('POKECHAT_ENABLED');

  @override
  State<PokeOverlay> createState() => PokeOverlayState();
}

/// [PokeOverlay] 的状态：测试/宿主可以拿 `GlobalKey<PokeOverlayState>` 检查
/// 当前拾取态和各 surface 的矩形。
class PokeOverlayState extends State<PokeOverlay> {
  final GlobalKey _boundaryKey = GlobalKey();
  late final PokeElementPicker _picker = PokeElementPicker(
    boundaryKey: _boundaryKey,
  );

  final Map<PokeSurface, PokeSurfaceLayout> _layouts = {};
  final List<StreamSubscription<Object?>> _subscriptions = [];

  Timer? _replyPoll;
  bool _picking = false;
  PokePick? _hover;
  bool _ready = false;
  bool _disposed = false;

  /// 是否处于原生拾取态（WebView 已藏起，鼠标交给渲染树）。
  bool get isPicking => _picking;

  /// JS 最近上报的各 surface 矩形（只读快照）。
  Map<PokeSurface, PokeSurfaceLayout> get layouts => Map.unmodifiable(_layouts);

  /// JS 是否已经 `ui.ready`。
  bool get ready => _ready;

  /// 当前 WebView 应该占据的 surface（多 surface 同时可见时按
  /// note > panel > launcher 取最高优先级）。
  PokeSurface? get activeSurface {
    for (final surface in const [
      PokeSurface.note,
      PokeSurface.panel,
      PokeSurface.launcher,
    ]) {
      final layout = _layouts[surface];
      if (layout != null && layout.isVisible) return surface;
    }
    return null;
  }

  /// 去重后的 WebView 实例（同一个 port 可以映射多个 surface）。
  List<PokeWebViewPort> get _uniquePorts {
    final seen = <PokeWebViewPort>{};
    final ports = <PokeWebViewPort>[];
    for (final port in widget.ports.values) {
      if (seen.add(port)) ports.add(port);
    }
    return ports;
  }

  @override
  void initState() {
    super.initState();
    if (!widget.enabled) return;
    if (widget.handleShortcuts) {
      HardwareKeyboard.instance.addHandler(_onKey);
    }
    for (final port in _uniquePorts) {
      _subscriptions.add(
        port.messages.listen(
          (message) => _onMessage(port, message),
          onError: (Object error) =>
              debugPrint('pokechat: WebView 桥消息流错误：$error'),
        ),
      );
      unawaited(_loadPort(port));
    }
    unawaited(_startReplyPoll());
  }

  @override
  void dispose() {
    _disposed = true;
    if (widget.handleShortcuts) {
      HardwareKeyboard.instance.removeHandler(_onKey);
    }
    _replyPoll?.cancel();
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    for (final port in _uniquePorts) {
      unawaited(port.dispose());
    }
    super.dispose();
  }

  // ------------------------------------------------------------------ 桥

  Future<void> _loadPort(PokeWebViewPort port) async {
    try {
      await port.load();
    } catch (error) {
      debugPrint('pokechat: WebView 加载失败（${error.runtimeType}）：$error');
      return;
    }
    await _attachHost(port);
  }

  /// 页面加载完成后调用 `window.PokeChat.attachHost({send})`（协议 §3.3）。
  Future<void> _attachHost(PokeWebViewPort port) async {
    final script =
        'window.PokeChat && window.PokeChat.attachHost({send: '
        'function(msg){ ${port.sendExpression}; }});';
    try {
      await port.runJavaScript(script);
    } catch (error) {
      debugPrint('pokechat: 注入 attachHost 失败：$error');
    }
  }

  Future<void> _sendToJs(Map<String, Object?> message) async {
    final payload = jsonEncode(message);
    for (final port in _uniquePorts) {
      try {
        await port.runJavaScript(
          'window.PokeChat && window.PokeChat.receive($payload);',
        );
      } catch (error) {
        debugPrint('pokechat: 注入 ${message['type']} 失败：$error');
      }
    }
  }

  void _onMessage(PokeWebViewPort port, Object? raw) {
    final event = PokeBridgeEvent.parse(raw);
    if (event == null) {
      debugPrint('pokechat: 忽略无法解析的桥消息：$raw');
      return;
    }
    widget.onEvent?.call(event);
    switch (event) {
      case PokeUiReady():
        _onReady();
      case PokeUiRect(:final surface, :final layout):
        _onRect(surface, layout);
      case PokePickStart():
        _startPicking();
      case PokePickCancel():
        _stopPicking();
      case PokeUiFocus(:final surface):
        final port = widget.ports[surface];
        if (port != null) unawaited(port.requestFocus());
      case PokeSubmit(:final items):
        unawaited(_handleSubmit(items));
      case PokeUnknownEvent(:final type):
        debugPrint('pokechat: 未处理的桥消息类型：$type');
    }
  }

  void _onReady() {
    if (_ready) return;
    _ready = true;
    unawaited(_sendConfig());
  }

  Future<void> _sendConfig() async {
    final media = MediaQuery.maybeOf(context);
    final viewport = media == null
        ? null
        : (width: media.size.width, height: media.size.height);
    await _sendToJs(
      pokeConfigMessage(
        widget.config,
        viewport: viewport,
        devicePixelRatio: media?.devicePixelRatio,
      ),
    );
  }

  // ---------------------------------------------------------------- 布局

  void _onRect(PokeSurface surface, PokeSurfaceLayout layout) {
    setState(() => _layouts[surface] = layout);
  }

  /// 某 port 当前应该占据的矩形：它映射的 surface 里优先级最高的可见一个。
  PokeSurfaceLayout? _activeLayoutFor(PokeWebViewPort port) {
    for (final surface in const [
      PokeSurface.note,
      PokeSurface.panel,
      PokeSurface.launcher,
    ]) {
      if (!identical(widget.ports[surface], port)) continue;
      final layout = _layouts[surface];
      if (layout != null && layout.isVisible) return layout;
    }
    return null;
  }

  // ---------------------------------------------------------------- 拾取

  void _startPicking() {
    if (_picking) return;
    setState(() {
      _picking = true;
      _hover = null;
    });
  }

  void _stopPicking() {
    if (!_picking) return;
    setState(() {
      _picking = false;
      _hover = null;
    });
  }

  bool _onKey(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    final keyboard = HardwareKeyboard.instance;
    final key = event.logicalKey;
    if (keyboard.isControlPressed &&
        keyboard.isShiftPressed &&
        key == LogicalKeyboardKey.keyF) {
      if (_picking) {
        _stopPicking();
      } else {
        _startPicking();
      }
      return true;
    }
    if (key == LogicalKeyboardKey.escape && _picking) {
      _stopPicking();
      return true;
    }
    return false;
  }

  void _handlePickTap(Offset local) {
    final pick = _picker.pickAt(local);
    if (pick == null) return;
    setState(() {
      _picking = false;
      _hover = null;
    });
    unawaited(
      _sendToJs(
        pokePickSelectedMessage(
          pick: pick,
          route: widget.routeNameProvider?.call(),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------- 提交

  Future<void> _handleSubmit(List<Map<String, Object?>> items) async {
    if (items.isEmpty) return;
    final messages = [
      for (final item in items) pokeMessageFromSubmitItem(item),
    ];
    final store = widget.store;
    if (store != null) {
      try {
        for (final message in messages) {
          await store.submit(message: message);
        }
      } catch (error) {
        debugPrint('pokechat: submit 写库失败：$error');
      }
    }
    final callback = widget.onSubmit;
    if (callback != null) {
      try {
        await callback(messages);
      } catch (error) {
        debugPrint('pokechat: onSubmit 回调失败：$error');
      }
    }
    if (store != null) await _pushReplies(force: true);
  }

  // ------------------------------------------------------- 结论轮询（reply.sync）

  Future<void> _startReplyPoll() async {
    final store = widget.store;
    if (store == null) return;
    _replyPoll = Timer.periodic(
      store.pollInterval,
      (_) => unawaited(_pushReplies()),
    );
    unawaited(_pushReplies());
  }

  Future<void> _pushReplies({bool force = false}) async {
    final store = widget.store;
    if (store == null || _disposed) return;
    try {
      final result = await store.sync();
      if (_disposed) return;
      if (!result.changed && !force) return;
      await _sendToJs(pokeReplySyncMessage(result.messages));
    } catch (error) {
      debugPrint('pokechat: 轮询结论失败：$error');
    }
  }

  // ---------------------------------------------------------------- 渲染

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) return widget.child;
    final children = <Widget>[
      RepaintBoundary(key: _boundaryKey, child: widget.child),
    ];
    // WebView 一直留在树上（Offstage 隐藏而不是卸载），拾取完恢复时
    // 页面 JS 状态、WebView2 纹理都不用重建。
    for (final port in _uniquePorts) {
      final layout = _activeLayoutFor(port);
      if (layout == null) continue;
      children.add(
        Positioned.fromRect(
          rect: layout.rect,
          child: Offstage(offstage: _picking, child: port.build(context)),
        ),
      );
    }
    if (_picking) {
      children.add(_buildPickLayer());
      final hover = _hover;
      if (hover != null) children.add(_buildHoverHighlight(hover));
    }
    return Stack(children: children);
  }

  Widget _buildPickLayer() {
    return Positioned.fill(
      key: const Key('poke-pick-layer'),
      child: MouseRegion(
        cursor: SystemMouseCursors.precise,
        onHover: (event) {
          final pick = _picker.pickAt(event.localPosition);
          if (pick?.rect != _hover?.rect || pick?.label != _hover?.label) {
            setState(() => _hover = pick);
          }
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapUp: (details) => _handlePickTap(details.localPosition),
          onSecondaryTap: _stopPicking,
          child: const SizedBox.expand(),
        ),
      ),
    );
  }

  Widget _buildHoverHighlight(PokePick pick) {
    return Positioned.fromRect(
      rect: pick.rect,
      child: IgnorePointer(
        child: CustomPaint(
          painter: PokeHighlightPainter(
            color: widget.theme.accent,
            dashed: true,
          ),
        ),
      ),
    );
  }
}
