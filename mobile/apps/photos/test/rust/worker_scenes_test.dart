import "dart:convert";
import "dart:io";

import "package:dio/dio.dart";
import "package:ente_crypto/ente_crypto.dart";
import "package:flutter/services.dart";
import "package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart";
import "package:flutter_secure_storage/flutter_secure_storage.dart";
import "package:flutter_test/flutter_test.dart";
import "package:package_info_plus/package_info_plus.dart";
import "package:path_provider_platform_interface/path_provider_platform_interface.dart";
import "package:photos/core/configuration.dart";
import "package:photos/db/files_db.dart";
import "package:photos/db/ml/clip_vector_db.dart";
import "package:photos/db/ml/db.dart";
import "package:photos/gateways/entity/entity_gateway.dart";
import "package:photos/gateways/entity/models/data.dart";
import "package:photos/gateways/entity/models/key.dart";
import "package:photos/gateways/entity/models/type.dart";
import "package:photos/models/file/file.dart";
import "package:photos/models/ml/clip.dart";
import "package:photos/service_locator.dart";
import "package:photos/services/immich_people_service.dart";
import "package:photos/services/machine_learning/semantic_search/semantic_search_service.dart";
import "package:photos/services/people_entity_store.dart";
import "package:photos/services/worker_scenes_service.dart";
import "package:photos/src/rust/api/ml_db_api.dart" as rust;
import "package:photos/src/rust/frb_generated.dart";
import "package:shared_preferences/shared_preferences.dart";

const _owner = 42;
const _themeSize = 520;
const _dimensions = 511;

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

class _Museum extends Fake implements EntityGateway {
  final master = CryptoUtil.generateKey();
  final key = CryptoUtil.generateKey();
  final _rows = <String, EntityData>{};
  int _time = 0;

  void put(String id, Map<String, Object?>? data) {
    final encrypted = data == null
        ? null
        : chachaEncryptData({
            "source": utf8.encode(jsonEncode(data)),
            "key": key,
          });
    _time++;
    _rows[id] = EntityData(
      id,
      _owner,
      encrypted == null ? null : base64Encode(encrypted.encryptedData!),
      encrypted == null ? null : base64Encode(encrypted.header!),
      data == null,
      _time,
      _time,
    );
  }

  /// One photo for each code, in the worker's format.
  void scenes(String id, Map<int, List<int>> codes) => put(id, {
    "namespace": "ente-plus.index",
    "v": 1,
    "kind": "scenes",
    "libraryId": "library",
    "model": "siglip2-so400m-384.1",
    "fileIDs": codes.keys.toList(),
    "vectors": base64Encode([for (final code in codes.values) ...code]),
  });

  @override
  Future<List<EntityData>> getDiff(
    EntityType type,
    int sinceTime, {
    int limit = 500,
  }) async =>
      (_rows.values.where((row) => row.updatedAt > sinceTime).toList()
            ..sort((a, b) => a.updatedAt.compareTo(b.updatedAt)))
          .take(limit)
          .toList();

  @override
  Future<EntityKey> getKey(EntityType type) async {
    final wrapped = CryptoUtil.encryptSync(key, master);
    return EntityKey(
      _owner,
      base64Encode(wrapped.encryptedData!),
      base64Encode(wrapped.nonce!),
      1,
      type,
    );
  }
}

