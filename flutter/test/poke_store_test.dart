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
    expect(
      File('${store.shotsDir.path}/20261125-190312-482.png').existsSync(),
      isTrue,
    );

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
    File(
      '${store.doneDir.path}/id-2.json',
    ).writeAsStringSync(jsonEncode({'id': 'id-2', 'conclusion': 'done 里的回复'}));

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

  group('resolveDefaultDataDir 分辨率', () {
    late Directory temp;
    final sep = Platform.pathSeparator;

    setUp(() {
      // 单独建临时目录：不依赖进程当前目录（CI / example 的启动目录都可能不同）。
      temp = Directory.systemTemp.createTempSync('pokechat_resolve_');
    });

    tearDown(() {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });

    String join(List<String> parts) => parts.join(sep);

    Directory dir(List<String> parts) {
      final created = Directory(join([temp.path, ...parts]));
      created.createSync(recursive: true);
      return created;
    }

    File writeConfig(Directory root, Map<String, Object?> payload) {
      final file = File(join([root.path, '.pokechat.json']));
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(jsonEncode(payload));
      return file;
    }

    test('显式 override 优先于一切', () {
      final project = dir(['project']);
      writeConfig(project, {'version': 1, 'dataDir': './from-config'});
      final override = dir(['explicit']);

      final resolved = PokeStore.resolveDefaultDataDir(
        override: override.path,
        startDir: project.path,
      );
      expect(resolved.path, override.path);
    });

    test('.pokechat.json 的相对 dataDir 相对配置文件目录解析', () {
      final project = dir(['project']);
      writeConfig(project, {'version': 1, 'dataDir': './shared-data'});
      final nested = dir(['project', 'lib', 'src']);

      final resolved = PokeStore.resolveDefaultDataDir(startDir: nested.path);
      expect(resolved.path, join([project.path, 'shared-data']));
    });

    test('.pokechat.json 缺省 dataDir 时用配置目录下的 data', () {
      final project = dir(['project']);
      writeConfig(project, {'version': 1});
      final nested = dir(['project', 'nested']);

      final resolved = PokeStore.resolveDefaultDataDir(startDir: nested.path);
      expect(resolved.path, join([project.path, 'data']));
    });

    test('.pokechat.json 带 UTF-8 BOM 也能解析', () {
      final project = dir(['project']);
      final file = File(join([project.path, '.pokechat.json']));
      file.writeAsBytesSync([
        0xEF, 0xBB, 0xBF, // UTF-8 BOM
        ...utf8.encode(jsonEncode({'version': 1, 'dataDir': './bom-data'})),
      ]);

      final resolved = PokeStore.resolveDefaultDataDir(startDir: project.path);
      expect(resolved.path, join([project.path, 'bom-data']));
    });

    test('向上查找时最近的 .pokechat.json 生效', () {
      final root = dir(['root']);
      writeConfig(root, {'version': 1, 'dataDir': './outer-data'});
      final sub = dir(['root', 'sub']);
      writeConfig(sub, {'version': 1, 'dataDir': './inner-data'});
      final deep = dir(['root', 'sub', 'deep']);

      final resolved = PokeStore.resolveDefaultDataDir(startDir: deep.path);
      expect(resolved.path, join([sub.path, 'inner-data']));
    });

    test('.pokechat.json 的 dataDir 支持绝对路径', () {
      final project = dir(['project']);
      final absolute = join([temp.path, 'absolute-data']);
      writeConfig(project, {'version': 1, 'dataDir': absolute});

      final resolved = PokeStore.resolveDefaultDataDir(startDir: project.path);
      expect(resolved.path, absolute);
    });

    test('坏掉的 .pokechat.json 不抛异常，继续找旧布局标记', () {
      final project = dir(['project']);
      File(join([project.path, '.pokechat.json']))
          .writeAsStringSync('{ broken');
      File(join([project.path, 'devtools', 'pokechat', 'watch.py']))
          .createSync(recursive: true);
      final nested = dir(['project', 'app']);

      final resolved = PokeStore.resolveDefaultDataDir(startDir: nested.path);
      expect(
        resolved.path,
        join([project.path, 'devtools', 'pokechat', 'data']),
      );
    });

    test('旧布局标记优先于本仓库布局标记', () {
      final root = dir(['legacy']);
      File(join([root.path, 'devtools', 'pokechat', 'watch.py']))
          .createSync(recursive: true);
      File(join([root.path, 'flutter', 'watch.py']))
          .createSync(recursive: true);

      final resolved = PokeStore.resolveDefaultDataDir(startDir: root.path);
      expect(resolved.path, join([root.path, 'devtools', 'pokechat', 'data']));
    });

    test('本仓库布局标记 flutter/watch.py → <root>/flutter/data', () {
      final root = dir(['repo']);
      File(join([root.path, 'flutter', 'watch.py']))
          .createSync(recursive: true);
      final nested = dir(['repo', 'flutter', 'lib']);

      final resolved = PokeStore.resolveDefaultDataDir(startDir: nested.path);
      expect(resolved.path, join([root.path, 'flutter', 'data']));
    });

    test('什么都没有时回落 startDir/.pokechat', () {
      final start = dir(['empty', 'app']);

      final resolved = PokeStore.resolveDefaultDataDir(startDir: start.path);
      expect(resolved.path, join([start.path, '.pokechat']));
    });
  });
}
