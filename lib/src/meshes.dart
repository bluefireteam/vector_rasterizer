import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_gpu/gpu.dart' as gpu;
import 'package:vector_rasterizer/src/atlas.dart' show maxPageSize;
import 'package:vector_rasterizer/src/atlas_pages.dart';
import 'package:vector_rasterizer/src/core.dart' as ra;
import 'package:vector_rasterizer/src/image_run.dart';
import 'package:vector_rasterizer/src/mesh_gpu.dart';
import 'package:vector_rasterizer/src/viewport_clip.dart';
import 'package:vector_rasterizer/vector_rasterizer.dart';

// The mesh renderer. It imports SVGs and plain paths once into meshes, whose
// triangles stay in GPU buffers. Each frame, it draws the scenes added to
// each run (the run's entries), with their transforms, into a target texture
// of the run's own.

/// A scene imported into a mesh for the mesh renderer: an SVG or plain
/// paths.
///
/// Its triangles are in the scene's units. They're uploaded to GPU buffers
/// the first time a run adds the scene, and stay there until the scene is
/// disposed of. A scene made without a GPU, as in unit tests, still has the
/// import's bounds and counts.
class MeshScene(ra.Mesh mesh) implements VectorRasterizerScene {
  /// Creates a scene of [mesh], which it keeps until a run first adds the
  /// scene and uploads it.
  this
    : _mesh = mesh,
      bounds = _rect(mesh.bounds),
      viewBox = ui.Rect.fromLTRB(
        mesh.svgBounds.lx,
        mesh.svgBounds.ly,
        mesh.svgBounds.ux,
        mesh.svgBounds.uy,
      ),
      pathCount = mesh.paths.length;

  @override
  VectorRasterizerBackend get backend => VectorRasterizerBackend.mesh;

  @override
  final ui.Rect bounds;

  @override
  final ui.Rect viewBox;

  /// The number of the mesh's [ra.Mesh.paths], which includes a glow's halos
  /// and cores.
  @override
  final int pathCount;

  /// The imported mesh, until it's uploaded.
  ra.Mesh? _mesh;
  MeshBuffers? _buffers;

  /// For tests: the imported mesh, until it's uploaded.
  @visibleForTesting
  ra.Mesh? get debugMesh => _mesh;

  /// The scene's buffers, uploaded when a run first adds the scene.
  ///
  /// Null after the scene is disposed of, or if it has no triangles.
  MeshBuffers? get _uploaded {
    final mesh = _mesh;
    if (mesh != null) {
      _buffers = MeshBuffers.upload(mesh);
      _mesh = null;
    }
    return _buffers;
  }

  @override
  void drawPaths(
    ui.Canvas canvas, {
    double opacity = 1,
    VectorRasterizerColorTransform? colorTransform,
  }) => throw StateError('A mesh scene has no paths to draw with dart:ui');

  @override
  ui.Rect get paintedBounds =>
      throw StateError('A mesh scene has no paths to draw with dart:ui');

  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    _mesh = null;
    _buffers = null;
  }

  // Bounds without an area, such as a straight hairline's, are kept.
  static ui.Rect _rect(ra.Bounds b) =>
      b.isNull || !(b.ux >= b.lx && b.uy >= b.ly)
      ? ui.Rect.zero
      : ui.Rect.fromLTRB(b.lx, b.ly, b.ux, b.uy);
}

