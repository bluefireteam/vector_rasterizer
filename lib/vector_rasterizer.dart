/// Renders SVGs and scenes of dart:ui paths on the GPU where it can, with
/// three renderers behind one API ([VectorRasterizerBackend]):
///
/// - The GPU renderer renders each frame into an atlas with Flutter GPU, on
///   Impeller's Metal, Vulkan and OpenGL ES backends.
/// - The mesh renderer, made for games, imports each SVG once into triangles
///   that stay on the GPU. It works wherever the GPU renderer does.
/// - The canvas renderer draws paths with [ui.Canvas.drawPath] everywhere
///   else: on Skia and on the web.
///
/// Each frame holds runs ([VectorRasterizerRun]): groups of scenes
/// ([VectorRasterizerScene]), each with its own transform, drawn as one unit
/// at one place in the app's paint order.
///
/// ```dart
/// final renderer = await VectorRasterizerRenderer.create();
/// final scene = VectorRasterizerScene.fromSvg(bytes);
///
/// // Once per frame, in device pixels:
/// final frame = renderer.beginFrame(widthPx, heightPx);
/// final run = frame.addRun()..add(scene, 1, 0, 0, 1, x, y);
/// frame.render();
/// run.draw(canvas, scale: devicePixelRatio);
/// ```
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show immutable, visibleForTesting;
import 'package:vector_math/vector_math_64.dart' show Matrix4;
import 'package:vector_rasterizer/src/canvas_renderer.dart';
// Use dart.library.nativewrappers rather than dart.library.ffi: flutter_gpu
// imports dart:nativewrappers and pub.dev's analyzer pana doesn't consider it
// as part of the Flutter SDK.
import 'package:vector_rasterizer/src/gpu_stub.dart'
    if (dart.library.nativewrappers) 'src/atlas.dart'
    as native;
import 'package:vector_rasterizer/src/paths/scene_paths.dart';
import 'package:vector_rasterizer/src/svg_paths/svg_paths.dart';

export 'src/rasterizer_canvas.dart' show VectorRasterizerCanvas;

/// Whether a GPU renderer can render here, and if not, why.
enum VectorRasterizerSupport() {
  /// It can render here.
  supported,

  /// The platform isn't macOS, iOS, 64-bit Android, Linux or Windows, as is
  /// the case on 32-bit Android or the web.
  unsupportedPlatform,

  /// Flutter renders with Skia, not Impeller.
  noImpeller,

  /// Flutter GPU isn't turned on.
  ///
  /// To turn it on, set:
  /// - on iOS and macOS, `FLTEnableFlutterGPU` in Info.plist.
  /// - on Android, nothing: this package's manifest sets it.
  /// - on Linux, `fl_dart_project_set_enable_flutter_gpu(project, TRUE)` in
  ///   `linux/runner/my_application.cc`.
  /// - on Windows, `project.set_enable_flutter_gpu(true)` in
  ///   `windows/runner/main.cpp`.
  noFlutterGpu,

  /// Impeller renders with OpenGL ES, and [VectorRasterizer.allowOpenGles] is
  /// off.
  ///
  /// Android uses OpenGL ES where Vulkan is missing or blocked, as on the
  /// emulator. Linux and Windows always do.
  openGles,

  /// Impeller renders with OpenGL ES, but can't make the 4096-pixel-wide
  /// textures that both GPU renderers need. OpenGL ES only guarantees 2048.
  smallTextures,

  /// Impeller renders with OpenGL ES, and a GPU renderer didn't compile its
  /// pipelines within [VectorRasterizer.warmUpTimeout].
  warmUpTimeout,
}

/// Which renderer parses and draws scenes.
enum VectorRasterizerBackend() {
  /// The GPU renderer: Rasterizer's core, with Flutter GPU.
  ///
  /// It parses SVGs with NanoSVG, and renders each frame into an atlas. It
  /// works only where [VectorRasterizer.support] is
  /// [VectorRasterizerSupport.supported].
  gpu,

  /// The fallback, which works with any of Flutter's renderers.
  ///
  /// vector_graphics_compiler parses SVGs in Dart, and runs draw their paths
  /// with [ui.Canvas].
  canvas,

  /// The mesh renderer, made for games.
  ///
  /// It imports each SVG once into triangles that stay on the GPU, so each
  /// frame only writes its entries' transforms. It antialiases with 4× MSAA
  /// where Flutter GPU supports it (`meshSamples` in
  /// [VectorRasterizerRenderer.create]). It works wherever the GPU renderer
  /// does ([VectorRasterizer.of]).
  mesh,
}

/// The GPU renderers' support and the options that all renderers share.
///
/// [of] returns each GPU renderer's state. [support], [supportDetail] and
/// [backend] are those of [VectorRasterizerBackend.gpu].
abstract final class VectorRasterizer() {
  /// Returns the state of the GPU renderer [gpu]: [VectorRasterizerBackend.gpu]
  /// or [VectorRasterizerBackend.mesh].
  ///
  /// Throws [ArgumentError] for the canvas renderer.
  static VectorRasterizerBackendState of(VectorRasterizerBackend gpu) =>
      switch (gpu) {
        VectorRasterizerBackend.gpu => _gpu,
        VectorRasterizerBackend.mesh => _mesh,
        VectorRasterizerBackend.canvas => throw ArgumentError.value(
          gpu,
          'gpu',
          'Not a GPU renderer',
        ),
      };

  static final _gpu = VectorRasterizerBackendState._(
    VectorRasterizerBackend.gpu,
  );
  static final _mesh = VectorRasterizerBackendState._(
    VectorRasterizerBackend.mesh,
  );

  /// Whether Flutter GPU can render here, as both GPU renderers need.
  ///
  /// It's checked once. Without Impeller, getting Flutter GPU's context
  /// throws, so the check first looks at whether Impeller is on.
  static VectorRasterizerSupport get _context =>
      _contextSupport ??= native.checkSupport(debugCheckedTextureWidth);
  static VectorRasterizerSupport? _contextSupport;

