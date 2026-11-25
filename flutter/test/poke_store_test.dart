import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pokechat/pokechat.dart';

void main() {
  late Directory root;
  late PokeStore store;

  setUp(() {
    root = Directory.systemTemp.createTempSync('pokechat_test_');
    store = PokeStore(dataDir: root);
  });

  tearDown(() {
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  PokeMessage feedback(String id, {String note = '这里不对'}) => PokeMessage(
        id: id,
        kind: PokeMessageKind.feedback,
        createdAt: DateTime(2026, 11, 25, 19, 3, 12),
        route: '设置',
        selector: 'Scaffold > Column > TextButton',
        text: '同步草稿',
        note: note,
      );

  test('提交写 inbox、截图落盘、追加对话记录', () async {
    final result = await store.submit(
      message: feedback('20261125-190312-482'),
      screenshotPng: Uint8List.fromList([137, 80, 78, 71]),
    );

    expect(result.inboxPath, contains('inbox'));
    final inbox = File('${store.inboxDir.path}/20261125-190312-482.json');
    expect(inbox.existsSync(), isTrue);
    final json = jsonDecode(inbox.readAsStringSync()) as Map;
    expect(json['note'], '这里不对');
    expect(json['conclusion'], isNull);
    expect(File('${store.shotsDir.path}/20261125-190312-482.png').existsSync(),
        isTrue);

    final thread = await store.loadThread();
    expect(thread, hasLength(1));
    expect(thread.single.note, '这里不对');
  });

  test('sync 读到 conclusion 后合并进对话记录', () async {
    await store.submit(message: feedback('id-1'));
    final inbox = File('${store.inboxDir.path}/id-1.json');
    final json = jsonDecode(inbox.readAsStringSync()) as Map<String, Object?>;
    json['conclusion'] = '已修好';
    inbox.writeAsStringSync(jsonEncode(json));

    final result = await store.sync();
    expect(result.changed, isTrue);
    expect(result.messages.single.conclusion, '已修好');

    // 落盘：再读一次仍然是已答状态。
    final reloaded = await store.loadThread();
    expect(reloaded.single.conclusion, '已修好');
  });

  test('done 目录里的结论也能合并，且不重复计为变更', () async {
    await store.submit(message: feedback('id-2'));
    store.doneDir.createSync(recursive: true);
    File('${store.doneDir.path}/id-2.json').writeAsStringSync(
      jsonEncode({'id': 'id-2', 'conclusion': 'done 里的回复'}),
    );

    final first = await store.sync();
    expect(first.changed, isTrue);
    expect(first.messages.single.conclusion, 'done 里的回复');

    final second = await store.sync();
    expect(second.changed, isFalse);
  });

  test('对话面板直接发消息也是收件箱条目', () async {
    final message = PokeMessage(
      id: 'chat-1',
      kind: PokeMessageKind.message,
      createdAt: DateTime(2026, 11, 25, 19, 4),
      note: '这个页面能直接聊吗',
    );
    await store.submit(message: message);
    final files = store.inboxDir.listSync().whereType<File>().toList();
    expect(files, hasLength(1));
    final json = jsonDecode(files.single.readAsStringSync()) as Map;
    expect(json['kind'], 'message');
    expect(json['note'], '这个页面能直接聊吗');
  });

  test('损坏的 thread 文件不会抛异常', () async {
    store.threadsDir.createSync(recursive: true);
    store.threadFile.writeAsStringSync('{ broken');
    expect(await store.loadThread(), isEmpty);
  });
}