/// The mesh renderer, which renders each run into a target texture of its
/// own.
///
/// Each of the [slots] frames in flight has its own pool of targets. So a
/// frame's images stay valid for [slots] frames, until the renderer renders
/// into that pool again. Targets have the requested samples per pixel, 1 or
/// 4, where offscreen MSAA is supported, else 1.
///
/// A run's targets have the same size in every frame in flight, so they
/// share one multisampled texture. They're sized as atlas pages are, with one
/// page per run ([AtlasPages]). They grow at once. They shrink at the end of
/// a window of 120 frames that all needed less than [shrinkBelow] of their
/// area, or at the end of the first window after a viewport change. The
/// renderer releases the targets of runs that no frame needed for a whole
/// window.
class MeshRenderer(
  gpu.ShaderLibrary library,
  @override final int slots,
  int samples,
) implements VectorRasterizerRenderer {
  this
    : _gpu = MeshGpu(library, samples),
      _targets = List.generate(slots, (_) => []),
      _instances = List.generate(slots, (_) => MeshInstances());

  /// A run's targets shrink at the end of a window whose frames all needed
  /// less than this fraction of their area.
  ///
  /// It's higher than the atlas pages' 0.5, so a run that covered the
  /// viewport and then much less of it gives most of its target back.
  static const shrinkBelow = 0.75;

  @override
  VectorRasterizerBackend get backend => VectorRasterizerBackend.mesh;

  final MeshGpu _gpu;

  // Per frame in flight: its runs' targets, in the order the runs are placed,
  // and the buffer for its instance records.
  final List<List<MeshTarget>> _targets;
  final List<MeshInstances> _instances;

  // The sizes of the runs' targets, one page per run.
  final AtlasPages _sizes = AtlasPages(
    maxPageSize,
    step: MeshGpu.targetStep,
    shrinkBelow: shrinkBelow,
  );
  int _frames = 0;
  int _resizes = 0;
  bool _disposed = false;
  bool _trimPending = false;

  /// The single frame, which every [beginFrame] reuses.
  late final MeshFrame _frame = MeshFrame._(this);

  /// Targets' samples per pixel: 1 unless offscreen MSAA is supported.
  int get samples => _gpu.samples;

  /// Whether targets are multisampled.
  bool get multisampled => _gpu.multisampled;

  @override
  int get maxViewportSize => maxPageSize;

  @override
  int get atlasResizes => _gpu.resizes;

  @override
  int get atlasBytes {
    var n = _gpu.multisampledBytes;
    for (final slot in _targets) {
      for (final target in slot) {
        n += target.texture?.getBaseMipLevelSizeInBytes() ?? 0;
      }
    }
    return n;
  }

  /// Compiles its pipelines now, rather than in the first frame that draws
  /// with each, and completes after the GPU has run them ([MeshGpu.warmUp]).
  Future<void> warmUp() => _gpu.warmUp();

  @override
  void trimAtlas() {
    if (_disposed) {
      return;
    }
    if (_frame._open) {
      _trimPending = true;
      return;
    }
    _sizes.trim();
    for (final slot in _targets) {
      slot.clear();
    }
    _gpu.releaseMultisampled(const []);
  }

  /// Ends a [width] x [height] frame whose runs needed targets of the sizes
  /// in [needs].
  ///
  /// At the end of a window, the targets' sizes shrink. It releases the
  /// targets of runs that no frame had for a window, and the multisampled
  /// textures whose size no target has any more.
  void _endFrame(int width, int height, List<VectorRasterizerPixelSize> needs) {
    _sizes.endFrame(width, height, needs);
    var released = _gpu.resizes != _resizes;
    _resizes = _gpu.resizes;
    for (final slot in _targets) {
      if (slot.length > _sizes.length) {
        slot.removeRange(_sizes.length, slot.length);
        released = true;
      }
    }
    if (released) {
      _gpu.releaseMultisampled([for (final s in _targets) ...s]);
    }
  }

  @override
  MeshFrame beginFrame(int width, int height, {bool curves = true}) {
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
    return _frame.._begin(width, height);
  }

  @override
  void dispose() {
    if (_disposed) {
      return;
    }
    _disposed = true;
    for (final slot in _targets) {
      for (final target in slot) {
        target.image?.dispose();
      }
      slot.clear();
    }
    _gpu.releaseMultisampled(const []);
  }
}