  /// The GPU renderer's [VectorRasterizerBackendState.support].
  static VectorRasterizerSupport get support => _gpu.support;

  /// The GPU renderer's [VectorRasterizerBackendState.supportDetail].
  static String? get supportDetail => _gpu.supportDetail;

  /// Whether Impeller renders with OpenGL ES, whether or not the GPU renderers
  /// draw there ([allowOpenGles]).
  static bool get openGles {
    _context;
    return native.openGles;
  }

  /// Whether the GPU renderers may draw on OpenGL ES. It's on by default.
  ///
  /// There, [VectorRasterizerRenderer.create] compiles a renderer's pipelines
  /// before it completes, so show a loader meanwhile. The first
  /// [VectorRasterizerBackend.gpu] renderer also checks that the driver draws
  /// its coverage format correctly, and switches format if not, so its first
  /// frames may be wrong. [VectorRasterizerBackendState.supportDetail] says
  /// what it found. Where textures can't be 4096 pixels wide, support is
  /// [VectorRasterizerSupport.smallTextures].
  ///
  /// Nothing else is checked: a driver that draws wrongly keeps doing so, and
  /// one that crashes crashes the app. The GPU renderers have only been tested
  /// on the Android emulator and Mesa's llvmpipe. Turn this off, before
  /// creating scenes and renderers, to draw with the canvas renderer there.
  static bool allowOpenGles = true;

  /// How long [VectorRasterizerRenderer.create] waits for a GPU renderer's
  /// pipelines to compile on OpenGL ES.
  ///
  /// After that, the renderer's support becomes
  /// [VectorRasterizerSupport.warmUpTimeout], and `create` makes the canvas
  /// renderer, or throws [TimeoutException] when given a `backend`.
  static Duration warmUpTimeout = const Duration(seconds: 5);

  /// For tests: what the format probe treats as failing.
  ///
  /// It holds accumulation formats by their Flutter GPU `PixelFormat` names,
  /// such as `r32Float`. A listed format fails at once. A format followed by
  /// ` pixels`, such as `r32Float pixels`, fails after its pixels are read
  /// back, as with a driver that draws it wrongly.
  @visibleForTesting
  static Set<String> debugFailFormatProbe = {};

  /// For tests: the texture width that the support check requires on OpenGL
  /// ES, 4096 by default.
  ///
  /// When the device can't create it, support is
  /// [VectorRasterizerSupport.smallTextures].
  @visibleForTesting
  static int debugCheckedTextureWidth = 4096;

  /// For tests: the OpenGL ES format probe that the first
  /// [VectorRasterizerBackend.gpu] renderer started, if any.
  ///
  /// It completes with the probe's failure, or null if it passed.
  @visibleForTesting
  static Future<String?>? get debugFormatProbe => native.formatProbe;

  /// For tests: forgets each GPU renderer's support and the format probe's
  /// result, so they're checked again.
  @visibleForTesting
  static void debugResetSupport() {
    _contextSupport = null;
    _gpu._timedOut = _mesh._timedOut = null;
    native.contextError = null;
    native.resetFormatProbe();
  }

  /// For tests: runs the format probe by itself wherever the GPU renderer is
  /// supported, including on Metal and Vulkan, without changing the
  /// renderer's format.
  ///
  /// Returns null if it passed, or else why it failed.
  @visibleForTesting
  static Future<String?> debugProbeFormat() =>
      native.debugProbeFormat(debugFailFormatProbe);

  /// Uses the canvas renderer even where a GPU renderer is supported, for
  /// scenes and renderers created afterwards without a `backend`.
  static bool forceCanvas = false;

  /// The GPU renderer's [VectorRasterizerBackendState.backend].
  static VectorRasterizerBackend get backend => _gpu.backend;

  /// Whether the canvas renderer records each scene once as a [ui.Picture],
  /// which takes less UI thread time than drawing its paths each time.
  static bool canvasPictures = true;

  /// The asset of the GPU renderers' shaders, which the build hook builds.
  static const shaderBundle =
      'packages/vector_rasterizer/build/shaderbundles/rasterizer.shaderbundle';
}

/// The state of a GPU renderer, [VectorRasterizerBackend.gpu] or
/// [VectorRasterizerBackend.mesh], from [VectorRasterizer.of].
final class VectorRasterizerBackendState._(
  /// Which GPU renderer it is.
  final VectorRasterizerBackend gpu,
) {
  /// Whether it can render here.
  ///
  /// On OpenGL ES, it's [VectorRasterizerSupport.openGles] while
  /// [VectorRasterizer.allowOpenGles] is off, and
  /// [VectorRasterizerSupport.warmUpTimeout] after a renderer of this kind
  /// timed out compiling its pipelines.
  VectorRasterizerSupport get support {
    final context = VectorRasterizer._context;
    if (context != VectorRasterizerSupport.openGles ||
        !VectorRasterizer.allowOpenGles) {
      return context;
    }
    return _timedOut == null
        ? VectorRasterizerSupport.supported
        : VectorRasterizerSupport.warmUpTimeout;
  }

  /// The [VectorRasterizer.warmUpTimeout] that a renderer of this kind
  /// exceeded, if any.
  Duration? _timedOut;

  /// More about [support], or null.
  ///
  /// It's Flutter GPU's error for [VectorRasterizerSupport.noFlutterGpu] and
  /// [VectorRasterizerSupport.smallTextures]. On OpenGL ES, it says how the
  /// renderer draws: the GPU renderer's coverage format and what its check
  /// found ([VectorRasterizer.allowOpenGles]), or whether the mesh renderer
  /// multisamples. It also says when [VectorRasterizer.allowOpenGles] is off
  /// or the pipelines timed out.
  String? get supportDetail => switch (VectorRasterizer._context) {
    VectorRasterizerSupport.noFlutterGpu ||
    VectorRasterizerSupport.smallTextures => native.contextError,
    VectorRasterizerSupport.openGles when !VectorRasterizer.allowOpenGles =>
      'OpenGL ES: set VectorRasterizer.allowOpenGles',
    VectorRasterizerSupport.openGles when _timedOut != null =>
      "OpenGL ES: the pipelines didn't compile within "
          '${_timedOut!.inMilliseconds} ms',
    VectorRasterizerSupport.openGles =>
      'OpenGL ES, ${switch (gpu) {
        VectorRasterizerBackend.mesh => native.meshDetail,
        _ => native.formatDetail,
      }}',
    _ => null,
  };

  /// The backend of scenes and renderers created with this as their `gpu`
  /// and no `backend`.
  ///
  /// It's this renderer where it's supported and
  /// [VectorRasterizer.forceCanvas] isn't set, and the canvas renderer
  /// otherwise.
  VectorRasterizerBackend get backend =>
      !VectorRasterizer.forceCanvas &&
          support == VectorRasterizerSupport.supported
      ? gpu
      : VectorRasterizerBackend.canvas;
}

