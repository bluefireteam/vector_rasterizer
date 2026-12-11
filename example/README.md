# vector_rasterizer example

A minimal app that draws an SVG with vector_rasterizer, fitted to the window.

The repository keeps no platform folders, so make them first with `flutter create`, then turn on
Flutter GPU in them as the package's [App setup](../README.md#app-setup) says. Without it,
vector_rasterizer draws with its canvas renderer. On macOS:

```sh
flutter create --platforms=macos .
plutil -replace FLTEnableFlutterGPU -bool true macos/Runner/Info.plist
flutter run -d macos
```

On iOS, the same `plutil` command turns it on in `ios/Runner/Info.plist`. In debug and profile
builds, `flutter run --enable-flutter-gpu` also turns it on without the key, but release builds
need it.

`assets/flame.svg` comes from [flame_extended_svg](https://github.com/adario/flame_extended_svg),
under the MIT license.
