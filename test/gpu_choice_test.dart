// Checks the GPU renderer that scenes and renderers pick, their `gpu`, when
// they're made without a backend. Runs without a GPU. From this package's
// folder:
//   flutter test test/gpu_choice_test.dart
//
// Each GPU renderer has its own support and state. Without a GPU, scenes and
// renderers made for either one draw with the canvas renderer. The mesh
// renderer needs a maximum size, and 1 or 4 samples, even when it isn't
// picked. Every renderer needs at least 2 slots. Mesh scenes are made without
// a GPU, which they need only once drawn.
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:vector_rasterizer/vector_rasterizer.dart';

final _bytes = Uint8List.fromList(
  utf8.encode(
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 40 40">'
    '<rect x="4" y="4" width="20" height="20" fill="red"/>'
    '<circle cx="24" cy="24" r="12" fill="none" stroke="blue" '
    'stroke-width="4"/></svg>',
  ),
);

void main() {
  test('each GPU renderer has its own state; the canvas renderer has none', () {
    final gpu = VectorRasterizer.of(VectorRasterizerBackend.gpu);
    final mesh = VectorRasterizer.of(VectorRasterizerBackend.mesh);
    expect(gpu.gpu, VectorRasterizerBackend.gpu);
    expect(mesh.gpu, VectorRasterizerBackend.mesh);
    expect(VectorRasterizer.support, gpu.support);
    expect(VectorRasterizer.backend, gpu.backend);
    expect(
      () => VectorRasterizer.of(VectorRasterizerBackend.canvas),
      throwsArgumentError,
    );
  });

  test('without a GPU, scenes and renderers made for either GPU renderer are '
      'canvas ones', () async {
    final mesh = VectorRasterizer.of(VectorRasterizerBackend.mesh);
    expect(mesh.support, isNot(VectorRasterizerSupport.supported));
    expect(mesh.backend, VectorRasterizerBackend.canvas);
    final scene = VectorRasterizerScene.fromSvg(
      _bytes,
      gpu: VectorRasterizerBackend.mesh,
      maxSize: 100,
    );
    expect(scene.backend, VectorRasterizerBackend.canvas);
    final renderer = await VectorRasterizerRenderer.create(
      gpu: VectorRasterizerBackend.mesh,
    );
    expect(renderer.backend, VectorRasterizerBackend.canvas);
    await expectLater(
      VectorRasterizerRenderer.create(backend: VectorRasterizerBackend.mesh),
      throwsUnsupportedError,
    );
    renderer.dispose();
    scene.dispose();
  });

  test("the mesh renderer's samples are 1 or 4, even where it isn't the one "
      'chosen', () async {
    for (final samples in [0, 2, 8]) {
      await expectLater(
        VectorRasterizerRenderer.create(
          gpu: VectorRasterizerBackend.mesh,
          meshSamples: samples,
        ),
        throwsArgumentError,
      );
    }
    for (final samples in [1, 4]) {
      (await VectorRasterizerRenderer.create(
        gpu: VectorRasterizerBackend.mesh,
        meshSamples: samples,
      )).dispose();
    }
  });

  test('renderers need at least 2 slots, even where a canvas renderer is the '
      'one chosen', () async {
    for (final backend in [null, VectorRasterizerBackend.canvas]) {
      for (final slots in [0, 1]) {
        await expectLater(
          VectorRasterizerRenderer.create(slots: slots, backend: backend),
          throwsArgumentError,
        );
      }
      // The default, 2 slots.
      (await VectorRasterizerRenderer.create(backend: backend)).dispose();
    }
  });

  test("the mesh renderer needs a maximum size, even where it isn't the one "
      'chosen', () {
    expect(
      () => VectorRasterizerScene.fromSvg(
        _bytes,
        gpu: VectorRasterizerBackend.mesh,
      ),
      throwsArgumentError,
    );
    expect(
      () => VectorRasterizerScene.fromSvg(
        _bytes,
        backend: VectorRasterizerBackend.mesh,
      ),
      throwsArgumentError,
    );
    VectorRasterizerScene.fromSvg(_bytes).dispose();
  });

  test('a mesh scene is made without a GPU, with its bounds and counts', () {
    final scene = VectorRasterizerScene.fromSvg(
      _bytes,
      backend: VectorRasterizerBackend.mesh,
      maxSize: 100,
    );
    expect(scene.backend, VectorRasterizerBackend.mesh);
    expect(scene.viewBox, const Rect.fromLTWH(0, 0, 40, 40));
    for (final (actual, expected) in [
      (scene.bounds.left, 4),
      (scene.bounds.top, 4),
      (scene.bounds.right, 38),
      (scene.bounds.bottom, 38),
    ]) {
      expect(actual, closeTo(expected, 0.1));
    }
    expect(scene.pathCount, 2);
    scene.dispose();
  });
}
