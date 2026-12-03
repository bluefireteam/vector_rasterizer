# vector_rasterizer example

A minimal app that draws an SVG with vector_rasterizer, fitted to the window.

The repository keeps no platform folders, so make them first, such as `flutter create
--platforms=macos .`, and turn on Flutter GPU in them as the package's
[App setup](../README.md#app-setup) says: on iOS and macOS, `FLTEnableFlutterGPU` in `Info.plist`.
Without it, vector_rasterizer draws with its canvas renderer.

In debug and profile builds, `flutter run --enable-flutter-gpu` turns it on instead:

```sh
flutter create --platforms=macos .
flutter run -d macos --enable-flutter-gpu
```

`assets/flame.svg` comes from [flame_extended_svg](https://github.com/adario/flame_extended_svg),
under the MIT license.
