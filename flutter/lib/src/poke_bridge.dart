/// PokeChat 桥协议 v1（JS UI ⇄ 原生宿主）。
///
/// 设计见 `docs/upgrade-plan.md` §3.3；这里只是 Dart 侧的编解码，不依赖
/// 具体 WebView 插件，方便单元测试与后续换端。
///
/// JS → 宿主：
/// ```ndjson
/// {"v":1,"type":"ui.ready"}
/// {"v":1,"type":"ui.rect","surface":"launcher","rect":[x,y,w,h],"visible":true}
/// {"v":1,"type":"pick.start"}
/// {"v":1,"type":"pick.cancel"}
/// {"v":1,"type":"ui.focus","surface":"note"}
/// {"v":1,"type":"submit","items":[...]}
/// ```
///
/// 宿主 → JS（通过 `window.PokeChat.receive(msg)` 注入）：
/// ```ndjson
/// {"v":1,"type":"pick.selected","payload":{...}}
/// {"v":1,"type":"config","payload":{...}}
/// {"v":1,"type":"reply.sync","payload":{"items":[...]}}
/// ```
library;

import 'dart:convert';
import 'dart:ui' show Rect;

import 'package:flutter/foundation.dart';

import 'poke_models.dart';

/// 协议版本（所有消息都带 `v: 1`）。
const int pokeBridgeVersion = 1;

/// JS UI 的三个面板。宿主只负责按 `ui.rect` 把 WebView 摆到对应矩形。
enum PokeSurface {
  launcher('launcher'),
  note('note'),
  panel('panel');

  const PokeSurface(this.wireName);

  /// 协议里的字符串值。
  final String wireName;

  static PokeSurface? tryParse(Object? value) {
    for (final surface in PokeSurface.values) {
      if (surface.wireName == value) return surface;
    }
    return null;
  }
}

/// 一个 panel 的布局：JS 上报的矩形（宿主/overlay 坐标，逻辑像素）+ 可见性。
@immutable
class PokeSurfaceLayout {
  const PokeSurfaceLayout({required this.rect, this.visible = true});

  final Rect rect;
  final bool visible;

  bool get isVisible => visible && !rect.isEmpty;

  PokeSurfaceLayout copyWith({Rect? rect, bool? visible}) => PokeSurfaceLayout(
    rect: rect ?? this.rect,
    visible: visible ?? this.visible,
  );
}

/// JS → 宿主的事件。
@immutable
sealed class PokeBridgeEvent {
  const PokeBridgeEvent();

  /// 解析一行 JS 消息（JSON 字符串或已解码的 Map）；不合法返回 null。
  static PokeBridgeEvent? parse(Object? raw) {
    final json = _asJsonMap(raw);
    if (json == null) return null;
    final type = json['type'];
    if (type is! String || type.isEmpty) return null;
    switch (type) {
      case 'ui.ready':
        return const PokeUiReady();
      case 'ui.rect':
        final surface = PokeSurface.tryParse(json['surface']);
        final rect = _parseRect(json['rect']);
        if (surface == null || rect == null) return null;
        return PokeUiRect(
          surface: surface,
          rect: rect,
          visible: json['visible'] != false,
        );
      case 'pick.start':
        return const PokePickStart();
      case 'pick.cancel':
        return const PokePickCancel();
      case 'ui.focus':
        final surface = PokeSurface.tryParse(json['surface']);
        if (surface == null) return null;
        return PokeUiFocus(surface);
      case 'submit':
        final rawItems = json['items'];
        final items = <Map<String, Object?>>[];
        if (rawItems is List) {
          for (final item in rawItems) {
            final map = _asJsonMap(item);
            if (map != null) items.add(map);
          }
        }
        return PokeSubmit(items);
      default:
        return PokeUnknownEvent(type: type, json: json);
    }
  }

  /// 消息类型，例如 `ui.rect`。
  String get type;

  Map<String, Object?> toJson();
}

class PokeUiReady extends PokeBridgeEvent {
  const PokeUiReady();

  @override
  String get type => 'ui.ready';

  @override
  Map<String, Object?> toJson() => {'v': pokeBridgeVersion, 'type': type};
}

class PokeUiRect extends PokeBridgeEvent {
  const PokeUiRect({
    required this.surface,
    required this.rect,
    this.visible = true,
  });

