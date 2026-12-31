import 'dart:typed_data';

import 'package:photos/core/cache/lru_map.dart';
import 'package:photos/core/constants.dart';
import 'package:photos/models/file/file.dart';

enum _Source { local, remote, generated }

typedef _Key = (_Source, Object?, int);

class ThumbnailInMemoryLruCache {
  static final LRUMap<_Key, Uint8List> _map = LRUMap(1000);

  // Local Android MediaStore IDs and Ente file IDs can have identical digits.
  // Keep the ID domains separate, without converting IDs and sizes to strings.
  static _Key _key(EnteFile file, int size) {
    if (file.localID != null) return (_Source.local, file.localID, size);
    if (file.uploadedFileID != null) {
      return (_Source.remote, file.uploadedFileID, size);
    }
    return (_Source.generated, file.generatedID, size);
  }

  static Uint8List? get(EnteFile file, [int? size]) =>
      _map.get(_key(file, size ?? thumbnailLargeSize));

  static void put(EnteFile file, Uint8List? imageData, [int? size]) {
    if (imageData == null || imageData.isEmpty) return;
    _map.put(_key(file, size ?? thumbnailLargeSize), imageData);
  }

  static void clearCache(EnteFile file) {
    _map.remove(_key(file, thumbnailLargeSize));
    _map.remove(_key(file, thumbnailSmallSize));
  }

  static void clearAll() {
    _map.clear();
  }
}
