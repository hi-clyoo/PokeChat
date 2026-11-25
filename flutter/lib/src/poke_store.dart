import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'poke_models.dart';

/// pokechat 的存储接口。
///
/// 生产实现是 [PokeStore]（文件协议）；测试可以塞一个纯内存实现，免得在
/// widget 测试的假时钟里等 dart:io。
abstract class PokeStorage {
  /// 轮询间隔：对话面板打开时按这个节奏找 AI 回写的结论。
  Duration get pollInterval;

  Future<PokeSubmitResult> submit({
    required PokeMessage message,
    Uint8List? screenshotPng,
  });

  Future<List<PokeMessage>> loadThread();

  /// 把 AI 回写的结论合并进对话记录；`changed` 表示这一轮有没有新回复。
  Future<({List<PokeMessage> messages, bool changed})> sync();
}

/// pokechat 的本地存储。
///
/// 目录协议（与 `watch.py`、AI 处理端共用）：
/// ```
/// <data>/
///   inbox/<id>.json    待处理：pokechat 写，AI 读；AI 回写 conclusion 后即算已答
///   done/<id>.json     AI 处理完把文件挪到这里（也可以原地写 conclusion）
///   shots/<id>.png     反馈截图
///   threads/<thread>.json  对话记录（用户消息 + 回写到消息上的 conclusion）
/// ```
///
/// 为什么走文件而不是直连 IM：pokechat 是开发工具，反馈要交给「当前正在开的
/// 那个 AI 会话」处理。文件是最稳的中间层——pokechat 只写，监控脚本（watch.py）
/// 读走并把 JSON 打给 AI，AI 处理完把 conclusion 写回去，面板轮询就能看到回复。
class PokeStore implements PokeStorage {
  PokeStore({
    required this.dataDir,
    this.thread = 'default',
    this.pollInterval = const Duration(seconds: 2),
  });

  final Directory dataDir;
  final String thread;
  @override
  final Duration pollInterval;

  Directory get inboxDir => Directory('${dataDir.path}/inbox');
  Directory get doneDir => Directory('${dataDir.path}/done');
  Directory get shotsDir => Directory('${dataDir.path}/shots');
  Directory get threadsDir => Directory('${dataDir.path}/threads');
  File get threadFile =>
      File('${threadsDir.path}${Platform.pathSeparator}$thread.json');

  /// 解析默认数据目录：显式注入 > `POKECHAT_DIR` > 从当前目录向上找
  /// `devtools/pokechat/watch.py` > 当前目录下的 `.pokechat`。
  static Directory resolveDefaultDataDir({String? override}) {
    if (override != null && override.trim().isNotEmpty) {
      return Directory(override);
    }
    const fromEnv = String.fromEnvironment('POKECHAT_DIR');
    if (fromEnv.isNotEmpty) return Directory(fromEnv);
    final env = Platform.environment['POKECHAT_DIR'];
    if (env != null && env.trim().isNotEmpty) return Directory(env);

    var dir = Directory.current;
    for (var depth = 0; depth < 8; depth++) {
      final marker = File(
        '${dir.path}${Platform.pathSeparator}devtools'
        '${Platform.pathSeparator}pokechat${Platform.pathSeparator}watch.py',
      );
      if (marker.existsSync()) {
        return Directory(
          '${dir.path}${Platform.pathSeparator}devtools'
          '${Platform.pathSeparator}pokechat${Platform.pathSeparator}data',
        );
      }
      final parent = dir.parent;
      if (parent.path == dir.path) break;
      dir = parent;
    }
    return Directory(
      '${Directory.current.path}${Platform.pathSeparator}.pokechat',
    );
  }

  Future<void> ensureDirs() async {
    for (final dir in [inboxDir, doneDir, shotsDir, threadsDir]) {
      if (!dir.existsSync()) await dir.create(recursive: true);
    }
  }