  final PokeSurface surface;
  final Rect rect;
  final bool visible;

  @override
  String get type => 'ui.rect';

  PokeSurfaceLayout get layout =>
      PokeSurfaceLayout(rect: rect, visible: visible);

  @override
  Map<String, Object?> toJson() => {
    'v': pokeBridgeVersion,
    'type': type,
    'surface': surface.wireName,
    'rect': [rect.left, rect.top, rect.width, rect.height],
    'visible': visible,
  };
}

class PokePickStart extends PokeBridgeEvent {
  const PokePickStart();

  @override
  String get type => 'pick.start';

  @override
  Map<String, Object?> toJson() => {'v': pokeBridgeVersion, 'type': type};
}

class PokePickCancel extends PokeBridgeEvent {
  const PokePickCancel();

  @override
  String get type => 'pick.cancel';

  @override
  Map<String, Object?> toJson() => {'v': pokeBridgeVersion, 'type': type};
}

class PokeUiFocus extends PokeBridgeEvent {
  const PokeUiFocus(this.surface);

  final PokeSurface surface;

  @override
  String get type => 'ui.focus';

  @override
  Map<String, Object?> toJson() => {
    'v': pokeBridgeVersion,
    'type': type,
    'surface': surface.wireName,
  };
}

class PokeSubmit extends PokeBridgeEvent {
  const PokeSubmit(this.items);

  /// 原始条目（Web 形状 v2 字段；具体字段由 JS UI 决定）。
  final List<Map<String, Object?>> items;

  @override
  String get type => 'submit';

  @override
  Map<String, Object?> toJson() => {
    'v': pokeBridgeVersion,
    'type': type,
    'items': items,
  };
}

/// 认不出来的消息：保留原始 JSON，方便宿主诊断 / 前向兼容。
class PokeUnknownEvent extends PokeBridgeEvent {
  const PokeUnknownEvent({required this.type, required this.json});

  @override
  final String type;
  final Map<String, Object?> json;

  @override
  Map<String, Object?> toJson() => json;
}

/// 宿主下发给 JS 的配置（§3.3），对应 `.pokechat.json` 的 client 段。
@immutable
class PokeHostConfig {
  const PokeHostConfig({
    this.endpoint = '',
    this.apiPrefix = '/api/feedback',
    this.directSend = true,
    this.theme = 'auto',
  });

  final String endpoint;
  final String apiPrefix;
  final bool directSend;
  final String theme;

  PokeHostConfig copyWith({
    String? endpoint,
    String? apiPrefix,
    bool? directSend,
    String? theme,
  }) => PokeHostConfig(
    endpoint: endpoint ?? this.endpoint,
    apiPrefix: apiPrefix ?? this.apiPrefix,
    directSend: directSend ?? this.directSend,
    theme: theme ?? this.theme,
  );

  /// [viewport] / [devicePixelRatio] 是宿主额外补的字段（协议 v1 没定义，
  /// 见报告「与 §3.3 的偏差」）：JS 在宿主模式下拿不到浏览器窗口尺寸，
  /// 又需要用窗口坐标上报 `ui.rect`，所以由 config 顺带下发。
  Map<String, Object?> toPayload({
    ({double width, double height})? viewport,
    double? devicePixelRatio,
  }) => {
    'endpoint': endpoint,
    'apiPrefix': apiPrefix,
    'directSend': directSend,
    'theme': theme,
    if (viewport != null) 'viewport': [viewport.width, viewport.height],
    if (devicePixelRatio != null) 'devicePixelRatio': devicePixelRatio,
  };
}

// --------------------------------------------------------------- 宿主 → JS 消息

/// `pick.selected`：宿主拾取完成，把选中元素交给 JS 弹备注卡。
Map<String, Object?> pokePickSelectedMessage({
  required PokePick pick,
  String? name,
  String? image,
  String? route,
}) => {
  'v': pokeBridgeVersion,
  'type': 'pick.selected',
  'payload': {
    'selector': pick.selector,
    'name': name,
    'text': pick.label,
    'rect': [pick.rect.left, pick.rect.top, pick.rect.width, pick.rect.height],
    'image': image,
    if (route != null) 'route': route,
  },
};

