import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pokechat/pokechat.dart';

/// 纯内存存储：widget 测试不用等 dart:io，假时钟下也能推进。
class MemoryPokeStorage implements PokeStorage {
  MemoryPokeStorage({this.pollInterval = const Duration(milliseconds: 80)});

  @override
  final Duration pollInterval;

  final List<PokeMessage> messages = [];
  final Map<String, String> _conclusions = {};

  void reply(String id, String conclusion) => _conclusions[id] = conclusion;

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
  Future<({List<PokeMessage> messages, bool changed})> sync() async {
    var changed = false;
    for (var i = 0; i < messages.length; i++) {
      final reply = _conclusions[messages[i].id];
      if (reply != null && messages[i].conclusion != reply) {
        messages[i] = messages[i].copyWith(conclusion: reply);
        changed = true;
      }
    }
    return (messages: List.of(messages), changed: changed);
  }
}

Widget appShell({required PokeStorage store, bool enabled = true}) {
  return MaterialApp(
    home: PokeChatHost(
      store: store,
      enabled: enabled,
      captureScreenshot: false,
      child: const Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: Padding(
            padding: EdgeInsets.all(40),
            child: TextButton(onPressed: _noop, child: Text('目标按钮')),
          ),
        ),
      ),
    ),
  );
}

void _noop() {}

/// 点开点选态并选中「目标按钮」。
Future<void> pickTarget(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('poke-launcher-pick')));
  await tester.pump();
  await tester.tapAt(tester.getCenter(find.text('目标按钮')));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('launcher 有两个入口，enabled=false 时整个不挂', (tester) async {
    await tester.pumpWidget(appShell(store: MemoryPokeStorage()));
    await tester.pump();
    expect(find.byKey(const Key('poke-launcher-pick')), findsOneWidget);
    expect(find.byKey(const Key('poke-launcher-chat')), findsOneWidget);

    await tester.pumpWidget(
      appShell(store: MemoryPokeStorage(), enabled: false),
    );
    await tester.pump();
    expect(find.byKey(const Key('poke-launcher-pick')), findsNothing);
    expect(find.byKey(const Key('poke-launcher-chat')), findsNothing);
    expect(find.text('目标按钮'), findsOneWidget);
  });

  testWidgets('点选元素 → 备注浮卡显示组件上下文', (tester) async {
    await tester.pumpWidget(appShell(store: MemoryPokeStorage()));
    await tester.pump();

    await pickTarget(tester);

    expect(find.byKey(const Key('poke-note-card')), findsOneWidget);
    expect(find.text('PokeChat'), findsOneWidget);
    expect(find.text('DEV'), findsOneWidget);
    expect(find.text('文案'), findsOneWidget);
    expect(find.textContaining('目标按钮'), findsWidgets);
  });

  testWidgets('发送后收起浮卡，消息进存储', (tester) async {
    final store = MemoryPokeStorage();
    await tester.pumpWidget(appShell(store: store));
    await tester.pump();
    await pickTarget(tester);

    await tester.enterText(find.byKey(const Key('poke-note-input')), '按钮位置不对');
    await tester.pump();
    await tester.tap(find.byKey(const Key('poke-note-send')));
    await tester.pump(const Duration(milliseconds: 200));

    expect(store.messages, hasLength(1));
    expect(store.messages.single.note, '按钮位置不对');
    expect(store.messages.single.kind, PokeMessageKind.feedback);
    expect(store.messages.single.text, contains('目标按钮'));
    expect(find.byKey(const Key('poke-note-card')), findsNothing);
    expect(find.byKey(const Key('poke-launcher-pick')), findsOneWidget);
  });

  testWidgets('对话面板显示反馈，并轮询到 AI 回的结论', (tester) async {
    final store = MemoryPokeStorage();
    await tester.pumpWidget(appShell(store: store));
    await tester.pump();
    await pickTarget(tester);

    await tester.enterText(find.byKey(const Key('poke-note-input')), '改一下这个按钮');
    await tester.pump();
    await tester.tap(find.byKey(const Key('poke-note-send')));
    await tester.pump(const Duration(milliseconds: 200));

    await tester.tap(find.byKey(const Key('poke-launcher-chat')));
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byKey(const Key('poke-panel')), findsOneWidget);
    expect(find.text('改一下这个按钮'), findsOneWidget);
    expect(find.text('等待 AI 处理…'), findsOneWidget);

    store.reply(store.messages.single.id, '已改成主按钮');
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.text('已改成主按钮'), findsOneWidget);
    expect(find.text('等待 AI 处理…'), findsNothing);
  });

  testWidgets('Esc 先关备注卡，再退出点选态', (tester) async {
    await tester.pumpWidget(appShell(store: MemoryPokeStorage()));
    await tester.pump();

    await tester.tap(find.byKey(const Key('poke-launcher-pick')));
    await tester.pump();
    expect(find.byKey(const Key('poke-note-card')), findsNothing);

    await tester.tapAt(tester.getCenter(find.text('目标按钮')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('poke-note-card')), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('poke-note-card')), findsNothing);
    expect(find.byKey(const Key('poke-launcher-pick')), findsOneWidget);
  });
}
