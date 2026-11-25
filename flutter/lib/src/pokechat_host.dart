import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import 'poke_models.dart';
import 'poke_store.dart';
import 'poke_theme.dart';

/// pokechat 浮窗宿主：包住应用内容，提供
///
/// - 左下角两个气泡：🎯 点选元素、💬 对话面板；
/// - 点选态：悬停虚线高亮 + 点一下选中（不遮挡、不变暗）；
/// - 备注浮卡：写完点发送，落到 [PokeStore] 的 inbox；
/// - 对话面板：IM 式消息列表，轮询 AI 回写的结论。
///
/// 只在 dev 构建挂载由宿主决定（CCHand 用 `Config.ENABLE_POKE`），
/// 包本身不做环境判断。
class PokeChatHost extends StatefulWidget {
  const PokeChatHost({
    super.key,
    required this.child,
    required this.store,
    this.theme,
    this.enabled = true,
    this.routeNameProvider,
    this.captureScreenshot = true,
  });

  final Widget child;
  final PokeStorage store;
  final PokeTheme? theme;
  final bool enabled;

  /// 提交时是否抓一张宿主截图一起落到 `shots/`。widget 测试里关掉，免得
  /// `RepaintBoundary.toImage` 在假时钟下永远等不到回调。
  final bool captureScreenshot;

  /// 当前页面名（页面路由/标题）。宿主在 Navigator 外层，取不到 `ModalRoute`，
  /// 需要应用自己传一个回调；不传就留空。
  final String? Function()? routeNameProvider;

  @override
  State<PokeChatHost> createState() => PokeChatHostState();
}

class PokeChatHostState extends State<PokeChatHost> {
  static const double _cardWidth = 340;
  static const double _panelWidth = 340;
  static const double _panelHeight = 440;

  final GlobalKey _boundaryKey = GlobalKey();
  final GlobalKey _noteKey = GlobalKey();
  final GlobalKey _panelKey = GlobalKey();
  final TextEditingController _note = TextEditingController();
  final TextEditingController _chat = TextEditingController();
  final FocusNode _noteFocus = FocusNode();

  bool _picking = false;
  PokePick? _hover;
  PokePick? _selected;
  bool _noteOpen = false;
  bool _panelOpen = false;
  bool _busy = false;
  bool _loadingThread = false;
  int _unread = 0;

  List<PokeMessage> _messages = const [];
  Timer? _poll;
  Timer? _toastTimer;
  String? _toast;

  Offset? _noteOffset;
  Size? _noteSize;
  Offset? _panelOffset;
  Size? _panelSize;

