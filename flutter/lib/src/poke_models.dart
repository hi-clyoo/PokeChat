import 'dart:ui' show Rect;

/// 一条 pokechat 消息。
///
/// 两类：用户提交的反馈（[PokeMessageKind.feedback]，可能带点选元素和截图），
/// 以及对话面板里直接发的纯文本（[PokeMessageKind.message]）。
/// AI 的回复不单独存消息，而是回写到同一条反馈的 [conclusion] 上。
enum PokeMessageKind { feedback, message }

class PokeMessage {
  const PokeMessage({
    required this.id,
    required this.kind,
    required this.createdAt,
    this.route,
    this.selector,
    this.name,
    this.text,
    this.note = '',
    this.image,
    this.rect,
    this.conclusion,
  });

  /// 时间戳 ID，同时是收件箱文件名：`20261125-190312-482`。
  final String id;
  final PokeMessageKind kind;
  final DateTime createdAt;

  /// 页面路由（`ModalRoute.settings.name` 或页面标题）。
  final String? route;

  /// 选中元素的选择器式描述（控件类型链）。
  final String? selector;

  /// 最近的 `data-name` 式标识；Flutter 里取 Semantics/Tooltip 文案。
  final String? name;

  /// 选中元素上的文字。
  final String? text;

  /// 用户备注。
  final String note;

  /// 截图相对路径（相对 pokechat 数据目录）。
  final String? image;

  /// 选中区域（逻辑像素，相对宿主窗口）。
  final Rect? rect;

  /// AI 回写的结论。
  final String? conclusion;

  bool get isFeedback => kind == PokeMessageKind.feedback;
  bool get answered => (conclusion ?? '').trim().isNotEmpty;

  PokeMessage copyWith({String? conclusion}) => PokeMessage(
        id: id,
        kind: kind,
        createdAt: createdAt,
        route: route,
        selector: selector,
        name: name,
        text: text,
        note: note,
        image: image,
        rect: rect,
        conclusion: conclusion ?? this.conclusion,
      );

  Map<String, Object?> toJson() => {
        'id': id,
        'kind': kind.name,
        'createdAt': createdAt.toIso8601String(),
        'route': route,
        'selector': selector,
        'name': name,
        'text': text,
        'note': note,
        'image': image,
        'rect': rect == null
            ? null
            : {
                'left': rect!.left,
                'top': rect!.top,
                'width': rect!.width,
                'height': rect!.height,
              },
        'conclusion': conclusion,
      };

  static PokeMessage fromJson(Map<String, Object?> json) {
    final rawRect = json['rect'];
    Rect? rect;
    if (rawRect is Map) {
      rect = Rect.fromLTWH(
        (rawRect['left'] as num?)?.toDouble() ?? 0,
        (rawRect['top'] as num?)?.toDouble() ?? 0,
        (rawRect['width'] as num?)?.toDouble() ?? 0,
        (rawRect['height'] as num?)?.toDouble() ?? 0,
      );
    }
    return PokeMessage(
      id: (json['id'] as String?) ?? '',
      kind: PokeMessageKind.values.firstWhere(
        (value) => value.name == json['kind'],
        orElse: () => PokeMessageKind.feedback,
      ),
      createdAt: DateTime.tryParse((json['createdAt'] as String?) ?? '') ??
          DateTime.now(),
      route: json['route'] as String?,
      selector: json['selector'] as String?,
      name: json['name'] as String?,
      text: json['text'] as String?,
      note: (json['note'] as String?) ?? '',
      image: json['image'] as String?,
      rect: rect,
      conclusion: json['conclusion'] as String?,
    );
  }
}

/// 点选到的元素：标签、控件链、位置。
class PokePick {
  const PokePick({
    required this.label,
    required this.selector,
    required this.rect,
  });

  final String label;
  final String selector;
  final Rect rect;
}

/// 提交结果。
class PokeSubmitResult {
  const PokeSubmitResult({required this.message, this.inboxPath});

  final PokeMessage message;
  final String? inboxPath;
}