/// A mesh renderer's frame: the entries of its runs, which [render] renders
/// into each run's own target.
///
/// [MeshRenderer.beginFrame]'s `curves` has no effect, as the import already
/// flattened the meshes' curves.
class MeshFrame._(final MeshRenderer _renderer)
    implements VectorRasterizerFrame {
  final List<MeshRun> _runs = [];
  int _runCount = 0;
  int _width = 0;
  int _height = 0;
  int _slot = 0;
  int _frame = 0;
  bool _rendered = false;

  // The margin around a run's entries' bounds, in pixels.
  static const _margin = 1;

  // How far, in pixels, ra_mesh_stroked.vert can push a stroke past its
  // bounds: the largest `MeshGpu.leastHalfWidth`, 0.5, times the longest
  // offset that the shader counts, 4.
  static const _strokeReach = 2.0;

  // The runs placed with something to draw, which take the slot's targets in
  // that order.
  final List<MeshRun> _placed = [];

  // The sizes those runs needed, which their pages follow.
  List<VectorRasterizerPixelSize> _needs = [];

  // The entries, in the order they were added: their scenes, transforms (9
  // values each, a b c d tx ty g h i), opacities and color transforms.
  final List<MeshScene> _scenes = [];
  final List<VectorRasterizerColorTransform?> _colorTransforms = [];
  Float64List _ctms = Float64List(9 * 256);
  Float32List _opacities = Float32List(256);

  // The instance records, run by run, as MeshGpu reads them.
  Float32List _records = Float32List(MeshGpu.instanceFloats * 256);

  @override
  int cpuMicros = 0;

  @override
  int uploadMicros = 0;

  @override
  int encodeMicros = 0;

  /// The sizes of the runs' targets.
  @override
  final List<VectorRasterizerPixelSize> pageSizes = [];

  @override
  VectorRasterizerBackend get backend => VectorRasterizerBackend.mesh;

  @override
  int get width => _width;
  @override
  int get height => _height;
  @override
  int get entryCount => _scenes.length;

  @override
  Iterable<MeshRun> get runs => _runs.take(_runCount);

  void _begin(int width, int height) {
    final renderer = _renderer;
    _width = width;
    _height = height;
    _rendered = false;
    _runCount = 0;
    _scenes.clear();
    _colorTransforms.clear();
    _placed.clear();
    // A new list, because the renderer's pages keep the last frame's list.
    _needs = [];
    pageSizes.clear();
    _frame = ++renderer._frames;
    _slot = _frame % renderer.slots;
  }

  @override
  MeshRun addRun({ui.Rect? clip}) {
    _checkOpen();
    if (_runCount == _runs.length) {
      _runs.add(MeshRun._(this, _runCount));
    }
    return _runs[_runCount++]
      .._reset(viewportClip(clip, _width, _height, _margin));
  }

  /// Adds an entry of [scene] to [run], unless it draws nothing in the run's
  /// clip.
  void _add(
    MeshRun run,
    VectorRasterizerScene scene,
    double a,
    double b,
    double c,
    double d,
    double tx,
    double ty,
    double g,
    double h,
    double w,
    double opacity,
    VectorRasterizerColorTransform? colorTransform,
  ) {
    _checkOpen();
    if (run._placed) {
      throw StateError('VectorRasterizerRun already placed');
    }
    if (scene is! MeshScene) {
      throw ArgumentError.value(
        scene,
        'scene',
        'Not a scene for the mesh renderer',
      );
    }
    if (scene._disposed) {
      throw StateError('VectorRasterizerScene disposed');
    }
    final buffers = scene._uploaded;
    if (!(opacity > 0) || buffers == null) {
      return;
    }
    final r = scene.bounds;
    // Empty bounds draw nothing, except a straight hairline's: its vertices
    // are its points, and the stroke shader widens them.
    if (r.isEmpty && !buffers.stroked) {
      return;
    }
    double minX;
    double minY;
    double maxX;
    double maxY;
    var wholeViewport = false;
    if (g == 0 && h == 0 && w == 1) {
      // The bounds' corners through the transform, in the viewport.
      final x0 = a * r.left + c * r.top + tx;
      final y0 = b * r.left + d * r.top + ty;
      final dxw = a * r.width;
      final dyw = b * r.width;
      final dxh = c * r.height;
      final dyh = d * r.height;
      minX = x0 + (dxw < 0 ? dxw : 0) + (dxh < 0 ? dxh : 0);
      maxX = x0 + (dxw > 0 ? dxw : 0) + (dxh > 0 ? dxh : 0);
      minY = y0 + (dyw < 0 ? dyw : 0) + (dyh < 0 ? dyh : 0);
      maxY = y0 + (dyw > 0 ? dyw : 0) + (dyh > 0 ? dyh : 0);
    } else {
      // Under a projection, the bounds are the projected corners' bounds if
      // all corners are in front of the eye. If only some are, the bounds are
      // the viewport. If none are, the entry is clipped away.
      minX = minY = double.infinity;
      maxX = maxY = double.negativeInfinity;
      var behind = 0;
      for (final (x, y) in [
        (r.left, r.top),
        (r.right, r.top),
        (r.left, r.bottom),
        (r.right, r.bottom),
      ]) {
        final q = g * x + h * y + w;
        if (!(q > 0)) {
          behind++;
          continue;
        }
        final px = (a * x + c * y + tx) / q;
        final py = (b * x + d * y + ty) / q;
        if (px < minX) {
          minX = px;
        }
        if (px > maxX) {
          maxX = px;
        }
        if (py < minY) {
          minY = py;
        }
        if (py > maxY) {
          maxY = py;
        }
      }
      if (behind == 4) {
        return;
      }
      wholeViewport = behind > 0;
    }
    // Bounds that overflow to infinity, as under a huge transform or with a
    // corner so close to the eye's plane that it projects to infinity, are
    // the viewport too.
    if (wholeViewport ||
        minX.isInfinite ||
        minY.isInfinite ||
        maxX.isInfinite ||
        maxY.isInfinite) {
      minX = minY = 0;
      maxX = _width.toDouble();
      maxY = _height.toDouble();
    }
    if (buffers.stroked) {
      minX -= _strokeReach;
      minY -= _strokeReach;
      maxX += _strokeReach;
      maxY += _strokeReach;
    }
    // Skip entries outside the clip, or with NaN bounds.
    final clip = run._clip;
    if (!(maxX > clip.left &&
        maxY > clip.top &&
        minX < clip.right &&
        minY < clip.bottom)) {
      return;
    }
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

    final i = _scenes.length;
    if (i == _opacities.length) {
      _ctms = Float64List(_ctms.length * 2)..setAll(0, _ctms);
      _opacities = Float32List(_opacities.length * 2)..setAll(0, _opacities);
    }
    _scenes.add(scene);
    _colorTransforms.add(colorTransform);
    _opacities[i] = opacity < 1 ? opacity : 1;
    _ctms
      ..[9 * i] = a
      ..[9 * i + 1] = b
      ..[9 * i + 2] = c
      ..[9 * i + 3] = d
      ..[9 * i + 4] = tx
      ..[9 * i + 5] = ty
      ..[9 * i + 6] = g
      ..[9 * i + 7] = h
      ..[9 * i + 8] = w;
    run._entries.add(i);
  }

  /// Places [run] in the next target of the frame's slot.
  ///
  /// The run covers its entries' bounds plus the margin, rounded out to whole
  /// pixels and clipped to the run's clip. Its target is the size of its
  /// page, which fits that area.
  void _place(MeshRun run) {
    run._placed = true;
    if (run._entries.isEmpty) {
      return;
    }
    final clip = run._clip;
    final lx = (run._lx.floor() - _margin).clamp(clip.left, clip.right);
    final ly = (run._ly.floor() - _margin).clamp(clip.top, clip.bottom);
    final ux = (run._ux.ceil() + _margin).clamp(clip.left, clip.right);
    final uy = (run._uy.ceil() + _margin).clamp(clip.top, clip.bottom);
    final w = ux - lx;
    final h = uy - ly;
    if (w <= 0 || h <= 0) {
      return;
    }
    final renderer = _renderer;
    final targets = renderer._targets[_slot];
    final index = _placed.length;
    if (index == targets.length) {
      targets.add(MeshTarget());
    }
    final target = run._target = targets[index];
    final (width: pageWidth, height: pageHeight) = renderer._sizes.fit(
      index,
      w,
      h,
    );
    renderer._gpu.fit(target, pageWidth, pageHeight);
    _needs.add((width: w, height: h));
    _placed.add(run);
    run
      .._x = lx
      .._y = ly
      ..parts = [
        VectorRasterizerRunPart(
          index,
          target.image!,
          ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
          ui.Rect.fromLTWH(
            lx.toDouble(),
            ly.toDouble(),
            w.toDouble(),
            h.toDouble(),
          ),
        ),
      ];
  }

  @override
  void render() {
    _checkOpen();
    _rendered = true;
    final renderer = _renderer;
    final gpu = renderer._gpu;
    final watch = Stopwatch()..start();
    for (final run in runs) {
      if (!run._placed) {
        _place(run);
      }
    }
    var count = 0;
    for (final run in _placed) {
      count += run._entries.length;
    }
    if (MeshGpu.instanceFloats * count > _records.length) {
      _records = Float32List(MeshGpu.instanceFloats * count * 2);
    }
    var k = 0;
    for (final run in _placed) {
      final texture = run._target!.texture!;
      pageSizes.add((width: texture.width, height: texture.height));
      for (final i in run._entries) {
        _write(k++, i, run._x.toDouble(), run._y.toDouble());
      }
    }
    cpuMicros = watch.elapsedMicroseconds;
    watch.reset();

    uploadMicros = encodeMicros = 0;
    if (count > 0) {
      gpu.beginFrame();
      final instances = renderer._instances[_slot];
      final buffer = gpu.upload(instances, _records, count);
      uploadMicros = watch.elapsedMicroseconds;
      watch.reset();
      // Consecutive entries that show the same scene make one draw. For an
      // opaque mesh, or a mesh with strips, the draw splits where entries
      // start or stop keeping the scene's alpha. Entries of an opaque mesh
      // that keep its alpha draw without blending. Entries of a mesh with
      // strips that keep its alpha draw the strips, which keep strokes at
      // their least width on screen. The other entries draw the strokes'
      // unions instead, as a strip would blend twice where it overlaps
      // itself. For a mesh with gradients, the draw also splits where entries
      // start or stop having a color transform, or where it changes. Only
      // draws of entries with a color transform get it as a uniform, which
      // each fragment reads.
      //
      // An opaque mesh without strips or gradients gives an unblended draw of
      // its own only to [_leastUnblended] or more consecutive entries that
      // keep its alpha, or to all of the scene's consecutive entries when
      // they all keep it. Shorter groups join the blended draw of the entries
      // around them. That looks the same, as blending an opaque color changes
      // nothing, and a draw costs more to encode than blending a few entries.
      var first = 0;
      for (final (r, run) in _placed.indexed) {
        gpu.beginPass(run._target!, buffer);
        final entries = run._entries;
        for (var j = 0; j < entries.length;) {
          final scene = _scenes[entries[j]];
          final buffers = scene._buffers;
          final opaque = buffers?.opaque ?? false;
          final strips = buffers?.stripIndices != null;
          final gradients = buffers?.gradients ?? false;
          final merges = opaque && !strips && !gradients;
          final splits = (opaque || strips) && !merges;
          final transformed = gradients && _colorTransforms[entries[j]] != null;
          var keeps = splits && _keepsAlpha(entries[j]);
          var n = 1;
          if (merges) {
            final kept = _keeping(entries, j, scene);
            keeps =
                kept >= _leastUnblended ||
                (kept > 0 &&
                    (j + kept == entries.length ||
                        !identical(_scenes[entries[j + kept]], scene)));
            if (keeps) {
              n = kept;
            } else {
              n = 0;
              while (j + n < entries.length &&
                  identical(_scenes[entries[j + n]], scene)) {
                final kept = _keeping(entries, j + n, scene);
                if (kept >= _leastUnblended) {
                  break;
                }
                n += kept > 0 ? kept : 1;
              }
            }
          }
          while (!merges &&
              j + n < entries.length &&
              identical(_scenes[entries[j + n]], scene) &&
              (!splits || _keepsAlpha(entries[j + n]) == keeps) &&
              (!gradients ||
                  (transformed
                      ? _sameRows(first + j, first + j + n)
                      : _colorTransforms[entries[j + n]] == null))) {
            n++;
          }
          if (buffers != null) {
            final o = MeshGpu.instanceFloats * (first + j) + 12;
            gpu.draw(
              buffers,
              first + j,
              n,
              blend: !(opaque && keeps),
              strips: strips && keeps,
              colorTransform: transformed
                  ? Float32List.sublistView(_records, o, o + 16)
                  : null,
            );
          }
          j += n;
        }
        first += entries.length;
        gpu.endPass(instances, last: r == _placed.length - 1);
      }
      encodeMicros = watch.elapsedMicroseconds;
    }
    renderer._endFrame(_width, _height, _needs);
    if (renderer._trimPending) {
      renderer._trimPending = false;
      renderer.trimAtlas();
    }
  }

  /// Writes entry [i]'s instance record at index [k], with its transform moved
  /// from the viewport to its run's target at [ox], [oy].
  ///
  /// x - ox is ((a - ox g) x + (c - ox h) y + tx - ox w) divided by the
  /// third row, g x + h y + w, and likewise for y.
  void _write(int k, int i, double ox, double oy) {
    final o = MeshGpu.instanceFloats * k;
    final t = 9 * i;
    final r = _records;
    final m = _ctms;
    final g = m[t + 6];
    final h = m[t + 7];
    final w = m[t + 8];
    r
      ..[o] = m[t] - ox * g
      ..[o + 1] = m[t + 2] - ox * h
      ..[o + 2] = m[t + 4] - ox * w
      ..[o + 4] = m[t + 1] - oy * g
      ..[o + 5] = m[t + 3] - oy * h
      ..[o + 6] = m[t + 5] - oy * w
      ..[o + 8] = g
      ..[o + 9] = h
      ..[o + 10] = w;
    final s = _opacities[i];
    final c = _colorTransforms[i]?.values;
    for (var j = 0; j < 16; j++) {
      r[o + 12 + j] = (c == null ? (j % 5 == 0 ? 1.0 : 0.0) : c[j]) * s;
    }
  }

  /// Returns whether the instance records at [a] and [b] have the same color
  /// transform rows, scaled by their opacity.
  bool _sameRows(int a, int b) {
    final r = _records;
    final i = MeshGpu.instanceFloats * a + 12;
    final k = MeshGpu.instanceFloats * b + 12;
    for (var j = 0; j < 16; j++) {
      if (r[i + j] != r[k + j]) {
        return false;
      }
    }
    return true;
  }

  /// The fewest consecutive entries of an opaque mesh without strips or
  /// gradients that keep its alpha and get an unblended draw of their own,
  /// when other entries of the scene around them don't keep it.
  static const _leastUnblended = 8;

  /// Returns how many consecutive entries of [entries], from [j] on, show
  /// [scene] and keep its alpha.
  int _keeping(List<int> entries, int j, MeshScene scene) {
    var n = 0;
    while (j + n < entries.length &&
        identical(_scenes[entries[j + n]], scene) &&
        _keepsAlpha(entries[j + n])) {
      n++;
    }
    return n;
  }

  /// Returns whether entry [i] keeps its scene's alpha: its opacity is 1, and
  /// its color transform's alpha row, if any, is 0, 0, 0, 1.
  bool _keepsAlpha(int i) {
    final c = _colorTransforms[i]?.values;
    return _opacities[i] == 1 &&
        (c == null || (c[12] == 0 && c[13] == 0 && c[14] == 0 && c[15] == 1));
  }

  /// Whether the frame has begun and isn't rendered yet.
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
}

