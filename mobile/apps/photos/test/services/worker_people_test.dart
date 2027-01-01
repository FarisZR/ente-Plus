import "dart:convert";
import "dart:io";

import "package:dio/dio.dart";
import "package:flutter_secure_storage/flutter_secure_storage.dart";
import "package:flutter_test/flutter_test.dart";
import "package:package_info_plus/package_info_plus.dart";
import "package:path_provider_platform_interface/path_provider_platform_interface.dart";
import "package:photos/core/configuration.dart";
import "package:photos/db/ml/db.dart";
import "package:photos/db/ml/worker_faces_db.dart";
import "package:photos/gateways/entity/models/type.dart";
import "package:photos/models/file/file.dart";
import "package:photos/models/immich_people.dart";
import "package:photos/models/local_entity_data.dart";
import "package:photos/models/ml/face/person.dart";
import "package:photos/service_locator.dart";
import "package:photos/services/immich_people_service.dart";
import "package:photos/services/machine_learning/face_ml/feedback/cluster_feedback.dart";
import "package:photos/services/machine_learning/face_ml/person/person_service.dart";
import "package:photos/services/people_entity_store.dart";
import "package:photos/services/worker_person_service.dart";
import "package:shared_preferences/shared_preferences.dart";
import "package:worker_pool/worker_pool.dart";

const _a = "00000000-0000-4000-8000-00000000000a";
const _b = "00000000-0000-4000-8000-00000000000b";
const _c = "00000000-0000-4000-8000-00000000000c";
const _clusterA = "cluster_$_a";
const _clusterB = "cluster_$_b";
const _clusterC = "cluster_$_c";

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

class _Entities extends Fake implements PeopleEntityStore {
  final rows = <LocalEntityData>[];
  int writes = 0;

  void _add(Map<String, dynamic> data) => rows.add(
    LocalEntityData(
      id: "row-${rows.length}",
      ownerID: 42,
      type: EntityType.person,
      updatedAt: rows.length + 1,
      data: jsonEncode(data),
    ),
  );

  void person(
    String id,
    List<int> files, {
    int faces = 1,
    Map<int, int> parts = const {},
    List<Object> similar = const [],
  }) => _add({
    "namespace": "ente-plus.people",
    "v": 1,
    "kind": "person",
    "sourceId": id,
    "name": "",
    "fileIDs": files,
    "avatar": "AQID",
    "avatarMime": "image/jpeg",
    "avatarFileID": files.first,
    "faces": [
      for (final file in files)
        [
          file,
          [0, 0, 1000 + file, 1000],
          80,
          faces,
          parts[file] ?? 0,
        ],
    ],
    "similar": similar,
  });

  @override
  Future<List<LocalEntityData>> read(int owner) async => [...rows];

  @override
  Future<bool> hasProfile(int owner) async => true;

  @override
  Future<void> append(
    int owner,
    Iterable<ImmichEdit> edits, {
    required void Function() checkSession,
    required void Function() onChange,
  }) async {
    writes++;
    for (final edit in edits) {
      expect(ImmichPeople.supports(edit.toJson()), isTrue);
      _add(edit.toJson());
    }
    onChange();
  }
}

