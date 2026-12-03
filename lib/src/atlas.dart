import 'dart:async';
import 'dart:ffi';
import 'dart:io' show Platform;
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_gpu/gpu.dart' as gpu;
import 'package:vector_rasterizer/src/atlas_pages.dart';
import 'package:vector_rasterizer/src/atlas_parts.dart';
import 'package:vector_rasterizer/src/canvas_paths.dart';
import 'package:vector_rasterizer/src/core.dart' as ra;
import 'package:vector_rasterizer/src/format_probe.dart';
import 'package:vector_rasterizer/src/gpu_renderer.dart';
import 'package:vector_rasterizer/src/image_run.dart';
import 'package:vector_rasterizer/src/meshes.dart';
import 'package:vector_rasterizer/src/paths/scene_paths.dart';
import 'package:vector_rasterizer/src/viewport_clip.dart';
import 'package:vector_rasterizer/vector_rasterizer.dart';

// The GPU renderer, and the entry points that both GPU renderers use into
// the core (through FFI) and Flutter GPU. vector_rasterizer.dart imports this
// file where dart:ffi is available, and gpu_stub.dart, which has the same
// functions, elsewhere.

/// Flutter GPU's error when [checkSupport] found no context, or found that
/// Flutter GPU can't create large enough textures.
String? contextError;

/// Whether Impeller renders with OpenGL ES, as [checkSupport] found.
bool openGles = false;

/// The format the GPU renderer accumulates coverage in.
///
/// It's r32Float, unless the OpenGL ES format probe found that r32Float fails
/// ([probeFormat]).
gpu.PixelFormat accumulationFormat = gpu.PixelFormat.r32Float;

/// The OpenGL ES format probe that the first GPU renderer started, if any.
Future<String?>? formatProbe;

/// The format probe's failure in r32Float, or null.
String? _formatFailure;

/// The format probe's failure in r16g16b16a16Float, after r32Float failed,
/// or null.
String? _fallbackFailure;

/// Whether the format probe has decided.
bool _formatChecked = false;

/// What the OpenGL ES format probe found, for VectorRasterizer.supportDetail.
String get formatDetail =>
    'accumulating in ${accumulationFormat.name}'
    '${_formatFailure != null ? ', as r32Float failed: $_formatFailure' : ''}'
    '${!_formatChecked
        ? ', not checked yet'
        : _fallbackFailure != null
        ? ', and r16g16b16a16Float failed too: $_fallbackFailure'
        : ', checked'}';

/// How the mesh renderer's targets are sampled, for
/// VectorRasterizer.supportDetail.
String get meshDetail =>
    gpu.gpuContext.doesSupportOffscreenMSAA ? '4× multisampled' : 'aliased';

/// How many times [resetFormatProbe] has run, so that a probe started before
/// a reset doesn't write its result afterwards.
int _probeResets = 0;

/// Forgets the format probe and its result, for VectorRasterizer's tests.
void resetFormatProbe() {
  _probeResets++;
  accumulationFormat = gpu.PixelFormat.r32Float;
  formatProbe = _formatFailure = _fallbackFailure = null;
  _formatChecked = false;
}

/// The largest size of atlas pages, mesh targets and viewports.
///
/// That's VectorRasterizerRenderer.maxAtlasSize, except on OpenGL ES, where
/// it's 4096. OpenGL ES guarantees only 2048, and Flutter GPU doesn't report
/// the device's maximum. The data texture is 4096 wide.
int maxPageSize = VectorRasterizerRenderer.maxAtlasSize;

/// Returns whether Flutter GPU can render here, for both GPU renderers.
///
/// On OpenGL ES, it returns [VectorRasterizerSupport.openGles], and the
/// renderers draw there only with VectorRasterizer.allowOpenGles. Before that,
/// it creates a texture [textureWidth] pixels wide, which is [maxPageSize]
/// except in tests, and returns [VectorRasterizerSupport.smallTextures] if
/// Flutter GPU can't create it.
VectorRasterizerSupport checkSupport(int textureWidth) {
  if (!Platform.isMacOS &&
      !Platform.isIOS &&
      !Platform.isAndroid &&
      !Platform.isLinux &&
      !Platform.isWindows) {
    return VectorRasterizerSupport.unsupportedPlatform;
  }
  // The build hook builds no native code for 32-bit Android.
  if (Platform.isAndroid &&
      Abi.current() != Abi.androidArm64 &&
      Abi.current() != Abi.androidX64) {
    return VectorRasterizerSupport.unsupportedPlatform;
  }
  // dart:ui's flag for an Impeller engine.
  if (!ui.ImageFilter.isShaderFilterSupported) {
    return VectorRasterizerSupport.noImpeller;
  }
  final gpu.GpuContext context;
  try {
    context = gpu.gpuContext;
  } on Object catch (e) {
    contextError = '$e';
    return VectorRasterizerSupport.noFlutterGpu;
  }
  // Flutter GPU documents this as false only on the OpenGL ES backend, which
  // can't yet render into a texture's non-zero mip levels.
  if (!context.doesSupportFramebufferRenderMipmap) {
    openGles = true;
    maxPageSize = 4096;
    // Impeller refuses a texture larger than the device allows, so creating
    // one throws. This texture has the data texture's format.
    try {
      context.createTexture(
        gpu.StorageMode.devicePrivate,
        textureWidth,
        1,
        format: gpu.PixelFormat.r32g32b32a32Float,
        enableRenderTargetUsage: false,
      );
    } on Object catch (e) {
      contextError = '$e';
      return VectorRasterizerSupport.smallTextures;
    }
    return VectorRasterizerSupport.openGles;
  }
  return VectorRasterizerSupport.supported;
}