/// A mesh renderer's run, drawn as an image from its target.
class MeshRun._(final MeshFrame _frame, @override final int index)
    extends ImageRun {
  @override
  bool get rendererDisposed => _frame._renderer._disposed;

  // The run's entries and their bounds in the viewport, and the pixels its
  // clip leaves it, margin included. After it's placed, its target and its
  // position in the viewport.
  final List<int> _entries = [];
  double _lx = double.infinity;
  double _ly = double.infinity;
  double _ux = double.negativeInfinity;
  double _uy = double.negativeInfinity;
  PixelRect _clip = (left: 0, top: 0, right: 0, bottom: 0);
  MeshTarget? _target;
  int _x = 0;
  int _y = 0;
  bool _placed = false;

  @override
  List<VectorRasterizerRunPart> parts = const [];

  @override
  bool get isEmpty => _placed ? parts.isEmpty : _entries.isEmpty;

  void _reset(PixelRect clip) {
    _clip = clip;
    _entries.clear();
    _lx = _ly = double.infinity;
    _ux = _uy = double.negativeInfinity;
    _target = null;
    _placed = false;
    parts = const [];
  }

  @override
  void place() {
    _frame._checkOpen();
    if (!_placed) {
      _frame._place(this);
    }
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
  }) => _frame._add(
    this,
    scene,
    a,
    b,
    c,
    d,
    tx,
    ty,
    0,
    0,
    1,
    opacity,
    colorTransform,
  );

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
  }) => _frame._add(
    this,
    scene,
    a,
    b,
    c,
    d,
    tx,
    ty,
    g,
    h,
    i,
    opacity,
    colorTransform,
  );
}