  PokeTheme get _theme =>
      widget.theme ??
      (Theme.of(context).brightness == Brightness.dark
          ? PokeTheme.darkTheme
          : PokeTheme.lightTheme);

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_onKey);
    unawaited(_refresh(silent: true));
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    _poll?.cancel();
    _toastTimer?.cancel();
    _note.dispose();
    _chat.dispose();
    _noteFocus.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------- 生命周期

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
    if (key == LogicalKeyboardKey.escape) {
      if (_noteOpen) {
        _closeNote();
        return true;
      }
      if (_picking) {
        _stopPicking();
        return true;
      }
      if (_panelOpen) {
        _closePanel();
        return true;
      }
    }
    return false;
  }

  void _toastFor(String message) {
    _toastTimer?.cancel();
    setState(() => _toast = message);
    _toastTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _toast = null);
    });
  }

  // ------------------------------------------------------------------ 点选

  void _startPicking() {
    setState(() {
      _picking = true;
      _hover = null;
      _selected = null;
      _noteOpen = false;
    });
  }

  void _stopPicking() {
    setState(() {
      _picking = false;
      _hover = null;
    });
  }

  void _handlePick(Offset local) {
    final pick = _pickAt(local);
    if (pick == null) {
      _toastFor('这里没有可点选的元素');
      return;
    }
    setState(() {
      _selected = pick;
      _picking = false;
      _hover = null;
      _noteOpen = true;
      _noteOffset = null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _noteFocus.requestFocus();
    });
  }

  /// 命中测试：拿活着的控件树找元素，而不是看截图。
  PokePick? _pickAt(Offset local) {
    final root = _boundaryKey.currentContext;
    final boundary = root?.findRenderObject() as RenderRepaintBoundary?;
    if (root is! Element || boundary == null) return null;
    final result = BoxHitTestResult();
    if (!boundary.hitTest(result, position: local)) return null;

    RenderParagraph? paragraph;
    RenderBox? smallest;
    Rect? smallestRect;
    for (final entry in result.path) {
      final target = entry.target;
      if (target is RenderParagraph && paragraph == null) {
        paragraph = target;
      }
      if (target is RenderBox &&
          target.hasSize &&
          target.size.width >= 12 &&
          target.size.height >= 12) {
        final rect = MatrixUtils.transformRect(
          target.getTransformTo(boundary),
          Offset.zero & target.size,
        );
        if (smallestRect == null ||
            rect.width * rect.height <
                smallestRect.width * smallestRect.height) {
          smallestRect = rect;
          smallest = target;
        }
      }
    }

    final hitTarget = paragraph ?? smallest;
    if (hitTarget == null) return null;
    final hitElement = _elementFor(root, hitTarget);
    final chain = _widgetChain(hitElement);
    final label = _labelOf(paragraph, hitElement) ?? '控件';
    final rect = _componentRect(hitElement, boundary) ??
        (paragraph == null
            ? null
            : MatrixUtils.transformRect(
                paragraph.getTransformTo(boundary),
                Offset.zero & paragraph.size,
              )) ??
        smallestRect;
    if (rect == null) return null;
    return PokePick(label: label, selector: chain, rect: rect);
  }

  Element? _elementFor(Element root, RenderObject target) {
    Element? hit;
    void visit(Element element) {
      if (hit != null) return;
      if (element.renderObject == target) {
        hit = element;
        return;
      }
      element.visitChildElements(visit);
    }

    visit(root);
    return hit;
  }

  /// 从命中点往上取三段有意义的控件类型，拼成 `Scaffold > Column > TextButton`。
  String _widgetChain(Element? start) {
    final names = <String>[];
    start?.visitAncestorElements((ancestor) {
      final name = ancestor.widget.runtimeType.toString();
      if (_interesting(name) && !names.contains(name)) {
        names.insert(0, name);
      }
      return names.length < 3;
    });
    if (names.isEmpty) return 'Element';
    return names.join(' > ');
  }

  static bool _interesting(String name) {
    if (name.startsWith('_')) return false;
    const suffixes = [
      'Button', 'Tile', 'Card', 'Row', 'Field', 'Switch', 'Chip', 'Text',
      'List', 'Bar', 'Menu', 'Input', 'Tab', 'Nav', 'Scaffold', 'Container',
      'Panel', 'Sheet', 'Dialog', 'Icon', 'Avatar', 'Header', 'Footer',
    ];
    return suffixes.any(name.endsWith);
  }

  /// 往上找最近的「组件级」控件；整屏容器不算，免得框住整页。
  Rect? _componentRect(Element? start, RenderRepaintBoundary boundary) {
    Rect? rect;
    final screenArea = boundary.size.width * boundary.size.height;
    start?.visitAncestorElements((ancestor) {
      final name = ancestor.widget.runtimeType.toString();
      if (!_interesting(name)) return true;
      final object = ancestor.renderObject;
      if (object is RenderBox && object.hasSize) {
        final candidate = MatrixUtils.transformRect(
          object.getTransformTo(boundary),
          Offset.zero & object.size,
        );
        final area = candidate.width * candidate.height;
        if (area > 0 && area <= screenArea * 0.85) {
          rect = candidate;
          return false;
        }
      }
      return true;
    });
    return rect;
  }

  String? _labelOf(RenderParagraph? paragraph, Element? start) {
    final text = paragraph?.text.toPlainText().trim();
    if (text != null && text.isNotEmpty && !_looksLikeIconGlyph(text)) {
      return _shorten(text);
    }
    String? semantic;
    start?.visitAncestorElements((ancestor) {
      final widget = ancestor.widget;
      if (widget is Semantics) {
        final label = widget.properties.label?.trim();
        if (label != null && label.isNotEmpty) {
          semantic = label;
          return false;
        }
      }
      if (widget is Tooltip) {
        final message = widget.message?.trim();
        if (message != null && message.isNotEmpty) {
          semantic = message;
          return false;
        }
      }
      return true;
    });
    return semantic == null ? null : _shorten(semantic!);
  }

  bool _looksLikeIconGlyph(String text) {
    final runes = text.runes;
    if (runes.isEmpty || runes.length > 2) return false;
    return runes.every((rune) => rune >= 0xE000 && rune <= 0xF8FF);
  }

  String _shorten(String raw) {
    final text = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (text.length <= 40) return text;
    return '${text.substring(0, 40)}…';
  }

  // ------------------------------------------------------------------ 消息

  String _stamp(DateTime time) {
    String two(int value) => value.toString().padLeft(2, '0');
    return '${time.year}${two(time.month)}${two(time.day)}-'
        '${two(time.hour)}${two(time.minute)}${two(time.second)}'
        '-${time.millisecond.toString().padLeft(3, '0')}';
  }

  Future<Uint8List?> _capture() async {
    final boundary = _boundaryKey.currentContext?.findRenderObject()
        as RenderRepaintBoundary?;
    if (boundary == null) return null;
    try {
      final image = await boundary.toImage(pixelRatio: 1);
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      return data?.buffer.asUint8List();
    } catch (_) {
      return null;
    }
  }

  Future<void> _refresh({bool silent = false}) async {
    if (_loadingThread) return;
    _loadingThread = true;
    try {
      final result = await widget.store.sync();
      if (!mounted) return;
      setState(() {
        _messages = result.messages;
        if (result.changed && !_panelOpen) _unread += 1;
      });
    } finally {
      _loadingThread = false;
    }
    if (!silent && mounted) _scrollPanelToEnd();
  }

  void _scrollPanelToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_panelOpen) return;
      final context = _panelKey.currentContext;
      if (context == null) return;
      final scrollable = Scrollable.maybeOf(context);
      scrollable?.position.animateTo(
        scrollable.position.maxScrollExtent,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOut,
      );
    });
  }

  Future<void> _submit() async {
    final note = _note.text.trim();
    if (note.isEmpty) {
      _toastFor('写一句备注再发送');
      return;
    }
    setState(() => _busy = true);
    try {
      final now = DateTime.now();
      final pick = _selected;
      final screenshot = widget.captureScreenshot ? await _capture() : null;
      final message = PokeMessage(
        id: _stamp(now),
        kind: PokeMessageKind.feedback,
        createdAt: now,
        route: widget.routeNameProvider?.call(),
        selector: pick?.selector,
        name: null,
        text: pick?.label,
        note: note,
        rect: pick?.rect,
      );
      await widget.store.submit(message: message, screenshotPng: screenshot);
      if (!mounted) return;
      _note.clear();
      setState(() {
        _busy = false;
        _noteOpen = false;
        _selected = null;
        _noteOffset = null;
      });
      await _refresh(silent: true);
      _toastFor('已提交到收件箱，等 AI 读走');
    } catch (error) {
      if (!mounted) return;
      setState(() => _busy = false);
      _toastFor('提交失败：$error');
    }
  }

  Future<void> _sendChat() async {
    final text = _chat.text.trim();
    if (text.isEmpty) return;
    final now = DateTime.now();
    final message = PokeMessage(
      id: _stamp(now),
      kind: PokeMessageKind.message,
      createdAt: now,
      route: widget.routeNameProvider?.call(),
      note: text,
    );
    await widget.store.submit(message: message);
    if (!mounted) return;
    _chat.clear();
    await _refresh(silent: true);
  }

  // ------------------------------------------------------------------ 面板

  void _openPanel() {
    setState(() {
      _panelOpen = true;
      _unread = 0;
      _picking = false;
    });
    _poll?.cancel();
    _poll = Timer.periodic(widget.store.pollInterval, (_) => _refresh());
    unawaited(_refresh());
  }

  void _closePanel() {
    _poll?.cancel();
    _poll = null;
    setState(() => _panelOpen = false);
  }

  void _closeNote() {
    setState(() {
      _noteOpen = false;
      _selected = null;
      _noteOffset = null;
    });
  }

  // ------------------------------------------------------------------ 布局

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) return widget.child;
    final theme = _theme;
    return Overlay(
      initialEntries: [
        OverlayEntry(
          builder: (_) => RepaintBoundary(key: _boundaryKey, child: widget.child),
        ),
        OverlayEntry(builder: (_) => _buildForeground(theme)),
      ],
    );
  }

  Widget _buildForeground(PokeTheme theme) {
    final pick = _hover;
    return Stack(
      children: [
        if (!_picking) _buildLaunchers(theme),
        if (_picking) _buildPickLayer(theme),
        if (_picking && pick != null)
          _buildHighlight(theme, pick.rect, pick.label, dashed: true),
        if (!_picking && _selected != null && _noteOpen)
          _buildHighlight(theme, _selected!.rect, _selected!.label, dashed: false),
        if (_noteOpen) _buildNoteCard(theme),
        if (_panelOpen) _buildPanel(theme),
        if (_toast != null) _buildToast(theme),
      ],
    );
  }

  Widget _buildLaunchers(PokeTheme theme) {
    Widget bubble({
      required Key key,
      required IconData icon,
      required String tooltip,
      required VoidCallback onTap,
      int badge = 0,
    }) {
      return Material(
        color: theme.surface,
        shape: const CircleBorder(),
        elevation: 4,
        child: Semantics(
          button: true,
          label: tooltip,
          child: Tooltip(
            message: tooltip,
            child: InkWell(
              key: key,
              customBorder: const CircleBorder(),
              onTap: onTap,
              child: SizedBox(
                width: 40,
                height: 40,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    Icon(icon, size: 20, color: theme.fg),
                    if (badge > 0)
                      Positioned(
                        right: 6,
                        top: 6,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          decoration: BoxDecoration(
                            color: theme.danger,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            '$badge',
                            style: theme
                                .text(9, color: theme.accentFg)
                                .copyWith(height: 1.2),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Positioned(
      right: 16,
      bottom: 16,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          bubble(
            key: const Key('poke-launcher-chat'),
            icon: Icons.chat_bubble_outline,
            tooltip: 'PokeChat 对话（Ctrl+Shift+F 点选）',
            onTap: _panelOpen ? _closePanel : _openPanel,
            badge: _unread,
          ),
          const SizedBox(height: 8),
          bubble(
            key: const Key('poke-launcher-pick'),
            icon: Icons.my_location,
            tooltip: '点选元素（Ctrl+Shift+F）',
            onTap: _startPicking,
          ),
        ],
      ),
    );
  }

  Widget _buildPickLayer(PokeTheme theme) {
    return Positioned.fill(
      child: MouseRegion(
        cursor: SystemMouseCursors.precise,
        onHover: (event) {
          final pick = _pickAt(event.localPosition);
          if (pick?.rect != _hover?.rect || pick?.label != _hover?.label) {
            setState(() => _hover = pick);
          }
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapUp: (details) => _handlePick(details.localPosition),
          onSecondaryTap: _stopPicking,
          child: const SizedBox.expand(),
        ),
      ),
    );
  }

  Widget _buildHighlight(
    PokeTheme theme,
    Rect rect,
    String label, {
    required bool dashed,
  }) {
    return Positioned.fromRect(
      rect: rect,
      child: IgnorePointer(
        child: CustomPaint(
          painter: _BorderPainter(
            color: theme.accent,
            dashed: dashed,
            fill: dashed ? null : theme.accent.withValues(alpha: 0.10),
          ),
          child: Align(
            alignment: Alignment.topLeft,
            child: FractionalTranslation(
              translation: const Offset(0, -1.1),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: theme.accent,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.text(10, color: theme.accentFg),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildNoteCard(PokeTheme theme) {
    final pick = _selected;
    final card = _draggable(
      key: _noteKey,
      size: _noteSize,
      offset: _noteOffset,
      onStart: (offset, size) {
        _noteOffset = offset;
        _noteSize = size;
      },
      onMove: (offset) => setState(() => _noteOffset = offset),
      defaultBuilder: (child) => Align(
        alignment: Alignment.bottomCenter,
        child: Padding(
          padding: const EdgeInsets.only(bottom: 24),
          child: child,
        ),
      ),
      child: Material(
        key: const Key('poke-note-card'),
        color: theme.surface,
        borderRadius: BorderRadius.circular(theme.radius),
        elevation: 12,
        child: Container(
          width: _cardWidth,
          padding: EdgeInsets.all(theme.space),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(Icons.my_location, size: 16, color: theme.accent),
                  const SizedBox(width: 6),
                  Text('PokeChat', style: theme.title),
                  const SizedBox(width: 6),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                    decoration: BoxDecoration(
                      color: theme.accent.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text('DEV', style: theme.text(9, color: theme.accent)),
                  ),
                  const Spacer(),
                  InkWell(
                    key: const Key('poke-note-close'),
                    onTap: _closeNote,
                    child: Icon(Icons.close, size: 16, color: theme.fgMuted),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              _contextRow(theme, '页面', widget.routeNameProvider?.call() ?? '—'),
              _contextRow(theme, '组件', pick?.selector ?? '—'),
              _contextRow(theme, '文案', pick?.label ?? '—'),
              const SizedBox(height: 8),
              Container(
                decoration: BoxDecoration(
                  color: theme.surfaceSubtle,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: theme.border),
                ),
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Focus(
                  onKeyEvent: (node, event) {
                    if (event is KeyDownEvent &&
                        event.logicalKey == LogicalKeyboardKey.enter) {
                      if (HardwareKeyboard.instance.isShiftPressed) {
                        return KeyEventResult.ignored;
                      }
                      unawaited(_submit());
                      return KeyEventResult.handled;
                    }
                    return KeyEventResult.ignored;
                  },
                  child: TextField(
                    key: const Key('poke-note-input'),
                    controller: _note,
                    focusNode: _noteFocus,
                    minLines: 3,
                    maxLines: 6,
                    style: theme.body,
                    cursorColor: theme.accent,
                    decoration: InputDecoration(
                      border: InputBorder.none,
                      hintText: '这里哪里不对？期望是什么？（Enter 发送，Shift+Enter 换行）',
                      hintStyle: theme.bodySmall.copyWith(color: theme.fgMuted),
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(vertical: 10),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Flexible(
                    child: Text(
                      '发给：本地收件箱 · 当前会话',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.caption,
                    ),
                  ),
                  const SizedBox(width: 8),
                  TextButton(
                    key: const Key('poke-note-cancel'),
                    onPressed: _busy ? null : _closeNote,
                    child: Text('取消', style: theme.bodySmall),
                  ),
                  const SizedBox(width: 4),
                  FilledButton(
                    key: const Key('poke-note-send'),
                    onPressed: _busy ? null : _submit,
                    child: Text(_busy ? '提交中…' : '发送',
                        style: theme.text(12, color: theme.accentFg)),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    return card;
  }

  Widget _contextRow(PokeTheme theme, String label, String value) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Row(
        children: [
          SizedBox(
            width: 32,
            child: Text(label, style: theme.caption),
          ),
          Expanded(
            child: Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.text(11, color: theme.fgMuted).copyWith(
                fontFamily: theme.monoFamily,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPanel(PokeTheme theme) {
    return _draggable(
      key: _panelKey,
      size: _panelSize,
      offset: _panelOffset,
      onStart: (offset, size) {
        _panelOffset = offset;
        _panelSize = size;
      },
      onMove: (offset) => setState(() => _panelOffset = offset),
      defaultBuilder: (child) => Align(
        alignment: Alignment.bottomRight,
        child: Padding(
          padding: const EdgeInsets.only(right: 24, bottom: 96),
          child: child,
        ),
      ),
      child: Material(
        key: const Key('poke-panel'),
        color: theme.surface,
        borderRadius: BorderRadius.circular(theme.radius),
        elevation: 16,
        child: SizedBox(
          width: _panelWidth,
          height: _panelHeight,
          child: Column(
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(
                    theme.space, theme.space * 0.6, theme.space * 0.5, 0),
                child: Row(
                  children: [
                    Icon(Icons.chat_bubble_outline,
                        size: 16, color: theme.accent),
                    const SizedBox(width: 6),
                    Text('PokeChat 对话', style: theme.title),
                    const Spacer(),
                    InkWell(
                      key: const Key('poke-panel-close'),
                      onTap: _closePanel,
                      child: Icon(Icons.close, size: 16, color: theme.fgMuted),
                    ),
                  ],
                ),
              ),
              Divider(height: 12, color: theme.border),
              Expanded(
                child: _messages.isEmpty
                    ? Center(
                        child: Text('还没有反馈，点 🎯 选一个元素试试',
                            style: theme.bodySmall),
                      )
                    : ListView.builder(
                        padding: EdgeInsets.symmetric(
                            horizontal: theme.space, vertical: 4),
                        itemCount: _messages.length,
                        itemBuilder: (context, index) =>
                            _buildMessage(theme, _messages[index]),
                      ),
              ),
              Divider(height: 1, color: theme.border),
              Padding(
                padding: EdgeInsets.all(theme.space * 0.7),
                child: Row(
                  children: [
                    Expanded(
                      child: TextField(
                        key: const Key('poke-panel-input'),
                        controller: _chat,
                        style: theme.bodySmall,
                        cursorColor: theme.accent,
                        decoration: InputDecoration(
                          isDense: true,
                          hintText: '直接发一句话…',
                          hintStyle:
                              theme.bodySmall.copyWith(color: theme.fgMuted),
                          border: InputBorder.none,
                        ),
                        onSubmitted: (_) => _sendChat(),
                      ),
                    ),
                    InkWell(
                      key: const Key('poke-panel-send'),
                      onTap: _sendChat,
                      child: Icon(Icons.send, size: 16, color: theme.accent),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildMessage(PokeTheme theme, PokeMessage message) {
    // 对话记录里存的都是用户侧消息（反馈或直接发的文字）；AI 的回复以
    // `conclusion` 挂在同一条反馈下面。
    final text = message.note;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          if (message.isFeedback)
            Text(
              [message.selector, message.text]
                  .whereType<String>()
                  .where((value) => value.isNotEmpty)
                  .join(' · '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.text(10, color: theme.fgMuted),
            ),
          const SizedBox(height: 3),
          Container(
            constraints: const BoxConstraints(maxWidth: _panelWidth - 80),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: theme.accent,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(
              text,
              style: theme.bodySmall.copyWith(color: theme.accentFg),
            ),
          ),
          if (message.isFeedback) ...[
            const SizedBox(height: 4),
            Container(
              constraints: const BoxConstraints(maxWidth: _panelWidth - 80),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: theme.surfaceSubtle,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: theme.border),
              ),
              child: Text(
                message.answered ? message.conclusion! : '等待 AI 处理…',
                style: theme.bodySmall.copyWith(
                  color: message.answered ? theme.fg : theme.fgMuted,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildToast(PokeTheme theme) {
    return Positioned(
      left: 0,
      right: 0,
      bottom: 96,
      child: IgnorePointer(
        child: Center(
          child: Material(
            color: theme.surface,
            borderRadius: BorderRadius.circular(8),
            elevation: 8,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              child: Text(_toast!, style: theme.bodySmall),
            ),
          ),
        ),
      ),
    );
  }

  // --------------------------------------------------------------- 拖拽浮卡

  Widget _draggable({
    required GlobalKey key,
    required Size? size,
    required Offset? offset,
    required void Function(Offset offset, Size size) onStart,
    required void Function(Offset offset) onMove,
    required Widget Function(Widget child) defaultBuilder,
    required Widget child,
  }) {
    final positioned = child;
    if (offset == null) return defaultBuilder(positioned);
    final viewport = MediaQuery.sizeOf(context);
    final maxX = math.max(0.0, viewport.width - (size?.width ?? _cardWidth));
    final maxY = math.max(0.0, viewport.height - (size?.height ?? 200));
    final clamped = Offset(
      offset.dx.clamp(0.0, maxX).toDouble(),
      offset.dy.clamp(0.0, maxY).toDouble(),
    );
    return Positioned(
      left: clamped.dx,
      top: clamped.dy,
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onPanStart: (_) {
          final box = key.currentContext?.findRenderObject() as RenderBox?;
          if (box == null) return;
          onStart(box.localToGlobal(Offset.zero), box.size);
        },
        onPanUpdate: (details) {
          onMove(offset + details.delta);
        },
        child: child,
      ),
    );
  }
}

/// 虚线/实线边框 + 可选填充。
class _BorderPainter extends CustomPainter {
  _BorderPainter({required this.color, this.dashed = false, this.fill});

  final Color color;
  final bool dashed;
  final Color? fill;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    if (fill != null) {
      canvas.drawRect(rect, Paint()..color = fill!);
    }
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    if (!dashed) {
      canvas.drawRect(rect, paint);
      return;
    }
    final path = Path()..addRect(rect);
    for (final metric in path.computeMetrics()) {
      var distance = 0.0;
      while (distance < metric.length) {
        final end = math.min(distance + 5, metric.length);
        canvas.drawPath(metric.extractPath(distance, end), paint);
        distance = end + 4;
      }
    }
  }

  @override
  bool shouldRepaint(covariant _BorderPainter old) =>
      old.color != color || old.dashed != dashed || old.fill != fill;
}
