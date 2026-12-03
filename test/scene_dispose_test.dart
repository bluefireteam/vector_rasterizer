// Checks that each renderer's runs refuse a scene that was disposed of, in
// flutter_tester on macOS. From this package's folder:
//   flutter test test/scene_dispose_test.dart
//   flutter test --enable-impeller --enable-flutter-gpu \
//     test/scene_dispose_test.dart
//
// Adding a disposed scene throws, whatever its opacity, before the run
// changes. The GPU renderers' tests skip without Flutter GPU.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_gpu/gpu.dart' as gpu;
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_rasterizer/src/atlas.dart';
import 'package:vector_rasterizer/src/canvas_renderer.dart';
import 'package:vector_rasterizer/src/meshes.dart';
import 'package:vector_rasterizer/vector_rasterizer.dart';

final _svg = Uint8List.fromList(
  utf8.encode(
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10">'
    '<rect width="10" height="10" fill="red"/></svg>',
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final backend in VectorRasterizerBackend.values) {
    test('the ${backend.name} renderer throws for a disposed scene', () async {
      final VectorRasterizerRenderer renderer;
      if (backend == VectorRasterizerBackend.canvas) {
        renderer = CanvasRenderer(1);
      } else {
        final support = VectorRasterizer.of(backend).support;
        if (support != VectorRasterizerSupport.supported) {
          markTestSkipped('support ${support.name}');
          return;
        }
        // This package's own tests have its assets without the packages/
        // prefix.
        final library = await gpu.ShaderLibrary.fromAsset(
          VectorRasterizer.shaderBundle.replaceFirst(
            'packages/vector_rasterizer/',
            '',
          ),
        );
        renderer = backend == VectorRasterizerBackend.mesh
            ? MeshRenderer(library!, 1, 1)
            : AtlasRenderer.debug(library!);
      }
      addTearDown(renderer.dispose);
      final scene = VectorRasterizerScene.fromSvg(
        _svg,
        backend: backend,
        maxSize: 100,
      )..dispose();
      final run = renderer.beginFrame(100, 80).addRun();
      for (final opacity in [1.0, 0.0]) {
        expect(
          () => run.add(scene, 1, 0, 0, 1, 0, 0, opacity: opacity),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              'VectorRasterizerScene disposed',
            ),
          ),
        );
      }
      expect(run.isEmpty, isTrue);
    });
  }
}
