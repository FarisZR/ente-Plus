import "dart:convert";
import "dart:io";
import "dart:typed_data";

import "package:flutter_test/flutter_test.dart";
import "package:path_provider_platform_interface/path_provider_platform_interface.dart";
import "package:photos/db/entities_db.dart";
import "package:photos/db/files_db.dart";
import "package:photos/db/ml/db.dart";
import "package:photos/gateways/entity/entity_gateway.dart";
import "package:photos/gateways/entity/models/type.dart";
import "package:photos/models/file/file.dart";
import "package:photos/models/local_entity_data.dart";
import "package:photos/models/ml/indexing_coverage.dart";
import "package:photos/models/ml/ml_versions.dart";
import "package:photos/services/immich_people_service.dart";
import "package:photos/services/people_entity_store.dart";
import "package:photos/settings/local_settings.dart";
import "package:photos/src/rust/api/ml_db_api.dart" as rust;
import "package:photos/utils/ml_util.dart";
import "package:shared_preferences/shared_preferences.dart";

class _Gateway extends Fake implements EntityGateway {}

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;
}

class _Hydrator extends Fake implements MLDataDB {
  _Hydrator(this.results);

  final List<rust.Hydration> results;
  late final List<rust.HydrationRequest> requests;

  @override
  Future<List<rust.HydratedFile>> hydrate(
    List<rust.HydrationRequest> files,
  ) async {
    requests = files;
    return [
      for (final (i, request) in files.indexed)
        rust.HydratedFile(fileId: request.fileId, hydration: results[i]),
    ];
  }
}

