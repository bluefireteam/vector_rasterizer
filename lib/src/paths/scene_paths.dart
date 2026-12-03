// Holds the plain paths or polygons, with their paints, that
// VectorRasterizerScene.fromPaths and fromPolygons copy. The canvas renderer
// draws them with dart:ui. The GPU renderers flatten each path into contours
// once and use polygons as they are.
//
// This file doesn't use dart:ffi, because the canvas renderer also draws on
// the web.

import 'dart:math' show max;
import 'dart:ui' as ui;

import 'package:vector_rasterizer/src/canvas_paths.dart';
import 'package:vector_rasterizer/src/paths/path_contours.dart';
import 'package:vector_rasterizer/src/svg_paths/svg_paths.dart';
import 'package:vector_rasterizer/vector_rasterizer.dart'
    show
        VectorRasterizerGlow,
        VectorRasterizerPaintedPath,
        VectorRasterizerPaintedPolygons,
        VectorRasterizerPolygons;

/// Returns why the GPU renderers can't draw with [paint], or null if they can.
///
/// They draw only a plain sRGB color, with [ui.BlendMode.srcOver] and
/// antialiasing, as a fill or as a stroke of a positive width. [ScenePaths]
/// copies only those fields of a paint, and a stroke's cap, join and miter
/// limit.
String? undrawable(ui.Paint paint) {
  if (paint.shader != null) {
    return 'A shader';
  }
  if (paint.colorFilter != null) {
    return 'A color filter';
  }
  if (paint.maskFilter != null) {
    return 'A mask filter';
  }
  if (paint.imageFilter != null) {
    return 'An image filter';
  }
  if (paint.blendMode != ui.BlendMode.srcOver) {
    return 'The blend mode ${paint.blendMode.name}';
  }
  if (paint.invertColors) {
    return 'Inverted colors';
  }
  if (!paint.isAntiAlias) {
    return 'No antialiasing';
  }
  if (paint.color.colorSpace != ui.ColorSpace.sRGB) {
    return 'A color in ${paint.color.colorSpace.name}';
  }
  final width = paint.strokeWidth;
  if (paint.style == ui.PaintingStyle.stroke &&
      (!width.isFinite || width <= 0)) {
    // A hairline stays one device pixel wide under any transform, so a single
    // import can't fit every scale it's drawn at.
    return 'A stroke ${width == 0 ? 'hairline' : 'width of $width'}';
  }
  return null;
}

