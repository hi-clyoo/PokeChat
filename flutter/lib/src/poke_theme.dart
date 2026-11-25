import 'package:flutter/material.dart';

/// pokechat 自己的配色与尺寸。
///
/// 这个包要能独立接入任何 Flutter 应用，所以不依赖宿主的主题 token；
/// 宿主可以传一套颜色进来（例如从自己的 UiPalette 映射），不传就用默认深色。
@immutable
class PokeTheme {
  const PokeTheme({
    required this.surface,
    required this.surfaceSubtle,
    required this.fg,
    required this.fgMuted,
    required this.border,
    required this.accent,
    required this.accentFg,
    required this.danger,
    this.radius = 12,
    this.space = 12,
    this.fontFamily,
    this.monoFamily,
  });

  final Color surface;
  final Color surfaceSubtle;
  final Color fg;
  final Color fgMuted;
  final Color border;
  final Color accent;
  final Color accentFg;
  final Color danger;
  final double radius;
  final double space;
  final String? fontFamily;
  final String? monoFamily;

  static const PokeTheme darkTheme = PokeTheme(
    surface: Color(0xFF1C1C1E),
    surfaceSubtle: Color(0xFF2A2A2E),
    fg: Color(0xFFF5F5F7),
    fgMuted: Color(0xFF9A9AA2),
    border: Color(0xFF3A3A40),
    accent: Color(0xFF0A84FF),
    accentFg: Color(0xFFFFFFFF),
    danger: Color(0xFFFF5A5F),
  );

  static const PokeTheme lightTheme = PokeTheme(
    surface: Color(0xFFFFFFFF),
    surfaceSubtle: Color(0xFFF2F2F5),
    fg: Color(0xFF1B1B1F),
    fgMuted: Color(0xFF6B6B72),
    border: Color(0xFFD9D9E0),
    accent: Color(0xFF0A84FF),
    accentFg: Color(0xFFFFFFFF),
    danger: Color(0xFFD92D20),
  );

  TextStyle text(double size, {Color? color, FontWeight? weight}) => TextStyle(
        fontSize: size,
        color: color ?? fg,
        fontWeight: weight ?? FontWeight.w400,
        fontFamily: fontFamily,
        height: 1.4,
      );

  TextStyle get title => text(15, weight: FontWeight.w600);
  TextStyle get body => text(13);
  TextStyle get bodySmall => text(12);
  TextStyle get caption => text(11, color: fgMuted);
  TextStyle get mono => text(11, color: fgMuted).copyWith(fontFamily: monoFamily);
}