FileMLInstruction _instruction(int id, {bool useImmich = true, bool? clip}) =>
    FileMLInstruction(
      file: EnteFile()..uploadedFileID = id,
      mode: MLMode.enteGallery,
      useImmich: useImmich,
      shouldRunFaces: !useImmich,
      shouldRunClip: clip ?? useImmich,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    "only a real profile for the current self-hosted account allows pausing",
    () async {
      final files = FilesDB.instance;
      final directory = await Directory.systemTemp.createTemp("immich_index_");
      final oldPaths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(directory.path);
      addTearDown(() async {
        await (await files.sqliteAsyncDB).close();
        PathProviderPlatform.instance = oldPaths;
        await directory.delete(recursive: true);
      });
      const cursor = "entity_last_sync_time_immich";
      SharedPreferences.setMockInitialValues({cursor: 1});
      final prefs = await SharedPreferences.getInstance();
      final settings = LocalSettings(prefs);
      final entities = PeopleEntityStore(
        gateway: _Gateway(),
        database: files,
        masterKey: () => fail("background check should not request keys"),
      );
      int? owner = 42;
      final people = ImmichPeopleService(
        entities: () => entities,
        owner: () => owner,
        files: () => fail("background check should not read the gallery"),
        activate: (_, _) {},
      );
      Future<bool> active([MLMode mode = MLMode.enteGallery]) =>
          useImmichForFaces(
            mode,
            pauseNativeFaces: settings.pauseNativeFaces,
            people: people,
          );
      LocalEntityData row(String id, String json, {int owner = 42}) =>
          LocalEntityData(
            id: id,
            type: EntityType.person,
            data: json,
            updatedAt: 1,
            ownerID: owner,
          );
      final data = jsonEncode({
        "v": 1,
        "kind": "person",
        "namespace": "ente-plus.people",
        "sourceId": "00000000-0000-4000-8000-000000000001",
        "name": "",
        "fileIDs": [1],
        "avatar": "",
        "avatarMime": "",
      });
      await files.upsertEntities([
        row("other", data, owner: 7),
        row("legacy", data.replaceFirst('"namespace":"ente-plus.people",', '')),
        row(
          "near",
          data.replaceFirst("ente-plus.people", "ente-plus.people-v2"),
        ),
        row("broken", "not JSON"),
        row("edit", '{"kind":"edit","v":1}'),
        for (var i = 0; i < 5; i++)
          row("invalid-$i", '{"kind":"person","v":1}'),
      ]);
      expect(settings.pauseNativeFaces, isTrue);
      expect(await active(), isFalse);
      await files.upsertEntities([row("worker", data)]);
      expect(prefs.getInt(cursor), 1);
      expect(await active(), isTrue);
      expect(await active(MLMode.localGallery), isFalse);
      await settings.setPauseNativeFaces(false);
      expect(await active(), isFalse);
      expect(
        LocalSettings(await SharedPreferences.getInstance()).pauseNativeFaces,
        isFalse,
      );
      await settings.setPauseNativeFaces(true);
      owner = 11;
      expect(await active(), isFalse);
      owner = null;
      expect(await active(), isFalse);
      owner = 42;
      expect(await active(), isTrue);
      await settings.setPauseNativeFaces(false);
      expect(await active(), isFalse);
      await settings.setPauseNativeFaces(true);
      await files.deleteEntities(["worker"]);
      expect(prefs.getInt(cursor), 1);
      expect(await active(), isFalse);
    },
  );

  test(
    "progress and queue both count only enabled models without changing the indexes",
    () {
      final clip = {1: clipMlVersion, 2: clipMlVersion - 1, 3: clipMlVersion};
      final faces = {3: faceMlVersion};
      final pets = {1: petMlVersion, 3: petMlVersion - 1};
      final worker = IndexingCoverage(clip: clip);
      expect(worker.pending(1), isFalse);
      expect(worker.needsFaces(2), isFalse);
      expect(worker.needsClip(2), isTrue);
      expect(worker.pending(4), isTrue);
      final withPets = IndexingCoverage(clip: clip, pets: pets);
      expect(withPets.pending(1), isFalse);
      expect(withPets.needsPets(3), isTrue);
      // The worker also recognized what the photos show.
      final onlyPets = IndexingCoverage(pets: pets);
      expect(onlyPets.needsClip(4), isFalse);
      expect([1, 3].where(onlyPets.pending), [3]);
      expect(const IndexingCoverage().pending(4), isFalse);
      final native = IndexingCoverage(clip: clip, faces: faces);
      expect(native.pending(3), isFalse);
      expect(native.needsFaces(1), isTrue);
      expect(native.needsClip(1), isFalse);
      expect(faces, {3: faceMlVersion});
    },
  );

  test(
    "Immich mode requests only remote CLIP and never uploads missing or incomplete records",
    () async {
      final data = Uint8List.fromList(utf8.encode('{"face":{"version":1}}'));
      final db = _Hydrator([
        const rust.Hydration.found(storedFaces: false, storedClip: true),
        const rust.Hydration.absent(),
        rust.Hydration.found(storedFaces: false, storedClip: false, json: data),
        const rust.Hydration.unreadable(message: "invalid"),
        const rust.Hydration.unavailable(),
      ]);
      final instructions = [for (var i = 1; i <= 5; i++) _instruction(i)];
      final pending = await hydrateRemoteMLDataForInstructions(
        instructions,
        mlDataDB: db,
      );
      expect(db.requests.every((r) => r.clip && !r.faces), isTrue);
      expect(pending.map((i) => i.fileKey), [2, 3, 4]);
      for (final item in pending) {
        item.prepareForIndexing();
        expect(item.shouldRunFaces, isFalse);
        expect(item.shouldRunClip, isTrue);
        expect(item.storeLocally, isTrue);
      }
      expect(pending[1].existingRemoteMLJson, same(data));
    },
  );

  test(
    "resuming native faces hydrates existing matches and rebuilds only confirmed empty remote packets",
    () async {
      rust.Hydration payload(String json) => rust.Hydration.found(
        storedFaces: false,
        storedClip: false,
        json: Uint8List.fromList(utf8.encode(json)),
      );
      final db = _Hydrator([
        const rust.Hydration.found(storedFaces: true, storedClip: false),
        const rust.Hydration.absent(),
        payload('{"clip":{"version":1}}'),
        payload('{"clip":null}'),
        payload('{}'),
        payload('invalid'),
        const rust.Hydration.unreadable(message: "invalid"),
      ]);
      final instructions = [
        for (var i = 1; i <= 7; i++) _instruction(i, useImmich: false),
      ];
      final pending = await hydrateRemoteMLDataForInstructions(
        instructions,
        mlDataDB: db,
      );
      expect(db.requests.every((r) => r.faces && !r.clip), isTrue);
      expect(pending.map((i) => i.fileKey), [2, 3, 4, 5, 6, 7]);
      for (final item in pending) {
        item.prepareForIndexing();
        expect(item.shouldRunFaces, isTrue);
        expect(item.shouldRunClip, item.fileKey == 2);
        expect(item.storeLocally, item.fileKey >= 4);
      }
      final unknown = _instruction(8, useImmich: false)..prepareForIndexing();
      expect(unknown.shouldRunClip, isFalse);
      expect(unknown.storeLocally, isTrue);
      expect(
        _instruction(9, useImmich: false, clip: true).storeLocally,
        isFalse,
      );
    },
  );
}