/// An SVG's paths as one [ui.Path], such as for hitboxes.
///
/// It parses the SVG in Dart whatever the backend, and ignores clips.
class SvgOutline._(
  /// The SVG's paths, in its coordinates, x right and y down.
  ///
  /// Filled paths have their contours closed, while paths that are only
  /// stroked keep open contours open.
  final ui.Path path,

  /// The rectangle that the SVG is drawn from, in its coordinates.
  ///
  /// It's the same as its scenes' [VectorRasterizerSceneRect.rect].
  final ui.Rect rect,
) {
  /// Creates an outline by parsing an SVG's bytes.
  ///
  /// Throws [ArgumentError] if it can't parse them.
  factory SvgOutline.fromSvg(Uint8List bytes) {
    final SvgPaths paths;
    try {
      paths = SvgPaths(utf8.decode(bytes), merge: false);
    } catch (e, stackTrace) {
      Error.throwWithStackTrace(
        ArgumentError('Not parseable SVG data: $e'),
        stackTrace,
      );
    }
    final path = ui.Path();
    for (final p in paths.paths) {
      path.addPath(p.paint.isFilled ? _closed(p.path) : p.path, paths.origin);
    }
    return SvgOutline._(path, _drawnRect(paths.viewBox, paths.bounds));
  }

  /// Returns [path] with its open contours closed.
  static ui.Path _closed(ui.Path path) {
    final metrics = path.computeMetrics().toList();
    if (metrics.every((metric) => metric.isClosed)) {
      return path;
    }
    final closed = ui.Path()..fillType = path.fillType;
    for (final metric in metrics) {
      closed.addPath(
        metric.extractPath(0, metric.length)..close(),
        ui.Offset.zero,
      );
    }
    return closed;
  }
}

/// A neon tube's glow around the paths of a scene from
/// [VectorRasterizerScene.fromPaths] or [VectorRasterizerScene.fromPolygons].
///
/// Only the mesh renderer draws it. The other renderers draw the same paths
/// without it.
///
/// Each path gets a halo under its draws, which fades out from the path's
/// edge. A stroked path's halo spreads on both sides of its lines, with its
/// widest stroke's caps. A filled path's spreads outward, so the fill hides
/// a hole's halo. Halos add light: they add up where they overlap, and a
/// black one is invisible.
///
/// Each stroke also gets a core over it, nearly white along its middle,
/// which keeps the stroke's color where it's under about 2.7 pixels wide.
/// With [VectorRasterizerGlow.widths], fills get a core too. A faded entry
/// shows its cores over their draws.
///
/// The scene creates halos and cores once, as triangles, so a glow takes no
/// extra pass, and entries' opacities and color transforms apply to it.
/// Changing a glow means creating the scene again.
@immutable
class const VectorRasterizerGlow._(
  /// How far the halo reaches, from a stroke's centre line or a fill's
  /// contour, in the paths' units, or with [inWidths], in line widths.
  final double radius, {

  /// The halo's alpha on the path, from 0 to 1, as a fraction of its color's
  /// alpha.
  final double strength = 1,

  /// The halo's color, or null for the color of the path's last draw.
  ///
  /// A core has its draw's color.
  final ui.Color? color,

  /// Whether [radius] is in line widths: see [VectorRasterizerGlow.widths].
  final bool inWidths = false,
}) {
  this
    : assert(
        radius >= 0 && radius < double.infinity,
        'radius must be finite, >= 0',
      ),
      assert(strength >= 0 && strength <= 1, 'strength must be 0 to 1');

  /// Creates a glow that reaches [radius] in the paths' units, the units of a
  /// stroke's width.
  const VectorRasterizerGlow(
    double radius, {
    double strength = 1,
    ui.Color? color,
  }) : this._(radius, strength: strength, color: color);

  /// Creates a glow that reaches [widths] line widths, so it follows lines
  /// that taper.
  ///
  /// A stroked path's line width is its widest stroke's. A fill's is its
  /// shorter edge at each point, which suits thin shapes, so a fill that no
  /// draw strokes gets a core too, inside each contour that neither has a
  /// hole nor is one. A hairline gets no glow.
  const VectorRasterizerGlow.widths(
    double widths, {
    double strength = 1,
    ui.Color? color,
  }) : this._(widths, strength: strength, color: color, inWidths: true);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is VectorRasterizerGlow &&
          other.radius == radius &&
          other.strength == strength &&
          other.color == color &&
          other.inWidths == inWidths;

  @override
  int get hashCode => Object.hash(radius, strength, color, inWidths);
}

/// A path and the paint to draw it with, for [VectorRasterizerScene.fromPaths].
typedef VectorRasterizerPaintedPath = ({ui.Path path, ui.Paint paint});