/// Runs the format probe, which checks that the GPU renderer draws correctly
/// when it accumulates coverage in r32Float, or else in r16g16b16a16Float.
///
/// Completes with null if r32Float passed, else with why each format failed.
///
/// It renders [probeSvg]'s scene with curves and without. The scene is built
/// without parsing (`src/ra_probe_scene.hpp`), so the probe checks the GPU
/// alone: a parser bug would otherwise fail it as if the GPU drew wrongly.
/// It renders before it returns, then reads the pixels back through a
/// canvas, alongside the app's frames.
///
/// With [apply], an r32Float failure sets [accumulationFormat] to
/// r16g16b16a16Float, which renderers switch to at their next frame. That
/// happens at once if rendering throws, as creating an r32Float texture does
/// where the format isn't supported. Otherwise it happens after the pixels
/// are read back, so the frames rendered meanwhile may be wrong. The probe
/// then checks r16g16b16a16Float the same way. If that fails too, the
/// renderers keep drawing, wrongly, and only VectorRasterizer.supportDetail
/// reports it.
///
/// For tests, [fail] names formats to treat as failing, as
/// VectorRasterizer.debugFailFormatProbe does. The probe runs wherever the
/// renderer can, because tests also check it on Metal and Vulkan.
Future<String?> probeFormat(
  gpu.ShaderLibrary library,
  Set<String> fail, {
  bool apply = true,
}) {
  final resets = _probeResets;
  bool applies() => apply && resets == _probeResets;
  return _then(_probe(library, gpu.PixelFormat.r32Float, fail), (failure) {
    if (failure == null) {
      if (applies()) {
        _formatChecked = true;
      }
      return null;
    }
    if (applies()) {
      _formatFailure = failure;
      accumulationFormat = gpu.PixelFormat.r16g16b16a16Float;
    }
    return _then(_probe(library, gpu.PixelFormat.r16g16b16a16Float, fail), (
      fallback,
    ) {
      if (applies()) {
        _fallbackFailure = fallback;
        _formatChecked = true;
      }
      return 'r32Float: $failure'
          '${fallback == null ? '' : '; r16g16b16a16Float: $fallback'}';
    });
  });
}

/// Runs [then] on [result]: at once if it's a value, else when it completes.
Future<String?> _then(
  FutureOr<String?> result,
  FutureOr<String?> Function(String? failure) then,
) => result is Future<String?>
    ? result.then(then)
    : Future.sync(() => then(result));

/// Probes [format], and returns its failure at once if [fail] names it or
/// rendering throws.
///
/// Otherwise it returns a future of the pixels' failure, or of null if they
/// pass. When [fail] names the format followed by ` pixels`, the pixels fail
/// after they're read.
FutureOr<String?> _probe(
  gpu.ShaderLibrary library,
  gpu.PixelFormat format,
  Set<String> fail,
) {
  if (fail.contains(format.name)) {
    return 'forced to fail';
  }
  final failPixels = fail.contains('${format.name} pixels');
  try {
    return _renderProbe(library, format).then(
      (failure) => failPixels ? 'forced to fail' : failure,
      onError: (Object e) => '$e',
    );
  } on Object catch (e) {
    return '$e';
  }
}

/// Renders [probeSvg]'s scene with curves and without, accumulating in
/// [format], and returns a future of the failure, or of null if the pixels
/// are as expected.
///
/// It renders before it returns, so rendering exceptions are thrown at once.
/// The pixels are read back afterwards.
Future<String?> _renderProbe(
  gpu.ShaderLibrary library,
  gpu.PixelFormat format,
) {
  // Built without parsing, so that a parser bug can't fail the GPU check.
  final scene = AtlasScene(ra.Scene.probe());
  final AtlasRenderer renderer;
  try {
    // Two frames in flight, so the first frame's image lasts until it's
    // read.
    renderer = AtlasRenderer._(library, 2, format);
  } catch (_) {
    scene.dispose();
    rethrow;
  }
  final parts = <({bool curves, VectorRasterizerRunPart? part})>[];
  try {
    for (final curves in [true, false]) {
      final frame = renderer.beginFrame(probeSize, probeSize, curves: curves);
      final run = frame.addRun()..add(scene, 1, 0, 0, 1, 0, 0);
      frame.render();
      parts.add((curves: curves, part: run.parts.firstOrNull));
    }
  } catch (_) {
    renderer.dispose();
    scene.dispose();
    rethrow;
  }
  return () async {
    try {
      for (final (:curves, :part) in parts) {
        final failure = await _checkPart(part);
        if (failure != null) {
          return '${curves ? 'with' : 'without'} curves, $failure';
        }
      }
      return null;
    } finally {
      renderer.dispose();
      scene.dispose();
    }
  }();
}

/// Reads [part]'s image back through a canvas, and checks it.
///
/// Returns null if its pixels match [probeSvg], else the failure.
Future<String?> _checkPart(VectorRasterizerRunPart? part) async {
  if (part == null) {
    return 'nothing rendered';
  }
  final image = part.image;
  final recorder = ui.PictureRecorder();
  // On OpenGL ES, reading the texture's image directly gives zeros, or an
  // earlier frame's pixels.
  ui.Canvas(
    recorder,
  ).drawImage(image, ui.Offset.zero, ui.Paint()..blendMode = ui.BlendMode.src);
  final picture = recorder.endRecording();
  final ui.Image copy;
  try {
    copy = await picture.toImage(image.width, image.height);
  } finally {
    picture.dispose();
  }
  final ByteData? data;
  try {
    data = await copy.toByteData();
  } finally {
    copy.dispose();
  }
  if (data == null) {
    return 'no readback';
  }
  final s = part.source;
  final d = part.destination;
  return checkProbePixels(
    Uint8List.sublistView(data),
    4 * image.width,
    s.left.toInt(),
    s.top.toInt(),
    (
      left: d.left.toInt(),
      top: d.top.toInt(),
      width: d.width.toInt(),
      height: d.height.toInt(),
    ),
  );
}

/// Runs the format probe without applying its result: [probeFormat] with
/// `apply` false.
Future<String?> debugProbeFormat(Set<String> fail) async =>
    probeFormat(await _library(), fail, apply: false);

/// Loads the GPU renderers' shaders.
Future<gpu.ShaderLibrary> _library() async {
  final library = await gpu.ShaderLibrary.fromAsset(
    VectorRasterizer.shaderBundle,
  );
  if (library == null) {
    throw StateError(
      "vector_rasterizer: can't load ${VectorRasterizer.shaderBundle}",
    );
  }
  return library;
}

/// Parses an SVG's [bytes] into a scene for the GPU renderer.
VectorRasterizerScene parseScene(Uint8List bytes) =>
    AtlasScene(ra.Scene.fromSvgBytes(bytes));

/// Creates a GPU renderer with [slots] frames in flight.
///
/// VectorRasterizerRenderer.create calls this only where the renderer is
/// supported. On OpenGL ES, the first renderer starts the format probe, passing
/// [fail] to [probeFormat]. Each renderer there also compiles its pipelines
/// when it's created, and this completes after the GPU has run them
/// ([GpuRenderer.warmUp]). If that takes longer than [timeout], it disposes of
/// the renderer and throws [TimeoutException].
Future<VectorRasterizerRenderer> createRenderer(
  int slots,
  Set<String> fail,
  Duration timeout,
) async {
  final library = await _library();
  if (openGles) {
    formatProbe ??= probeFormat(library, fail);
  }
  final renderer = AtlasRenderer._(library, slots);
  if (openGles) {
    await _warmUp(renderer, renderer._gpu.warmUp(), timeout);
  }
  return renderer;
}

