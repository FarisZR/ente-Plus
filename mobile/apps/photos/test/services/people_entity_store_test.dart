import "dart:convert";
import "dart:io";

import "package:ente_crypto/ente_crypto.dart";
import "package:flutter_test/flutter_test.dart";
import "package:path_provider_platform_interface/path_provider_platform_interface.dart";
import "package:photos/db/files_db.dart";
import "package:photos/db/people_entities.dart";
import "package:photos/gateways/entity/entity_gateway.dart";
import "package:photos/gateways/entity/models/data.dart";
import "package:photos/gateways/entity/models/key.dart";
import "package:photos/gateways/entity/models/type.dart";
import "package:photos/models/immich_people.dart";
import "package:photos/services/immich_people_service.dart";
import "package:photos/services/people_entity_store.dart";

const _source = "00000000-0000-4000-8000-000000000001";
const _profile = {
  "namespace": "ente-plus.people",
  "v": 1,
  "kind": "person",
  "sourceId": _source,
  "name": "Šárka",
  "fileIDs": [1, 2],
  "avatar": "",
  "avatarMime": "",
};

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;
}

// Exercise the real Ente secretbox/secretstream helpers and SQLite cache.
// Only the network boundary is fake, including Museum's old LIMIT behavior.
class _Museum extends Fake implements EntityGateway {
  final master = CryptoUtil.generateKey();
  final key = CryptoUtil.generateKey();
  final rows = <EntityData>[];
  final reads = <(int, int)>[];
  final edits = <Object?>[];
  int keyReads = 0;
  bool missingKey = false;
  bool withTies = false;
  int? failAt;

  @override
  Future<List<EntityData>> getDiff(
    EntityType type,
    int sinceTime, {
    int limit = 500,
  }) async {
    expect(type, EntityType.person);
    reads.add((sinceTime, limit));
    if (failAt == sinceTime) throw StateError("offline");
    final matches = rows.where((row) => row.updatedAt > sinceTime).toList();
    var end = matches.length > limit ? limit : matches.length;
    if (withTies && end > 0) {
      while (end < matches.length &&
          matches[end].updatedAt == matches[end - 1].updatedAt) {
        end++;
      }
    }
    return matches.sublist(0, end);
  }

  @override
  Future<EntityKey> getKey(EntityType type) async {
    expect(type, EntityType.person);
    keyReads++;
    if (missingKey) throw EntityKeyNotFound();
    final wrapped = CryptoUtil.encryptSync(key, master);
    return EntityKey(
      42,
      base64Encode(wrapped.encryptedData!),
      base64Encode(wrapped.nonce!),
      1,
      type,
    );
  }

  @override
  Future<void> createKey(EntityType entityType, String encKey, String header) =>
      fail("The mobile client cannot provision a worker key");

  @override
  Future<EntityData> createEntity(
    EntityType type,
    String? id,
    String encryptedData,
    String header,
  ) async {
    expect(type, EntityType.person);
    expect(id, isNull);
    final decrypted = chachaDecryptData({
      "source": base64Decode(encryptedData),
      "header": base64Decode(header),
      "key": key,
    });
    final json = jsonDecode(utf8.decode(decrypted));
    edits.add(json);
    return EntityData(
      "edit-${edits.length}",
      42,
      encryptedData,
      header,
      false,
      10,
      10 + edits.length,
    );
  }

  void put(String id, int time, Object data, {int owner = 42}) {
    final encrypted = chachaEncryptData({
      "source": utf8.encode(jsonEncode(data)),
      "key": key,
    });
    rows.add(
      EntityData(
        id,
        owner,
        base64Encode(encrypted.encryptedData!),
        base64Encode(encrypted.header!),
        false,
        time,
        time,
      ),
    );
  }

  void remove(String id, int time) =>
      rows.add(EntityData(id, 42, null, null, true, time, time));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final files = FilesDB.instance;
  late Directory directory;
  late PathProviderPlatform previousPaths;
  late _Museum museum;
  late PeopleEntityStore store;

  setUpAll(() async {
    CryptoUtil.init();
    directory = await Directory.systemTemp.createTemp("plus_people_");
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(directory.path);
  });

  tearDownAll(() async {
    await (await files.sqliteAsyncDB).close();
    PathProviderPlatform.instance = previousPaths;
    await directory.delete(recursive: true);
  });

  setUp(() async {
    await (await files.sqliteAsyncDB).execute("DELETE FROM entities");
    museum = _Museum();
    store = PeopleEntityStore(
      gateway: museum,
      database: files,
      masterKey: () => museum.master,
    );
  });

  Future<void> sync() => store.sync(42, checkSession: () {}, onChange: () {});