/// A shape of one or more polygons, which a scene from
/// [VectorRasterizerScene.fromPolygons] draws as it would a path, without
/// flattening curves first.
///
/// [vertices] holds each vertex's x and y, polygon after polygon, with y
/// down, and [vertexCounts] each polygon's number of vertices. Polygons
/// close by themselves, so don't repeat a first vertex. Both lists are kept
/// without copying, so don't change them afterwards.
class VectorRasterizerPolygons(
  final Float32List vertices,
  final Int32List vertexCounts,
) {
  /// Creates polygons from [vertices] and [vertexCounts].
  ///
  /// Throws [ArgumentError] if a polygon has fewer than 3 vertices, or if the
  /// counts don't add up to [vertices].
  this {
    var total = 0;
    for (final count in vertexCounts) {
      if (count < 3) {
        throw ArgumentError.value(count, 'vertexCounts', 'Fewer than 3');
      }
      total += count;
    }
    if (2 * total != vertices.length) {
      throw ArgumentError.value(
        vertices.length,
        'vertices',
        "Not twice the ${vertexCounts.length} polygons' $total vertices",
      );
    }
  }

  /// The bounds of the vertices, or [ui.Rect.zero] if there are no polygons
  /// or a vertex isn't finite.
  ///
  /// Polygons with a vertex that isn't finite draw nothing, as a path with
  /// such a point doesn't.
  late final ui.Rect bounds = () {
    if (vertices.isEmpty) {
      return ui.Rect.zero;
    }
    var left = vertices[0];
    var right = left;
    var top = vertices[1];
    var bottom = top;
    // NaN once a coordinate is NaN or infinite.
    var check = 0.0;
    for (var i = 0; i < vertices.length; i += 2) {
      final x = vertices[i];
      final y = vertices[i + 1];
      check += x * 0 + y * 0;
      if (x < left) {
        left = x;
      } else if (x > right) {
        right = x;
      }
      if (y < top) {
        top = y;
      } else if (y > bottom) {
        bottom = y;
      }
    }
    if (check.isNaN) {
      return ui.Rect.zero;
    }
    return ui.Rect.fromLTRB(left, top, right, bottom);
  }();

  /// The polygons as a path, for the canvas renderer and other dart:ui
  /// drawing, created when it's first read.
  late final ui.Path path = () {
    final path = ui.Path();
    var offset = 0;
    for (final count in vertexCounts) {
      path.addPolygon([
        for (var k = offset; k < offset + 2 * count; k += 2)
          ui.Offset(vertices[k], vertices[k + 1]),
      ], true);
      offset += 2 * count;
    }
    return path;
  }();
}

/// Polygons and the paint to draw them with, for
/// [VectorRasterizerScene.fromPolygons].
typedef VectorRasterizerPaintedPolygons = ({
  VectorRasterizerPolygons polygons,
  ui.Paint paint,
});

/// An SVG's paths, or plain paths with their paints, ready to draw.
///
/// Any number of entries ([VectorRasterizerRun.add]) can draw a scene, each
/// with its own transform. Only the renderers of the backend it was parsed
/// for can draw it.
abstract class VectorRasterizerScene {
  /// Creates a scene by parsing an SVG's bytes, such as an asset's.
  ///
  /// It's parsed for [backend], which [gpu] chooses by default: [gpu] where
  /// it's supported, and the canvas renderer elsewhere
  /// ([VectorRasterizerBackendState.backend]). Throws if it can't parse the
  /// bytes.
  ///
  /// The mesh renderer needs [maxSize], positive and finite: the largest
  /// size, in device pixels, that the SVG's longer side is drawn at. It's
  /// required whenever the mesh renderer is asked for, even if the canvas
  /// renderer is chosen. Other renderers ignore it.
  ///
  /// [dispose] frees a GPU scene's native memory, or a finalizer does.
  factory VectorRasterizerScene.fromSvg(
    Uint8List bytes, {
    VectorRasterizerBackend? backend,
    VectorRasterizerBackend gpu = VectorRasterizerBackend.gpu,
    double? maxSize,
  }) {
    if ((backend ?? gpu) == VectorRasterizerBackend.mesh) {
      if (maxSize == null) {
        throw ArgumentError.notNull('maxSize');
      }
      if (!(maxSize > 0) || !maxSize.isFinite) {
        throw ArgumentError.value(
          maxSize,
          'maxSize',
          'Not a positive finite number',
        );
      }
    }
    final chosen = backend ?? VectorRasterizer.of(gpu).backend;
    switch (chosen) {
      case VectorRasterizerBackend.mesh:
        return native.parseMeshScene(bytes, maxSize!);
      case VectorRasterizerBackend.gpu:
        return native.parseScene(bytes);
      case VectorRasterizerBackend.canvas:
        return CanvasScene(bytes);
    }
  }

  /// Creates a scene of plain paths, each drawn with its paint in list order,
  /// for [backend] or [gpu] as with [VectorRasterizerScene.fromSvg].
  ///
  /// Fills use the path's [ui.Path.fillType] and close open contours, while
  /// strokes leave them open. Coordinates are the paths' own, with y down,
  /// and the [viewBox] is the paths' bounds without their strokes.
  ///
  /// The GPU renderers flatten the paths once, to within 1/4 of a device
  /// pixel when the [viewBox]'s longer side spans [maxSize] device pixels. So
  /// [maxSize] is required for every renderer, and the paths mustn't change
  /// afterwards. The paints are copied.
  ///
  /// Zero-length contours are left out, so a dot drawn as a zero-length line
  /// with round caps doesn't show. The GPU renderer's strokes have a fixed
  /// miter limit, and draw bevel joins as miters. Only the mesh renderer
  /// draws a [glow], whose halos and cores then count in [pathCount] and
  /// [bounds].
  ///
  /// Throws [ArgumentError] if [maxSize] isn't positive and finite, or, with
  /// any backend, for a paint that the GPU renderers can't draw ([canDraw]),
  /// so that a scene looks the same with every renderer.
  factory VectorRasterizerScene.fromPaths(
    List<VectorRasterizerPaintedPath> paths, {
    required double maxSize,
    VectorRasterizerBackend? backend,
    VectorRasterizerBackend gpu = VectorRasterizerBackend.gpu,
    VectorRasterizerGlow? glow,
  }) {
    if (!(maxSize > 0) || !maxSize.isFinite) {
      throw ArgumentError.value(
        maxSize,
        'maxSize',
        'Not a positive finite number',
      );
    }
    return _fromScenePaths(
      ScenePaths(paths, glow: glow),
      backend ?? VectorRasterizer.of(gpu).backend,
      maxSize,
    );
  }

