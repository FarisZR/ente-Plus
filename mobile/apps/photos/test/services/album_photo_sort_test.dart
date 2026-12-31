import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:photos/db/device_files_db.dart';
import 'package:photos/db/files_db.dart';
import 'package:photos/models/api/collection/user.dart';
import 'package:photos/models/collection/collection.dart';
import 'package:photos/models/file/file.dart';
import 'package:photos/models/file/file_type.dart';
import 'package:photos/services/collections_service.dart';
import 'package:photos/settings/local_settings.dart';
import 'package:photos/src/rust/frb_generated.dart';
import 'package:photos/utils/device_collection_sort_util.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final files = FilesDB.instance;
  late Directory directory;
  late PathProviderPlatform previousPaths;
  late LocalSettings settings;

  setUpAll(() async {
    EntePhotosRust.initMock(api: _PhotosRustApi());
    directory = await Directory.systemTemp.createTemp('album_photo_sort_');
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(directory.path);
    await files.insertMultiple([
      _file(1, 100, 100),
      _file(2, 100, 500),
      _file(3, 200, 300),
      _file(4, 300, 300),
    ]);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    settings = LocalSettings(await SharedPreferences.getInstance());
  });

  tearDownAll(() async {
    await (await files.sqliteAsyncDB).close();
    PathProviderPlatform.instance = previousPaths;
    await directory.delete(recursive: true);
  });

  test(
    'default sorts by newest capture, including ties and empty albums',
    () async {
      final albums = [
        _album(200, 'B', 3000),
        _album(100, 'Z', 1000),
        _album(300, 'A', 2000),
        _album(400, 'Empty', 4000),
      ];
      Future<void> sort() =>
          CollectionsService.instance.sortCollectionsByAlbumPreferences(
            albums,
            sortKey: settings.albumSortKey(),
            sortDirection: settings.albumSortDirection(),
          );
      await sort();
      expect(albums.map((a) => a.id), [100, 300, 200, 400]);

      await settings.setAlbumSortDirection(AlbumSortDirection.descending);
      await sort();
      expect(albums.map((a) => a.id), [400, 200, 300, 100]);
      await settings.setAlbumSortKey(AlbumSortKey.lastUpdated);
      await settings.setAlbumSortDirection(AlbumSortDirection.ascending);
      settings = LocalSettings(await SharedPreferences.getInstance());
      await sort();
      expect(albums.map((a) => a.id), [400, 200, 300, 100]);
      await settings.setAlbumSortKey(AlbumSortKey.albumName);
      await sort();
      expect(albums.map((a) => a.id), [300, 200, 400, 100]);
    },
  );

  test(
    'device albums use all captures, independent of modified time and cover',
    () async {
      final db = await files.sqliteAsyncDB;
      await db.executeBatch(
        'INSERT INTO device_collections(id,name,cover_id,modified_at) VALUES (?,?,?,?)',
        [
          ['z', 'Z', '1', 1000],
          ['a', 'A', '3', 3000],
        ],
      );
      await files.insertPathIDToLocalIDMapping({
        'z': {'1', '2'},
        'a': {'3'},
      });
      final albums = await files.getDeviceCollections(
        includeCoverThumbnail: true,
        includeNewestPhotoTime: true,
      );
      sortDeviceCollections(
        albums,
        settings.albumSortKey(),
        settings.albumSortDirection(),
      );
      expect(albums.map((a) => a.id), ['z', 'a']);
      expect(albums.first.thumbnail!.creationTime, 100);
      expect(albums.first.newestPhotoTime, 500);
      sortDeviceCollections(
        albums,
        AlbumSortKey.lastUpdated,
        AlbumSortDirection.ascending,
      );
      expect(albums.map((a) => a.id), ['a', 'z']);
    },
  );
}

Collection _album(int id, String name, int edited) => Collection(
  id,
  User(id: 1, email: 'test@example.org'),
  null,
  null,
  name,
  null,
  null,
  CollectionType.album,
  CollectionAttributes(),
  [],
  [],
  edited,
);

EnteFile _file(int id, int album, int captured) => EnteFile()
  ..localID = id.toString()
  ..uploadedFileID = id
  ..ownerID = 1
  ..collectionID = album
  ..title = 'photo-$id.jpg'
  ..fileType = FileType.image
  ..creationTime = captured
  ..modificationTime = 5000 - captured;

class _PhotosRustApi extends Fake implements EntePhotosRustApi {
  @override
  int crateApiMetadataApiPhotoLocalTime({
    required int creationTime,
    String? localDateTime,
    required int utcOffsetSeconds,
  }) => creationTime;
}

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;
}
