import 'dart:math' show max;
import 'dart:ui' as ui;

import 'package:vector_graphics_compiler/vector_graphics_compiler.dart';
import 'package:vector_rasterizer/src/canvas_paths.dart';
import 'package:vector_rasterizer/src/svg_paths/vector_graphics_compiler_extensions.dart';
import 'package:xml/xml_events.dart';

/// An SVG's paths, parsed in Dart by vector_graphics_compiler and drawn with
/// a [ui.Canvas], for the canvas renderer's scenes.
///
/// It's based on the SvgPaths class that this package's author wrote for
/// flame_svg, which Flame didn't merge. It drops that class's hitboxes,
/// animations and Flame types, and draws the way scenes of the native
/// Rasterizer core do:
/// - It imports only paths, as the core's NanoSVG parser does. It removes
///   clip paths before parsing. It skips the shapes of masks, the tiles of
///   patterns and the fills and strokes that paint patterns. It doesn't import
///   text or images.
/// - It multiplies opacity into the paints' colors, as the core does.
///   vector_graphics_compiler draws opacity as layers instead.
/// - It doesn't fill paths without an area, such as a line with SVG's default
///   fill. A canvas would paint a hairline for that fill, which shows under
///   the path's stroke when the stroke is translucent.
/// - It draws in the SVG's coordinates. vector_graphics_compiler moves their
///   origin to the viewBox's origin, so [draw] moves it back.
class SvgPaths(
  String svg, {

  /// Whether to merge consecutive paths with the same paint into one.
  ///
  /// Merging only consecutive paths keeps the SVG's paint order. It doesn't
  /// merge paths that have both a fill and a stroke, paths with a different
  /// fill type, or paths whose bounds with their strokes overlap those of a
  /// path already in the merge.
  final bool merge = true,
}) implements CanvasPaths {
  /// Creates the paths of [svg], merging consecutive paths with the same
  /// paint into one if [merge] is true.
  ///
  /// Throws if [svg] can't be parsed.
  this {
    _import(svg);
  }

  /// The paths, in paint order. Their 0, 0 lies at the viewBox's origin,
  /// [origin].
  final List<VectorPath> paths = [];

  /// Where the paths' 0, 0 lies in the SVG's coordinates: its viewBox's
  /// origin.
  late final ui.Offset origin;

  /// The SVG's own rectangle in its coordinates: its viewBox, or else from 0, 0
  /// to its width and height.
  @override
  late final ui.Rect viewBox;

  /// The paths' bounds in the SVG's coordinates, grown by half their strokes'
  /// widths as the core computes them, or [ui.Rect.zero] if there are no
  /// paths.
  @override
  late final ui.Rect bounds;

  /// The area that [draw] can paint, in the SVG's coordinates: the paths'
  /// bounds grown to take in all of their strokes, joins and caps, or
  /// [ui.Rect.zero] if there are no paths.
  @override
  late final ui.Rect paintedBounds;

  /// How many draws [draw] makes: one per fill and one per stroke.
  @override
  int get drawCount => paths.fold(
    0,
    (n, p) => n + (p.paint.isFilled ? 1 : 0) + (p.paint.isStroked ? 1 : 0),
  );

  /// Draws the paths into [canvas], in the SVG's coordinates.
  ///
  /// [opacity] scales each path's alpha, so paths that overlap show through
  /// each other, as the core's do. [colorFilter] filters each path's color.
  @override
  void draw(
    ui.Canvas canvas, {
    double opacity = 1,
    ui.ColorFilter? colorFilter,
  }) {
    final o = origin;
    if (o != ui.Offset.zero) {
      canvas.save();
      canvas.translate(o.dx, o.dy);
    }
    for (final path in paths) {
      path.draw(canvas, opacity: opacity, colorFilter: colorFilter);
    }
    if (o != ui.Offset.zero) {
      canvas.restore();
    }
  }

  /// Parses [source] into [paths], [origin], [viewBox] and the bounds.
  void _import(String source) {
    final prepared = _prepared(source);
    final instructions = parseWithoutOptimizers(prepared.svg);
    origin = prepared.origin;
    viewBox = origin & ui.Size(instructions.width, instructions.height);

    // The converted paints, by paint ID and opacity, and the converted paths,
    // by path ID and paint. vector_graphics_compiler shares one path among the
    // draws with the same path data, so each path is converted once.
    final paints = <({int paintId, double opacity}), VectorPaint>{};
    // The same paints without their fills, for paths without an area.
    final unfilled = <VectorPaint, VectorPaint>{};
    final converted = <({int pathId, VectorPaint paint}), VectorPath>{};

    // The consecutive paths to merge, added to [paths] when the run ends.
    // Merging only consecutive paths keeps the SVG's paint order. Merging only
    // paths whose bounds with their strokes don't overlap keeps their look:
    // overlapping contours of a merged path could cancel each other out,
    // depending on their direction and fill type, and overlapping translucent
    // paints wouldn't add up.
    final run = <VectorPath>[];
    final runBounds = <ui.Rect>[];
    // The union of their bounds. A path that misses it can't overlap any of
    // them, so it's checked first.
    ui.Rect? runUnion;
    VectorPaint? runPaint;

    void endRun() {
      if (run.isEmpty) {
        return;
      }
      if (run.length == 1) {
        paths.add(run.first);
      } else {
        final merged = ui.Path()..fillType = run.first.path.fillType;
        for (final path in run) {
          merged.addPath(path.path, ui.Offset.zero);
        }
        paths.add(VectorPath(merged, run.first.paint));
      }
      run.clear();
      runBounds.clear();
      runUnion = null;
      runPaint = null;
    }

    // How deeply the commands are nested in a mask or a pattern, whose own
    // shapes are skipped. A mask's shapes only say which parts of its content
    // show, and a pattern's shapes are its tile.
    var skipDepth = 0;
    // The product of the opacities of the layers the commands are in, and its
    // value before each save, which each restore pops.
    var opacity = 1.0;
    final saved = <double>[];

    for (final c in instructions.commands) {
      if (c.type != DrawCommandType.path) {
        // Other commands, such as clips, aren't imported, but they still end
        // the run of paths to merge.
        endRun();
        switch (c.type) {
          case DrawCommandType.saveLayer ||
              DrawCommandType.clip ||
              DrawCommandType.mask ||
              DrawCommandType.pattern:
            saved.add(opacity);
            final layer = c.type == DrawCommandType.saveLayer
                ? instructions.paints[c.paintId!]
                : null;
            if (skipDepth > 0) {
              skipDepth++;
            } else if (c.type == DrawCommandType.mask ||
                c.type == DrawCommandType.pattern) {
              skipDepth = 1;
            } else if (layer?.blendMode == BlendMode.dstIn) {
              // Only alpha masks use this blend mode, which SVG groups can't
              // have.
              skipDepth = 1;
            } else if (layer != null) {
              opacity *= ((layer.fill?.color.value ?? 0xFF000000) >>> 24) / 255;
            }
          case DrawCommandType.restore:
            if (skipDepth > 0) {
              skipDepth--;
            }
            if (saved.isNotEmpty) {
              opacity = saved.removeLast();
            }
          default:
        }
        continue;
      }
      // _prepared drops the paints that use patterns. A path that still has a
      // pattern ID, from a reference it didn't recognize, is skipped rather
      // than painted white.
      if (skipDepth > 0 || c.patternId != null) {
        continue;
      }

      final paintId = c.paintId;
      final pathId = c.objectId;
      if (paintId == null || pathId == null) {
        endRun();
        continue;
      }
      var paint = paints[(paintId: paintId, opacity: opacity)] ??= instructions
          .paints[paintId]
          .toVectorPaint(opacity);
      if (paint.isFilled && !instructions.paths[pathId].hasArea) {
        paint = unfilled[paint] ??= VectorPaint(stroke: paint.stroke);
      }
      // Skip paths that paint nothing, such as a path with a gradient without
      // colors, or with only a fill and no area.
      if (!paint.isFilled && !paint.isStroked) {
        continue;
      }
      final path = converted[(pathId: pathId, paint: paint)] ??= VectorPath(
        instructions.paths[pathId].toUiPath(),
        paint,
      );

      // Paths with both a fill and a stroke aren't merged: a merged path paints
      // its fill for all its paths, then its stroke, which would change the
      // paint order. Paths with a different fill type aren't merged either, as
      // a merged path has only one.
      final canMerge = merge && !(paint.isFilled && paint.isStroked);
      final b = _paintedBounds(path);
      if (!canMerge ||
          !identical(paint, runPaint) ||
          path.path.fillType != run.first.path.fillType ||
          (runUnion != null &&
              runUnion!.overlaps(b) &&
              runBounds.any(b.overlaps))) {
        endRun();
      }
      run.add(path);
      runBounds.add(b);
      runUnion = runUnion?.expandToInclude(b) ?? b;
      runPaint = paint;
      if (!canMerge) {
        endRun();
      }
    }
    endRun();

    ui.Rect? all;
    ui.Rect? painted;
    for (final path in paths) {
      final stroke = path.paint.stroke;
      final b = path.path.getBounds().inflate(
        stroke == null ? 0 : stroke.strokeWidth / 2,
      );
      all = all?.expandToInclude(b) ?? b;
      final p = _paintedBounds(path);
      painted = painted?.expandToInclude(p) ?? p;
    }
    bounds = all == null || all.isEmpty ? ui.Rect.zero : all.shift(origin);
    paintedBounds = painted == null || painted.isEmpty
        ? ui.Rect.zero
        : painted.shift(origin);
  }

  /// Returns the bounds of [path] with its stroke, if any, for merging.
  static ui.Rect _paintedBounds(VectorPath path) =>
      paintedBoundsOf(path.path.getBounds(), path.paint.stroke);

  /// Returns a path's [bounds], grown to take in its [stroke], if any.
  ///
  /// A miter join can reach the miter limit times half the stroke's width.
  /// Other joins and caps reach less than twice its width.
  static ui.Rect paintedBoundsOf(ui.Rect bounds, ui.Paint? stroke) {
    if (stroke == null) {
      return bounds;
    }
    final reach = stroke.strokeJoin == ui.StrokeJoin.miter
        ? max(2.0, miterLimitOf(stroke) / 2)
        : 2.0;
    return bounds.inflate(stroke.strokeWidth * reach);
  }

  /// Returns [svg], edited so that vector_graphics_compiler parses it into the
  /// same paths as the core, and the viewBox origin of the root `<svg>`.
  ///
  /// vector_graphics_compiler parses that origin the same way, but only to
  /// move the paths by it. The edits are:
  /// - The root gets SVG's default stroke width, 1, unless it sets one.
  ///   vector_graphics_compiler scales a stroke's width by its transform only
  ///   when the SVG sets the width, and gives other strokes a width of 1 after
  ///   the transform. The core's NanoSVG scales the default width of 1 too.
  ///   Set on the root, the default is inherited as a set width, so it's
  ///   scaled. It goes before the root's other attributes, so the root's
  ///   `style` still overrides it.
  /// - Without a viewBox, the root gets a width and a height of 0 if it
  ///   doesn't set them, as NanoSVG reads them. Then the scene's rect is the
  ///   paths' bounds, as for the GPU renderers. vector_graphics_compiler
  ///   can't parse an SVG with neither a viewBox nor a size, and makes a
  ///   missing width or height infinite.
  /// - Clip-path attributes are removed, including those in `style`, as
  ///   NanoSVG ignores them. vector_graphics_compiler would draw a group once
  ///   per clip path when a `<clipPath>` mixes clip rules.
  /// - A fill or stroke that paints a pattern becomes `none`, including in
  ///   `style`, as NanoSVG drops a paint whose url isn't a gradient's. The
  ///   path's other paint is still drawn. vector_graphics_compiler would give
  ///   the path a pattern ID instead, and [_import] would skip both paints.
  static ({String svg, ui.Offset origin}) _prepared(String svg) {
    final edits = <({int start, int stop, String tag})>[];
    // The indices in edits of the tags that may paint a pattern, which are
    // rewritten once all the patterns' IDs are known.
    final painting = <int>[];
    final patterns = <String>{};
    ui.Offset? origin;
    // Parse past the root only if the SVG has clip paths or patterns, as
    // parsing all of it slows the import.
    final all = _parsedWhole.hasMatch(svg);
    for (final event in parseEvents(svg, withLocation: true)) {
      if (event is! XmlStartElementEvent) {
        continue;
      }
      final start = event.start!;
      final stop = event.stop!;
      String? tag;
      if (event.name == 'pattern') {
        for (final attribute in event.attributes) {
          if (attribute.name == 'id') {
            patterns.add(attribute.value);
          }
        }
      }
      if (origin == null) {
        origin = ui.Offset.zero;
        final names = {
          for (final attribute in event.attributes) attribute.name,
        };
        for (final attribute in event.attributes) {
          if (attribute.name != 'viewBox') {
            continue;
          }
          final parts = attribute.value.trim().split(RegExp('[ ,]+'));
          if (parts.length >= 4) {
            origin = ui.Offset(
              double.tryParse(parts[0]) ?? 0,
              double.tryParse(parts[1]) ?? 0,
            );
          }
        }
        final viewBox = names.contains('viewBox');
        final added = [
          if (!names.contains('stroke-width')) ' stroke-width="1"',
          if (!viewBox && !names.contains('width')) ' width="0"',
          if (!viewBox && !names.contains('height')) ' height="0"',
        ];
        if (added.isNotEmpty) {
          // Insert them right after the root's name, which follows its '<'.
          final at = 1 + event.name.length;
          final root = svg.substring(start, stop);
          tag = '${root.substring(0, at)}${added.join()}${root.substring(at)}';
        }
      }
      if (event.attributes.any(
        (a) =>
            a.name == 'clip-path' ||
            (a.name == 'style' && a.value.contains('clip-path')),
      )) {
        tag = (tag ?? svg.substring(start, stop))
            .replaceAll(_clipPathAttribute, '')
            .replaceAll(_clipPathStyle, '');
      }
      final paintsUrl = event.attributes.any(
        (a) =>
            (a.name == 'fill' || a.name == 'stroke' || a.name == 'style') &&
            a.value.contains('url('),
      );
      if (paintsUrl) {
        painting.add(edits.length);
        tag ??= svg.substring(start, stop);
      }
      if (tag != null) {
        edits.add((start: start, stop: stop, tag: tag));
      }
      if (!all) {
        break;
      }
    }
    if (patterns.isNotEmpty) {
      for (final i in painting) {
        final (:start, :stop, :tag) = edits[i];
        edits[i] = (
          start: start,
          stop: stop,
          tag: tag
              .replaceAllMapped(
                _urlAttribute,
                (m) => patterns.contains(m[3])
                    ? '${m[1]}${m[2]}none${m[2]}'
                    : m[0]!,
              )
              .replaceAllMapped(
                _urlStyle,
                (m) => patterns.contains(m[2]) ? '${m[1]}none' : m[0]!,
              ),
        );
      }
    }
    if (edits.isEmpty) {
      return (svg: svg, origin: origin ?? ui.Offset.zero);
    }
    final prepared = StringBuffer();
    var from = 0;
    for (final (:start, :stop, :tag) in edits) {
      prepared
        ..write(svg.substring(from, start))
        ..write(tag);
      from = stop;
    }
    prepared.write(svg.substring(from));
    return (svg: prepared.toString(), origin: origin ?? ui.Offset.zero);
  }

  // Searched with a RegExp, which is faster than String.contains on large
  // SVGs.
  static final _parsedWhole = RegExp('clip-path|<pattern');

  static final _clipPathAttribute = RegExp(
    r"""\sclip-path\s*=\s*("[^"]*"|'[^']*')""",
  );

  // Matches clip-path in a style attribute's value, the only place it can be
  // left in a tag after _clipPathAttribute's matches are removed. A
  // parenthesized part, such as url('#c') or url(&quot;#c&quot;), goes whole,
  // with its quotes and semicolons.
  static final _clipPathStyle = RegExp(
    r"""clip-path\s*:(?:[^;"'(]|\([^)]*\))*;?""",
  );

  // Matches a fill or stroke attribute whose value starts with url(#id), with
  // the id in group 3. The whole value goes, as NanoSVG ignores what follows
  // the url, such as a fallback color.
  static final _urlAttribute = RegExp(
    r"""(\s(?:fill|stroke)\s*=\s*)(["'])url\(#([^)]*)\)[^"']*\2""",
  );

  // Matches a fill or stroke in a style attribute's value whose value starts
  // with url(#id), with the id in group 2, up to the next semicolon.
  static final _urlStyle = RegExp(
    r"""((?:^|[;"'\s])(?:fill|stroke)\s*:\s*)url\(#([^)]*)\)[^;"']*""",
  );
}