  /// Creates a scene of polygons, each drawn with its paint in list order, as
  /// [VectorRasterizerScene.fromPaths] does with paths.
  ///
  /// Fills use the non-zero rule. With [separate], the mesh renderer fills
  /// each polygon on its own rather than their union, which is much faster
  /// for many polygons, but overlaps then show through translucent entries,
  /// colors and glows. The other renderers ignore [separate].
  ///
  /// Throws [ArgumentError] as [VectorRasterizerScene.fromPaths] does.
  factory VectorRasterizerScene.fromPolygons(
    List<VectorRasterizerPaintedPolygons> polygons, {
    required double maxSize,
    VectorRasterizerBackend? backend,
    VectorRasterizerBackend gpu = VectorRasterizerBackend.gpu,
    VectorRasterizerGlow? glow,
    bool separate = false,
  }) {
    if (!(maxSize > 0) || !maxSize.isFinite) {
      throw ArgumentError.value(
        maxSize,
        'maxSize',
        'Not a positive finite number',
      );
    }
    return _fromScenePaths(
      ScenePaths.polygons(polygons, glow: glow, separate: separate),
      backend ?? VectorRasterizer.of(gpu).backend,
      maxSize,
    );
  }

  /// Imports [paths] for [backend].
  static VectorRasterizerScene _fromScenePaths(
    ScenePaths paths,
    VectorRasterizerBackend backend,
    double maxSize,
  ) => switch (backend) {
    VectorRasterizerBackend.mesh => native.importPathMeshScene(paths, maxSize),
    VectorRasterizerBackend.gpu => native.importPathScene(paths, maxSize),
    VectorRasterizerBackend.canvas => CanvasScene.fromPaths(paths),
  };

  /// Returns whether the GPU renderers can draw a path with [paint] in
  /// [VectorRasterizerScene.fromPaths].
  ///
  /// They draw a fill, or a stroke of positive width, in an sRGB color, with
  /// [ui.BlendMode.srcOver] and antialiasing, and no shader, filter or
  /// [ui.Paint.invertColors]. They can't draw hairlines, which stay a pixel
  /// wide under any transform.
  static bool canDraw(ui.Paint paint) => undrawable(paint) == null;

  /// The backend it's parsed for, whose renderers draw it.
  VectorRasterizerBackend get backend;

  /// Its paths' bounds, grown by half of each stroke's width, in the SVG's
  /// coordinates: x right, y down. Empty if it has no paths.
  ///
  /// A mesh scene's bounds are its triangles', which can be slightly tighter.
  /// Fit scenes by [viewBox] to place them the same with every renderer.
  ui.Rect get bounds;

  /// The SVG's own rectangle, in its coordinates.
  ///
  /// It's the SVG's viewBox, or else the rectangle from (0, 0) to its width
  /// and height. Its paths can draw outside it, as [bounds] shows.
  ui.Rect get viewBox;

  /// The number of draws it makes: each path's fill and stroke.
  int get pathCount;

  /// Draws its paths straight into [canvas], in the SVG's coordinates, as the
  /// canvas renderer does, with no frame or renderer.
  ///
  /// [opacity] scales each path's alpha, and [colorTransform] filters each
  /// path's color. Only canvas scenes keep their paths, so it throws
  /// [StateError] unless [backend] is [VectorRasterizerBackend.canvas].
  void drawPaths(
    ui.Canvas canvas, {
    double opacity = 1,
    VectorRasterizerColorTransform? colorTransform,
  });

  /// The area that [drawPaths] can paint, in the SVG's coordinates, with all
  /// strokes, joins and caps, or [ui.Rect.zero] if there are no paths.
  ///
  /// Throws [StateError] unless [backend] is [VectorRasterizerBackend.canvas].
  ui.Rect get paintedBounds;

  /// Frees its memory.
  ///
  /// Don't dispose of it between [VectorRasterizerRun.add] and
  /// [VectorRasterizerFrame.render], nor before drawing a canvas run that
  /// draws it. Afterwards, [VectorRasterizerRun.add] throws for it.
  void dispose();
}

/// The rectangle that a [VectorRasterizerScene] is drawn from.
extension VectorRasterizerSceneRect on VectorRasterizerScene {
  /// The rectangle to fit the scene by, in its coordinates.
  ///
  /// It's the scene's [VectorRasterizerScene.viewBox], or its
  /// [VectorRasterizerScene.bounds] for an SVG with neither a viewBox nor a
  /// size.
  ui.Rect get rect => _drawnRect(viewBox, bounds);
}

/// Returns [viewBox], or [bounds] if [viewBox] is empty.
ui.Rect _drawnRect(ui.Rect viewBox, ui.Rect bounds) =>
    viewBox.width > 0 && viewBox.height > 0 ? viewBox : bounds;

