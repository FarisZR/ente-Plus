import "dart:async";
import "dart:convert";
import "dart:io";

import "package:dio/dio.dart";
import "package:ente_components/ente_components.dart";
import "package:ente_strings/ente_strings.dart";
import "package:flutter/services.dart";
import "package:flutter_secure_storage/flutter_secure_storage.dart";
import "package:flutter_test/flutter_test.dart";
import "package:material_ui/material_ui.dart";
import "package:package_info_plus/package_info_plus.dart";
import "package:path_provider_platform_interface/path_provider_platform_interface.dart";
import "package:photo_manager/photo_manager.dart" show AssetEntity;
import "package:photos/core/cache/thumbnail_in_memory_cache.dart";
import "package:photos/core/configuration.dart";
import "package:photos/core/errors.dart";
import "package:photos/core/network/network.dart";
import "package:photos/db/files_db.dart";
import "package:photos/ente_theme_data.dart";
import "package:photos/models/file/file.dart";
import "package:photos/models/file/file_type.dart";
import "package:photos/models/file_load_result.dart";
import "package:photos/models/selected_files.dart";
import "package:photos/module/download/thumbnail.dart";
import "package:photos/service_locator.dart";
import "package:photos/services/favorites_service.dart";
import "package:photos/settings/local_settings.dart";
import "package:photos/src/rust/frb_generated.dart";
import "package:photos/ui/home/home_gallery_widget.dart";
import "package:photos/ui/settings/backup/backup_settings_screen.dart";
import "package:photos/ui/settings/gallery_settings_screen.dart";
import "package:photos/ui/settings/hide_raw_photos_setting.dart";
import "package:photos/ui/settings/hide_shared_items_setting.dart";
import "package:photos/ui/settings/search/settings_search_registry.dart";
import "package:photos/ui/viewer/file/thumbnail_widget.dart";
import "package:photos/ui/viewer/gallery/component/group/type.dart";
import "package:photos/ui/viewer/gallery/gallery.dart";
import "package:photos/ui/viewer/gallery/layout_settings.dart";
import "package:photos/ui/viewer/gallery/state/gallery_boundaries_provider.dart";
import "package:photos/ui/viewer/gallery/state/gallery_files_inherited_widget.dart";
import "package:shared_preferences/shared_preferences.dart";

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late PathProviderPlatform previousPathProvider;
  late _HeldThumbnailDownloads downloads;
  late Dio serviceDio;
  var filesDBOpened = false;
  const userAgentChannel = MethodChannel("ua_client_hints");

  setUpAll(() async {
    EntePhotosRust.initMock(api: _PhotosRustApi());
    directory = await Directory.systemTemp.createTemp("gallery_thumbnails_");
    previousPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(directory.path);
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({
      "remote_flags": '{"disableCFWorker":true}',
      "ls.internal_user_disabled": true,
    });
    final preferences = await SharedPreferences.getInstance();
    final info = PackageInfo(
      appName: "Photos",
      packageName: "photos",
      version: "1.0.0",
      buildNumber: "1",
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          userAgentChannel,
          (_) async => <String, String>{"appName": "Photos", "version": "1"},
        );
    serviceDio = Dio()
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) => handler.resolve(
            Response(
              requestOptions: options,
              data: <String, dynamic>{"disableCFWorker": true},
            ),
          ),
        ),
      );
    ServiceLocator.instance.init(
      preferences,
      serviceDio,
      serviceDio,
      serviceDio,
      info,
    );
    await Configuration.instance.init(preferences);
    await Configuration.instance.setUserID(1);
    await Configuration.instance.setToken("test-token");
    await FavoritesService.instance.initFav();
    await NetworkClient.instance.init(info, preferences);
    downloads = _HeldThumbnailDownloads();
    for (final dio in [
      NetworkClient.instance.enteDio,
      NetworkClient.instance.downloadDio,
    ]) {
      dio.interceptors.clear();
      dio.httpClientAdapter = downloads;
    }
  });

  tearDownAll(() async {
    if (filesDBOpened) await (await FilesDB.instance.sqliteAsyncDB).close();
    NetworkClient.instance.enteDio.close(force: true);
    NetworkClient.instance.downloadDio.close(force: true);
    NetworkClient.instance.getDio().close(force: true);
    serviceDio.close(force: true);
    FavoritesService.instance.dispose();
    ThumbnailInMemoryLruCache.clearAll();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(userAgentChannel, null);
    PathProviderPlatform.instance = previousPathProvider;
    await directory.delete(recursive: true);
  });

  EnteFile remoteFile(int id) => EnteFile()
    ..uploadedFileID = id
    ..generatedID = id
    ..ownerID = 1
    ..collectionID = 1
    ..fileType = FileType.image
    ..title = "remote-$id.jpg";

  Future<void> waitUntil(bool Function() condition) async {
    final timer = Stopwatch()..start();
    while (!condition() && timer.elapsed < const Duration(seconds: 5)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(condition(), isTrue);
  }

  test(
    "consumer cancellation is idempotent and tied to the exact request",
    () async {
      final file = remoteFile(5000);
      final first = requestThumbnailFromServer(file);
      final second = requestThumbnailFromServer(file);
      expect(identical(first.future, second.future), isTrue);
      final cancelled = expectLater(
        first.future,
        throwsA(isA<RequestCancelledError>()),
      );
      first.release();
      first.release();
      await waitUntil(() => downloads.pendingIDs.contains(5000));
      second.release();
      final replacement = requestThumbnailFromServer(file);
      final replacementCancelled = expectLater(
        replacement.future,
        throwsA(isA<RequestCancelledError>()),
      );
      await cancelled;
      await waitUntil(
        () => downloads.requestedIDs.where((id) => id == 5000).length == 2,
      );
      first.release();
      await waitUntil(
        () => downloads.pendingIDs.where((id) => id == 5000).length == 1,
      );
      replacement.release();
      await replacementCancelled;
      await waitUntil(() => downloads.pendingIDs.isEmpty);
    },
  );

  test(
    "rapidly removed tiles don't start network work after a disk miss",
    () async {
      final request = requestThumbnailFromServer(remoteFile(5001));
      final cancelled = expectLater(
        request.future,
        throwsA(isA<RequestCancelledError>()),
      );
      request.release();
      await cancelled;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(downloads.requestedIDs, isNot(contains(5001)));
    },
  );

  test(
    "a burst stays bounded and drops every queued offscreen request",
    () async {
      final tasks = [
        for (var id = 5100; id < 5200; id++)
          requestThumbnailFromServer(remoteFile(id)),
      ];
      final cancelled = Future.wait([
        for (final request in tasks)
          expectLater(request.future, throwsA(isA<RequestCancelledError>())),
      ]);
      await waitUntil(() => downloads.pendingIDs.length >= 12);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(downloads.pendingIDs, hasLength(12));
      for (final request in tasks) {
        request.release();
      }
      await cancelled;
      await waitUntil(() => downloads.pendingIDs.isEmpty);
      expect(
        downloads.requestedIDs.where((id) => id >= 5100 && id < 5200),
        hasLength(12),
      );
    },
  );

  test("local and remote IDs cannot collide in the thumbnail cache", () {
    final local = remoteFile(5501)..localID = "5500";
    final remote = remoteFile(5500);
    final first = Uint8List.fromList([1]);
    final second = Uint8List.fromList([2]);
    ThumbnailInMemoryLruCache.put(local, first);
    ThumbnailInMemoryLruCache.put(remote, second);
    expect(ThumbnailInMemoryLruCache.get(local), same(first));
    expect(ThumbnailInMemoryLruCache.get(remote), same(second));
    ThumbnailInMemoryLruCache.clearCache(local);
    expect(ThumbnailInMemoryLruCache.get(remote), same(second));
    ThumbnailInMemoryLruCache.clearAll();
  });

  testWidgets("recycling a tile cannot clear the new file's local reference", (
    tester,
  ) async {
    final first = _WaitingFile()
      ..localID = "local-first"
      ..uploadedFileID = 5301
      ..generatedID = 5301
      ..fileType = FileType.image;
    final second = _WaitingFile()
      ..localID = "local-second"
      ..uploadedFileID = 5302
      ..generatedID = 5302
      ..fileType = FileType.image;
    Future<void> mount(_WaitingFile file) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: lightThemeData,
          home: ThumbnailWidget(
            file,
            key: const ValueKey("same-tile"),
            rawThumbnail: true,
          ),
        ),
      );
      final timer = Stopwatch()..start();
      while (!file.requested && timer.elapsed < const Duration(seconds: 5)) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(file.requested, isTrue);
    }

    await mount(first);
    await mount(second);
    first.result.complete(null);
    await tester.pump();
    expect(second.localID, "local-second");
    await tester.pumpWidget(const SizedBox.shrink());
    second.result.complete(null);
    await tester.pumpAndSettle();
    expect(second.localID, "local-second");
    expect(downloads.requestedIDs, isNot(contains(5302)));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'RAW search shortcuts open the screens with the matching switches',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: lightThemeData,
          localizationsDelegates: StringsLocalizations.localizationsDelegates,
          supportedLocales: StringsLocalizations.supportedLocales,
          home: const Scaffold(),
        ),
      );
      final context = tester.element(find.byType(Scaffold));
      // Building the full registry triggers the memories service's delayed
      // database work, which must run outside the widget test's fake clock.
      final items = await tester.runAsync(
        () async => SettingsSearchRegistry.getSearchableItems(context),
      );
      Widget destination(String title) => items!
          .singleWhere((item) => item.title == title)
          .routeBuilder!(context);
      expect(
        destination(context.strings.backupRawPhotos),
        isA<BackupSettingsScreen>(),
      );
      expect(
        destination(context.strings.hideRawPhotos),
        isA<GallerySettingsScreen>(),
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 5));
    },
  );

  testWidgets("pinching starts no new thumbnails in covered galleries", (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await localSettings.setGalleryLayoutType(GalleryLayoutType.grid);
    await localSettings.setPhotoGridSize(4);
    ThumbnailInMemoryLruCache.clearAll();
    expect(
      Directory(Configuration.instance.getThumbnailCacheDirectory()).listSync(),
      isEmpty,
    );

    final navigation = GlobalKey<NavigatorState>();
    final keys = List.generate(3, (_) => GlobalKey<GalleryState>());
    final files = List.generate(
      3,
      (gallery) => List.generate(
        200,
        (index) => EnteFile()
          ..generatedID = gallery * 1000 + index + 1
          ..uploadedFileID = gallery * 1000 + index + 1
          ..ownerID = 1
          ..collectionID = 1
          ..creationTime = DateTime(2026, 10, 1).microsecondsSinceEpoch
          ..fileType = FileType.image
          ..title = "photo-$gallery-$index.jpg",
      ),
    );
    Widget galleryPage(int index) => GalleryBoundariesProvider(
      child: GalleryFilesState(
        child: Gallery(
          key: keys[index],
          asyncLoader: (start, end, {limit, asc}) async =>
              FileLoadResult(files[index], false),
          tagPrefix: "thumbnails_$index",
          enableFileGrouping: false,
          showSelectAll: false,
        ),
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigation,
        theme: lightThemeData.copyWith(platform: TargetPlatform.iOS),
        localizationsDelegates: StringsLocalizations.localizationsDelegates,
        supportedLocales: StringsLocalizations.supportedLocales,
        home: galleryPage(0),
      ),
    );
    await _waitForMountedThumbnails(tester, downloads);
    for (var index = 1; index < keys.length; index++) {
      unawaited(
        navigation.currentState!.push<void>(
          MaterialPageRoute(builder: (_) => galleryPage(index)),
        ),
      );
      await _waitForMountedThumbnails(tester, downloads);
    }

    List<int> requestCounts() => List.generate(
      keys.length,
      (gallery) =>
          downloads.requestedIDs.where((id) => id ~/ 1000 == gallery).length,
    );
    final before = requestCounts();
    expect(before, everyElement(greaterThan(0)));
    expect(downloads.pendingIDs.where((id) => id < 2000), isNotEmpty);

    final first = await tester.startGesture(const Offset(115, 400), pointer: 1);
    final second = await tester.startGesture(
      const Offset(275, 400),
      pointer: 2,
    );
    await tester.pump();
    await first.moveTo(const Offset(155, 400));
    await second.moveTo(const Offset(235, 400));
    await tester.pump();
    await first.up();
    await second.up();
    await _waitForMountedThumbnails(tester, downloads);

    expect(keys.last.currentState!.galleryGroups!.crossAxisCount, 6);
    expect(requestCounts().last, greaterThan(before.last));
    expect(requestCounts().take(2), orderedEquals(before.take(2)));
    await tester.pump(const Duration(seconds: 5));
    await _waitForMountedThumbnails(tester, downloads);
    expect(requestCounts().take(2), orderedEquals(before.take(2)));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets(
    "RAW and shared items filter independently in the open gallery preview",
    (tester) async {
      await localSettings.setGalleryLayoutType(GalleryLayoutType.grid);
      await localSettings.setHideSharedItemsFromHomeGallery(false);
      await localSettings.setPhotoGridSize(4);
      await localSettings.setGalleryGroupType(GroupType.day);
      filesDBOpened = true;
      await tester.runAsync(() async {
        await FilesDB.instance.insertMultiple([
          EnteFile()
            ..uploadedFileID = 9003
            ..ownerID = 1
            ..collectionID = 1
            ..title = "unmodified.DNG"
            ..fileType = FileType.image
            ..creationTime = DateTime(2026, 10, 1).microsecondsSinceEpoch
            ..modificationTime = DateTime(2026, 10, 1).microsecondsSinceEpoch,
          for (final ownerID in [1, 2])
            EnteFile()
              ..uploadedFileID = 9000 + ownerID
              ..ownerID = ownerID
              ..collectionID = 1
              ..title = "photo-$ownerID.jpg"
              ..fileType = FileType.image
              ..creationTime = DateTime(2026, 10, 1).microsecondsSinceEpoch
              ..modificationTime = DateTime(2026, 10, 1).microsecondsSinceEpoch,
        ]);
        // Open SQLite readers outside the widget test's fake clock.
        await (await FilesDB.instance.sqliteAsyncDB).getAll("SELECT 1");
      });
      final selectedFiles = SelectedFiles();
      await tester.pumpWidget(
        MaterialApp(
          theme: lightThemeData.copyWith(platform: TargetPlatform.iOS),
          localizationsDelegates: StringsLocalizations.localizationsDelegates,
          supportedLocales: StringsLocalizations.supportedLocales,
          home: Scaffold(body: HomeGalleryWidget(selectedFiles: selectedFiles)),
        ),
      );
      Future<void> waitForFileCount(int count) async {
        final deadline = Stopwatch()..start();
        while (deadline.elapsed < const Duration(seconds: 5)) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 200));
          final state = tester.state<GalleryState>(find.byType(Gallery));
          if (state.galleryGroups?.allFiles.length == count) return;
        }
        expect(
          tester
              .state<GalleryState>(find.byType(Gallery))
              .galleryGroups
              ?.allFiles
              .length,
          count,
        );
      }

      await waitForFileCount(3);
      await tester.tap(
        find.byIcon(Icons.more_vert_outlined).hitTestable().first,
      );
      await tester.pumpAndSettle();
      final rawToggle = find.descendant(
        of: find.byType(HideRawPhotosSetting),
        matching: find.byType(ToggleSwitchComponent),
      );
      final sharedToggle = find.descendant(
        of: find.byType(HideSharedItemsSetting),
        matching: find.byType(ToggleSwitchComponent),
      );
      await tester.tap(rawToggle);
      await waitForFileCount(2);
      expect(localSettings.hideRawPhotos, isTrue);
      expect(backupSettings.shouldBackupRawPhotos(), isTrue);
      await tester.tap(sharedToggle);
      await waitForFileCount(1);
      final gallery = tester.state<GalleryState>(find.byType(Gallery));
      expect(gallery.galleryGroups!.allFiles.single.ownerID, 1);
      await tester.tap(find.byKey(const ValueKey("more-photos-per-row")));
      await tester.pumpAndSettle();
      expect(gallery.galleryGroups!.crossAxisCount, 5);
      await tester.tap(sharedToggle);
      await waitForFileCount(2);
      await tester.tap(rawToggle);
      await waitForFileCount(3);
      expect(localSettings.hideRawPhotos, isFalse);
      expect(find.byType(GalleryLayoutSettings), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 3));
      selectedFiles.dispose();
    },
  );
}

