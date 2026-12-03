// Checks the mesh renderer's bounds for entries with extreme transforms, in
// flutter_tester on macOS. From this package's folder:
//   flutter test --enable-impeller --enable-flutter-gpu \
//     test/mesh_bounds_test.dart
//
// An entry's bounds that overflow to infinity, under a huge transform or a
// projection that brings a corner close to the eye's plane, are the
// viewport's, so that its run's target stays within the viewport.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_gpu/gpu.dart' as gpu;
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_rasterizer/vector_rasterizer.dart';
import 'package:vector_rasterizer/src/meshes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'an entry whose affine bounds overflow is placed in the viewport',
    () async {
      final support = VectorRasterizer.of(VectorRasterizerBackend.mesh).support;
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
      final renderer = MeshRenderer(library!, 1, 1);
      final scene = VectorRasterizerScene.fromSvg(
        Uint8List.fromList(
          utf8.encode(
            '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10">'
            '<rect width="10" height="10" fill="red"/></svg>',
          ),
        ),
        backend: VectorRasterizerBackend.mesh,
        maxSize: 100,
      );
      addTearDown(() {
        renderer.dispose();
        scene.dispose();
      });
      // Returns the target size of a run of one entry scaled by [scale].
      VectorRasterizerPixelSize target(double scale) {
        final frame = renderer.beginFrame(100, 80);
        frame.addRun()
          ..add(scene, scale, 0, 0, 1, 0, 0)
          ..place();
        frame.render();
        return frame.pageSizes.single;
      }

      // Scaled by 1e308, the scene's width of 10 overflows. Scaled by 10, it
      // covers the viewport.
      expect(target(1e308), target(10));
    },
  );
}