/// Waits up to [timeout] for [renderer]'s [warmUp], else disposes of
/// [renderer] and throws [TimeoutException].
Future<void> _warmUp(
  VectorRasterizerRenderer renderer,
  Future<void> warmUp,
  Duration timeout,
) async {
  try {
    await warmUp.timeout(timeout);
  } on TimeoutException {
    renderer.dispose();
    rethrow;
  }
}

/// Imports an SVG's [bytes] as a scene for the mesh renderer.
///
/// It flattens the curves for the largest size the scene is drawn at, when
/// its longer side is [maxSize] device pixels.
VectorRasterizerScene parseMeshScene(Uint8List bytes, double maxSize) =>
    MeshScene(ra.Mesh.fromSvgBytes(bytes, maxSize: maxSize));

/// Imports [paths] as a scene for the GPU renderer.
///
/// It flattens them as [ScenePaths.contours] does for [maxSize].
VectorRasterizerScene importPathScene(ScenePaths paths, double maxSize) =>
    AtlasScene(
      ra.Scene.fromPaths(
        paths.contours(maxSize),
        _pathDraws(paths),
        _bounds(paths.viewBox),
      ),
    );

/// Imports [paths] as a scene for the mesh renderer.
///
/// It flattens them as [ScenePaths.contours] does for [maxSize].
VectorRasterizerScene importPathMeshScene(ScenePaths paths, double maxSize) =>
    MeshScene(
      ra.Mesh.fromPaths(
        paths.contours(maxSize),
        _pathDraws(paths),
        _bounds(paths.viewBox),
        tolerance: paths.tolerance(maxSize),
        glow: _glow(paths.glow),
      ),
    );

/// Returns [glow] for the core, with its color in sRGB.
ra.Glow? _glow(VectorRasterizerGlow? glow) => glow == null
    ? null
    : ra.Glow(
        radius: glow.radius,
        strength: glow.strength,
        color: glow.color
            ?.withValues(colorSpace: ui.ColorSpace.sRGB)
            .toARGB32(),
        inWidths: glow.inWidths,
      );

ra.Bounds _bounds(ui.Rect r) => ra.Bounds(r.left, r.top, r.right, r.bottom);

/// Returns [paths]' draws for the core, each a stroke or a fill.
List<ra.PathDraw> _pathDraws(ScenePaths paths) => [
  for (final (i, paint) in paths.paints.indexed)
    if (paint.style == ui.PaintingStyle.stroke)
      ra.PathDraw(
        path: paths.pathIndices[i],
        color: paint.color.toARGB32(),
        strokeWidth: paint.strokeWidth,
        miterLimit: miterLimitOf(paint),
        cap: paint.strokeCap,
        join: paint.strokeJoin,
      )
    else
      ra.PathDraw(
        path: paths.pathIndices[i],
        color: paint.color.toARGB32(),
        evenOdd: paths.isEvenOdd(i),
        separate: paths.separate,
      ),
];

/// Creates a mesh renderer with [slots] frames in flight.
///
/// Its targets have [samples] samples per pixel where offscreen MSAA is
/// supported. Like [createRenderer], it's called only where the renderer is
/// supported. On OpenGL ES, the renderer compiles its pipelines when it's
/// created, and this completes after the GPU has run them (`MeshGpu.warmUp`).
/// After [timeout], it throws as [createRenderer] does.
Future<VectorRasterizerRenderer> createMeshRenderer(
  int slots,
  int samples,
  Duration timeout,
) async {
  final renderer = MeshRenderer(await _library(), slots, samples);
  if (openGles) {
    await _warmUp(renderer, renderer.warmUp(), timeout);
  }
  return renderer;
}

/// A scene that the core parsed, for the GPU renderer.
class AtlasScene(final ra.Scene scene) implements VectorRasterizerScene {
  this : bounds = _rect(scene.bounds), viewBox = _viewBox(scene.svgBounds);

  @override
  VectorRasterizerBackend get backend => VectorRasterizerBackend.gpu;

  @override
  final ui.Rect bounds;

  @override
  final ui.Rect viewBox;

  @override
  int get pathCount => scene.count;

  @override
  void drawPaths(
    ui.Canvas canvas, {
    double opacity = 1,
    VectorRasterizerColorTransform? colorTransform,
  }) => throw StateError('A GPU scene has no paths to draw with dart:ui');

  @override
  ui.Rect get paintedBounds =>
      throw StateError('A GPU scene has no paths to draw with dart:ui');

  @override
  void dispose() => scene.dispose();

  static ui.Rect _rect(ra.Bounds b) => b.isNull || !b.isRect
      ? ui.Rect.zero
      : ui.Rect.fromLTRB(b.lx, b.ly, b.ux, b.uy);
  static ui.Rect _viewBox(ra.Bounds b) =>
      ui.Rect.fromLTRB(b.lx, b.ly, b.ux, b.uy);
}