  test(
    "normal UTF-8 person records round trip, appending only namespaced edits",
    () async {
      museum.put("profile", 1, _profile);
      await sync();
      expect(museum.reads, [(0, 100)]);
      expect((await files.peopleCursor(42)).time, 1);
      expect((await files.peopleCursor(7)).time, 0);
      expect(await store.hasProfile(42), isTrue);
      expect(await store.hasProfile(7), isFalse);
      final edits = [
        ImmichEdit.rename(_source, "佐藤"),
        ImmichEdit.merge(_source, null),
        ImmichEdit.exclude(_source, 2, true),
      ];
      await store.append(42, edits, checkSession: () {}, onChange: () {});
      expect(museum.edits, edits.map((e) => e.toJson()).toList());
      expect(museum.keyReads, 2);
      expect((await files.peopleCursor(42)).time, 1);
      museum.put(
        "other-device",
        5,
        ImmichEdit.rename(_source, "Earlier").toJson(),
      );
      await sync();
      expect(museum.reads.last, (0, 100));
      final rows = await store.read(42);
      expect(rows.length, 5);
      expect(rows.every((row) => row.type == EntityType.person), isTrue);
      final index = ImmichPeople.resolve(rows, 42)!;
      expect(index.persons.values.single.name, "佐藤");
      expect(index.fileToClusters.keys, {1});
      expect(index.excluded[_source], {2});
    },
  );

  test(
    "legacy rows, future schemas, cgroups and the previous Plus cache survive conflicts and tombstones",
    () async {
      final db = await files.sqliteAsyncDB;
      final legacy = {..._profile}..remove("namespace");
      final unrelated = [
        ["legacy", "person", 42, jsonEncode(legacy), 1],
        [
          "foreign",
          "person",
          42,
          jsonEncode({..._profile, "namespace": "elsewhere"}),
          2,
        ],
        [
          "future",
          "person",
          42,
          jsonEncode({..._profile, "v": 2}),
          3,
        ],
        ["native", "cgroup", 42, jsonEncode(_profile), 4],
        ["previous", "immich", 42, jsonEncode(legacy), 5000],
        ["other-account", "person", 72, jsonEncode(_profile), 6],
      ];
      await db.executeBatch(
        "INSERT INTO entities(id,type,ownerID,data,updatedAt) VALUES (?,?,?,?,?)",
        unrelated,
      );
      expect(await store.hasProfile(42), isFalse);
      expect(await store.read(42), isEmpty);
      for (final row in unrelated) {
        museum.put(row.first as String, 10, _profile);
      }
      museum.put("old-remote", 11, legacy);
      museum.put("worker", 12, _profile);
      await sync();
      expect((await store.read(42)).single.id, "worker");
      for (final id in [
        ...unrelated.map((row) => row.first as String),
        "worker",
      ]) {
        museum.remove(id, 20);
      }
      await sync();
      expect(await store.hasProfile(42), isFalse);
      expect(await store.read(42), isEmpty);
      expect((await files.peopleCursor(42)).time, 20);
      for (final initial in unrelated) {
        final current = await db.get(
          "SELECT id,type,ownerID,data,updatedAt FROM entities WHERE id=?",
          [initial.first],
        );
        expect(current.values.toList(), initial);
      }
      expect(
        await db.getOptional("SELECT id FROM entities WHERE id='old-remote'"),
        isNull,
      );
    },
  );

  test("only self-hosted web endpoints support the enhanced index", () {
    for (final address in [
      "https://api.ente.com",
      "https://API.ente.io:443/",
      "https://api.ente.io./x",
      "file:///tmp",
      "not a URL",
      "http://",
    ]) {
      expect(PeopleEntityStore.isSelfHosted(address), isFalse, reason: address);
    }
    expect(PeopleEntityStore.isSelfHosted("http://192.168.10.22:8080"), isTrue);
    expect(
      PeopleEntityStore.isSelfHosted("https://photos.example/api"),
      isTrue,
    );
  });

  test("a bulk edit saves every change in its group", () async {
    museum.put("worker", 1, _profile);
    final edits = [
      for (var id = 1; id <= 20; id++) ImmichEdit.exclude(_source, id, true),
    ];
    var changes = 0;
    await store.append(
      42,
      edits,
      checkSession: () {},
      onChange: () => changes++,
    );
    expect(changes, 20);
    expect(museum.edits.map((e) => (e as Map)["fileID"]).toSet(), {
      for (var id = 1; id <= 20; id++) id,
    });
    expect(await store.read(42), hasLength(20));
  });

  test("a missing key never generates one or advances a page", () async {
    museum.missingKey = true;
    await sync();
    expect(museum.keyReads, 0);
    museum.put("worker", 1, _profile);
    await expectLater(sync(), throwsA(isA<EntityKeyNotFound>()));
    await expectLater(
      store.append(
        42,
        [ImmichEdit.rename(_source, "A")],
        checkSession: () {},
        onChange: () {},
      ),
      throwsA(isA<EntityKeyNotFound>()),
    );
    expect(museum.edits, isEmpty);
    expect((await files.peopleCursor(42)).time, 0);
    expect(await store.read(42), isEmpty);
  });

