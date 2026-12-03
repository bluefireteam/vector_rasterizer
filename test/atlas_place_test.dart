// Checks the GPU renderer's atlas pages when runs are placed early, in
// flutter_tester on macOS. From this package's folder:
//   flutter test --enable-impeller --enable-flutter-gpu \
//     test/atlas_place_test.dart
//
// Runs placed early go onto pages in the order they're placed, so a frame
// can draw on more pages than its runs would need packed together. Those
// pages are in use, so they must not be released as idle.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_gpu/gpu.dart' as gpu;
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_rasterizer/src/atlas.dart';
import 'package:vector_rasterizer/vector_rasterizer.dart';

/// Returns a scene of a [width] × [height] rectangle.
VectorRasterizerScene _rect(int width, int height) => parseScene(
  Uint8List.fromList(
    utf8.encode(
      '<svg xmlns="http://www.w3.org/2000/svg" width="$width" '
      'height="$height" viewBox="0 0 $width $height">'
      '<rect width="$width" height="$height" fill="red"/></svg>',
    ),
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a page that runs placed early draw on every frame is kept', () async {
    final support = VectorRasterizer.of(VectorRasterizerBackend.gpu).support;
    if (support != VectorRasterizerSupport.supported) {
      markTestSkipped('support ${support.name}');
      return;
    }
    // This package's own tests have its assets without the packages/ prefix.
    final library = await gpu.ShaderLibrary.fromAsset(
      VectorRasterizer.shaderBundle.replaceFirst(
        'packages/vector_rasterizer/',
        '',
      ),
    );
    final renderer = AtlasRenderer.debug(library!);
    final tall = _rect(500, 600);
    final short = _rect(500, 40);
    addTearDown(() {
      renderer.dispose();
      tall.dispose();
      short.dispose();
    });
    // Packed in run order, the tall runs share a shelf and the short ones
    // the next, so they fit on one page. Placed early, the first tall run
    // shares its shelf with a short one, and the second tall run goes onto
    // a second page.
    List<VectorRasterizerPixelSize> frame() {
      final frame = renderer.beginFrame(1000, 1000);
      final first = frame.addRun()..add(tall, 1, 0, 0, 1, 0, 0);
      first.place();
      frame.addRun().add(tall, 1, 0, 0, 1, 0, 0);
      frame.addRun()
        ..add(short, 1, 0, 0, 1, 0, 0)
        ..place();
      frame.addRun().add(short, 1, 0, 0, 1, 0, 0);
      frame.render();
      return [...frame.pageSizes];
    }

    expect(frame(), hasLength(2));
    final resizes = renderer.atlasResizes;
    // Past the 120 frames after which an idle page is released.
    for (var i = 0; i < 130; i++) {
      expect(frame(), hasLength(2));
    }
    expect(renderer.atlasResizes, resizes);
  });
}