/// The GPU renderer.
///
/// Once per frame, it renders all the frame's runs into atlas pages:
/// textures that hold each run's parts, the groups of its overlapping
/// entries ([AtlasParts]). Each run then draws as images of its parts'
/// rectangles on those pages.
///
/// It keeps [slots] frames in flight, each with its own atlas textures, so a
/// frame's images stay valid for [slots] frames, until it renders into the
/// same textures again.
///
/// It accumulates coverage in [accumulationFormat], and switches format when
/// the format probe changes it, unless it was created with its own
/// [_format].
class AtlasRenderer._(
  gpu.ShaderLibrary library,
  @override final int slots, [
  final gpu.PixelFormat? _format,
]) implements VectorRasterizerRenderer {
  this
    : _gpu = GpuRenderer(
        library,
        accumulationFormat: _format ?? accumulationFormat,
      ),
      _slotPages = List.generate(slots, (_) => []);

  /// For tests: a renderer with [slots] frames in flight, which draws with
  /// [library]'s shaders.
  @visibleForTesting
  factory AtlasRenderer.debug(gpu.ShaderLibrary library, {int slots = 1}) =>
      AtlasRenderer._(library, slots);

  @override
  VectorRasterizerBackend get backend => VectorRasterizerBackend.gpu;

  final GpuRenderer _gpu;
  final ra.Renderer _renderer = ra.Renderer();
  ra.FrameBuffer _buffer = ra.FrameBuffer();
  final ra.SceneList _list = ra.SceneList();
  // Each page's target, per frame in flight, then each page's depth and
  // accumulation. Both lists have as many pages as [_sizes].
  final List<List<_PageTargets>> _slotPages;
  final List<SharedTargets> _shared = [];
  final AtlasPages _sizes = AtlasPages(maxPageSize);
  int _frames = 0;

  // After a frame in which runs were placed early, with
  // [VectorRasterizerRun.place]: the page extents its runs would need, packed
  // together. The next frame's pages first grow to these, because runs placed
  // early go onto pages that already exist.
  List<VectorRasterizerPixelSize> _planned = const [];

  @override
  int get maxViewportSize => maxPageSize;

  @override
  int get atlasResizes => _sizes.resizes;

  @override
  int get atlasBytes {
    int bytes(gpu.Texture? texture) =>
        texture?.getBaseMipLevelSizeInBytes() ?? 0;
    var n = 0;
    for (final slot in _slotPages) {
      for (final page in slot) {
        n += bytes(page.targets.target);
      }
    }
    for (final shared in _shared) {
      n += bytes(shared.depth) + bytes(shared.accumulation);
    }
    return n;
  }

  @override
  void trimAtlas() {
    if (_disposed) {
      return;
    }
    // A frame being built may have placed runs on its pages already, so the
    // trim waits until it renders.
    if (_frame._open) {
      _trimPending = true;
      return;
    }
    _sizes.trim();
    _release();
  }

  bool _trimPending = false;

  /// Adds texture holders for every page that [_sizes] has, and drops those of
  /// the pages it released.
  void _keepPages() {
    final n = _sizes.length;
    while (_shared.length < n) {
      _shared.add(SharedTargets());
    }
    for (final slot in _slotPages) {
      while (slot.length < n) {
        slot.add(_PageTargets());
      }
    }
    _release();
  }

  /// Drops the texture holders of the pages that [_sizes] released.
  void _release() {
    final n = _sizes.length;
    if (_shared.length > n) {
      _shared.length = n;
    }
    for (final slot in _slotPages) {
      if (slot.length > n) {
        slot.length = n;
      }
    }
  }

  bool _disposed = false;

  /// Called with each atlas page's frame, as the core wrote it, before it's
  /// uploaded.
  ///
  /// For tools that check frames.
  void Function(int page, ra.Frame frame)? debugFrameWritten;

  /// Whether to write each frame into a new, zeroed buffer, and upload it
  /// through a new staging buffer and data texture.
  ///
  /// Reused buffers hold an earlier frame's bytes past the current frame's
  /// own, so fresh ones check that the shaders read only what the core
  /// writes.
  bool debugFreshFrameBuffers = false;

  /// For tests: the format of the first page's accumulation, or null before
  /// the first frame.
  gpu.PixelFormat? get debugAccumulationFormat =>
      _shared.firstOrNull?.accumulation?.format;

  late final AtlasFrame _frame = AtlasFrame._(this);

  @override
  AtlasFrame beginFrame(int width, int height, {bool curves = true}) {
    if (_disposed) {
      throw StateError('VectorRasterizerRenderer disposed');
    }
    final maxSize = maxPageSize;
    if (width <= 0 || height <= 0 || width > maxSize || height > maxSize) {
      throw ArgumentError(
        'Invalid viewport size $width×$height, which must be within '
        '$maxSize×$maxSize',
      );
    }
    if (_format == null) {
      _gpu.accumulationFormat = accumulationFormat;
    }
    return _frame.._begin(width, height, curves);
  }

  @override
  void dispose() {
    if (_disposed) {
      return;
    }
    _disposed = true;
    _frame._dispose();
    _list.dispose();
    _buffer.dispose();
    _renderer.dispose();
    for (final slot in _slotPages) {
      for (final page in slot) {
        page._dispose();
      }
      slot.clear();
    }
    _shared.clear();
  }
}