  test("an updated app fetches the edits its older version skipped", () async {
    await (await files.sqliteAsyncDB).execute(
      "INSERT INTO entities (id, ownerID, type, data, updatedAt) "
      "VALUES (?, ?, ?, ?, ?)",
      ["ente-plus.people.cursor.2/42", 42, "ente-plus.people.cursor.2", "2", 2],
    );
    museum.put("faces", 1, {
      "namespace": "ente-plus.index",
      "v": 1,
      "kind": "faces",
      "faces": [
        [
          9,
          [0, 0, 5, 5],
          80,
          1,
          0,
        ],
      ],
      "noFaces": [7],
    });
    museum.put("worker", 1, _profile);
    museum.put("born", 2, ImmichEdit.birthDate(_source, "1990-02-28").toJson());
    await sync();
    expect(museum.reads.first.$1, 0);
    final rows = await store.read(42);
    expect(rows, hasLength(3));
    final people = ImmichPeople.resolve(rows, 42)!;
    expect(people.persons.values.single.birthDate, "1990-02-28");
    expect(people.isAnalyzed(9), isTrue);
    expect(people.isAnalyzed(7), isTrue);
  });

  test(
    "a new app session works offline without trusting a stale stock cursor",
    () async {
      museum.put("worker", 1, _profile);
      await sync();
      museum.failAt = 0;
      final service = ImmichPeopleService(
        entities: () => store,
        owner: () => 42,
        nativePeople: () async => const [],
        nativeSyncTime: () => 0,
        activate: (_, _) {},
        onSwitch: () {},
      );
      expect(await service.sync(), isFalse);
      final people = (await service.read())!;
      expect(people.persons.values.single.name, "Šárka");
      expect(people.fileToClusters.keys, {1, 2});
      expect(museum.keyReads, 1);
      museum.failAt = null;
      museum.remove("worker", 2);
      expect(await service.sync(force: true), isTrue);
      expect(await service.read(), isNull);
      expect(await service.hasWorkerIndex(), isFalse);
      expect(museum.keyReads, 1);
    },
  );

  test(
    "late commits at an existing timestamp are replayed once, including deletes",
    () async {
      museum.put("profile", 50, _profile);
      await sync();
      await sync();
      expect(museum.keyReads, 1);
      museum.put("late", 50, ImmichEdit.rename(_source, "Alex").toJson());
      await sync();
      expect(museum.reads.last, (49, 100));
      expect((await store.read(42)).length, 2);
      expect(museum.keyReads, 2);
      museum.rows.removeAt(0);
      museum.remove("profile", 50);
      await sync();
      expect((await store.read(42)).single.id, "late");
      expect(await store.hasProfile(42), isFalse);
      expect(museum.keyReads, 2);
    },
  );

  for (final withTies in [false, true]) {
    test(
      "the timestamp boundary is complete with Museum WITH TIES = $withTies",
      () async {
        museum.withTies = withTies;
        for (var i = 1; i < 100; i++) {
          museum.remove("gone-$i", i);
        }
        museum.remove("gone-boundary", 100);
        museum.put("profile", 100, _profile);
        museum.put("rename", 100, ImmichEdit.rename(_source, "Ana").toJson());
        await sync();
        expect((await files.peopleCursor(42)).time, 100);
        expect((await store.read(42)).length, 2);
        expect(museum.reads, [(0, 100), (withTies ? 100 : 99, 100)]);
      },
    );
  }

  test("a full page of ties is retried at a larger limit", () async {
    for (var i = 0; i < 100; i++) {
      museum.remove("gone-$i", 10);
    }
    museum.put("profile", 10, _profile);
    await sync();
    expect(museum.reads, [(0, 100), (0, 5000)]);
    expect((await store.read(42)).single.id, "profile");
    expect((await files.peopleCursor(42)).time, 10);
  });

  test("ambiguous timestamp at Museum's maximum cannot skip records", () async {
    for (var i = 0; i < 5000; i++) {
      museum.remove("gone-$i", 10);
    }
    await expectLater(sync(), throwsStateError);
    expect(museum.reads, [(0, 100), (0, 5000)]);
    expect((await files.peopleCursor(42)).time, 0);
  });

  test("a failed page is replayed after the last committed page", () async {
    museum.put("profile", 1, _profile);
    for (var i = 2; i <= 100; i++) {
      museum.remove("gone-$i", i);
    }
    museum.failAt = 99;
    await expectLater(sync(), throwsStateError);
    expect((await files.peopleCursor(42)).time, 99);
    expect((await store.read(42)).single.id, "profile");
    museum.failAt = null;
    museum.remove("profile", 101);
    await sync();
    expect((await files.peopleCursor(42)).time, 101);
    expect(await store.read(42), isEmpty);
  });

  test(
    "unexpected owner or interrupted session cannot publish a stale page",
    () async {
      museum.put("foreign", 1, _profile, owner: 7);
      await expectLater(sync(), throwsStateError);
      museum.rows.clear();
      museum.put("profile", 2, _profile);
      var checks = 0;
      await expectLater(
        store.sync(
          42,
          checkSession: () {
            checks++;
            if (checks == 6) {
              throw StateError("logged out during the database transaction");
            }
          },
          onChange: () => fail("A cancelled page must not be announced"),
        ),
        throwsStateError,
      );
      expect((await files.peopleCursor(42)).time, 0);
      expect(await store.read(42), isEmpty);
    },
  );
}
