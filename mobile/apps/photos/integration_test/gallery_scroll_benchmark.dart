// Run with flutter run --profile --flavor independent -t integration_test/gallery_scroll_benchmark.dart.
// Uses a private temporary cache and in-memory preferences. No account or media
// permissions are needed. Compare runs on the same display and build mode.
// The final two runs use plain GridView widgets to help isolate renderer costs
// from gallery layout, scrolling, thumbnail I/O, and image decoding.
import "dart:async";
import "dart:convert";
import "dart:io";
import "dart:math";
import "dart:ui" show FrameTiming;

import "package:dio/dio.dart";
import "package:ente_strings/ente_strings.dart";
import "package:flutter/foundation.dart";
import "package:flutter/services.dart";
import "package:flutter_secure_storage/flutter_secure_storage.dart";
import "package:material_ui/material_ui.dart";
import "package:package_info_plus/package_info_plus.dart";
import "package:path_provider_platform_interface/path_provider_platform_interface.dart";
import "package:photos/core/configuration.dart";
import "package:photos/ente_theme_data.dart";
import "package:photos/models/file/file.dart";
import "package:photos/models/file/file_type.dart";
import "package:photos/models/file_load_result.dart";
import "package:photos/models/gallery_type.dart";
import "package:photos/models/selected_files.dart";
import "package:photos/module/download/thumbnail.dart";
import "package:photos/service_locator.dart";
import "package:photos/services/favorites_service.dart";
import "package:photos/settings/local_settings.dart";
import "package:photos/src/rust/frb_generated.dart";
import "package:photos/ui/viewer/file/thumbnail_widget.dart";
import "package:photos/ui/viewer/gallery/gallery.dart";
import "package:photos/ui/viewer/gallery/state/gallery_boundaries_provider.dart";
import "package:photos/ui/viewer/gallery/state/gallery_files_inherited_widget.dart";
import "package:photos/ui/viewer/gallery/state/selection_state.dart";
import "package:shared_preferences/shared_preferences.dart";

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final temp = await Directory.systemTemp.createTemp("ente_gallery_benchmark");
  try {
    await _run(temp);
  } finally {
    await temp.delete(recursive: true);
  }
}

