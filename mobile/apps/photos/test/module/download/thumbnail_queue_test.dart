import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:photos/module/download/thumbnail_queue.dart';

void main() {
  test(
    'bounds active work, drops offscreen requests and resumes in order',
    () async {
      final active = <int, Completer<void>>{};
      final started = <int>[];
      final queue = ThumbnailQueue<int>(2, (i) async {
        started.add(i);
        final request = active[i] = Completer<void>();
        await request.future;
        active.remove(i);
      });
      for (var i = 0; i < 6; i++) {
        queue.add(i);
      }
      queue.remove(2);
      queue.remove(4);
      expect(started, [0, 1]);
      active[1]!.complete();
      await Future<void>.delayed(Duration.zero);
      expect(started, [0, 1, 3]);
      active[0]!.complete();
      await Future<void>.delayed(Duration.zero);
      expect(started, [0, 1, 3, 5]);
      active[3]!.complete();
      active[5]!.complete();
      await Future<void>.delayed(Duration.zero);
      expect(active, isEmpty);
    },
  );
}