String _faceID(int file) => "${file}_0_0_${1000 + file}_1000";

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late PathProviderPlatform previousPaths;
  late _Entities entities;
  late WorkerFacesDB db;
  final feedback = ClusterFeedbackService.instance;

  setUpAll(() async {
    await WorkerPool.shared.start();
    directory = await Directory.systemTemp.createTemp("plus_worker_people_");
    previousPaths = PathProviderPlatform.instance;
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
  });

  tearDownAll(() async {
    await WorkerPool.shared.stop();
    PathProviderPlatform.instance = previousPaths;
    await directory.delete(recursive: true);
  });

  setUp(() async {
    entities = _Entities();
    final service = ImmichPeopleService(
      entities: () => entities,
      owner: () => 42,
      files: () async => {
        for (var id = 1; id < 20; id++) id: EnteFile()..uploadedFileID = id,
      },
      nativePeople: () async => const [],
      nativeSyncTime: () => 0,
      activate: (_, _) {},
      onSwitch: () {},
    );
    MLDataDB.worker = db = WorkerFacesDB(service);
    PersonService.worker = WorkerPersonService(service);
    addTearDown(() {
      MLDataDB.worker = null;
      PersonService.worker = null;
    });
  });

  PersonService persons() => PersonService.instance;
  Future<PersonData> data(String id) async =>
      (await persons().getPerson(id))!.data;

  test("Ente's own screens name, edit and forget a worker's person", () async {
    entities.person(_a, [1, 2, 3]);
    expect(await persons().getPersons(), isEmpty);
    expect(await db.clusterIdToFaceCount(), {_clusterA: 3});

    final created = await persons().addPerson(
      name: "Alex",
      clusterID: _clusterA,
      birthdate: "1990-02-03",
      isPinned: true,
    );
    expect(created.remoteID, _a);
    expect(entities.writes, 1);
    await persons().updateAttributes(
      _a,
      name: "Alexa",
      birthDate: "1991-02-03",
      hideFromMemories: true,
    );
    var person = await data(_a);
    expect(
      (person.name, person.birthDate, person.isPinned, person.hideFromMemories),
      ("Alexa", "1991-02-03", true, true),
    );
    expect(await db.getFileIDsOfPersonID(_a), unorderedEquals([1, 2, 3]));
    expect(await db.getPersonToClusterIDs(), {
      _a: {_clusterA},
    });

    // Ente clears a birthday with an empty text.
    await persons().updateAttributes(_a, birthDate: "");
    person = await data(_a);
    expect(person.birthDate ?? "", isEmpty);

    await persons().deletePerson(_a);
    expect(await persons().getPerson(_a), isNull);
    expect(await db.clusterIdToFaceCount(), {_clusterA: 3});
  });

  test("groups join a person and leave again", () async {
    entities
      ..person(_a, [1, 2])
      ..person(_b, [3, 4])
      ..person(_c, [5]);
    final alex = await persons().addPerson(name: "Alex", clusterID: _clusterA);
    final writes = entities.writes;
    await feedback.addClustersToExistingPerson(
      person: alex,
      clusterIDs: [_clusterB, _clusterC],
    );
    expect(entities.writes, writes + 1);
    expect(await db.getPersonClusterIDs(_a), {_clusterA, _clusterB, _clusterC});

    await persons().removeClusterToPerson(personID: _a, clusterID: _clusterB);
    expect(await db.getPersonClusterIDs(_a), {_clusterA, _clusterC});
    expect(await db.clusterIdToFaceCount(), {
      _clusterA: 2,
      _clusterB: 2,
      _clusterC: 1,
    });
    // Without the profile that gave the person its ID, the others keep it.
    await db.removeClusterToPerson(personID: _a, clusterID: _clusterA);
    final left = (await persons().getPersons()).single;
    expect((left.remoteID, left.data.name), (_c, "Alex"));
  });

  test("several named people become one", () async {
    entities
      ..person(_a, [1, 2])
      ..person(_b, [3]);
    await persons().addPerson(name: "Alex", clusterID: _clusterA);
    await persons().addPerson(
      name: "Sasha",
      clusterID: _clusterB,
      birthdate: "1990-02-03",
    );
    await db.mergePersons(_a, [_a, _b]);
    final person = (await persons().getPersons()).single.data;
    expect((person.name, person.birthDate), ("Alex", "1990-02-03"));
    expect(person.assigned, hasLength(2));
  });

  test("wrong photos leave a person and do not come back", () async {
    entities.person(_a, [1, 2, 3]);
    final alex = await persons().addPerson(name: "Alex", clusterID: _clusterA);
    await feedback.removeFilesFromPerson([
      EnteFile()..uploadedFileID = 2,
    ], alex);
    expect(await db.getFaceIDsForPerson(_a), {_faceID(1), _faceID(3)});
    expect((await data(_a)).rejectedFaceIDs, [_faceID(2)]);

    final cluster = await feedback.removeFaceFromPerson(
      _faceID(3),
      (await persons().getPerson(_a))!,
    );
    expect(cluster, "cluster_${_faceID(3)}");
    expect(await db.getFaceIDsForPerson(_a), {_faceID(1)});
    // The plus button next to the face names someone new, or the same person.
    final bo = await persons().addPerson(name: "Bo", clusterID: cluster);
    expect(await db.getFileIDsOfPersonID(bo.remoteID), [3]);
    await feedback.addClusterToExistingPerson(
      person: (await persons().getPerson(_a))!,
      clusterID: cluster,
    );
    expect(await db.getFaceIDsForPerson(_a), {_faceID(1), _faceID(3)});
    expect(await db.getFileIDsOfPersonID(bo.remoteID), isEmpty);
  });

  test("photos can be assigned by hand", () async {
    entities.person(_a, [1]);
    await persons().addPerson(name: "Alex", clusterID: _clusterA);
    await persons().addManualFileAssignments(personID: _a, fileIDs: {1, 7, 8});
    expect((await data(_a)).manuallyAssigned, unorderedEquals([7, 8]));
    await feedback.removeFilesFromPerson([
      EnteFile()..uploadedFileID = 7,
    ], (await persons().getPerson(_a))!);
    expect((await data(_a)).manuallyAssigned, [8]);
  });

  test("any number of groups can be ignored at once", () async {
    entities
      ..person(_a, [1])
      ..person(_b, [2])
      ..person(_c, [3]);
    var progress = (0, 0);
    await feedback.ignoreClusters([
      _clusterA,
      _clusterB,
    ], onProgress: (done, total) => progress = (done, total));
    expect(progress, (2, 2));
    expect(entities.writes, 1);
    final ignored = await persons().getPersons();
    expect(ignored.map((person) => person.remoteID), [_a, _b]);
    expect(ignored.every((person) => person.data.isIgnored), isTrue);
    expect((await db.recognizedFaces())!.single.personId, _clusterC);
    await persons().deletePerson(_a);
    expect((await persons().getPersons()).single.remoteID, _b);
  });

  test("a mixed group is split into its people", () async {
    entities.person(_a, [1, 2, 3, 4, 5], parts: {4: 1, 5: 1});
    final parts = await feedback.splitCluster(_clusterA);
    expect(parts.values.map((faces) => faces.toSet()), [
      {_faceID(1), _faceID(2), _faceID(3)},
      {_faceID(4), _faceID(5)},
    ]);
    expect(await db.clusterIdToFaceCount(), {
      for (final MapEntry(key: id, value: faces) in parts.entries)
        id: faces.length,
    });
    // Nothing left to separate.
    expect((await feedback.splitCluster(_clusterA)).keys, [_clusterA]);
  });

  test("questions use the worker's comparison and remember a no", () async {
    entities
      ..person(_a, [1, 2])
      ..person(
        _b,
        [3, 4, 5],
        similar: [
          [_a, 380],
        ],
      );
    await persons().addPerson(name: "Alex", clusterID: _clusterA);
    expect((await db.suggestions())!.single.clusterID, _clusterB);
    expect(await db.similarities(_clusterB, [_a]), {_a: closeTo(.62, .001)});
    await db.captureNotPersonFeedback(personID: _a, clusterID: _clusterB);
    expect(await db.suggestions(), isEmpty);
    expect(await db.getPersonIgnoredClusters(_a), {_clusterB});
    await db.removeNotPersonFeedback(personID: _a, clusterID: _clusterB);
    expect(await db.suggestions(), hasLength(1));
  });

  test("covers and portraits come from the worker", () async {
    entities.person(_a, [1, 2], faces: 3);
    expect(await db.portrait(_clusterA), [1, 2, 3]);
    await persons().addPerson(name: "Alex", clusterID: _clusterA);
    expect(await db.portrait(_a), [1, 2, 3]);
    final face = await persons().getCoverFace(
      fileID: 2,
      avatarFaceID: _faceID(2),
      personID: _a,
    );
    expect(face!.faceID, _faceID(2));
    expect(face.detection.box.width, closeTo(.01002, .0001));
    // Two people in every photo were not recognized.
    expect(await db.getAllFileIDsOfFaceIDsNotInAnyCluster(), {1, 2});
  });
}
