import "dart:async";
import "dart:convert";

import "package:flutter_test/flutter_test.dart";
import "package:photos/core/event_bus.dart";
import "package:photos/events/people_changed_event.dart";
import "package:photos/gateways/entity/models/type.dart";
import "package:photos/models/file/file.dart";
import "package:photos/models/immich_people.dart";
import "package:photos/models/local_entity_data.dart";
import "package:photos/services/immich_people_service.dart";
import "package:photos/services/people_entity_store.dart";

const _source = "00000000-0000-4000-8000-000000000001";

class _Entities extends Fake implements PeopleEntityStore {
  int cursor = 0;
  int pulls = 0;
  int reads = 0;
  bool offline = false;
  bool deleteOnSync = false;
  int? failAfter;
  final rows = <LocalEntityData>[];
  final writes = <Map<String, dynamic>>[];
  Completer<void>? hold;

  void seed({List<Object>? faces, String id = "worker"}) {
    cursor++;
    rows.add(
      LocalEntityData(
        id: id,
        ownerID: 42,
        type: EntityType.person,
        updatedAt: cursor,
        data: jsonEncode({
          "kind": "person",
          "namespace": "ente-plus.people",
          "v": 1,
          "sourceId": _source,
          "name": "",
          "fileIDs": [1, 2, 3],
          "avatar": "",
          "avatarMime": "",
          "faces": ?faces,
        }),
      ),
    );
  }

  @override
  Future<List<LocalEntityData>> read(int owner) async {
    reads++;
    return rows.where((row) => row.ownerID == owner).toList();
  }

  @override
  Future<bool> hasProfile(int owner) async =>
      rows.any((row) => row.ownerID == owner && row.id == "worker");

  @override
  Future<void> sync(
    int owner, {
    required void Function() checkSession,
    required void Function() onChange,
  }) async {
    pulls++;
    if (offline) throw StateError("offline");
    if (hold != null) await hold!.future;
    checkSession();
    if (deleteOnSync) {
      rows.clear();
      cursor++;
      onChange();
      return;
    }
    if (cursor != 0) return;
    seed();
    onChange();
  }

  @override
  Future<void> append(
    int owner,
    Iterable<ImmichEdit> edits, {
    required void Function() checkSession,
    required void Function() onChange,
  }) async {
    for (final edit in edits) {
      checkSession();
      if (failAfter == writes.length) throw StateError("offline");
      writes.add(edit.toJson());
      rows.add(
        LocalEntityData(
          id: "edit-${writes.length}",
          type: EntityType.person,
          data: jsonEncode(edit.toJson()),
          updatedAt: cursor + writes.length,
          ownerID: owner,
        ),
      );
      onChange();
    }
  }
}

