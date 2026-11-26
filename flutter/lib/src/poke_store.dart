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

  /// 解析默认数据目录。
  ///
  /// 分辨率（优先级从高到低）：
  /// 1. 显式 [override]；
  /// 2. `POKECHAT_DIR`：先 `--dart-define`，再进程环境变量；
  /// 3. 从 [startDir]（默认当前目录）向上最多 8 层找 `.pokechat.json`，
  ///    读它的 `dataDir`（相对配置文件所在目录解析；缺省 `./data`）；
  /// 4. 兼容旧布局标记 `devtools/pokechat/watch.py` → `<dir>/devtools/pokechat/data`；
  /// 5. 本仓库布局标记 `flutter/watch.py` → `<dir>/flutter/data`；
  /// 6. 回落 `<startDir>/.pokechat`。
  ///
  /// [startDir] 主要给测试/宿主用：不传时等价于旧行为（从 `Directory.current`
  /// 向上找），传了就不依赖进程当前目录。
  static Directory resolveDefaultDataDir({String? override, String? startDir}) {
    final explicit = override?.trim();
    if (explicit != null && explicit.isNotEmpty) return Directory(explicit);

    const compileTimeEnv = String.fromEnvironment('POKECHAT_DIR');
    final compileTimeDir = compileTimeEnv.trim();
    if (compileTimeDir.isNotEmpty) return Directory(compileTimeDir);

    final processEnv = Platform.environment['POKECHAT_DIR']?.trim();
    if (processEnv != null && processEnv.isNotEmpty)
      return Directory(processEnv);

    final requestedStart = startDir?.trim();
    final start = Directory(
      (requestedStart == null || requestedStart.isEmpty)
          ? Directory.current.path
          : requestedStart,
    );

    // 1) 仓库根 .pokechat.json：与 Web / Python 控制面共用同一份配置。
    final configRoot = _findUpward(start, const ['.pokechat.json']);
    if (configRoot != null) {
      final config = File(_join(configRoot.path, const ['.pokechat.json']));
      final fromConfig = _dataDirFromConfig(config);
      if (fromConfig != null) return fromConfig;
    }

    // 2) 旧布局（Artilume Studio）：<root>/devtools/pokechat/watch.py。
    final legacyRoot = _findUpward(start, const [
      'devtools',
      'pokechat',
      'watch.py',
    ]);
    if (legacyRoot != null) {
      return Directory(
        _join(legacyRoot.path, const ['devtools', 'pokechat', 'data']),
      );
    }

    // 3) 本仓库布局：<root>/flutter/watch.py。
    final repoRoot = _findUpward(start, const ['flutter', 'watch.py']);
    if (repoRoot != null) {
      return Directory(_join(repoRoot.path, const ['flutter', 'data']));
    }

    // 4) 什么都没有：跟旧行为一致，落到启动目录下的 `.pokechat`。
    return Directory(_join(start.path, const ['.pokechat']));
  }

  /// 从 [start] 向上最多 8 层，返回第一个包含 [segments] 相对路径的目录。
  static Directory? _findUpward(Directory start, List<String> segments) {
    var dir = start;
    for (var depth = 0; depth < 8; depth++) {
      if (File(_join(dir.path, segments)).existsSync()) return dir;
      final parent = dir.parent;
      if (parent.path == dir.path) break;
      dir = parent;
    }
    return null;
  }

  /// 读 `.pokechat.json` 的 `dataDir`（相对配置文件所在目录）；
  /// 缺省 / 非法 JSON / 非字符串时返回 `null`，交给后面的兼容标记。
  static Directory? _dataDirFromConfig(File config) {
    try {
      // Windows 编辑器可能写出带 BOM 的 UTF-8，Dart 的 jsonDecode 不认 BOM。
      var content = config.readAsStringSync();
      if (content.startsWith('\uFEFF')) content = content.substring(1);
      final raw = jsonDecode(content);
      if (raw is! Map) return null;
      final value = raw['dataDir'];
      if (value is! String || value.trim().isEmpty) {
        // 配置存在但没写 dataDir：按 §4.1 默认 `./data`（配置文件所在目录）。
        return Directory(_join(config.parent.path, const ['data']));
      }
      final dataDirText = value.trim();
      if (File(dataDirText).isAbsolute) return Directory(dataDirText);
      final relative = dataDirText
          .replaceFirst(RegExp(r'^[.][\\/]'), '')
          .replaceFirst(RegExp(r'[\\/]+$'), '');
      if (relative.isEmpty) {
        return Directory(_join(config.parent.path, const ['data']));
      }
      return Directory(
        _join(config.parent.path, relative.split(RegExp(r'[\\/]'))),
      );
    } catch (_) {
      return null;
    }
  }

  static String _join(String base, List<String> segments) {
    var path = base;
    for (final segment in segments) {
      if (segment.isEmpty) continue;
      final hasSeparator =
          path.endsWith(Platform.pathSeparator) || path.endsWith('/');
      path = hasSeparator
          ? '$path$segment'
          : '$path${Platform.pathSeparator}$segment';
    }
    return path;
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
    return PokeSubmitResult(message: stored, inboxPath: inboxFile.path);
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
