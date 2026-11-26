import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pokechat/pokechat.dart';

/// 纯内存存储：submit / reply.sync 测试不需要真磁盘。
class MemoryPokeStorage implements PokeStorage {
  MemoryPokeStorage({this.pollInterval = const Duration(milliseconds: 60)});

  @override
  final Duration pollInterval;

  final List<PokeMessage> messages = [];

  @override
  Future<PokeSubmitResult> submit({
    required PokeMessage message,
    Uint8List? screenshotPng,
  }) async {
    messages.add(message);
    return PokeSubmitResult(message: message);
  }

  @override
  Future<List<PokeMessage>> loadThread() async => List.of(messages);

  @override
  Future<({List<PokeMessage> messages, bool changed})> sync() async =>
      (messages: List.of(messages), changed: false);
}

Widget appShell({
  required PokeWebViewPort port,
  PokeOverlayState Function()? onState,
  PokeStorage? store,
  PokeSubmitCallback? onSubmit,
  void Function(PokeBridgeEvent event)? onEvent,
  bool enabled = true,
}) {
  return MaterialApp(
    builder: (context, child) => PokeOverlay(
      ports: {for (final surface in PokeSurface.values) surface: port},
      store: store,
      enabled: enabled,
      onSubmit: onSubmit,
      onEvent: onEvent,
      child: child!,
    ),
    home: Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(40),
          child: TextButton(onPressed: () {}, child: const Text('目标按钮')),
        ),
      ),
    ),
  );
}

void emitMessage(PokeFakeWebViewPort port, Map<String, Object?> message) {
  port.emit(jsonEncode(message));
}

Future<void> pumpOverlay(WidgetTester tester, Widget widget) async {
  await tester.pumpWidget(widget);
  await tester.pump();
}

/// 拾取态下 WebView 用 Offstage 隐藏（保留 WebView2 实例，拾取完直接恢复）。
///
/// 传 `skipOffstage: false` 的 finder：默认 finder 会跳过 Offstage 子树，
/// 这里要恰恰检查「它在树里但被藏起来了」。
bool webViewOffstage(WidgetTester tester, Finder webView) {
  Element? offstage;
  tester.element(webView).visitAncestorElements((ancestor) {
    if (ancestor.widget is Offstage) {
      offstage = ancestor;
      return false;
    }
    return true;
  });
  return (offstage!.widget as Offstage).offstage;
}

