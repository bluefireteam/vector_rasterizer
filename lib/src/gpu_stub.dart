import 'dart:typed_data';

import 'package:vector_rasterizer/src/paths/scene_paths.dart';
import 'package:vector_rasterizer/vector_rasterizer.dart';

// This file replaces atlas.dart where dart:nativewrappers (needed by 
// flutter_gpu) isn't available like on web, which uses the canvas renderer.

String? contextError;

VectorRasterizerSupport checkSupport(int textureWidth) =>
    VectorRasterizerSupport.unsupportedPlatform;

bool openGles = false;

int maxPageSize = VectorRasterizerRenderer.maxAtlasSize;

Future<String?>? formatProbe;

String get formatDetail => 'no GPU renderer without dart:ffi';

String get meshDetail => formatDetail;

void resetFormatProbe() {}

Future<String?> debugProbeFormat(Set<String> fail) async =>
    'no GPU renderer without dart:ffi';

VectorRasterizerScene parseScene(Uint8List bytes) => throw UnsupportedError(
  'vector_rasterizer: no GPU renderer without dart:ffi',
);

Future<VectorRasterizerRenderer> createRenderer(
  int slots,
  Set<String> fail,
  Duration timeout,
) => throw UnsupportedError(
  'vector_rasterizer: no GPU renderer without dart:ffi',
);

VectorRasterizerScene parseMeshScene(Uint8List bytes, double maxSize) =>
    throw UnsupportedError(
      'vector_rasterizer: no mesh renderer without dart:ffi',
    );

VectorRasterizerScene importPathScene(ScenePaths paths, double maxSize) =>
    throw UnsupportedError(
      'vector_rasterizer: no GPU renderer without dart:ffi',
    );

VectorRasterizerScene importPathMeshScene(ScenePaths paths, double maxSize) =>
    throw UnsupportedError(
      'vector_rasterizer: no mesh renderer without dart:ffi',
    );

Future<VectorRasterizerRenderer> createMeshRenderer(
  int slots,
  int samples,
  Duration timeout,
) => throw UnsupportedError(
  'vector_rasterizer: no mesh renderer without dart:ffi',
);
