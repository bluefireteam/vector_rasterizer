# vector_rasterizer

Renders SVGs (and scenes of `dart:ui` paths) on the GPU where it can, with three renderers behind one API:

| Renderer | Where it draws | Made for |
|---|---|---|
| **GPU** (atlas) | With Flutter GPU, on Impeller's Metal, Vulkan and OpenGL ES backends | Any SVG at any size, with exact antialiasing |
| **Mesh** | Wherever the GPU renderer does | Games: each SVG is imported once into triangles that stay on the GPU |
| **Canvas** | Everywhere else: on Skia and on the web | The fallback, drawing paths with `Canvas.drawPath` |

Each frame holds runs: groups of scenes, each with its own transform, drawn as one unit at one place in the app's paint
order. So vector content keeps its z-order among sprites, text and widgets.

`VectorRasterizer.backend` is the GPU renderer where `VectorRasterizer.support` is `supported`, and the canvas renderer
otherwise, or when the app sets `VectorRasterizer.forceCanvas`. `VectorRasterizer.of(VectorRasterizerBackend.mesh)` does
the same for the mesh renderer.

For Flame games, the flame_vector_rasterizer package draws components with these renderers.

## Platforms

| Platform | GPU renderers | Setup |
|---|---|---|
| iOS, macOS | Metal | `FLTEnableFlutterGPU` in `Info.plist` |
| Android (API 24+) | Vulkan or OpenGL ES, on 64-bit devices with Impeller | None |
| Linux | OpenGL ES | Flutter GPU on in the runner |
| Windows | OpenGL ES, through ANGLE on Direct3D 11 | Flutter GPU on in the runner |
| Web | None: the canvas renderer draws | None |