/// A frame of the GPU renderer.
///
/// [render] renders its runs' entries into atlas pages.
class AtlasFrame._(final AtlasRenderer _renderer)
    implements VectorRasterizerFrame {
  final List<AtlasRun> _runs = [];
  int _runCount = 0;
  int _width = 0;
  int _height = 0;
  int _slot = 0;
  bool _curves = true;
  bool _rendered = false;

  // The margin around each entry's bounds, for miters and antialiasing, and
  // the gap between parts in the atlas, so that filtering never reads a
  // neighboring part.
  static const _margin = 2;
  static const _gap = 1;

  // For placing runs early: how many were placed, the sizes and images of
  // the pages used so far, and the position and height of the shelf being
  // filled.
  int _placedCount = 0;
  final List<VectorRasterizerPixelSize> _placedSizes = [];
  final List<ui.Image> _placedImages = [];
  int _placePage = 0;
  int _placeX = 0;
  int _placeY = 0;
  int _placeShelf = 0;

  // The entries, in the order they were added. Per entry: its scene, its
  // transform (6 doubles: a b c d tx ty), its opacity, its color transform
  // (0, or 1 + its index in [_colorTransforms]) and its run's index. Then its
  // rectangle in the viewport (4 ints: lx ly ux uy): its bounds with the
  // margin, rounded out and clipped to its run's clip within the viewport.
  // Then the next of its run's entries that has a rectangle, or -1, and its
  // part, or -1.
  final List<ra.Scene> _scenes = [];
  Float64List _ctms = Float64List(6 * 256);
  Float32List _opacities = Float32List(256);
  Int32List _entryColors = Int32List(256);
  Int32List _entryRuns = Int32List(256);
  Int32List _entryRects = Int32List(4 * 256);
  Int32List _entryNext = Int32List(256);
  Int32List _entryParts = Int32List(256);

  // The runs' parts, 7 ints each: page (-1 until placed), atlas x y, viewport
  // x y, width and height.
  Int32List _parts = Int32List(7 * 64);
  int _partCount = 0;

  // Groups a run's entries into parts, and the list of the entry ids that it
  // groups.
  final AtlasParts _grouper = AtlasParts();
  final List<int> _groupIds = [];

  // The entries' color transforms, each once, and their indices.
  final List<VectorRasterizerColorTransform> _colorTransforms = [];
  final Map<VectorRasterizerColorTransform, int> _colorIds = Map.identity();

  // Native memory: the RaListEntry structs, rewritten for each page, and the
  // color transforms' matrices.
  Pointer<Uint8> _native = nullptr;
  int _nativeCapacity = 0;
  Pointer<Float> _nativeMatrices = nullptr;
  int _nativeMatricesCapacity = 0;

  @override
  int cpuMicros = 0;

  @override
  int uploadMicros = 0;

  @override
  int encodeMicros = 0;

  @override
  final List<VectorRasterizerPixelSize> pageSizes = [];

  @override
  int get width => _width;
  @override
  int get height => _height;
  @override
  int get entryCount => _scenes.length;

  @override
  Iterable<AtlasRun> get runs => _runs.take(_runCount);

  void _begin(int width, int height, bool curves) {
    final renderer = _renderer;
    _width = width;
    _height = height;
    _curves = curves;
    _rendered = false;
    _runCount = 0;
    _partCount = 0;
    _scenes.clear();
    _colorTransforms.clear();
    _colorIds.clear();
    _slot = renderer._frames++ % renderer.slots;
    _placedCount = _placePage = _placeX = _placeY = _placeShelf = 0;
    _placedSizes.clear();
    _placedImages.clear();
    final planned = renderer._planned;
    for (var p = 0; p < planned.length && p < renderer._sizes.length; p++) {
      renderer._sizes.fit(p, planned[p].width, planned[p].height);
    }
    renderer._planned = const [];
  }

  @override
  VectorRasterizerBackend get backend => VectorRasterizerBackend.gpu;

  @override
  AtlasRun addRun({ui.Rect? clip}) {
    _checkOpen();
    if (_runCount == _runs.length) {
      _runs.add(AtlasRun._(this, _runCount));
    }
    return _runs[_runCount++]
      .._reset(viewportClip(clip, _width, _height, _margin));
  }

  void _add(
    AtlasRun run,
    VectorRasterizerScene scene,
    double a,
    double b,
    double c,
    double d,
    double tx,
    double ty,
    double opacity,
    VectorRasterizerColorTransform? colorTransform,
  ) {
    _checkOpen();
    if (run._placed) {
      throw StateError('VectorRasterizerRun already placed');
    }
    if (scene is! AtlasScene) {
      throw ArgumentError.value(
        scene,
        'scene',
        'Not a scene for the GPU renderer',
      );
    }
    if (scene.scene.isDisposed) {
      throw StateError('VectorRasterizerScene disposed');
    }
    if (!(opacity > 0)) {
      return;
    }
    final i = _scenes.length;
    if (i == _entryRuns.length) {
      _ctms = Float64List(_ctms.length * 2)..setAll(0, _ctms);
      _opacities = Float32List(_opacities.length * 2)..setAll(0, _opacities);
      _entryColors = Int32List(_entryColors.length * 2)
        ..setAll(0, _entryColors);
      _entryRuns = Int32List(_entryRuns.length * 2)..setAll(0, _entryRuns);
      _entryRects = Int32List(_entryRects.length * 2)..setAll(0, _entryRects);
      _entryNext = Int32List(_entryNext.length * 2)..setAll(0, _entryNext);
      _entryParts = Int32List(_entryParts.length * 2)..setAll(0, _entryParts);
    }
    _entryParts[i] = -1;
    _opacities[i] = opacity < 1 ? opacity : 1;
    _entryColors[i] = colorTransform == null
        ? 0
        : _colorIds[colorTransform] ??=
              (_colorTransforms..add(colorTransform)).length;
    _scenes.add(scene.scene);
    _ctms
      ..[6 * i] = a
      ..[6 * i + 1] = b
      ..[6 * i + 2] = c
      ..[6 * i + 3] = d
      ..[6 * i + 4] = tx
      ..[6 * i + 5] = ty;
    _entryRuns[i] = run.index;
    final r = scene.bounds;
    if (r.isEmpty) {
      return;
    }
    // The box around the bounds' transformed corners, in the viewport.
    final x0 = a * r.left + c * r.top + tx;
    final y0 = b * r.left + d * r.top + ty;
    final dxw = a * r.width;
    final dyw = b * r.width;
    final dxh = c * r.height;
    final dyh = d * r.height;
    final minX = x0 + (dxw < 0 ? dxw : 0) + (dxh < 0 ? dxh : 0);
    final maxX = x0 + (dxw > 0 ? dxw : 0) + (dxh > 0 ? dxh : 0);
    final minY = y0 + (dyw < 0 ? dyw : 0) + (dyh < 0 ? dyh : 0);
    final maxY = y0 + (dyw > 0 ? dyw : 0) + (dyh > 0 ? dyh : 0);
    if (minX < run._lx) {
      run._lx = minX;
    }
    if (minY < run._ly) {
      run._ly = minY;
    }
    if (maxX > run._ux) {
      run._ux = maxX;
    }
    if (maxY > run._uy) {
      run._uy = maxY;
    }
    // The entry's rectangle. The box is clamped first, because huge values
    // don't round to ints.
    if (!(minX.isFinite && minY.isFinite && maxX.isFinite && maxY.isFinite)) {
      return;
    }
    const out = 2.0 * _margin;
    final w = _width + out;
    final h = _height + out;
    final clip = run._clip;
    final lx = (minX.clamp(-out, w).floor() - _margin).clamp(
      clip.left,
      clip.right,
    );
    final ly = (minY.clamp(-out, h).floor() - _margin).clamp(
      clip.top,
      clip.bottom,
    );
    final ux = (maxX.clamp(-out, w).ceil() + _margin).clamp(
      clip.left,
      clip.right,
    );
    final uy = (maxY.clamp(-out, h).ceil() + _margin).clamp(
      clip.top,
      clip.bottom,
    );
    if (ux <= lx || uy <= ly) {
      return;
    }
    _entryRects
      ..[4 * i] = lx
      ..[4 * i + 1] = ly
      ..[4 * i + 2] = ux
      ..[4 * i + 3] = uy;
    _entryNext[i] = -1;
    if (run._last >= 0) {
      _entryNext[run._last] = i;
    } else {
      run._first = i;
    }
    run._last = i;
  }

  @override
  void render() {
    _checkOpen();
    _rendered = true;
    final renderer = _renderer;
    final watch = Stopwatch()..start();
    cpuMicros = uploadMicros = encodeMicros = 0;
    pageSizes.clear();

    final slot = renderer._slotPages[_slot];
    final List<VectorRasterizerPixelSize> sizes;
    List<VectorRasterizerPixelSize>? pageExtents;
    if (_placedCount == 0) {
      // No run was placed early, so this packs them all together onto pages
      // sized to fit.
      final extents = pageExtents = _pack(assign: true);
      sizes = [
        for (var p = 0; p < extents.length; p++)
          renderer._sizes.fit(p, extents[p].width, extents[p].height),
      ];
      renderer._keepPages();
    } else {
      // Some runs were placed early, onto pages that keep the size they had
      // when first used. This places the rest now.
      for (final run in runs) {
        if (!run._placed) {
          _place(run);
        }
      }
      sizes = _placedSizes;
    }

    renderer._gpu.beginFrame();
    final images = <ui.Image>[];
    for (var p = 0; p < sizes.length; p++) {
      final (width: tw, height: th) = sizes[p];
      pageSizes.add(sizes[p]);
      _writeEntries(p, th);
      renderer._list.params = ra.Params(useCurves: _curves, clearColor: 0);
      if (renderer.debugFreshFrameBuffers) {
        renderer._buffer.dispose();
        renderer._buffer = ra.FrameBuffer();
        slot[p].targets
          ..data = null
          ..staging = null;
      }
      final frame = renderer._renderer.render(
        renderer._list,
        tw.toDouble(),
        th.toDouble(),
        1,
        renderer._buffer,
      );
      cpuMicros += watch.elapsedMicroseconds;
      renderer.debugFrameWritten?.call(p, frame);
      final texture = renderer._gpu.render(
        frame,
        slot[p].targets,
        renderer._shared[p],
        tw,
        th,
      );
      uploadMicros += renderer._gpu.uploadMicros;
      encodeMicros += renderer._gpu.encodeMicros;
      images.add(slot[p].image(texture));
      watch.reset();
    }
    for (final run in runs) {
      run._setParts(images);
    }
    // What the runs needed, packed together, for AtlasPages.endFrame. When
    // runs were placed early, the next frame's pages also grow to it.
    final needs = pageExtents ?? (renderer._planned = _pack(assign: false));
    renderer._sizes.endFrame(_width, _height, needs, used: sizes.length);
    renderer._release();
    if (renderer._trimPending) {
      renderer._trimPending = false;
      renderer.trimAtlas();
    }
    cpuMicros += watch.elapsedMicroseconds;
  }

  /// Groups [run]'s entries into parts, once, with [AtlasParts].
  void _group(AtlasRun run) {
    if (run._grouped) {
      return;
    }
    run._grouped = true;
    run._partStart = _partCount;
    final ids = _groupIds..clear();
    for (var i = run._first; i >= 0; i = _entryNext[i]) {
      ids.add(i);
    }
    _grouper.group(_entryRects, ids, _addPart, _setPart);
    run._partCount = _partCount - run._partStart;
  }

  /// Adds a part, not placed yet, at the viewport rectangle [lx], [ly], [ux],
  /// [uy], and returns its index.
  int _addPart(int lx, int ly, int ux, int uy) {
    final q = _partCount++;
    if (7 * _partCount > _parts.length) {
      _parts = Int32List(_parts.length * 2)..setAll(0, _parts);
    }
    _parts
      ..[7 * q] = -1
      ..[7 * q + 1] = 0
      ..[7 * q + 2] = 0
      ..[7 * q + 3] = lx
      ..[7 * q + 4] = ly
      ..[7 * q + 5] = ux - lx
      ..[7 * q + 6] = uy - ly;
    return q;
  }

  void _setPart(int i, int q) => _entryParts[i] = q;

  /// Returns [run]'s parts, tallest first, the order they're placed in.
  List<int> _tallestFirst(AtlasRun run) {
    final start = run._partStart;
    final parts = [for (var q = start; q < start + run._partCount; q++) q];
    if (parts.length > 1) {
      parts.sort((a, b) => _parts[7 * b + 6] - _parts[7 * a + 6]);
    }
    return parts;
  }

  /// Packs the runs' parts onto shelves, and returns the pages' extents.
  ///
  /// A shelf is a row of parts, as tall as its tallest part. Parts go in run
  /// order, each run's tallest first. When a page is full, a new one starts.
  /// With [assign], it also places each part where it packs it.
  ///
  /// A shelf is about as wide as the side of a square with the parts' total
  /// area, rounded up to [VectorRasterizerRenderer.atlasStep], and at least as
  /// wide as the widest part. So a page's area stays close to the parts' area,
  /// instead of the page being as wide as the viewport.
  List<VectorRasterizerPixelSize> _pack({required bool assign}) {
    final maxSize = maxPageSize;
    var area = 0;
    var widest = 0;
    for (final run in runs) {
      _group(run);
      for (var q = run._partStart; q < run._partStart + run._partCount; q++) {
        final w = _parts[7 * q + 5];
        final h = _parts[7 * q + 6];
        area += (w + _gap) * (h + _gap);
        if (w > widest) {
          widest = w;
        }
      }
    }
    const step = VectorRasterizerRenderer.atlasStep;
    final side = (math.sqrt(area).ceil() + step - 1) ~/ step * step;
    final shelfWidth = math.max(widest, math.min(side, maxSize));
    var page = 0;
    var x = 0;
    var y = 0;
    var shelfHeight = 0;
    var pageWidth = 0;
    var pageHeight = 0;
    final pageExtents = <VectorRasterizerPixelSize>[];
    for (final run in runs) {
      for (final q in _tallestFirst(run)) {
        final w = _parts[7 * q + 5];
        final h = _parts[7 * q + 6];
        if (x > 0 && x + w > shelfWidth) {
          x = 0;
          y += shelfHeight + _gap;
          shelfHeight = 0;
        }
        if (y > 0 && y + h > maxSize) {
          pageExtents.add((width: pageWidth, height: pageHeight));
          page++;
          x = y = shelfHeight = pageWidth = pageHeight = 0;
        }
        if (assign) {
          _parts
            ..[7 * q] = page
            ..[7 * q + 1] = x
            ..[7 * q + 2] = y;
        }
        x += w + _gap;
        if (h > shelfHeight) {
          shelfHeight = h;
        }
        if (x - _gap > pageWidth) {
          pageWidth = x - _gap;
        }
        if (y + h > pageHeight) {
          pageHeight = y + h;
        }
      }
    }
    if (pageWidth > 0) {
      pageExtents.add((width: pageWidth, height: pageHeight));
    }
    return pageExtents;
  }

  /// Places [run]'s parts, tallest first, after the parts placed so far.
  ///
  /// They go on the current page's shelves, which are as wide as the page, or
  /// else on the next page. Pages keep the sizes that [_begin] gave them from
  /// the last frame's needs. A new page, or one too small for the first part
  /// that goes on it, grows before that part goes on. That's safe, because no
  /// image of the page has been handed out yet this frame.
  void _place(AtlasRun run) {
    run._placed = true;
    _placedCount++;
    _group(run);
    for (final q in _tallestFirst(run)) {
      final w = _parts[7 * q + 5];
      final h = _parts[7 * q + 6];
      while (true) {
        final (width: tw, height: th) = _placedPage(_placePage, w, h);
        var x = _placeX;
        var y = _placeY;
        var shelf = _placeShelf;
        if (x > 0 && x + w > tw) {
          x = 0;
          y += shelf + _gap;
          shelf = 0;
        }
        if (x + w <= tw && y + h <= th) {
          _parts
            ..[7 * q] = _placePage
            ..[7 * q + 1] = x
            ..[7 * q + 2] = y;
          _placeX = x + w + _gap;
          _placeY = y;
          _placeShelf = h > shelf ? h : shelf;
          break;
        }
        _placePage++;
        _placeX = _placeY = _placeShelf = 0;
      }
    }
    run._setParts(_placedImages);
  }

  /// Returns page [p]'s size this frame, which is fixed after its first use.
  ///
  /// When the frame first uses the page, this grows it to fit a [w] x [h]
  /// part, and hands out its image.
  VectorRasterizerPixelSize _placedPage(int p, int w, int h) {
    if (p < _placedSizes.length) {
      return _placedSizes[p];
    }
    final renderer = _renderer;
    final sizes = renderer._sizes;
    // A page that no earlier frame sized starts at least as large as the
    // viewport, so a first frame's runs don't spread over many pages. It
    // shrinks to what frames need at the end of a window ([AtlasPages]).
    final size = p == sizes.length
        ? sizes.fit(p, w > _width ? w : _width, h > _height ? h : _height)
        : sizes.fit(p, w, h);
    renderer._keepPages();
    final targets = renderer._slotPages[_slot][p];
    _placedSizes.add(size);
    _placedImages.add(
      targets.image(
        renderer._gpu.target(
          targets.targets,
          renderer._shared[p],
          size.width,
          size.height,
        ),
      ),
    );
    return size;
  }

  /// Writes the entries of the parts on [page] as RaListEntry structs, and
  /// sets them as the list's entries, along with the color transforms'
  /// matrices.
  ///
  /// The page's texture is [textureHeight] pixels high. Each entry's
  /// transform is followed by the move of its part from the viewport to the
  /// part's atlas rectangle, in the core's device space, where y points up:
  /// x' = x - vx + ax, y' = textureHeight - (y - vy + ay). The entry's device
  /// clip is that atlas rectangle.
  void _writeEntries(int page, int textureHeight) {
    final count = _scenes.length;
    if (count > _nativeCapacity) {
      if (_native != nullptr) {
        calloc.free(_native);
      }
      _nativeCapacity = count < 256 ? 256 : count * 2;
      _native = calloc<Uint8>(_nativeCapacity * ra.SceneList.entrySize);
    }
    final bytes = _native
        .asTypedList(_nativeCapacity * ra.SceneList.entrySize)
        .buffer
        .asByteData();
    final colors = _colorTransforms.length;
    if (colors > _nativeMatricesCapacity) {
      if (_nativeMatrices != nullptr) {
        calloc.free(_nativeMatrices);
      }
      _nativeMatricesCapacity = colors < 16 ? 16 : colors * 2;
      _nativeMatrices = calloc<Float>(16 * _nativeMatricesCapacity);
    }
    if (colors > 0) {
      final matrices = _nativeMatrices.asTypedList(16 * colors);
      for (var j = 0; j < colors; j++) {
        matrices.setAll(16 * j, _colorTransforms[j].values);
      }
    }
    _renderer._list.setColorMatrices(_nativeMatrices, colors);
    var n = 0;
    for (var i = 0; i < count; i++) {
      final q = _entryParts[i];
      if (q < 0 || _parts[7 * q] != page) {
        continue;
      }
      final ax = _parts[7 * q + 1];
      final ay = _parts[7 * q + 2];
      final vx = _parts[7 * q + 3];
      final vy = _parts[7 * q + 4];
      final w = _parts[7 * q + 5];
      final h = _parts[7 * q + 6];
      final ox = (ax - vx).toDouble();
      final oy = (textureHeight - ay + vy).toDouble();
      final o = n++ * ra.SceneList.entrySize;
      final k = 6 * i;
      bytes
        ..setInt64(o, _scenes[i].address, Endian.host)
        ..setFloat32(o + ra.SceneList.entryCtm, _ctms[k], Endian.host)
        ..setFloat32(o + ra.SceneList.entryCtm + 4, -_ctms[k + 1], Endian.host)
        ..setFloat32(o + ra.SceneList.entryCtm + 8, _ctms[k + 2], Endian.host)
        ..setFloat32(o + ra.SceneList.entryCtm + 12, -_ctms[k + 3], Endian.host)
        ..setFloat32(
          o + ra.SceneList.entryCtm + 16,
          _ctms[k + 4] + ox,
          Endian.host,
        )
        ..setFloat32(
          o + ra.SceneList.entryCtm + 20,
          oy - _ctms[k + 5],
          Endian.host,
        )
        ..setFloat32(
          o + ra.SceneList.entryDeviceClip,
          ax.toDouble(),
          Endian.host,
        )
        ..setFloat32(
          o + ra.SceneList.entryDeviceClip + 4,
          (textureHeight - ay - h).toDouble(),
          Endian.host,
        )
        ..setFloat32(
          o + ra.SceneList.entryDeviceClip + 8,
          (ax + w).toDouble(),
          Endian.host,
        )
        ..setFloat32(
          o + ra.SceneList.entryDeviceClip + 12,
          (textureHeight - ay).toDouble(),
          Endian.host,
        )
        ..setFloat32(o + ra.SceneList.entryOpacity, _opacities[i], Endian.host)
        ..setUint32(
          o + ra.SceneList.entryColorMatrix,
          _entryColors[i],
          Endian.host,
        );
    }
    _renderer._list.setEntries(_native, n);
  }

  /// Returns the transform the core draws entry [i] with, and its device clip,
  /// as the last [render] wrote them, rounded to floats.
  ///
  /// The transform is a b c d tx ty in device space, and the clip is lx ly ux
  /// uy. Returns null before [render], or for an entry that's in no placed
  /// part. Tools use this to render the same list natively.
  ({List<double> transform, List<double> clip})? coreEntry(int i) {
    final q = _entryParts[i];
    if (!_rendered || q < 0 || _parts[7 * q] < 0) {
      return null;
    }
    final th = pageSizes[_parts[7 * q]].height;
    final ax = _parts[7 * q + 1];
    final ay = _parts[7 * q + 2];
    final vx = _parts[7 * q + 3];
    final vy = _parts[7 * q + 4];
    final w = _parts[7 * q + 5];
    final h = _parts[7 * q + 6];
    final ox = (ax - vx).toDouble();
    final oy = (th - ay + vy).toDouble();
    final k = 6 * i;
    final f = Float32List.fromList([
      _ctms[k],
      -_ctms[k + 1],
      _ctms[k + 2],
      -_ctms[k + 3],
      _ctms[k + 4] + ox,
      oy - _ctms[k + 5],
    ]);
    final clip = Float32List.fromList([
      ax.toDouble(),
      (th - ay - h).toDouble(),
      (ax + w).toDouble(),
      (th - ay).toDouble(),
    ]);
    return (transform: f.toList(), clip: clip.toList());
  }

  /// Returns entry [i]'s run index and page, after [render].
  ///
  /// The page is -1 if the entry is on none.
  ({int run, int page}) entryRun(int i) {
    final q = _entryParts[i];
    return (run: _entryRuns[i], page: q < 0 ? -1 : _parts[7 * q]);
  }

  bool get _open => _width > 0 && !_rendered;

  void _checkOpen() {
    if (_renderer._disposed) {
      throw StateError('VectorRasterizerRenderer disposed');
    }
    if (_rendered) {
      throw StateError(
        'VectorRasterizerFrame already rendered: begin a new one',
      );
    }
  }

  void _dispose() {
    if (_native != nullptr) {
      calloc.free(_native);
    }
    _native = nullptr;
    if (_nativeMatrices != nullptr) {
      calloc.free(_nativeMatrices);
    }
    _nativeMatrices = nullptr;
    _nativeMatricesCapacity = 0;
    _nativeCapacity = 0;
  }
}