/// Renders frames with its [backend]'s renderer.
///
/// A GPU renderer keeps [slots] frames in flight, each with its own
/// textures, so a frame's images stay valid until [slots] frames later.
///
/// Draw the runs again in each frame: a GPU run draws the atlas without
/// copying it, so a picture or layer kept without repainting, such as under
/// a `RepaintBoundary`, would later show other runs' pixels.
abstract class VectorRasterizerRenderer() {
  /// Creates a renderer for [backend], which [gpu] chooses by default, as
  /// with [VectorRasterizerScene.fromSvg].
  ///
  /// [slots] must be at least 2, which suits Flutter's pipeline. An app that
  /// captures frames after drawing them, such as with
  /// `RepaintBoundary.toImage`, needs 3. [meshSamples] is the mesh renderer's
  /// samples per pixel: 4 antialiases with MSAA where Flutter GPU supports
  /// it, and 1 draws aliased edges, which costs the GPU less.
  ///
  /// Throws [UnsupportedError] for a GPU renderer whose support
  /// ([VectorRasterizer.of]) isn't [VectorRasterizerSupport.supported].
  ///
  /// On OpenGL ES, the future completes once the renderer's pipelines have
  /// compiled. After [VectorRasterizer.warmUpTimeout], it completes with the
  /// canvas renderer instead, or with a [TimeoutException] when [backend] is
  /// given. So create scenes after the renderer, to parse them for the
  /// renderer actually made.
  static Future<VectorRasterizerRenderer> create({
    int slots = 2,
    VectorRasterizerBackend? backend,
    VectorRasterizerBackend gpu = VectorRasterizerBackend.gpu,
    int meshSamples = 4,
  }) async {
    if (slots < 2) {
      throw ArgumentError.value(slots, 'slots', 'At least 2');
    }
    if (meshSamples != 1 && meshSamples != 4) {
      throw ArgumentError.value(meshSamples, 'meshSamples', 'Either 1 or 4');
    }
    final chosen = backend ?? VectorRasterizer.of(gpu).backend;
    if (chosen == VectorRasterizerBackend.canvas) {
      return CanvasRenderer(slots);
    }
    final state = VectorRasterizer.of(chosen);
    final support = state.support;
    if (support != VectorRasterizerSupport.supported) {
      final detail = state.supportDetail;
      throw UnsupportedError(
        'vector_rasterizer: the ${chosen.name} renderer: ${support.name}'
        '${detail == null ? '' : ': $detail'}',
      );
    }
    final timeout = VectorRasterizer.warmUpTimeout;
    try {
      return await (chosen == VectorRasterizerBackend.mesh
          ? native.createMeshRenderer(slots, meshSamples, timeout)
          : native.createRenderer(
              slots,
              VectorRasterizer.debugFailFormatProbe,
              timeout,
            ));
    } on TimeoutException {
      state._timedOut = timeout;
      if (backend != null) {
        throw TimeoutException(
          'vector_rasterizer: the ${chosen.name} renderer: '
          '${state.supportDetail}',
          timeout,
        );
      }
      return CanvasRenderer(slots);
    }
  }

  /// The longest side, in pixels, of the GPU renderer's atlas pages, and so
  /// of its viewports.
  ///
  /// On OpenGL ES, it's 4096 instead, as Flutter GPU doesn't report the
  /// device's maximum.
  static const maxAtlasSize = 8192;

  /// The step, in pixels, that atlas page sizes are multiples of.
  ///
  /// Pages grow at once to what a frame needs. They shrink, at most every 120
  /// frames, when those frames needed much less, and with [trimAtlas]. Each
  /// change reallocates a page's textures.
  static const atlasStep = 256;

  /// The backend it renders with.
  VectorRasterizerBackend get backend;

  /// How many frames it keeps in flight, from [create].
  int get slots;

  /// The longest viewport side, in device pixels, that [beginFrame] takes.
  ///
  /// For the GPU renderers, it's [maxAtlasSize], or 4096 on OpenGL ES. It's
  /// null for the canvas renderer, which takes any size.
  int? get maxViewportSize;

  /// How many times the atlas pages have changed size, reallocating their
  /// textures.
  ///
  /// For the mesh renderer, it counts allocations of its runs' targets. It's
  /// 0 for the canvas renderer.
  int get atlasResizes;

  /// An estimate of its atlas pages' textures in bytes, or of its runs'
  /// targets for the mesh renderer. It's 0 for the canvas renderer.
  ///
  /// GPUs that render in tiles, such as Apple's and most mobile ones, keep
  /// the depth and multisampled textures in tile memory only, so they take
  /// less.
  int get atlasBytes;

  /// Shrinks the atlas pages to the last frame's needs, and releases the
  /// pages that frame didn't need.
  ///
  /// Call it when frames get lighter, such as at a level change. Between
  /// [beginFrame] and [VectorRasterizerFrame.render], it uses that frame's
  /// needs. The mesh renderer releases its runs' targets, and the canvas
  /// renderer does nothing.
  void trimAtlas();

  /// Begins a frame for a [width] x [height] viewport in device pixels, and
  /// ends the previous one.
  ///
  /// Entries' transforms map their scenes' coordinates to the viewport's, x
  /// right and y down. Each side can be up to [maxViewportSize]. Without
  /// [curves], the GPU renderer draws curves as line segments rather than
  /// quadratics.
  VectorRasterizerFrame beginFrame(int width, int height, {bool curves = true});

  /// Frees its native memory and GPU resources.
  ///
  /// Its frame and runs then throw [StateError], [VectorRasterizerRun.draw]
  /// included. Don't use its runs' images afterwards.
  void dispose();
}

/// A width and height, in pixels.
typedef VectorRasterizerPixelSize = ({int width, int height});

/// One frame's runs, rendered together.
///
/// Add entries to its runs, [render] it once, then draw each run. A renderer
/// reuses its frame object, so a frame is only valid until the next
/// [VectorRasterizerRenderer.beginFrame].
abstract class VectorRasterizerFrame() {
  /// The backend that draws it: its renderer's
  /// [VectorRasterizerRenderer.backend].
  VectorRasterizerBackend get backend;

  /// Its viewport's width, from [VectorRasterizerRenderer.beginFrame].
  int get width;

  /// Its viewport's height, from [VectorRasterizerRenderer.beginFrame].
  int get height;

  /// How many entries its runs have in all.
  int get entryCount;

  /// The frame's runs, in the order [addRun] added them.
  Iterable<VectorRasterizerRun> get runs;