  /// 提交一条反馈：截图落盘、写 inbox、追加到对话记录。
  @override
  Future<PokeSubmitResult> submit({
    required PokeMessage message,
    Uint8List? screenshotPng,
  }) async {
    await ensureDirs();
    var stored = message;
    if (screenshotPng != null && screenshotPng.isNotEmpty) {
      final file = File(
        '${shotsDir.path}${Platform.pathSeparator}${message.id}.png',
      );
      await file.writeAsBytes(screenshotPng, flush: true);
      stored = PokeMessage(
        id: message.id,
        kind: message.kind,
        createdAt: message.createdAt,
        route: message.route,
        selector: message.selector,
        name: message.name,
        text: message.text,
        note: message.note,
        image: 'shots/${message.id}.png',
        rect: message.rect,
        conclusion: message.conclusion,
      );
    }
    final inboxFile = File(
      '${inboxDir.path}${Platform.pathSeparator}${message.id}.json',
    );
    await inboxFile.writeAsString(
      const JsonEncoder.withIndent('  ').convert(stored.toJson()),
      flush: true,
    );
    final messages = await loadThread();
    messages.add(stored);
    await _writeThread(messages);
    return PokeSubmitResult(
      message: stored,
      inboxPath: inboxFile.path,
    );
  }

  /// 读取对话记录（按时间排序）。
  @override
  Future<List<PokeMessage>> loadThread() async {
    if (!threadFile.existsSync()) return <PokeMessage>[];
    try {
      final raw = jsonDecode(await threadFile.readAsString());
      final list = (raw is Map ? raw['messages'] : raw) as List?;
      if (list == null) return <PokeMessage>[];
      final messages = list
          .whereType<Map>()
          .map((item) => PokeMessage.fromJson(item.cast<String, Object?>()))
          .toList();
      messages.sort((a, b) => a.createdAt.compareTo(b.createdAt));
      return messages;
    } catch (error) {
      debugPrint('pokechat: 读取对话记录失败：$error');
      return <PokeMessage>[];
    }
  }

  /// 轮询 AI 回写的结论，合并进对话记录。
  ///
  /// 返回合并后的消息；[changed] 表示这次轮询有没有新回复，面板据此决定重绘。
  @override
  Future<({List<PokeMessage> messages, bool changed})> sync() async {
    final messages = await loadThread();
    if (messages.isEmpty) return (messages: messages, changed: false);

    final replies = <String, String>{};
    for (final dir in [inboxDir, doneDir]) {
      if (!dir.existsSync()) continue;
      for (final entity in dir.listSync()) {
        if (entity is! File || !entity.path.endsWith('.json')) continue;
        try {
          final raw = jsonDecode(await entity.readAsString());
          if (raw is! Map) continue;
          final id = raw['id'] as String?;
          final conclusion = (raw['conclusion'] as String?)?.trim();
          if (id != null && id.isNotEmpty && (conclusion ?? '').isNotEmpty) {
            replies[id] = conclusion!;
          }
        } catch (_) {
          // 半写入的文件跳过，下一轮再读。
        }
      }
    }
    if (replies.isEmpty) return (messages: messages, changed: false);

    var changed = false;
    for (var i = 0; i < messages.length; i++) {
      final reply = replies[messages[i].id];
      if (reply == null || messages[i].conclusion == reply) continue;
      messages[i] = messages[i].copyWith(conclusion: reply);
      changed = true;
    }
    if (changed) await _writeThread(messages);
    return (messages: messages, changed: changed);
  }

  Future<void> _writeThread(List<PokeMessage> messages) async {
    await ensureDirs();
    final payload = {
      'thread': thread,
      'updatedAt': DateTime.now().toIso8601String(),
      'messages': messages.map((message) => message.toJson()).toList(),
    };
    await threadFile.writeAsString(
      const JsonEncoder.withIndent('  ').convert(payload),
      flush: true,
    );
  }
}