void main() {
  group('PokeBridgeEvent.parse', () {
    test('解析 ui.rect / pick.start / submit / unknown', () {
      final ready = PokeBridgeEvent.parse('{"v":1,"type":"ui.ready"}');
      expect(ready, isA<PokeUiReady>());

      final rect = PokeBridgeEvent.parse(
        jsonEncode({
          'v': 1,
          'type': 'ui.rect',
          'surface': 'note',
          'rect': [10, 20, 300, 200],
          'visible': false,
        }),
      );
      expect(rect, isA<PokeUiRect>());
      final uiRect = rect! as PokeUiRect;
      expect(uiRect.surface, PokeSurface.note);
      expect(uiRect.rect, const Rect.fromLTWH(10, 20, 300, 200));
      expect(uiRect.visible, isFalse);

      expect(
        PokeBridgeEvent.parse('{"type":"pick.start"}'),
        isA<PokePickStart>(),
      );
      expect(
        PokeBridgeEvent.parse('{"type":"pick.cancel"}'),
        isA<PokePickCancel>(),
      );
      expect(
        PokeBridgeEvent.parse('{"type":"ui.focus","surface":"note"}'),
        isA<PokeUiFocus>(),
      );

      final submit = PokeBridgeEvent.parse(
        jsonEncode({
          'type': 'submit',
          'items': [
            {'note': '一句话'},
          ],
        }),
      );
      expect(submit, isA<PokeSubmit>());
      expect((submit! as PokeSubmit).items, hasLength(1));

      final unknown = PokeBridgeEvent.parse('{"type":"pick.hover"}');
      expect(unknown, isA<PokeUnknownEvent>());

      expect(PokeBridgeEvent.parse('not json'), isNull);
      expect(PokeBridgeEvent.parse('{"type":"ui.rect"}'), isNull);
    });

    test('submit 条目归一化为 PokeMessage（Web 形状 → Flutter 模型）', () {
      final message = pokeMessageFromSubmitItem({
        'ts': '20261126-120000-123',
        'path': '设置页',
        'selector': 'Scaffold > TextButton',
        'name': '保存',
        'text': '保存',
        'note': '按钮位置不对',
        'rect': [10, 20, 80, 30],
      }, now: DateTime(2026, 11, 26, 12));

      expect(message.id, '20261126-120000-123');
      expect(message.route, '设置页');
      expect(message.kind, PokeMessageKind.feedback);
      expect(message.selector, 'Scaffold > TextButton');
      expect(message.name, '保存');
      expect(message.text, '保存');
      expect(message.note, '按钮位置不对');
      expect(message.rect, const Rect.fromLTWH(10, 20, 80, 30));
    });
  });

  group('PokeOverlay 桥与拾取', () {
    testWidgets('加载后注入 attachHost，ui.ready 后下发 config', (tester) async {
      final port = PokeFakeWebViewPort(debugLabel: 'main');
      await pumpOverlay(tester, appShell(port: port));
      await tester.pump();

      expect(port.loaded, isTrue);
      final attachScripts = port.executedScripts
          .where((script) => script.contains('attachHost'))
          .toList();
      expect(attachScripts, hasLength(1));
      expect(attachScripts.single, contains('window.PokeChat'));

      emitMessage(port, {'v': 1, 'type': 'ui.ready'});
      await tester.pump();

      final config = port.receivedMessages
          .where((message) => message['type'] == 'config')
          .toList();
      expect(config, hasLength(1));
      expect((config.single['payload'] as Map)['theme'], 'auto');

      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('ui.rect 驱动 WebView 矩形，surface 优先级 note > panel > launcher', (
      tester,
    ) async {
      final port = PokeFakeWebViewPort(debugLabel: 'main');
      await pumpOverlay(tester, appShell(port: port));
      final fake = find.byKey(const ValueKey('poke-fake-webview-main'));
      final overlayRect = tester.getRect(find.byType(PokeOverlay));

      expect(fake, findsNothing); // 还没上报矩形

      emitMessage(port, {
        'v': 1,
        'type': 'ui.rect',
        'surface': 'launcher',
        'rect': [16, 300, 48, 48],
      });
      await tester.pump();
      expect(
        tester.getRect(fake),
        Rect.fromLTWH(overlayRect.left + 16, overlayRect.top + 300, 48, 48),
      );

      // launcher 与 panel 同时可见：容器优先摆 panel。
      emitMessage(port, {
        'v': 1,
        'type': 'ui.rect',
        'surface': 'panel',
        'rect': [200, 100, 340, 440],
        'visible': true,
      });
      await tester.pump();
      expect(
        tester.getRect(fake),
        Rect.fromLTWH(overlayRect.left + 200, overlayRect.top + 100, 340, 440),
      );

      // note 出现后优先级最高。
      emitMessage(port, {
        'v': 1,
        'type': 'ui.rect',
        'surface': 'note',
        'rect': [30, 40, 300, 200],
        'visible': true,
      });
      await tester.pump();
      expect(
        tester.getRect(fake),
        Rect.fromLTWH(overlayRect.left + 30, overlayRect.top + 40, 300, 200),
      );

      // note / panel 都隐藏后回到 launcher。
      emitMessage(port, {
        'v': 1,
        'type': 'ui.rect',
        'surface': 'note',
        'rect': [30, 40, 300, 200],
        'visible': false,
      });
      emitMessage(port, {
        'v': 1,
        'type': 'ui.rect',
        'surface': 'panel',
        'rect': [200, 100, 340, 440],
        'visible': false,
      });
      await tester.pump();
      expect(
        tester.getRect(fake),
        Rect.fromLTWH(overlayRect.left + 16, overlayRect.top + 300, 48, 48),
      );

      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('pick.start 藏起 WebView → 原生命中 → pick.selected 回传 → 恢复', (
      tester,
    ) async {
      final port = PokeFakeWebViewPort(debugLabel: 'main');
      final fake = find.byKey(const ValueKey('poke-fake-webview-main'));
      final overlayKey = GlobalKey<PokeOverlayState>();
      await pumpOverlay(
        tester,
        MaterialApp(
          builder: (context, child) => PokeOverlay(
            key: overlayKey,
            ports: {for (final surface in PokeSurface.values) surface: port},
            child: child!,
          ),
          home: const Scaffold(body: Center(child: Text('目标按钮'))),
        ),
      );

      emitMessage(port, {
        'v': 1,
        'type': 'ui.rect',
        'surface': 'launcher',
        'rect': [16, 300, 48, 48],
      });
      await tester.pump();
      expect(fake, findsOneWidget);
      expect(overlayKey.currentState!.isPicking, isFalse);
      expect(webViewOffstage(tester, fake), isFalse);

      emitMessage(port, {'v': 1, 'type': 'pick.start'});
      await tester.pump();
      expect(overlayKey.currentState!.isPicking, isTrue);
      // WebView 隐藏（Offstage，不卸载），鼠标交给原生层；
      // 默认 finder 跳过 Offstage 子树，所以 fake 此时 findsNothing。
      final hidden = find.byKey(
        const ValueKey('poke-fake-webview-main'),
        skipOffstage: false,
      );
      expect(fake, findsNothing);
      expect(hidden, findsOneWidget);
      expect(webViewOffstage(tester, hidden), isTrue);
      expect(find.byKey(const Key('poke-pick-layer')), findsOneWidget);

      // 拾取层在最上面，用坐标点原生控件（tap(find) 会报 hit-test 警告）。
      await tester.tapAt(tester.getCenter(find.text('目标按钮')));
      await tester.pump();
      expect(overlayKey.currentState!.isPicking, isFalse);

      final selected = port.receivedMessages
          .where((message) => message['type'] == 'pick.selected')
          .toList();
      expect(selected, hasLength(1));
      final payload = selected.single['payload'] as Map;
      expect(payload['selector'], isNotEmpty);
      expect(payload['text'], '目标按钮');

      // JS 收到 pick.selected 后会弹备注卡并上报 note 矩形 → 容器恢复。
      emitMessage(port, {
        'v': 1,
        'type': 'ui.rect',
        'surface': 'note',
        'rect': [30, 40, 300, 200],
      });
      await tester.pump();
      expect(fake, findsOneWidget);
      expect(webViewOffstage(tester, fake), isFalse);

      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('pick.cancel 退出拾取态且不产生 pick.selected', (tester) async {
      final port = PokeFakeWebViewPort(debugLabel: 'main');
      final key = GlobalKey<PokeOverlayState>();
      await pumpOverlay(
        tester,
        MaterialApp(
          builder: (context, child) => PokeOverlay(
            key: key,
            ports: {for (final surface in PokeSurface.values) surface: port},
            child: child!,
          ),
          home: const Scaffold(body: Center(child: Text('目标按钮'))),
        ),
      );

      emitMessage(port, {'v': 1, 'type': 'pick.start'});
      await tester.pump();
      expect(key.currentState!.isPicking, isTrue);

      emitMessage(port, {'v': 1, 'type': 'pick.cancel'});
      await tester.pump();
      expect(key.currentState!.isPicking, isFalse);
      expect(
        port.receivedMessages.where((m) => m['type'] == 'pick.selected'),
        isEmpty,
      );

      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('ui.focus 让对应 surface 的 WebView 拿焦点', (tester) async {
      final port = PokeFakeWebViewPort(debugLabel: 'main');
      await pumpOverlay(tester, appShell(port: port));

      emitMessage(port, {'v': 1, 'type': 'ui.focus', 'surface': 'note'});
      await tester.pump();
      expect(port.focused, isTrue);

      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('submit 转发：onSubmit 回调 + 写 PokeStorage + reply.sync', (
      tester,
    ) async {
      final port = PokeFakeWebViewPort(debugLabel: 'main');
      final store = MemoryPokeStorage();
      final submitted = <PokeMessage>[];
      final events = <String>[];
      await pumpOverlay(
        tester,
        appShell(
          port: port,
          store: store,
          onSubmit: (messages) async => submitted.addAll(messages),
          onEvent: (event) => events.add(event.type),
        ),
      );
      await tester.pump();

      emitMessage(port, {
        'v': 1,
        'type': 'submit',
        'items': [
          {
            'ts': '20261126-120000-123',
            'path': '示例页',
            'selector': 'Scaffold > TextButton',
            'name': '保存',
            'text': '保存',
            'note': '按钮位置不对',
            'rect': [10, 20, 80, 30],
          },
        ],
      });
      await tester.pump();
      await tester.pump();

      expect(submitted, hasLength(1));
      expect(submitted.single.note, '按钮位置不对');
      expect(submitted.single.route, '示例页');
      expect(store.messages, hasLength(1));
      expect(store.messages.single.id, '20261126-120000-123');

      final replySync = port.receivedMessages
          .where((message) => message['type'] == 'reply.sync')
          .toList();
      expect(replySync, isNotEmpty);
      final items = (replySync.last['payload'] as Map)['items'] as List;
      expect(items, hasLength(1));
      expect((items.single as Map)['ts'], '20261126-120000-123');

      expect(events, contains('submit'));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('无法解析的桥消息被忽略，不影响后续消息', (tester) async {
      final port = PokeFakeWebViewPort(debugLabel: 'main');
      final key = GlobalKey<PokeOverlayState>();
      await pumpOverlay(
        tester,
        MaterialApp(
          builder: (context, child) => PokeOverlay(
            key: key,
            ports: {for (final surface in PokeSurface.values) surface: port},
            child: child!,
          ),
          home: const Scaffold(body: Center(child: Text('目标按钮'))),
        ),
      );

      port.emit('这不是 JSON');
      port.emit('{"type":"ui.rect"}'); // 缺 surface
      port.emit('{"type":"whatever"}');
      await tester.pump();

      emitMessage(port, {'v': 1, 'type': 'pick.start'});
      await tester.pump();
      expect(key.currentState!.isPicking, isTrue);

      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('enabled=false 时不加载 WebView、宿主内容照常', (tester) async {
      final port = PokeFakeWebViewPort(debugLabel: 'main');
      await pumpOverlay(tester, appShell(port: port, enabled: false));
      await tester.pump();

      expect(port.loaded, isFalse);
      expect(port.executedScripts, isEmpty);
      expect(find.text('目标按钮'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('poke-fake-webview-main')),
        findsNothing,
      );

      await tester.pumpWidget(const SizedBox());
    });
  });
}