void main() {
  late _Entities entities;
  late int? owner;
  late int nativeTime;
  late List<bool> active;
  late int switches;
  late Map<int, EnteFile> files;
  late List<PeopleEventType> events;
  late ImmichPeopleService service;

  setUp(() {
    owner = 42;
    nativeTime = 0;
    active = [];
    switches = 0;
    files = {};
    events = [];
    entities = _Entities();
    service = ImmichPeopleService(
      entities: () => entities,
      owner: () => owner,
      files: () async => files,
      nativePeople: () async => const [],
      nativeSyncTime: () => nativeTime,
      activate: (_, value) => active.add(value),
      onSwitch: () => switches++,
    );
    final subscription = Bus.instance.on<PeopleChangedEvent>().listen(
      (event) => events.add(event.type),
    );
    addTearDown(subscription.cancel);
  });

  Future<List<String>> names() async => [
    for (final person in (await service.read())!.persons.values) person.name,
  ];

  test(
    "an earlier index is used from the start, without the network",
    () async {
      await service.init();
      expect(service.isActive, isFalse);
      entities.seed();
      await service.init();
      expect(service.isActive, isTrue);
      expect(active, [true]);
      expect(switches, 0);
      expect(entities.pulls, 0);
    },
  );

  test("the first sync replaces the people found on this device", () async {
    expect(await service.sync(), isTrue);
    await pumpEventQueue();
    expect(active, [true]);
    expect(switches, 1);
    expect(events, [PeopleEventType.syncDone]);
    entities.deleteOnSync = true;
    expect(await service.sync(force: true), isTrue);
    expect(await service.read(), isNull);
    expect(active, [true, false]);
  });

  test("logout stops a running sync, even for the same numeric ID", () async {
    entities.hold = Completer<void>();
    final first = service.sync();
    service.clearSession();
    entities.hold!.complete();
    expect(await first, isFalse);
    expect(entities.rows, isEmpty);
    expect(service.isActive, isFalse);
    expect(await service.sync(), isTrue);
    expect(entities.pulls, 2);
    owner = 19;
    expect(service.isActive, isFalse);
    expect(await service.read(), isNull);
    await expectLater(
      service.save([ImmichEdit.rename(_source, "Sam")]),
      throwsStateError,
    );
    expect(entities.writes, isEmpty);
  });

  test("only known profiles and new people can be edited", () async {
    const other = "00000000-0000-4000-8000-000000000099";
    entities.seed();
    await expectLater(
      service.save([ImmichEdit.hide(other, true)]),
      throwsStateError,
    );
    expect(entities.writes, isEmpty);
    await service.save([
      ImmichEdit.create(other, true),
      ImmichEdit.include(other, 9, true),
      ImmichEdit.rename(other, "Bo"),
    ]);
    expect(await names(), ["Bo"]);
  });

  test("syncs once at a time and keeps the people while offline", () async {
    entities.hold = Completer<void>();
    final pulls = [service.sync(), service.sync()];
    entities.hold!.complete();
    expect(await Future.wait(pulls), [true, true]);
    expect(entities.pulls, 1);
    expect(await service.sync(), isTrue);
    expect(entities.pulls, 1);
    final local = await service.read();
    final reads = entities.reads;
    entities.offline = true;
    expect(await service.sync(force: true), isFalse);
    expect(await service.read(), same(local));
    expect(entities.reads, reads);
  });

  test("a change in Ente's own people is taken over", () async {
    entities.seed();
    final before = await service.read();
    final version = service.version;
    nativeTime++;
    expect(service.version, greaterThan(version));
    expect(await service.read(), isNot(same(before)));
  });

  test("recognition continues here once the worker is gone", () async {
    const day = Duration.microsecondsPerDay;
    final now = DateTime.now().microsecondsSinceEpoch;
    entities.cursor = now - 60 * day;
    expect(await service.isWorkerInCharge(), isFalse);
    entities.seed();
    EnteFile uploaded(int daysAgo) =>
        EnteFile()..updationTime = now - daysAgo * day;
    // An earlier worker does not say which photos it looked at.
    files = {for (var id = 10; id < 30; id++) id: uploaded(20)};
    expect(await service.isWorkerInCharge(), isTrue);

    entities.seed(faces: [], id: "updated");
    service.clearSession();
    expect(await service.isWorkerInCharge(), isFalse);
    // Photos from before its last record, recent ones and a few others.
    files = {
      for (var id = 10; id < 30; id++) id: uploaded(70),
      for (var id = 30; id < 50; id++) id: uploaded(5),
      for (var id = 50; id < 59; id++) id: uploaded(20),
    };
    expect(await service.isWorkerInCharge(), isTrue);
  });

  test("what was saved before a failure stays visible", () async {
    entities
      ..seed()
      ..failAfter = 1;
    final version = service.version;
    await expectLater(
      service.save([
        ImmichEdit.rename(_source, "Sam"),
        ImmichEdit.exclude(_source, 1, true),
      ]),
      throwsStateError,
    );
    expect(service.version, greaterThan(version));
    expect(await names(), ["Sam"]);
    entities.failAfter = null;
    await service.save([ImmichEdit.exclude(_source, 1, true)]);
    expect((await service.read())!.fileToClusters.keys, {2, 3});
    expect(entities.rows.first.id, "worker");
  });
}