Tested with [rasterizer_flutter](https://github.com/adario/rasterizer_flutter)'s golden and integration tests, where
this package was developed: on macOS (M1), an iPhone 11 Pro and the iOS Simulator, the Android Emulator (Vulkan, OpenGL
ES and Skia), Linux arm64 on Mesa's llvmpipe, and the web (CanvasKit and skwasm). Not tested yet: Windows, physical
Android devices, other Apple GPUs, and Linux on a hardware GPU.

## App setup

- **iOS and macOS:** turn on Flutter GPU in the app's `Info.plist`, as a plugin can't:

  ```xml
  <key>FLTEnableFlutterGPU</key>
  <true/>
  ```

- **Android:** this package's manifest turns on Flutter GPU. The canvas renderer draws on 32-bit devices, which get no
  native code, and below API 29, where Flutter renders with Skia. Impeller picks Vulkan where it can, and OpenGL ES
  otherwise, such as on emulators and older GPUs.

  In debug and profile builds, the app's manifest can ask for a backend inside `<application>`, such as Vulkan to test
  on the emulator. Release builds ignore it. Leave it out of builds that run below API 29: there it forces Impeller,
  which can't start, and the app crashes at launch.

  ```xml
  <meta-data android:name="io.flutter.embedding.android.ImpellerBackend" android:value="vulkan" />
  ```

- **Linux:** turn on Flutter GPU in `linux/runner/my_application.cc`, where the runner creates its project. Unlike the
  `FLUTTER_ENGINE_SWITCHES` environment variable, this works in release builds too:

  ```c
  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_enable_flutter_gpu(project, TRUE);
  ```

  The core links to the system's libstdc++, so build the app on the oldest distribution it supports.

- **Windows:** turn on Flutter GPU in `windows/runner/main.cpp`, where the runner creates its project:

  ```cpp
  flutter::DartProject project(L"data");
  project.set_enable_flutter_gpu(true);
  ```

  The build hook builds the core with MSVC, which Flutter's
  [Windows setup](https://docs.flutter.dev/platform-integration/windows/setup) installs.

- **Web:** nothing to set up.

## Use

```dart
final renderer = await VectorRasterizerRenderer.create(slots: 2);   // for VectorRasterizer.backend: gpu or canvas
final coin = VectorRasterizerScene.fromSvg(bytes);       // parsed for the same backend; shared by any number of entries

// Once per frame, in device pixels, y down
final frame = renderer.beginFrame(widthPx, heightPx);
final background = frame.addRun()..add(coin, a, b, c, d, tx, ty)..add(coin, a2, b2, c2, d2, tx2, ty2);
final foreground = frame.addRun()..addMatrix(coin, matrix);
frame.render();                                    // one render and GPU submit per atlas page

// While painting, in order, with sprites in between
background.draw(canvas, scale: devicePixelRatio);
foreground.draw(canvas, scale: devicePixelRatio);
```

- **Entries:** an entry's transform maps its SVG's coordinates, y down, to the viewport's device pixels. Entries in a
  run overlap in the order they were added.
- **Backends:** a scene is parsed for one backend, and only that backend's renderers can draw it. `fromSvg` and `create`
  default to `VectorRasterizer.backend`. Both take a `backend`, or a `gpu`: `VectorRasterizerBackend.gpu` by default, or
  `VectorRasterizerBackend.mesh`, either of them where it's supported and the canvas renderer elsewhere. A mesh scene
  needs a `maxSize` ([The mesh renderer](#the-mesh-renderer)).
- **Opacity:** `add` and `addMatrix` take an `opacity`, which scales the alpha of each of the entry's paths, so the
  SVG's overlapping paths show through each other. Entries with different opacities share a run.
- **Color transforms:** `add` and `addMatrix` also take a `colorTransform`, a color filter on each of the entry's paths.
  It draws as a layer with that filter would, but entries with different transforms share a run.
  - `VectorRasterizerColorTransform.mode(color, mode)` makes one from the modes `srcATop` (a tint), `dst` and `clear`.
    `.matrix(values)` makes one from a matrix that keeps alpha: greyscale, sepia, hue rotations, saturation and offsets.
    Both return null for other filters: put those on `draw`'s paint, with a run for each filter.
  - `VectorRasterizerColorTransform.of(filter)` finds the transform that made a filter.
  - Matrices are clamped per path rather than per pixel, so they can differ slightly from a layer where translucent
    paths overlap. Tints are exact.
- **Paints:** `draw(canvas, paint: …)` applies the paint to the run as a whole, as to an image.
- **Slots:** a frame's images stay valid until `slots` frames later. The default, 2, is enough for Flutter's pipeline.
  An app that captures frames after drawing them, such as with `RepaintBoundary.toImage`, needs 3.
- **Draw every frame:** a GPU run draws the atlas textures without copying them, so draw the runs again in each frame.
  A picture or layer that the app or Flutter keeps without repainting would show other runs' pixels later.
- **Atlas memory:** the GPU renderer packs each run's entries into rectangles of the atlas, on pages up to 8192 px a
  side, or 4096 on OpenGL ES. Pages grow at once, and shrink to what the last 120 frames needed. With 2 slots, they take
  about 17 bytes a pixel, or 12 on the tiled GPUs of Apple's and most mobile devices. `renderer.atlasBytes` reports it,
  and `renderer.trimAtlas()` shrinks pages to the last frame's needs, such as after a level change.
- **Disposing:** don't dispose of a scene between `add` and `render`, nor before drawing a canvas run that draws it.
- **Perspective:** `VectorRasterizerRun.addProjective(scene, a, b, c, d, tx, ty, g, h, i)` adds an entry under a
  perspective, as `addMatrix` does with a `Matrix4`'s w row. The mesh and canvas renderers draw it exactly. The GPU
  renderer only takes a constant w, with g and h 0, and throws an `ArgumentError` otherwise.
- **Rectangles:** a scene's `viewBox` is the SVG's own rectangle: its viewBox, or else its width and height. `bounds`
  are its paths' bounds. `rect` is the rectangle to fit it by: its `viewBox`, or its `bounds` for an SVG with neither.
- **Drawing a scene directly:** `scene.drawPaths(canvas)` draws a canvas scene into any canvas, with no frame or
  renderer.
- **Outlines:** `SvgOutline.fromSvg(bytes)` gives an SVG's paths as one `dart:ui` `Path`, in the SVG's coordinates, such
  as for hitboxes.

### Drawing while painting

To draw runs before the frame has rendered, place each run as it ends, and render the frame before Flutter rasterizes
the painting:

```dart
final frame = renderer.beginFrame(widthPx, heightPx);
final run = frame.addRun()..add(coin, a, b, c, d, tx, ty);
run.place();                                       // its rectangles in the atlas are set now
run.draw(canvas, scale: devicePixelRatio);
// ... more runs, each placed as it ends
frame.render();                                    // before Flutter rasterizes the picture
```

`VectorRasterizerCanvas` does this for a whole painting. It wraps a canvas for one frame: consecutive `drawScene` calls
make up a run, and anything else is drawn straight into the wrapped canvas. A run ends when anything else is drawn, the
clip changes, or a scene is drawn with another paint. Transforms don't end runs.

```dart
final frame = renderer.beginFrame(widthPx, heightPx);
rasterizerCanvas.begin(canvas, frame, devicePixelRatio);
rasterizerCanvas.drawScene(coin, 1, 0, 0, 1, x, y);
rasterizerCanvas.drawRect(rect, paint);            // ends the run
rasterizerCanvas.drawScene(coin, 1, 0, 0, 1, x2, y2);
rasterizerCanvas.end();
frame.render();
```

## Paths

A scene can also be made of `dart:ui` paths, each with its paint, in paint order, such as shapes built in code. It's
drawn as an SVG's scene is:

```dart
final star = VectorRasterizerScene.fromPaths([
  (path: path, paint: Paint()..color = const Color(0xffffc107)),
  (path: path, paint: Paint()..color = const Color(0xffff6f00)..style = PaintingStyle.stroke..strokeWidth = 4),
], maxSize: 128 * devicePixelRatio);
```

- **As SVG draws them:** fills use the path's `fillType`, with open contours closed. Strokes use the paint's width, cap,
  join and miter limit. The scene's `viewBox` is the paths' bounds without their strokes.
- **Imported once:** the GPU renderers flatten the paths into polylines, to within 1/4 of a device pixel when the
  `viewBox`'s longer side spans `maxSize` device pixels. So `fromPaths` needs `maxSize` for every renderer, and the
  paths must not change afterwards.
- **Paints:** `VectorRasterizerScene.canDraw(paint)` says whether the GPU renderers can draw a paint: a fill, or a
  stroke of positive width, in an sRGB color, with `BlendMode.srcOver` and antialiasing, and no shader, filter or
  `invertColors`. `fromPaths` throws for any other paint (whatever the backend), so a scene draws the same with each.
- **Glow:** `fromPaths(glow: VectorRasterizerGlow(radius))` gives each path a neon tube's glow: a halo that fades out
  from its edge, and a near-white core along each stroke. `VectorRasterizerGlow.widths` measures the radius in line
  widths. Only the mesh renderer draws it.
- **Polygons:** `VectorRasterizerScene.fromPolygons` makes a scene of `VectorRasterizerPolygons`, shapes of straight
  edges that the GPU renderers don't need to flatten, filled with the non-zero rule. Use them for shapes that change
  often, such as every frame. With `separate: true`, the mesh renderer fills each polygon on its own rather than their
  union, which is much faster for many polygons, but overlaps show through translucent colors.

## OpenGL ES

The GPU renderers draw on Impeller's OpenGL ES backend too. An app can turn them off there, before it parses scenes or
creates renderers, so that the canvas renderer draws instead, and `VectorRasterizer.support` is `openGles`:

```dart
void main() {
  VectorRasterizer.allowOpenGles = false;    // does nothing off OpenGL ES
  runApp(const MyApp());
}
```

- **Shaders compile up front:** creating a renderer compiles all its pipelines, so its first frames don't stall. That
  takes from tens of milliseconds to about a second, so show a loader until `VectorRasterizerRenderer.create` completes.
  If it takes longer than `VectorRasterizer.warmUpTimeout`, 5 s by default, `create` makes the canvas renderer instead.
  Create scenes after the renderer, so that they're parsed for the renderer actually made.
- **Format probe:** the first GPU renderer checks that the driver renders its coverage format correctly, and switches
  format if not, so the first frames may be wrong. `VectorRasterizer.supportDetail` reports what it found.
- **No other checks:** a driver that draws wrongly draws wrongly, and one that crashes crashes the app. The GPU
  renderers have only drawn on the Android Emulator and on Mesa's llvmpipe.
- **Textures:** where Flutter GPU can't create a texture 4096 px wide, support is
  `VectorRasterizerSupport.smallTextures`, and the canvas renderer draws.

## The mesh renderer

`VectorRasterizerBackend.mesh` is for games and other apps whose SVGs keep their shapes once loaded, and move each
frame:

```dart
final renderer = await VectorRasterizerRenderer.create(gpu: VectorRasterizerBackend.mesh);
final coin = VectorRasterizerScene.fromSvg(bytes, gpu: VectorRasterizerBackend.mesh, maxSize: 256 * devicePixelRatio);
```

- **Import:** each scene is triangulated once, fills and strokes, with SVG's joins, caps, miter limits and dashes. Its
  triangles stay on the GPU until the app disposes of the scene. Each frame then only writes its entries' transforms,
  and renders each run into its own image.
- **`maxSize`** is the largest size, in device pixels, at which the SVG's longer side is drawn, such as its size at the
  largest zoom times the device pixel ratio. Drawn larger, curves show their segments. Drawn much smaller, the GPU still
  pays for every triangle.
- **Samples:** `VectorRasterizerRenderer.create(meshSamples:)`, 4 by default, antialiases with MSAA where Flutter GPU
  supports it. 1 draws aliased edges, for less GPU time.
- **Differences from the GPU renderer:**
  - Antialiasing is 4× MSAA rather than exact coverage, so a few edge pixels differ.
  - Strokes thinner than a pixel on screen are widened to about half a pixel, or a pixel when aliased, so that they
    don't break into dots.
  - `bounds` are its triangles', so they're tighter. Fit scenes by `viewBox` to place them the same with each renderer.
  - Strokes follow SVG exactly. The GPU renderer draws bevel joins as miters, ignores `stroke-miterlimit`, and blends a
    translucent stroke twice where it overlaps itself.
- **Not drawn by either GPU renderer:** clip paths, which no renderer applies, and zero-length subpaths' caps (dots).

## The canvas renderer

Where the GPU renderer isn't supported, `VectorRasterizer.backend` is `canvas`. `VectorRasterizer.forceCanvas = true`
picks it everywhere, for scenes and renderers created afterwards without a `backend`.

- **Parsing:** [vector_graphics_compiler](https://pub.dev/packages/vector_graphics_compiler) parses SVGs in Dart, so it
  works on the web too, with the same `viewBox`, `bounds` and coordinates as the core's.
- **Drawing:** a run draws its entries when it's drawn, clipped to the viewport, skipping those outside it. There's no
  atlas and nothing to render: a frame's timings are 0, and a run has no `parts`. Draw a canvas run before the next
  `beginFrame`. Each scene is recorded once as a `Picture`, which takes less UI time than drawing its paths
  (`VectorRasterizer.canvasPictures`).
- **What it draws:** filled and stroked paths, with caps, joins, miter limits and dashes, even-odd fills, and linear
  and radial gradients, as the core does. It skips clips, masks, patterns, text and images.
- **Differences from the GPU renderer:**
  - Antialiasing is Impeller's, so edge pixels differ.
  - It always draws curves as curves: `curves: false` only applies to the GPU renderer.
  - Sharp miter joins follow SVG, where the core's differ.
  - vector_graphics_compiler keeps the color bands of rotated `objectBoundingBox` gradients perpendicular on non-square
    shapes, where SVG tilts them, and reads `skewX` and `skewY` angles as radians.
  - On iOS, Impeller draws only the inner half of a stroked rectangle whose horizontal or vertical linear gradient ends
    on the rectangle's bounds.
  - On the web, CanvasKit gives `Path.combine`'s result a nonzero fill type: set it back to `PathFillType.evenOdd`.

## Design

[DESIGN.md](DESIGN.md) explains why the package is built as it is, with its measurements and the repository's layout.
[UPSTREAM.md](UPSTREAM.md) lists how its core differs from [Rasterizer](https://github.com/mindbrix/Rasterizer)'s.

## Licences

MIT, © 2026 Dario Accornero (`LICENSE`).

- `src/core/`, `src/ra_frame.hpp`, `shaders/` and `lib/src/gpu_renderer.dart` are copied or ported from
  [Rasterizer](https://github.com/mindbrix/Rasterizer), MIT, © 2025 Nigel Timothy Barber. The core includes NanoSVG
  (zlib) and xxHash (BSD 2-clause).
- `src/libtess2/` is libtess2, under the SGI Free Software License B, version 2.0.
- `lib/src/paths/path_contours.dart` copies [Flame](https://github.com/flame-engine/flame)'s contour sampler, and
  `lib/src/svg_paths/` is based on `SvgPaths`, which this package's author wrote for flame_svg and Flame didn't merge:
  MIT, © 2021 Blue Fire.

`LICENSE` includes all these licences. Three of the SVGs in `test/svgs/` are CC0 1.0 (`test/svgs/README.md`).
`THIRD_PARTY_NOTICES.md` has the notices.