/// A path's fill and stroke paints, either of which may be null.
class const VectorPaint({final ui.Paint? fill, final ui.Paint? stroke}) {
  bool get isFilled => fill != null;
  bool get isStroked => stroke != null;
}

/// A path and its paints.
class VectorPath(final ui.Path path, final VectorPaint paint) {
  /// Draws the fill, then the stroke, both from [path].
  ///
  /// The fill closes open contours, as in SVG. [opacity] scales both paints'
  /// alpha, and [colorFilter] filters their colors.
  void draw(
    ui.Canvas canvas, {
    double opacity = 1,
    ui.ColorFilter? colorFilter,
  }) {
    final fill = paint.fill;
    final stroke = paint.stroke;
    if (fill != null) {
      _drawPath(canvas, fill, opacity, colorFilter);
    }
    if (stroke != null) {
      _drawPath(canvas, stroke, opacity, colorFilter);
    }
  }

  /// Draws [path] with [paint], its alpha scaled by [opacity] and its color
  /// filtered by [colorFilter].
  ///
  /// The paint color's alpha scales a gradient's alpha too. It restores the
  /// paint afterwards: the canvas reads the paint only during the draw call.
  void _drawPath(
    ui.Canvas canvas,
    ui.Paint paint,
    double opacity,
    ui.ColorFilter? colorFilter,
  ) {
    if (opacity == 1 && colorFilter == null) {
      return canvas.drawPath(path, paint);
    }
    final color = paint.color;
    if (opacity != 1) {
      paint.color = color.withValues(alpha: color.a * opacity);
    }
    paint.colorFilter = colorFilter;
    canvas.drawPath(path, paint);
    paint
      ..color = color
      ..colorFilter = null;
  }
}