/// The paths or polygons of a path scene, and their paints, in paint order.
///
/// It keeps a copy of each paint, for the canvas renderer to draw with. It
/// keeps each distinct path or set of polygons once, for the GPU renderers to
/// turn into contours.
class ScenePaths._(
  /// The distinct shapes, in the order they're first drawn: each a [ui.Path]
  /// or [VectorRasterizerPolygons].
  final List<Object> shapes,

  /// Each draw's shape, as its index in [shapes].
  final List<int> pathIndices,

  /// A copy of each draw's paint, a fill or a stroke.
  final List<ui.Paint> paints,
  @override final ui.Rect viewBox,
  @override final ui.Rect bounds,
  @override final ui.Rect paintedBounds,

  /// The glow around the paths. Only the mesh renderer's import reads it.
  final VectorRasterizerGlow? glow,

  /// Whether the mesh renderer fills each polygon on its own instead of
  /// their union (see `VectorRasterizerScene.fromPolygons`).
  final bool separate,
) implements CanvasPaths {
  /// Creates the scene paths of [paths], keeping the paths and copying their
  /// paints.
  ///
  /// Throws [ArgumentError] for a paint that the GPU renderers can't draw
  /// ([undrawable]).
  factory ScenePaths(
    List<VectorRasterizerPaintedPath> paths, {
    VectorRasterizerGlow? glow,
  }) => ScenePaths._of(
    [for (final (:path, :paint) in paths) (shape: path, paint: paint)],
    (shape) => (shape as ui.Path).getBounds(),
    'paths',
    glow,
    false,
  );

  /// Creates the scene paths of [polygons], keeping the polygons and copying
  /// their paints, as [ScenePaths.new] does with paths.
  factory ScenePaths.polygons(
    List<VectorRasterizerPaintedPolygons> polygons, {
    VectorRasterizerGlow? glow,
    bool separate = false,
  }) => ScenePaths._of(
    [
      for (final (:polygons, :paint) in polygons)
        (shape: polygons, paint: paint),
    ],
    (shape) => (shape as VectorRasterizerPolygons).bounds,
    'polygons',
    glow,
    separate,
  );

  /// Creates the scene paths of [draws], keeping the shapes and copying their
  /// paints.
  ///
  /// [boundsOf] returns a shape's bounds. Throws [ArgumentError] for a paint
  /// that the GPU renderers can't draw, naming its draw as an item of [name].
  factory ScenePaths._of(
    List<({Object shape, ui.Paint paint})> draws,
    ui.Rect Function(Object shape) boundsOf,
    String name,
    VectorRasterizerGlow? glow,
    bool separate,
  ) {
    final distinct = <Object>[];
    final indices = Map<Object, int>.identity();
    final pathIndices = <int>[];
    final paints = <ui.Paint>[];
    ui.Rect? viewBox;
    ui.Rect? bounds;
    ui.Rect? painted;
    for (final (i, (:shape, :paint)) in draws.indexed) {
      final reason = undrawable(paint);
      if (reason != null) {
        throw ArgumentError.value(
          paint,
          '$name[$i]',
          "$reason, which the GPU renderers can't draw",
        );
      }
      pathIndices.add(
        indices.putIfAbsent(shape, () {
          distinct.add(shape);
          return distinct.length - 1;
        }),
      );
      final copy = ui.Paint()
        ..color = paint.color
        ..style = paint.style
        ..strokeWidth = paint.strokeWidth
        ..strokeCap = paint.strokeCap
        ..strokeJoin = paint.strokeJoin
        ..strokeMiterLimit = miterLimitOf(paint);
      paints.add(copy);
      final stroke = copy.style == ui.PaintingStyle.stroke ? copy : null;
      // An empty shape has zero bounds, which would stretch the bounds to the
      // origin.
      final b = boundsOf(shape);
      if (b == ui.Rect.zero) {
        continue;
      }
      viewBox = viewBox?.expandToInclude(b) ?? b;
      final s = b.inflate(stroke == null ? 0 : stroke.strokeWidth / 2);
      bounds = bounds?.expandToInclude(s) ?? s;
      final p = SvgPaths.paintedBoundsOf(b, stroke);
      painted = painted?.expandToInclude(p) ?? p;
    }
    return ScenePaths._(
      distinct,
      pathIndices,
      paints,
      viewBox ?? ui.Rect.zero,
      bounds ?? ui.Rect.zero,
      painted ?? ui.Rect.zero,
      glow,
      separate,
    );
  }

  /// Each path's contours, at the last tolerance it was flattened to, kept for
  /// as long as the path lives. Polygons need no flattening, so their
  /// contours fit any tolerance.
  ///
  /// It assumes that paths and polygons don't change.
  static final _contours = Expando<({double tolerance, PathContours contours})>(
    'contours',
  );

  /// Each draw's path and paint, for the canvas renderer.
  ///
  /// The list, and the paths of any polygons, are made the first time it's
  /// read.
  late final List<VectorPath> draws = [
    for (final (i, paint) in paints.indexed)
      VectorPath(
        _pathOf(shapes[pathIndices[i]]),
        paint.style == ui.PaintingStyle.stroke
            ? VectorPaint(stroke: paint)
            : VectorPaint(fill: paint),
      ),
  ];

  /// Returns whether draw [i] fills with the even-odd rule. Polygons always
  /// fill with the non-zero rule.
  bool isEvenOdd(int i) => switch (shapes[pathIndices[i]]) {
    final ui.Path path => path.fillType == ui.PathFillType.evenOdd,
    _ => false,
  };

  static ui.Path _pathOf(Object shape) => switch (shape) {
    final ui.Path path => path,
    _ => (shape as VectorRasterizerPolygons).path,
  };

  @override
  int get drawCount => paints.length;

  @override
  void draw(
    ui.Canvas canvas, {
    double opacity = 1,
    ui.ColorFilter? colorFilter,
  }) {
    for (final draw in draws) {
      draw.draw(canvas, opacity: opacity, colorFilter: colorFilter);
    }
  }

  /// Returns the tolerance to flatten the paths to, in their units.
  ///
  /// It's a quarter of a device pixel when the longer side of [viewBox], or
  /// the widest stroke if that's wider, spans [maxSize] device pixels. It's
  /// never below 16 float steps of the coordinate farthest from 0. A finer
  /// tolerance would flatten a tiny path down to each sample's rounding error,
  /// or turn its round joins and caps into thousands of triangles. libtess can
  /// take seconds to tessellate those, or never finish.
  double tolerance(double maxSize) {
    var side = max(viewBox.width, viewBox.height);
    for (final paint in paints) {
      if (paint.style == ui.PaintingStyle.stroke) {
        side = max(side, paint.strokeWidth);
      }
    }
    final farthest = [
      bounds.left,
      bounds.top,
      bounds.right,
      bounds.bottom,
    ].fold(0.0, (m, v) => max(m, v.abs()));
    return max(0.25 * (side > 0 ? side : 1) / maxSize, _floatSteps * farthest);
  }

  /// 16 float32 steps, as a fraction of a coordinate's magnitude.
  ///
  /// Float32s hold the contours' points and the meshes' vertices.
  static const _floatSteps = 16 / (1 << 23);

  /// Returns the contours of each of [shapes].
  ///
  /// It flattens each path to the [tolerance] for [maxSize] and takes
  /// polygons as they are. A path that any scene already flattened to the
  /// same tolerance reuses those contours. Polygons always reuse theirs.
  List<PathContours> contours(double maxSize) {
    final tolerance = this.tolerance(maxSize);
    return [for (final shape in shapes) _contoursOf(shape, tolerance)];
  }

  static PathContours _contoursOf(Object shape, double tolerance) {
    final kept = _contours[shape];
    if (shape is VectorRasterizerPolygons) {
      if (kept != null) {
        return kept.contours;
      }
      final contours = PathContours.polygons(
        shape.vertices,
        shape.vertexCounts,
      );
      _contours[shape] = (tolerance: 0, contours: contours);
      return contours;
    }
    if (kept != null && kept.tolerance == tolerance) {
      return kept.contours;
    }
    final contours = PathContours([shape as ui.Path], tolerance: tolerance);
    _contours[shape] = (tolerance: tolerance, contours: contours);
    return contours;
  }
}