  /// Adds a run, which is drawn on its own.
  ///
  /// [clip], in the viewport's device pixels, is where the run's image can
  /// show, such as the bounds of the clip it's drawn under. The run then
  /// skips entries outside it, and the GPU renderers render only what's
  /// inside, within a pixel or two. So a blur in the run's paint loses what
  /// was outside.
  VectorRasterizerRun addRun({ui.Rect? clip});

  /// Renders all of its runs, which gives them their images.
  ///
  /// The GPU renderer renders each atlas page once, and the mesh renderer
  /// each run into its own target. The canvas renderer has nothing to
  /// render.
  void render();

  /// The time [render] took to write the frame on the CPU, including packing
  /// and entries, in microseconds.
  ///
  /// It's 0 for the canvas renderer.
  int get cpuMicros;

  /// The time [render] took to upload the frame, in microseconds.
  ///
  /// It's 0 for the canvas renderer.
  int get uploadMicros;

  /// The time [render] took to encode the frame's render passes, in
  /// microseconds.
  ///
  /// It's 0 for the canvas renderer.
  int get encodeMicros;

  /// The sizes of the atlas pages that the last [render] used.
  ///
  /// For the mesh renderer, they're its runs' targets. The canvas renderer has
  /// none.
  List<VectorRasterizerPixelSize> get pageSizes;
}

/// A color filter applied to each of an entry's paths, giving the same
/// pixels as a layer with that filter.
///
/// Entries with different color transforms can share a run. [mode] and
/// [matrix] create one, with its [filter], from:
/// - [ui.ColorFilter.mode] with [ui.BlendMode.srcATop] (a tint), `dst` or
///   `clear`, and an sRGB color. Tints are exact.
/// - [ui.ColorFilter.matrix] whose alpha row is (0, 0, 0, 1, 0) and whose
///   color rows have 0 in the alpha column, such as greyscale, sepia, hue
///   rotation and saturation, with or without offsets. Results are clamped
///   per path rather than per pixel, so they can differ from a layer's where
///   translucent paths overlap: by up to 40/255 for a hue rotation of 2
///   radians.
///
/// Modes that scale alpha, such as `modulate` or `srcIn`, can't be color
/// transforms, as overlapping paths would show through each other. A
/// [ui.ColorFilter] can't be read back, so [of] only recognizes the filters
/// that [mode] and [matrix] created.
class VectorRasterizerColorTransform._(
  /// Its filter, which [of] maps back to this transform.
  ///
  /// On a layer's paint, it gives the same pixels that this transform gives
  /// path by path.
  final ui.ColorFilter filter,

  /// The 4 x 4 matrix, row by row, that it applies to premultiplied colors.
  ///
  /// Its rows and columns are r, g, b and a. Each color channel is then
  /// clamped between 0 and the alpha. It's unmodifiable, like [filter].
  final Float32List values,
) {
  this {
    _known[filter] = this;
  }

  /// Returns the transform for [ui.ColorFilter.mode] with [color] and [mode],
  /// holding that filter.
  ///
  /// Returns null if it can't be a transform: see
  /// [VectorRasterizerColorTransform].
  static VectorRasterizerColorTransform? mode(
    ui.Color color,
    ui.BlendMode mode,
  ) {
    if (color.colorSpace != ui.ColorSpace.sRGB) {
      return null;
    }
    final m = _modeMatrix(color.a, color.r, color.g, color.b, mode);
    return m == null
        ? null
        : VectorRasterizerColorTransform._(
            ui.ColorFilter.mode(color, mode),
            m.asUnmodifiableView(),
          );
  }

  /// Returns the transform for [ui.ColorFilter.matrix] with [values], 20 of
  /// them row by row, holding that filter.
  ///
  /// Returns null if it can't be a transform: see
  /// [VectorRasterizerColorTransform].
  static VectorRasterizerColorTransform? matrix(List<double> values) {
    if (values.length != 20) {
      return null;
    }
    final m = _matrixMatrix(values);
    return m == null
        ? null
        : VectorRasterizerColorTransform._(
            // A copy, as the filter keeps the list it's given, and reads it
            // when it's used.
            ui.ColorFilter.matrix(List.unmodifiable(values)),
            m.asUnmodifiableView(),
          );
  }

  /// Returns the transform [mode] or [matrix] made [filter] with, or null for
  /// any other filter, even an equal one.
  static VectorRasterizerColorTransform? of(ui.ColorFilter filter) =>
      _known[filter];

  static final _known = Expando<VectorRasterizerColorTransform>();

  /// Returns [color] after this transform, as [filter] would color a path of
  /// that color.
  ///
  /// It applies [values] to the premultiplied color, then clamps each color
  /// channel between 0 and the alpha.
  ui.Color apply(ui.Color color) {
    final m = values;
    final a = color.a;
    final r = color.r * a;
    final g = color.g * a;
    final b = color.b * a;
    double row(int i) =>
        m[4 * i] * r + m[4 * i + 1] * g + m[4 * i + 2] * b + m[4 * i + 3] * a;
    final alpha = row(3).clamp(0.0, 1.0);
    if (alpha == 0) {
      return const ui.Color(0x00000000);
    }
    double channel(int i) => row(i).clamp(0.0, alpha) / alpha;
    return ui.Color.from(
      alpha: alpha,
      red: channel(0),
      green: channel(1),
      blue: channel(2),
    );
  }

  /// Returns the matrix of the mode filter for the source color (r, g, b) at
  /// alpha t over a destination pixel, both premultiplied.
  static Float32List? _modeMatrix(
    double t,
    double r,
    double g,
    double b,
    ui.BlendMode mode,
  ) {
    final m = Float32List(16);
    void diagonal(double c, double a) => m
      ..[0] = c
      ..[5] = c
      ..[10] = c
      ..[15] = a;
    switch (mode) {
      case ui.BlendMode.srcATop: // t·T·A + (1 - t)·C, A
        diagonal(1 - t, 1);
        m
          ..[3] = t * r
          ..[7] = t * g
          ..[11] = t * b;
      case ui.BlendMode.dst:
        diagonal(1, 1);
      case ui.BlendMode.clear:
        break;
      default:
        return null;
    }
    return m;
  }

  /// Returns [v] as a matrix on premultiplied colors, or null.
  ///
  /// [v] is a 5 x 4 matrix on unpremultiplied colors, with offsets from 0 to
  /// 255.
  ///
  /// It's null unless [v] keeps alpha and its colors don't depend on alpha.
  /// Then c' = M·c + o becomes C' = M·C + o·A once premultiplied.
  static Float32List? _matrixMatrix(List<double> v) {
    if (v[15] != 0 || v[16] != 0 || v[17] != 0 || v[18] != 1 || v[19] != 0) {
      return null;
    }
    final m = Float32List(16)..[15] = 1;
    for (var row = 0; row < 3; row++) {
      if (v[5 * row + 3] != 0) {
        return null;
      }
      for (var c = 0; c < 3; c++) {
        m[4 * row + c] = v[5 * row + c];
      }
      m[4 * row + 3] = v[5 * row + 4] / 255;
    }
    return m;
  }
}