/// A run of the GPU renderer, drawn as images of its parts' rectangles in the
/// frame's atlas pages.
class AtlasRun._(final AtlasFrame _frame, @override final int index)
    extends ImageRun {
  @override
  bool get rendererDisposed => _frame._renderer._disposed;

  // Its entries' bounds in the viewport, and the viewport pixels that its
  // clip, widened by the margin, leaves it. Its first and last entries that
  // have a rectangle, or -1. After grouping, the range of its parts among the
  // frame's.
  double _lx = double.infinity;
  double _ly = double.infinity;
  double _ux = double.negativeInfinity;
  double _uy = double.negativeInfinity;
  PixelRect _clip = (left: 0, top: 0, right: 0, bottom: 0);
  int _first = -1;
  int _last = -1;
  int _partStart = 0;
  int _partCount = 0;
  bool _grouped = false;
  bool _placed = false;

  @override
  List<VectorRasterizerRunPart> parts = const [];

  @override
  bool get isEmpty => _grouped ? _partCount == 0 : !_lx.isFinite;

  void _reset(PixelRect clip) {
    _clip = clip;
    _lx = _ly = double.infinity;
    _ux = _uy = double.negativeInfinity;
    _first = _last = -1;
    _partStart = _partCount = 0;
    _grouped = _placed = false;
    parts = const [];
  }

  @override
  void place() {
    _frame._checkOpen();
    if (!_placed) {
      _frame._place(this);
    }
  }

  /// Sets [parts] from its placed parts, with the pages' [images].
  void _setParts(List<ui.Image> images) {
    final p = _frame._parts;
    parts = [
      for (var q = _partStart; q < _partStart + _partCount; q++)
        if (p[7 * q] >= 0)
          VectorRasterizerRunPart(
            p[7 * q],
            images[p[7 * q]],
            ui.Rect.fromLTWH(
              p[7 * q + 1].toDouble(),
              p[7 * q + 2].toDouble(),
              p[7 * q + 5].toDouble(),
              p[7 * q + 6].toDouble(),
            ),
            ui.Rect.fromLTWH(
              p[7 * q + 3].toDouble(),
              p[7 * q + 4].toDouble(),
              p[7 * q + 5].toDouble(),
              p[7 * q + 6].toDouble(),
            ),
          ),
    ];
  }

  @override
  void add(
    VectorRasterizerScene scene,
    double a,
    double b,
    double c,
    double d,
    double tx,
    double ty, {
    double opacity = 1,
    VectorRasterizerColorTransform? colorTransform,
  }) => _frame._add(this, scene, a, b, c, d, tx, ty, opacity, colorTransform);

  /// Adds [scene] as [add] does, for affine transforms only: [g] and [h] must
  /// be 0.
  ///
  /// The w coordinate is then the constant [i], which divides the other
  /// terms.
  @override
  void addProjective(
    VectorRasterizerScene scene,
    double a,
    double b,
    double c,
    double d,
    double tx,
    double ty,
    double g,
    double h,
    double i, {
    double opacity = 1,
    VectorRasterizerColorTransform? colorTransform,
  }) {
    if (g != 0 || h != 0) {
      throw ArgumentError(
        'The GPU renderer only draws affine transforms: g and h must be 0',
      );
    }
    // When w isn't positive, the whole scene is behind the eye. Adding it
    // with zero opacity still checks it, but doesn't draw it.
    final s = 1 / i;
    _frame._add(
      this,
      scene,
      a * s,
      b * s,
      c * s,
      d * s,
      tx * s,
      ty * s,
      i > 0 ? opacity : 0,
      colorTransform,
    );
  }
}

/// The textures of one atlas page for one frame in flight, and the image of
/// its target.
class _PageTargets() {
  final RenderTargets targets = RenderTargets();
  gpu.Texture? _texture;
  ui.Image? _image;

  /// Returns the image of [texture], creating a new one only when the texture
  /// changed.
  ui.Image image(gpu.Texture texture) {
    if (!identical(texture, _texture)) {
      _texture = texture;
      // The replaced image is the one this page had `slots` frames ago, the
      // last time this frame-in-flight slot rendered.
      // VectorRasterizerRunPart.image is valid only until this point. A picture
      // that drew it keeps its own reference.
      _image?.dispose();
      _image = texture.asImage();
    }
    return _image!;
  }

  void _dispose() {
    _image?.dispose();
    _image = null;
    _texture = null;
  }
}
