import "dart:async";
import "dart:convert";

import "package:flutter_test/flutter_test.dart";
import "package:photos/gateways/entity/entity_gateway.dart";
import "package:photos/gateways/entity/models/key.dart";
import "package:photos/gateways/entity/models/type.dart";
import "package:photos/models/file/file.dart";
import "package:photos/models/immich_people.dart";
import "package:photos/models/local_entity_data.dart";
import "package:photos/services/entity_service.dart";
import "package:photos/services/immich_people_service.dart";
import "package:shared_preferences/shared_preferences.dart";

const _source = "00000000-0000-4000-8000-000000000001";

class _NoKeyGateway extends Fake implements EntityGateway {
  @override
  Future<EntityKey> getKey(EntityType type) async {
    expect(type, EntityType.immich);
    throw EntityKeyNotFound();
  }

  @override
  Future<void> createKey(EntityType entityType, String encKey, String header) =>
      fail("Only the worker may provision an Immich key");
}

class _Entities extends Fake implements EntityService {
  int cursor = 0;
  int pulls = 0;
  int reads = 0;
  bool offline = false;
  bool deleteOnSync = false;
  int? failAfter;
  final rows = <LocalEntityData>[];
  final writes = <Map<String, dynamic>>[];
  Completer<void>? hold;

  void seed() {
    cursor++;
    rows.add(
      LocalEntityData(
        id: "worker",
        ownerID: 42,
        type: EntityType.immich,
        updatedAt: cursor,
        data: jsonEncode({
          "kind": "person",
          "v": 1,
          "sourceId": _source,
          "name": "",
          "fileIDs": [1, 2, 3],
          "avatar": "",
          "avatarMime": "",
        }),
      ),
    );
  }

  @override
  int lastSyncTime(EntityType type) {
    expect(type, EntityType.immich);
    return cursor;
  }

  @override
  Future<List<LocalEntityData>> getEntities(EntityType type) async {
    expect(type, EntityType.immich);
    reads++;
    return List.of(rows);
  }

  @override
  Future<int> syncEntity(EntityType type) async {
    expect(type, EntityType.immich);
    pulls++;
    if (offline) throw StateError("offline");
    if (hold != null) await hold!.future;
    if (deleteOnSync) {
      rows.clear();
      cursor++;
      return 0;
    }
    if (cursor != 0) return 0;
    seed();
    return 1;
  }

  @override
  Future<LocalEntityData> addOrUpdate(
    EntityType type,
    Map<String, dynamic> jsonMap, {
    String? id,
    bool addWithCustomID = false,
    int? expectedUpdatedAt,
  }) async {
    expect(type, EntityType.immich);
    expect(id, isNull);
    expect(addWithCustomID, isFalse);
    expect(expectedUpdatedAt, isNull);
    if (failAfter == writes.length) throw StateError("offline");
    writes.add(jsonMap);
    final row = LocalEntityData(
      id: "edit-${writes.length}",
      type: type,
      data: jsonEncode(jsonMap),
      updatedAt: cursor + writes.length,
      ownerID: 42,
    );
    rows.add(row);
    return row;
  }
}

void main() {
  late _Entities entities;
  late int? owner;
  late Map<int, EnteFile> visible;
  late ImmichPeopleService service;

  setUp(() {
    owner = 42;
    entities = _Entities();
    visible = {
      for (final id in [1, 2])
        id: EnteFile()
          ..uploadedFileID = id
          ..localDateTime = id * 100,
    };
    service = ImmichPeopleService(
      entities: () => entities,
      owner: () => owner,
      visibleFiles: () async => visible,
    );
    addTearDown(service.dispose);
  });

  test(
    "during upload bursts the current projection can complete without rebuilding open views",
    () async {
      entities.seed();
      var updates = 0;
      service.addListener(() => updates++);
      final projection = service.read();
      service.invalidateFiles(refreshViews: false);
      expect((await projection)!.people.visible.single.fileIDs, {1, 2});
      expect(entities.reads, 1);
      expect(updates, 0);
      visible.remove(2);
      service.invalidateFiles();
      expect(updates, 1);
      expect((await service.read())!.people.visible.single.fileIDs, {1});
    },
  );

  test("the entity service never provisions a missing worker key", () async {
    SharedPreferences.setMockInitialValues({});
    final store = EntityService(
      await SharedPreferences.getInstance(),
      _NoKeyGateway(),
    );
    await expectLater(
      store.getOrCreateEntityKey(EntityType.immich),
      throwsA(isA<EntityKeyNotFound>()),
    );
  });

  test("cold cache reads do not touch the network or create keys", () async {
    expect(await service.read(), isNull);
    expect(entities.reads, 0);
    expect(entities.pulls, 0);
    owner = null;
    expect(await service.sync(), isFalse);
    expect(entities.pulls, 0);
  });

  test(
    "coalesces requests, reuses local projection offline and observes tombstones",
    () async {
      entities.hold = Completer<void>();
      final pulls = [service.sync(), service.sync()];
      entities.hold!.complete();
      expect(await Future.wait(pulls), [true, true]);
      expect(entities.pulls, 1);
      expect(await service.sync(), isTrue);
      expect(entities.pulls, 1);
      final local = (await service.read())!;
      final person = local.people.visible.single;
      expect(local.filesFor(person).map((file) => file.uploadedFileID), [2, 1]);
      entities.offline = true;
      expect(await service.sync(force: true), isFalse);
      expect(await service.read(), same(local));
      expect(entities.reads, 1);
      entities
        ..offline = false
        ..deleteOnSync = true;
      expect(await service.sync(force: true), isTrue);
      expect(await service.read(), isNull);
    },
  );

  test(
    "removing a file or switching user invalidates the displayed directory",
    () async {
      entities.seed();
      expect((await service.read())!.people.visible.single.fileIDs, {1, 2});
      visible.remove(1);
      service.invalidateFiles();
      expect((await service.read())!.people.visible.single.fileIDs, {2});
      owner = 19;
      expect(service.cached, isNull);
      expect(await service.read(), isNull);
      await expectLater(
        service.save(42, [ImmichEdit.rename(_source, "Sam")]),
        throwsStateError,
      );
      expect(entities.writes, isEmpty);
    },
  );

  test(
    "partial write remains visible and a retry is independent of the worker snapshot",
    () async {
      entities.seed();
      await service.read();
      var updates = 0;
      service.addListener(() => updates++);
      entities.failAfter = 1;
      await expectLater(
        service.save(42, [
          ImmichEdit.rename(_source, "Sam"),
          ImmichEdit.exclude(_source, 1, true),
        ]),
        throwsStateError,
      );
      expect(service.cached!.people.visible.single.name, "Sam");
      expect(updates, 1);
      entities.failAfter = null;
      await service.save(42, [ImmichEdit.exclude(_source, 1, true)]);
      expect((await service.read())!.people.visible.single.fileIDs, {2});
      expect(updates, 2);
      expect(entities.writes.map((e) => e["kind"]), ["edit", "edit"]);
      expect(entities.rows.first.id, "worker");
    },
  );
}
