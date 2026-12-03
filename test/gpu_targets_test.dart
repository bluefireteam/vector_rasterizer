// Checks how the GPU renderer pairs its targets with the shared depth
// texture, in flutter_tester on macOS. From this package's folder:
//   flutter test --enable-impeller --enable-flutter-gpu \
//     test/gpu_targets_test.dart
//
// Impeller's Vulkan backend caches a framebuffer on a pass's color texture,
// and reuses it whatever depth texture the pass has. So a target must not
// keep its texture once the depth texture it rendered with is replaced, or
// its passes would use the old depth texture after it's freed.

import 'package:flutter_gpu/gpu.dart' as gpu;
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_rasterizer/src/gpu_renderer.dart';
import 'package:vector_rasterizer/vector_rasterizer.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a slot gets a new target after another slot replaces the depth '
      'texture', () async {
    final support = VectorRasterizer.of(VectorRasterizerBackend.gpu).support;
    if (support != VectorRasterizerSupport.supported) {
      markTestSkipped('support ${support.name}');
      return;
    }
    // This package's own tests have its assets without the packages/ prefix.
    final library = await gpu.ShaderLibrary.fromAsset(
      VectorRasterizer.shaderBundle.replaceFirst(
        'packages/vector_rasterizer/',
        '',
      ),
    );
    final renderer = GpuRenderer(library!);
    final a = RenderTargets();
    final b = RenderTargets();
    final shared = SharedTargets();
    final first = renderer.target(a, shared, 64, 64);
    expect(renderer.target(a, shared, 64, 64), same(first));
    renderer.target(b, shared, 128, 128);
    final again = renderer.target(a, shared, 64, 64);
    expect(again, isNot(same(first)));
    expect(renderer.target(a, shared, 64, 64), same(again));
  });
}
