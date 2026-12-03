import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:vector_rasterizer/vector_rasterizer.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // The renderer first, so that the scene is parsed for its backend.
  final renderer = await VectorRasterizerRenderer.create();
  final data = await rootBundle.load('assets/flame.svg');
  final scene = VectorRasterizerScene.fromSvg(
    data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
  );
  runApp(SvgApp(renderer: renderer, scene: scene));
}

/// Draws [scene] fitted to the window, centered.
class const SvgApp({
  super.key,
  required final VectorRasterizerRenderer renderer,
  required final VectorRasterizerScene scene,
}) extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: const Color(0xFFFFFFFF),
      child: CustomPaint(
        painter: _SvgPainter(
          renderer,
          scene,
          MediaQuery.devicePixelRatioOf(context),
        ),
        size: Size.infinite,
      ),
    );
  }
}

class _SvgPainter(
  final VectorRasterizerRenderer renderer,
  final VectorRasterizerScene scene,
  final double ratio,
) extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    // The frame's viewport is in device pixels, with y down.
    final width = (size.width * ratio).ceil();
    final height = (size.height * ratio).ceil();
    final rect = scene.rect;
    if (width == 0 || height == 0 || rect.isEmpty) {
      return;
    }
    final scale = math.min(width / rect.width, height / rect.height);
    final frame = renderer.beginFrame(width, height);
    final run = frame.addRun()
      ..add(
        scene,
        scale,
        0,
        0,
        scale,
        (width - rect.width * scale) / 2 - rect.left * scale,
        (height - rect.height * scale) / 2 - rect.top * scale,
      );
    frame.render();
    run.draw(canvas, scale: ratio);
  }

  @override
  bool shouldRepaint(_SvgPainter oldDelegate) =>
      renderer != oldDelegate.renderer ||
      scene != oldDelegate.scene ||
      ratio != oldDelegate.ratio;
}
