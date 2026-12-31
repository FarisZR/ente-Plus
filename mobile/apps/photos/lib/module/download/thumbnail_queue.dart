import 'dart:async';
import 'dart:collection';

/// Limit the entire download/decrypt/decode pipeline, including the work that
/// follows the HTTP response. Pending tiles can be removed before they start.
class ThumbnailQueue<T extends Object> {
  final int maxActive;
  final Future<void> Function(T) run;
  final _pending = LinkedHashSet<T>.identity();
  int _active = 0;

  ThumbnailQueue(this.maxActive, this.run) : assert(maxActive > 0);

  void add(T item) {
    _pending.add(item);
    _pump();
  }

  void remove(T item) => _pending.remove(item);

  void _pump() {
    while (_active < maxActive && _pending.isNotEmpty) {
      final item = _pending.first;
      _pending.remove(item);
      _active++;
      unawaited(
        Future.sync(() => run(item)).whenComplete(() {
          _active--;
          _pump();
        }),
      );
    }
  }
}
