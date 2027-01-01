import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:venera_plus/foundation/animation_policy.dart';

class BlurEffect extends StatelessWidget {
  final Widget child;

  final double blur;

  final BorderRadius? borderRadius;

  const BlurEffect({
    required this.child,
    this.borderRadius,
    this.blur = 15,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    if (blur <= 0) {
      final radius = borderRadius;
      return radius == null
          ? child
          : ClipRRect(borderRadius: radius, child: child);
    }
    return ClipRRect(
      borderRadius: borderRadius ?? BorderRadius.zero,
      child: AnimationPolicy.disabledOf(context)
          ? child
          : BackdropFilter(
              filter: ui.ImageFilter.blur(
                sigmaX: blur,
                sigmaY: blur,
                tileMode: ui.TileMode.mirror,
              ),
              child: child,
            ),
    );
  }
}
