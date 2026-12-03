// Checks how the canvas renderer's frame reuses its runs. From this package's
// folder:
//   flutter test test/canvas_frame_test.dart
//
// The frame keeps its runs from frame to frame. Once a frame renders, the runs
// it didn't use hold no scenes, so they don't keep scenes that the app has
// disposed of alive.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vector_rasterizer/src/canvas_renderer.dart';

void main() {
  test("a frame's unused runs let go of earlier frames' scenes", () {
    final scene = CanvasScene(
      Uint8List.fromList(
        utf8.encode(
          '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10">'
          '<rect width="10" height="10" fill="red"/></svg>',
        ),
      ),
    );
    final renderer = CanvasRenderer(1);
    CanvasFrame frame(int runs) {
      final frame = renderer.beginFrame(100, 100);
      for (var i = 0; i < runs; i++) {
        frame.addRun()
          ..add(scene, 1, 0, 0, 1, 0, 0)
          ..add(scene, 1, 0, 0, 1, 20, 0);
      }
      return frame;
    }

    expect((frame(3)..render()).debugHeldScenes, 6);
    // A frame abandoned before it renders.
    frame(4);
    final last = frame(1);
    expect(last.debugHeldScenes, greaterThan(2));
    last.render();
    expect(last.debugHeldScenes, 2);
    expect(last.runs.single.isEmpty, isFalse);
  });
}