/// A part of a GPU run, in one rectangle of an atlas page.
///
/// It holds a group of the run's entries that no other part's entries
/// overlap. A mesh run has one part, its target, and [page] is the target's
/// index among the frame's.
class const VectorRasterizerRunPart(
  /// The index of the atlas page it's in.
  final int page,

  /// The atlas page it's in.
  ///
  /// It stays valid until [VectorRasterizerRenderer.slots] frames later, and
  /// holds the run's pixels only after the frame has rendered.
  final ui.Image image,

  /// Its rectangle in [image], in device pixels.
  final ui.Rect source,

  /// A rectangle of the same size in the viewport, in device pixels.
  final ui.Rect destination,
);

/// A run of entries, drawn as one unit at one place in the app's paint
/// order.
///
/// The GPU renderer draws it from its parts' rectangles in the frame's atlas,
/// the mesh renderer from its target, and the canvas renderer as its
/// entries' paths.
abstract class VectorRasterizerRun() {
  /// Its position in the frame's runs.
  int get index;

  /// Its parts, for GPU runs, after [place] or [VectorRasterizerFrame.render].
  ///
  /// Each part's rectangle in the atlas holds only its own entries, so
  /// scattered entries take up only their own area of the atlas. A mesh run
  /// has one part, its target. Canvas runs, and runs with nothing to draw,
  /// have none.
  List<VectorRasterizerRunPart> get parts;

  /// Whether it has nothing to draw: no entries, or, for a placed GPU run,
  /// none in the viewport.
  bool get isEmpty;

  /// Ends it, so it can be drawn while painting, before the frame renders.
  ///
  /// The frame must then render before the painting is rasterized. A GPU run
  /// is placed in the atlas at once, which sets its [parts], on pages sized
  /// for the previous frame, so a run that doesn't fit adds a page.
  void place();

  /// Adds an entry that draws [scene] with an affine transform from its
  /// coordinates to the viewport's.
  ///
  /// The transform maps (x, y) to (a * x + c * y + tx, b * x + d * y + ty), in
  /// device pixels with y down. Entries added later draw over earlier ones.
  /// [scene] must be parsed for the renderer's backend. Throws [StateError]
  /// if [scene] was disposed of.
  ///
  /// [opacity], from 0 to 1, scales the alpha of each of the scene's paths,
  /// so overlapping paths show through each other, unlike with a layer.
  /// [colorTransform] filters each path's color, as a layer with its filter
  /// would. Entries with different opacities and color transforms can share
  /// the run.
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
  });

  /// Adds [scene] as [add] does, with a projective transform such as a
  /// perspective.
  ///
  /// The transform maps (x, y) to ((a * x + c * y + tx) / w,
  /// (b * x + d * y + ty) / w), where w = g * x + h * y + i. The mesh
  /// renderer clips away points behind the eye, where w isn't positive.
  ///
  /// The mesh and canvas renderers draw any such transform. The GPU renderer
  /// throws [ArgumentError] unless g and h are 0. A perspective in the
  /// canvas's transform still applies to its run's images, sampled with
  /// [draw]'s `filterQuality`.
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
  });

  /// Adds [scene] as [addProjective] does, with a [Matrix4], such as a
  /// canvas's transform.
  ///
  /// It ignores the matrix's z row and column.
  void addMatrix(
    VectorRasterizerScene scene,
    Matrix4 m, {
    double opacity = 1,
    VectorRasterizerColorTransform? colorTransform,
  }) {
    final s = m.storage;
    addProjective(
      scene,
      s[0],
      s[1],
      s[4],
      s[5],
      s[12],
      s[13],
      s[3],
      s[7],
      s[15],
      opacity: opacity,
      colorTransform: colorTransform,
    );
  }

  /// Draws it into [canvas], with its viewport's origin at the canvas's
  /// origin.
  ///
  /// Each of the canvas's units is [scale] device pixels, such as the device
  /// pixel ratio. [paint] applies to the run as a layer's paint would, except
  /// that on a GPU run of several parts, a color filter that colors
  /// transparent pixels colors each part's rectangle rather than the run's
  /// bounds.
  ///
  /// Draw a canvas run before the next [VectorRasterizerRenderer.beginFrame].
  /// Draw a GPU run into each frame's picture rather than keeping one, as its
  /// images stay valid only until [VectorRasterizerRenderer.slots] frames
  /// later.
  ///
  /// [filterQuality] sets how a GPU run's images are sampled. The default
  /// takes the nearest pixel, for drawing them pixel for pixel. Use
  /// [ui.FilterQuality.low] when the canvas's transform resamples them, such
  /// as with a perspective.
  ///
  /// Throws [StateError] after its renderer is disposed of.
  void draw(
    ui.Canvas canvas, {
    double scale = 1,
    ui.Paint? paint,
    ui.FilterQuality filterQuality = ui.FilterQuality.none,
  });
}
