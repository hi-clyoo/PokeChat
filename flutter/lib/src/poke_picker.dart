import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show Tooltip;

import 'poke_models.dart';

/// 原生拾取：在**活着的 Flutter 渲染树**上做命中测试，拿到点选元素。
///
/// 这是 Flutter 侧唯一保留的原生 UI 逻辑（§3.1 / §6.2）：WebView 只负责画 UI，
/// 选中组件要靠宿主自己的渲染树；[PokeOverlay]（WebView 容器）用它做拾取。
/// 原生自绘 UI 已删除，但命中测试/高亮绘制能力保持不变。
///
/// 命中策略（沿用旧实现）：
/// 1. 用 `BoxHitTestResult` 命中点下的 RenderObject 路径；
/// 2. 优先取 `RenderParagraph`（文字）的文案作为 label；
/// 3. 否则取面积最小、≥12×12 的 RenderBox；
/// 4. 再向上找最近的「组件级」控件（Button/Card/ListTile/…）拿矩形；
/// 5. selector 是往上取三段有意义的控件类型的 `A > B > C`。
class PokeElementPicker {
  PokeElementPicker({required this.boundaryKey});

  /// 包住宿主应用的 `RepaintBoundary` key：命中测试以它为坐标原点。
  final GlobalKey boundaryKey;

  /// 拾取 [local]（相对 [boundaryKey] 左上角）处的元素；没命中返回 null。
  PokePick? pickAt(Offset local) {
    final root = boundaryKey.currentContext;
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
    final rect =
        _componentRect(hitElement, boundary) ??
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
      'Button',
      'Tile',
      'Card',
      'Row',
      'Field',
      'Switch',
      'Chip',
      'Text',
      'List',
      'Bar',
      'Menu',
      'Input',
      'Tab',
      'Nav',
      'Scaffold',
      'Container',
      'Panel',
      'Sheet',
      'Dialog',
      'Icon',
      'Avatar',
      'Header',
      'Footer',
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
      return shorten(text);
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
    return semantic == null ? null : shorten(semantic!);
  }

  static bool _looksLikeIconGlyph(String text) {
    final runes = text.runes;
    if (runes.isEmpty || runes.length > 2) return false;
    return runes.every((rune) => rune >= 0xE000 && rune <= 0xF8FF);
  }

  /// 把任意文案压成单行、最多 40 字符（给备注卡和 pick.selected 用）。
  static String shorten(String raw) {
    final text = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (text.length <= 40) return text;
    return '${text.substring(0, 40)}…';
  }
}

/// 拾取高亮：虚线 / 实线边框 + 可选填充。由宿主原生绘制（§3.6）。
class PokeHighlightPainter extends CustomPainter {
  PokeHighlightPainter({
    required this.color,
    this.dashed = false,
    this.fill,
    this.strokeWidth = 1.5,
  });

  final Color color;
  final bool dashed;
  final Color? fill;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    if (fill != null) {
      canvas.drawRect(rect, Paint()..color = fill!);
    }
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;
    if (!dashed) {
      canvas.drawRect(rect, paint);
      return;
    }
    final path = Path()..addRect(rect);
    for (final metric in path.computeMetrics()) {
      var distance = 0.0;
      while (distance < metric.length) {
        final end = distance + 5 < metric.length ? distance + 5 : metric.length;
        canvas.drawPath(metric.extractPath(distance, end), paint);
        distance = end + 4;
      }
    }
  }

  @override
  bool shouldRepaint(covariant PokeHighlightPainter old) =>
      old.color != color ||
      old.dashed != dashed ||
      old.fill != fill ||
      old.strokeWidth != strokeWidth;
}
