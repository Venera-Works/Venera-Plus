import 'dart:math' as math;

import 'package:flutter/material.dart';

class FavoriteFolderTitle extends StatelessWidget {
  const FavoriteFolderTitle(this.name, {super.key, this.fontSize});

  final String name;
  final double? fontSize;
  static const _lineHeight = 1.2;

  static double rowHeight(
    BuildContext context, {
    required double fontSize,
    required double minimum,
  }) {
    final size = MediaQuery.textScalerOf(context).scale(fontSize);
    return math.max(minimum, (size * _lineHeight * 2).ceilToDouble() + 12);
  }

  @override
  Widget build(BuildContext context) => Text(
    name,
    style: TextStyle(fontSize: fontSize, height: _lineHeight),
    maxLines: 2,
    overflow: TextOverflow.ellipsis,
  );
}