Future<void> _waitForMountedThumbnails(
  WidgetTester tester,
  _HeldThumbnailDownloads downloads,
) async {
  await tester.pumpAndSettle();
  final ids = tester
      .widgetList<ThumbnailWidget>(
        find.byType(ThumbnailWidget, skipOffstage: false),
      )
      .map((widget) => widget.file.uploadedFileID!)
      .toSet();
  expect(ids, isNotEmpty);
  final deadline = Stopwatch()..start();
  // Cache checks use real I/O; thumbnail delays use the test clock.
  while (!downloads.startedIDs.containsAll(ids) &&
      deadline.elapsed < const Duration(seconds: 5)) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 16));
  }
  expect(downloads.startedIDs, containsAll(ids));
}

class _WaitingFile extends EnteFile {
  final result = Completer<AssetEntity?>();
  bool requested = false;

  @override
  Future<AssetEntity?> get getAsset {
    requested = true;
    return result.future;
  }
}

class _HeldThumbnailDownloads implements HttpClientAdapter {
  final requestedIDs = <int>[];
  final startedIDs = <int>{};
  final _pending = <Completer<ResponseBody>, RequestOptions>{};

  Iterable<int> get pendingIDs => _pending.values.map(
    (options) => int.parse(options.uri.pathSegments.last),
  );

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final id = int.parse(options.uri.pathSegments.last);
    if (options.uri.path.startsWith("/files/thumbnail/v3/")) {
      requestedIDs.add(id);
      return ResponseBody.fromString(
        jsonEncode({"url": "https://thumbnail.test/$id"}),
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );
    }
    expect(options.uri.host, "thumbnail.test");
    startedIDs.add(id);
    // Keep one real pending request per covered gallery, allowing the other
    // tiles to finish without saturating the bounded queue indefinitely.
    if ((id < 5000 || id >= 6000) && id % 1000 != 1) {
      return ResponseBody.fromString("", 404);
    }
    final response = Completer<ResponseBody>();
    _pending[response] = options;
    unawaited(cancelFuture?.then((_) => _cancel(response)));
    return response.future;
  }

  void _cancel(Completer<ResponseBody> response) {
    final options = _pending.remove(response);
    if (options != null) {
      response.completeError(
        DioException(requestOptions: options, type: DioExceptionType.cancel),
      );
    }
  }

  @override
  void close({bool force = false}) {
    for (final response in _pending.keys.toList()) {
      _cancel(response);
    }
  }
}

class _PhotosRustApi extends Fake implements EntePhotosRustApi {
  @override
  int crateApiMetadataApiPhotoLocalTime({
    required int creationTime,
    String? localDateTime,
    required int utcOffsetSeconds,
  }) => creationTime;
}

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.path);

  final String path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;

  @override
  Future<String?> getApplicationSupportPath() async => path;

  @override
  Future<String?> getTemporaryPath() async => path;
}