void main() {
  final library = Platform.environment["ENTE_PHOTOS_FRB_LIBRARY"] ?? "";

  test(
    "the worker's scenes take over Ente's own features and give them back",
    () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      await EntePhotosRust.init(externalLibrary: ExternalLibrary.open(library));
      CryptoUtil.init();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel("io.ente.photos.platform/process_lock"),
            (_) async => true,
          );
      final directory = await Directory.systemTemp.createTemp("plus_scenes_");
      final previousPaths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(directory.path);
      FlutterSecureStorage.setMockInitialValues({});
      SharedPreferences.setMockInitialValues({});
      final preferences = await SharedPreferences.getInstance();
      await Configuration.instance.init(preferences);
      ServiceLocator.instance.init(
        preferences,
        Dio(),
        Dio(),
        Dio(),
        PackageInfo(appName: "", packageName: "", version: "", buildNumber: ""),
      );
      addTearDown(() async {
        MLDataDB.useWorkerScenes = false;
        await (await FilesDB.instance.sqliteAsyncDB).close();
        PathProviderPlatform.instance = previousPaths;
        await directory.delete(recursive: true);
      });

      final museum = _Museum();
      final visible = <int>{};
      PeopleEntityStore store() => PeopleEntityStore(
        gateway: museum,
        database: FilesDB.instance,
        masterKey: () => museum.master,
      );
      var switches = 0;
      final scenes = WorkerScenesService(
        entities: store,
        files: () async => {
          for (final id in visible) id: EnteFile()..uploadedFileID = id,
        },
        onSwitch: () => switches++,
      );
      var owner = _owner as int?;
      final people = ImmichPeopleService(
        entities: store,
        owner: () => owner,
        files: () async => const {},
        nativePeople: () async => const [],
        nativeSyncTime: () => 0,
        activate: (_, active) => scenes.enable(active),
        onSwitch: () {},
        scenes: scenes,
      );
      Future<void> sync() async {
        expect(await people.sync(force: true), isTrue);
        // Waits for the one in the background.
        await scenes.sync(_owner, () {});
      }

      Future<Set<int>> photos() async =>
          (await MLDataDB.scenes.clipIndexedFileWithVersion()).keys.toSet();

      // A photo of each built-in theme, as the worker would describe it.
      final themes = await File(
        "../../../rust/crates/photos/src/scenes/themes.bin",
      ).readAsBytes();
      final codes = {
        for (var i = 0; i * _themeSize < themes.length; i++)
          i + 1: themes.sublist(
            i * _themeSize + 8,
            i * _themeSize + 8 + _dimensions,
          ),
      };
      museum.scenes("a", codes);
      await sync();
      expect(MLDataDB.useWorkerScenes, isFalse, reason: "no people yet");

      museum
        ..put("person", {
          "namespace": "ente-plus.people",
          "v": 1,
          "kind": "person",
          "sourceId": "00000000-0000-4000-8000-000000000001",
          "name": "",
          "fileIDs": [1],
          "avatar": "",
          "avatarMime": "",
        })
        ..scenes("b", {201: codes[1]!, 202: codes[1]!});
      await sync();
      expect(MLDataDB.useWorkerScenes, isTrue);
      expect(localSettings.useWorkerScenes, isTrue);
      expect(switches, 1);
      expect(await photos(), {...codes.keys, 201, 202});

      // Discover knows its themes in the terms of the worker's model.
      const discover = {"screenshots": 0.18};
      final matches = await SemanticSearchService.instance
          .getMatchingFileIDsForCommonQueries(discover);
      expect(matches.values.single, isNotEmpty);

      // Similar photos.
      final groups = await ClipVectorDB.scenes.similarGroups(
        [
          for (final id in [2, 201, 202])
            rust.Candidate(fileId: id, createdAtMicros: id),
        ],
        maxDistance: 0.02,
        exact: true,
      );
      expect(groups.single.fileIds.inner, unorderedEquals([201, 202]));

      // Changed and deleted records, without reading the others again.
      museum
        ..scenes("b", {202: codes[2]!})
        ..put("a", null);
      await sync();
      expect(await photos(), {202});

      // Ente's own index is the better one once it knows more visible photos.
      await MLDataDB.instance.putClip([
        for (var id = 1; id <= 10; id++)
          ClipEmbedding(
            fileID: id,
            embedding: [for (var i = 0; i < 512; i++) i == id ? 1.0 : 0.0],
            version: 1,
          ),
      ]);
      scenes.enable(true); // As after a restart
      await sync();
      expect(MLDataDB.useWorkerScenes, isTrue, reason: "all of them hidden");
      visible.addAll([1, 2]);
      museum.scenes("b", {203: codes[2]!});
      await sync();
      expect(MLDataDB.useWorkerScenes, isFalse);
      expect(switches, 2);
      expect(await photos(), {for (var id = 1; id <= 10; id++) id});

      // The next account starts without anything.
      visible.clear();
      museum.scenes("b", {204: codes[2]!});
      await sync();
      expect(MLDataDB.useWorkerScenes, isTrue);
      museum.put("b", null);
      await sync();
      expect(MLDataDB.useWorkerScenes, isFalse, reason: "the worker stopped");
      museum.scenes("b", {204: codes[2]!});
      await sync();
      expect(MLDataDB.useWorkerScenes, isTrue);
      owner = null;
      people.clearSession();
      expect(MLDataDB.useWorkerScenes, isFalse);
      await scenes.clear();
      expect(await MLDataDB.workerScenes.clipIndexedFileWithVersion(), isEmpty);
    },
    skip: library.isEmpty ? "Set ENTE_PHOTOS_FRB_LIBRARY" : false,
  );
}