/// `config`：宿主下发连接配置 / 主题。
Map<String, Object?> pokeConfigMessage(
  PokeHostConfig config, {
  ({double width, double height})? viewport,
  double? devicePixelRatio,
}) => {
  'v': pokeBridgeVersion,
  'type': 'config',
  'payload': config.toPayload(
    viewport: viewport,
    devicePixelRatio: devicePixelRatio,
  ),
};

/// `reply.sync`：宿主把对话记录/新结论推给 JS 面板。
Map<String, Object?> pokeReplySyncMessage(List<PokeMessage> items) => {
  'v': pokeBridgeVersion,
  'type': 'reply.sync',
  'payload': {'items': items.map(pokeMessageToJson).toList()},
};

/// 消息的桥上形状：Flutter 的 `PokeMessage.toJson()` + Web 形状的
/// `ts` / `path` 别名（§7 兼容两套 v1，方便同一份 JS 直接消费）。
Map<String, Object?> pokeMessageToJson(PokeMessage message) {
  final json = message.toJson();
  json['ts'] ??= message.id;
  json['path'] ??= message.route;
  return json;
}

// --------------------------------------------------------------- submit → 消息

/// submit 条目 → [PokeMessage]。
///
/// JS UI 提交的是 Web 形状（`ts`/`path`/`selector`/`name`/`text`/`note`），
/// 这里归一到 Flutter 的模型；`id` 缺失时用 `ts`，再缺就按时间戳生成。
PokeMessage pokeMessageFromSubmitItem(
  Map<String, Object?> item, {
  DateTime? now,
}) {
  final created = now ?? DateTime.now();
  final rawId = item['id'];
  final rawTs = item['ts'];
  final id = (rawId is String && rawId.isNotEmpty)
      ? rawId
      : (rawTs is String && rawTs.isNotEmpty)
      ? rawTs
      : _stamp(created);

  final rawKind = item['kind'];
  final kind = PokeMessageKind.values.firstWhere(
    (value) => value.name == rawKind,
    orElse: () => PokeMessageKind.feedback,
  );

  final rawCreatedAt = item['createdAt'];
  final createdAt =
      (rawCreatedAt is String ? DateTime.tryParse(rawCreatedAt) : null) ??
      created;

  final rawRoute = item['route'] ?? item['path'];

  return PokeMessage(
    id: id,
    kind: kind,
    createdAt: createdAt,
    route: rawRoute is String && rawRoute.isNotEmpty ? rawRoute : null,
    selector: _asString(item['selector']),
    name: _asString(item['name']),
    text: _asString(item['text']),
    note: _asString(item['note']) ?? '',
    image: _asString(item['image']),
    rect: _parseRect(item['rect']),
    conclusion: _asString(item['conclusion']),
  );
}

/// 与 `PokeChatHost` 的旧 id 规则一致：`20261125-190312-482`。
String _stamp(DateTime time) {
  String two(int value) => value.toString().padLeft(2, '0');
  return '${time.year}${two(time.month)}${two(time.day)}-'
      '${two(time.hour)}${two(time.minute)}${two(time.second)}'
      '-${time.millisecond.toString().padLeft(3, '0')}';
}

// ------------------------------------------------------------------- 工具函数

Map<String, Object?>? _asJsonMap(Object? raw) {
  if (raw is String) {
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map ? decoded.cast<String, Object?>() : null;
    } catch (_) {
      return null;
    }
  }
  if (raw is Map) return raw.cast<String, Object?>();
  return null;
}

String? _asString(Object? value) =>
    value is String && value.isNotEmpty ? value : null;

/// rect 既接受协议里的 `[x,y,w,h]`，也接受 Flutter 风格的
/// `{left,top,width,height}`（宿主内部回传时可能用后者）。
Rect? _parseRect(Object? raw) {
  if (raw is List && raw.length >= 4) {
    final values = raw.take(4).map(_asDouble).toList();
    if (values.any((value) => value == null)) return null;
    return Rect.fromLTWH(values[0]!, values[1]!, values[2]!, values[3]!);
  }
  if (raw is Map) {
    final left = _asDouble(raw['left']);
    final top = _asDouble(raw['top']);
    final width = _asDouble(raw['width']);
    final height = _asDouble(raw['height']);
    if (left == null || top == null || width == null || height == null) {
      return null;
    }
    return Rect.fromLTWH(left, top, width, height);
  }
  return null;
}

double? _asDouble(Object? value) =>
    value is num ? value.toDouble() : double.tryParse('$value');