Future<void> _run(Directory temp) async {
  const columns = int.fromEnvironment("COLUMNS", defaultValue: 4);
  const count = 50000;
  await EntePhotosRust.init();
  PathProviderPlatform.instance = _Paths(temp.path);
  FlutterSecureStorage.setMockInitialValues({});
  SharedPreferences.setMockInitialValues({
    "ls.internal_user_disabled": true,
    Configuration.userIDKey: 1,
  });
  final prefs = await SharedPreferences.getInstance();
  final dio = Dio();
  ServiceLocator.instance.init(
    prefs,
    dio,
    dio,
    dio,
    await PackageInfo.fromPlatform(),
  );
  await Configuration.instance.init(prefs);
  await FavoritesService.instance.initFav();
  await localSettings.setGalleryLayoutType(GalleryLayoutType.grid);
  await localSettings.setPhotoGridSize(columns);
  final files = List.generate(
    count,
    (i) => EnteFile()
      ..generatedID = i + 1
      ..uploadedFileID = i + 1
      ..ownerID = 1
      ..collectionID = 1
      ..creationTime =
          DateTime.utc(2026, 10, 1).microsecondsSinceEpoch -
          i * const Duration(hours: 1).inMicroseconds
      ..fileType = FileType.image
      ..pubMmdEncodedJson = '{"w":2000,"h":4000}'
      ..title = "gallery-$i.jpg",
  );
  // Separate files ensure every cell goes through cache lookup, I/O, decode
  // and upload to the GPU. Cover the measured distance plus overscan.
  final bytes = (await rootBundle.load(
    "assets/memories.jpg",
  )).buffer.asUint8List();
  for (final file in files.take(2000)) {
    cachedThumbnailPath(file).writeAsBytesSync(bytes);
  }
  final key = GlobalKey<GalleryBoundariesProviderState>();
  final selection = SelectedFiles();
  runApp(
    MaterialApp(
      theme: lightThemeData,
      localizationsDelegates: StringsLocalizations.localizationsDelegates,
      supportedLocales: StringsLocalizations.supportedLocales,
      home: Scaffold(
        body: GalleryBoundariesProvider(
          key: key,
          child: GalleryFilesState(
            child: SelectionState(
              selectedFiles: selection,
              child: Gallery(
                selectedFiles: selection,
                galleryType: GalleryType.homepage,
                tagPrefix: "benchmark",
                asyncLoader: (_, _, {asc, limit}) async => FileLoadResult(
                  limit == null ? files : files.take(limit).toList(),
                  limit != null,
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  final deadline = Stopwatch()..start();
  while (key.currentState?.scrollControllerNotifier.value?.hasClients != true) {
    if (deadline.elapsed > const Duration(seconds: 30)) {
      throw TimeoutException("Gallery did not load");
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  final controller = key.currentState!.scrollControllerNotifier.value!;
  final binding = WidgetsBinding.instance;
  final hz = binding.platformDispatcher.views.first.display.refreshRate;
  final budget = (1000000 / hz).round();
  await Future<void>.delayed(const Duration(seconds: 2));
  Future<void> measure(
    ScrollController scrolling,
    String label,
    double position, {
    bool gallery = true,
  }) async {
    final timings = <FrameTiming>[];
    void collect(List<FrameTiming> frames) => timings.addAll(frames);
    binding.addTimingsCallback(collect);
    final timer = Stopwatch()..start();
    await scrolling.animateTo(
      position,
      duration: const Duration(seconds: 4),
      curve: Curves.linear,
    );
    timer.stop();
    // Flutter delivers frame timings in batches, up to 1s apart in profile.
    await Future<void>.delayed(const Duration(milliseconds: 1250));
    binding.removeTimingsCallback(collect);
    var thumbnails = 0;
    var loaded = 0;
    void visit(Element e) {
      if (e.widget is ThumbnailWidget) thumbnails++;
      if (e.widget is RawImage && (e.widget as RawImage).image != null) {
        loaded++;
      }
      e.visitChildren(visit);
    }

    if (gallery) visit(key.currentContext! as Element);
    if (timings.isEmpty ||
        (gallery && loaded == 0) ||
        (scrolling.offset - position).abs() > 1) {
      throw StateError(
        "Incomplete scroll, ${timings.length} frames and $loaded/$thumbnails thumbnails",
      );
    }
    final ui = timings.map((t) => t.buildDuration.inMicroseconds).toList()
      ..sort();
    final raster = timings.map((t) => t.rasterDuration.inMicroseconds).toList()
      ..sort();
    int p95(List<int> values) => values[(values.length * 0.95).ceil() - 1];
    final metrics = {
      'scenario': label,
      'debug': kDebugMode,
      'columns': columns,
      'hz': hz,
      'elapsed_ms': timer.elapsedMilliseconds,
      'frames': timings.length,
      'ui_p95_us': p95(ui),
      'raster_p95_us': p95(raster),
      'ui_over_budget': ui.where((t) => t > budget).length,
      'raster_over_budget': raster.where((t) => t > budget).length,
      'max_us': max(ui.last, raster.last),
      if (gallery) 'loaded': loaded,
      if (gallery) 'mounted': thumbnails,
    };
    debugPrint("GALLERY_BENCH ${jsonEncode(metrics)}");
  }

  await measure(controller, "disk", 12000);
  await measure(controller, "return", 0);
  await measure(controller, "warm", 12000);
  runApp(const SizedBox.shrink());
  await binding.endOfFrame;
  selection.dispose();
  FavoritesService.instance.dispose();
  dio.close(force: true);
  for (final images in [false, true]) {
    final control = ScrollController();
    runApp(
      MaterialApp(
        home: Scaffold(
          body: GridView.builder(
            controller: control,
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: columns,
              crossAxisSpacing: 1,
              mainAxisSpacing: 1,
            ),
            itemCount: count,
            itemBuilder: (_, index) => images
                ? Image.memory(
                    bytes,
                    fit: BoxFit.cover,
                    cacheWidth: 256,
                    filterQuality: FilterQuality.low,
                  )
                : ColoredBox(color: index.isEven ? Colors.green : Colors.blue),
          ),
        ),
      ),
    );
    await Future<void>.delayed(const Duration(seconds: 1));
    await measure(
      control,
      images ? "shared-image" : "color",
      12000,
      gallery: false,
    );
    runApp(const SizedBox.shrink());
    await binding.endOfFrame;
    control.dispose();
  }
  debugPrint("GALLERY_BENCH complete");
}

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;

  @override
  Future<String?> getApplicationSupportPath() async => path;

  @override
  Future<String?> getTemporaryPath() async => path;
}
