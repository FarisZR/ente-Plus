import "dart:convert";

import "package:flutter_test/flutter_test.dart";
import "package:photos/gateways/entity/models/type.dart";
import "package:photos/models/immich_people.dart";
import "package:photos/models/local_entity_data.dart";
import "package:photos/models/ml/face/person.dart";

const _a = "00000000-0000-4000-8000-00000000000a";
const _b = "00000000-0000-4000-8000-00000000000b";
const _c = "00000000-0000-4000-8000-00000000000c";
const _d = "00000000-0000-4000-8000-00000000000d";
const _absent = "10000000-0000-4000-8000-000000000000";

LocalEntityData _row(
  Map<String, Object?> data, {
  int time = 1,
  int owner = 42,
  String? id,
  EntityType type = EntityType.person,
}) => LocalEntityData(
  id: id ?? "entity-${data['sourceId']}-$time",
  ownerID: owner,
  type: type,
  data: jsonEncode(data),
  updatedAt: time,
);

List<Object> _face(int fileID, {int left = 0, int count = 1, int part = 0}) => [
  fileID,
  [left, 0, left + 1000, 1000],
  80,
  count,
  part,
];

String _faceID(int fileID, {int left = 0}) =>
    "${fileID}_${left}_0_${left + 1000}_1000";

LocalEntityData _person(
  String id,
  List<int> files, {
  String name = "",
  int time = 1,
  int? avatarID,
  Object? suggested,
  Object? faces,
  Object? similar,
}) => _row({
  "v": 1,
  "namespace": "ente-plus.people",
  "kind": "person",
  "sourceId": id,
  "name": name,
  "avatar": "AQID",
  "avatarMime": "image/jpeg",
  "avatarFileID": ?avatarID,
  "fileIDs": files,
  "suggestedMergeInto": ?suggested,
  "faces": faces ?? [for (final id in files) _face(id)],
  "similar": ?similar,
}, time: time);

var _time = 1;

LocalEntityData _edit(ImmichEdit change) =>
    _row(change.toJson(), time: ++_time);

LocalEntityData _native(String id, PersonData person) =>
    _row(person.toJson(), id: id, type: EntityType.cgroup);

ImmichPeople _resolve(
  List<LocalEntityData> rows, [
  List<LocalEntityData> native = const [],
]) => ImmichPeople.resolve(rows, 42, native: native)!;

Map<String, Set<int>> _groups(ImmichPeople people) => {
  for (final MapEntry(key: id, value: faces) in people.clusters.entries)
    ?ImmichPeople.sourceOf(id): faces.map(ImmichPeople.fileIDOf).toSet(),
};

void main() {
  setUp(() => _time = 1);

  test("every edit is one change that older versions can skip", () {
    Map<String, dynamic> envelope(String id) => {
      "v": 1,
      "namespace": "ente-plus.people",
      "kind": "edit",
      "sourceId": id,
    };
    final edits = {
      ImmichEdit.rename(_a, " Sam "): {"name": "Sam"},
      ImmichEdit.hide(_a, true): {"hidden": true},
      ImmichEdit.pin(_a, true): {"pinned": true},
      ImmichEdit.merge(_a, null): {"mergeInto": null},
      ImmichEdit.exclude(_a, 3, true): {"fileID": 3, "excluded": true},
      ImmichEdit.include(_a, 3, true, [0, 0, 9, 9]): {
        "fileID": 3,
        "included": true,
        "face": [0, 0, 9, 9],
      },
      ImmichEdit.reject(_a, _b, true): {"notPerson": _b, "rejected": true},
      ImmichEdit.birthDate(_a, "1990-02-03"): {"birthDate": "1990-02-03"},
      ImmichEdit.contact(_a, "a@example.org", 7): {
        "email": "a@example.org",
        "userID": 7,
      },
      ImmichEdit.cover(_a, _faceID(3)): {"avatarFaceID": _faceID(3)},
      ImmichEdit.hideFromMemories(_a, true): {"hideFromMemories": true},
      ImmichEdit.create(_a, true): {"created": true},
      ImmichEdit.split(_a, _b, [_faceID(3)]): {
        "splitFrom": _b,
        "faces": [_faceID(3)],
      },
    };
    for (final MapEntry(key: edit, value: change) in edits.entries) {
      expect(edit.toJson(), {...envelope(_a), ...change});
      expect(ImmichPeople.supports(edit.toJson()), isTrue, reason: "$change");
      expect(
        ImmichPeople.supports({...edit.toJson(), "future": 1}),
        isFalse,
        reason: "$change",
      );
    }
    for (final bad in [
      {"birthDate": "1990-13-40"},
      {"fileID": 0, "excluded": true},
      {
        "fileID": 3,
        "included": true,
        "face": [9, 9, 0, 0],
      },
      {"mergeInto": "someone"},
      {
        "splitFrom": _b,
        "faces": ["3"],
      },
    ]) {
      expect(ImmichPeople.supports({...envelope(_a), ...bad}), isFalse);
    }
  });

  test("foreign, malformed and future rows cannot replace native people", () {
    final good = jsonDecode(_person(_a, [1]).data) as Map<String, dynamic>;
    for (final change in [
      {"namespace": "ente"},
      {"v": 2},
      {"v": 1.0},
      {"kind": "other"},
      {"sourceId": "x"},
      {"fileIDs": "1"},
      {
        "fileIDs": [0],
      },
    ]) {
      expect(
        ImmichPeople.resolve([
          _row({...good, ...change}),
        ], 42),
        isNull,
      );
    }
    expect(ImmichPeople.resolve([_row(good, owner: 7)], 42), isNull);
    expect(
      ImmichPeople.resolve([_row(good, type: EntityType.cgroup)], 42),
      isNull,
    );
    expect(ImmichPeople.resolve([_edit(ImmichEdit.rename(_a, "A"))], 42), null);
  });

  test("a group becomes a person once it has a name or is ignored", () {
    final rows = [
      _person(_a, [1, 2]),
      _person(_b, [3]),
    ];
    var people = _resolve(rows);
    expect(people.persons, isEmpty);
    expect(_groups(people), {
      _a: {1, 2},
      _b: {3},
    });
    expect(people.portraits.keys, {"cluster_$_a", "cluster_$_b"});

    rows
      ..add(_edit(ImmichEdit.rename(_a, "Alex")))
      ..add(_edit(ImmichEdit.hide(_b, true)));
    people = _resolve(rows);
    expect(people.persons[_a]!.name, "Alex");
    expect(people.persons[_a]!.isIgnored, isFalse);
    expect(people.persons[_b]!.isIgnored, isTrue);
    expect(people.clusterToPerson, {"cluster_$_a": _a, "cluster_$_b": _b});
    // Ente reads the same people back from the encrypted entity.
    final stored = PersonData.fromJson(
      jsonDecode(people.entities[_a]!.data) as Map<String, dynamic>,
    );
    expect(stored.name, "Alex");
    expect(stored.assigned.single.faces, {_faceID(1), _faceID(2)});

    rows
      ..add(_edit(ImmichEdit.rename(_a, "")))
      ..add(_edit(ImmichEdit.hide(_b, false)));
    expect(_resolve(rows).persons, isEmpty);
  });

  test("merges are visible before and after naming, and can be undone", () {
    final rows = [
      _person(_a, [1]),
      _person(_b, [2]),
      _person(_c, [3]),
      _edit(ImmichEdit.merge(_b, _a)),
      _edit(ImmichEdit.merge(_c, _b)),
    ];
    expect(_groups(_resolve(rows)), {
      _a: {1, 2, 3},
    });
    rows.add(_edit(ImmichEdit.rename(_a, "Alex")));
    final people = _resolve(rows);
    expect(people.personToClusters[_a], {
      "cluster_$_a",
      "cluster_$_b",
      "cluster_$_c",
    });
    // Someone ignored one of them separately, such as on another device.
    rows.add(_edit(ImmichEdit.hide(_c, true)));
    expect(_resolve(rows).persons[_c]!.isHidden, isTrue);
    rows
      ..add(_edit(ImmichEdit.hide(_c, false)))
      ..add(_edit(ImmichEdit.merge(_b, null)));
    final separated = _resolve(rows);
    expect(separated.personToClusters, {
      _a: {"cluster_$_a"},
    });
    expect(_groups(separated), {
      _a: {1},
      _b: {2, 3},
    });
  });

  test("merge cycles and missing targets resolve the same everywhere", () {
    final rows = [
      for (final (i, id) in [_a, _b, _c, _d].indexed) _person(id, [i + 1]),
      _edit(ImmichEdit.merge(_a, _b)),
      _edit(ImmichEdit.merge(_b, _c)),
      _edit(ImmichEdit.merge(_c, _b)),
      _edit(ImmichEdit.merge(_d, _absent)),
    ];
    final expected = {
      _b: {1, 2, 3},
      _d: {4},
    };
    expect(_groups(_resolve(rows)), expected);
    expect(_groups(_resolve(rows.reversed.toList())), expected);
  });

  test("the worker's own links respect names, ignores and separations", () {
    final rows = [
      _person(_a, [1]),
      _person(_b, [2], suggested: _a),
      _person(
        _c,
        [1, 3],
        suggested: _a,
        faces: [_face(1, left: 5000), _face(3)],
      ),
    ];
    expect(_groups(_resolve(rows)), {
      _a: {1, 2},
      _c: {1, 3},
    }, reason: "two faces in one photo are two people");
    for (final edit in [
      ImmichEdit.rename(_b, "Bo"),
      ImmichEdit.hide(_b, true),
      ImmichEdit.reject(_a, _b, true),
      ImmichEdit.merge(_b, null),
    ]) {
      expect(_resolve([...rows, _edit(edit)]).roots[_b], _b);
    }
    // The decision outlives an updated record of the worker.
    rows
      ..add(_edit(ImmichEdit.merge(_b, null)))
      ..add(_person(_b, [2, 5], suggested: _a, time: 50));
    expect(_resolve(rows).roots[_b], _b);
  });

  test("a removed face can be found, named and brought back", () {
    final rows = [
      _person(_a, [1, 2], name: "Alex"),
      _edit(ImmichEdit.exclude(_a, 2, true)),
    ];
    var people = _resolve(rows);
    final loose = "cluster_${_faceID(2)}";
    expect(people.persons[_a]!.assigned.single.faces, {_faceID(1)});
    expect(people.persons[_a]!.rejectedFaceIDs, [_faceID(2)]);
    expect(people.faceToCluster[_faceID(2)], loose);
    expect(ImmichPeople.sourceOf(loose), isNull);
    expect(ImmichPeople.looseFaceOf(loose)!.fileID, 2);

    rows.add(_edit(ImmichEdit.exclude(_a, 2, false)));
    people = _resolve(rows);
    expect(people.persons[_a]!.assigned.single.faces, hasLength(2));
    expect(people.persons[_a]!.rejectedFaceIDs, isEmpty);
  });

  test("photos and faces can be added to a person by hand", () {
    final rows = [
      _person(_a, [1], name: "Alex"),
      _row({
        "namespace": "ente-plus.index",
        "v": 1,
        "kind": "faces",
        "faces": [_face(8, left: 500)],
        "noFaces": [9],
      }),
      _edit(ImmichEdit.include(_a, 9, true)),
      // The detector has moved the box since.
      _edit(ImmichEdit.include(_a, 8, true, [600, 0, 1600, 1000])),
    ];
    final people = _resolve(rows);
    final loose = _faceID(8, left: 500);
    expect(people.persons[_a]!.manuallyAssigned, [9]);
    expect(people.personToClusters[_a], {"cluster_$_a", "cluster_$loose"});
    expect(people.isAnalyzed(8), isTrue);
    expect(people.isAnalyzed(9), isTrue);
    expect(people.isAnalyzed(10), isFalse);

    rows.add(_edit(ImmichEdit.include(_a, 8, false)));
    expect(_resolve(rows).personToClusters[_a], {"cluster_$_a"});
  });

  test("someone the worker has no profile of can be named", () {
    final people = _resolve([
      _person(_a, [1]),
      _edit(ImmichEdit.create(_b, true)),
      _edit(ImmichEdit.include(_b, 8, true, [0, 0, 1000, 1000])),
      _edit(ImmichEdit.rename(_b, "Bo")),
    ]);
    expect(people.persons[_b]!.name, "Bo");
    expect(people.persons[_b]!.assigned.single.faces, {_faceID(8)});
  });

  test("a mixed group can be split and joined again", () {
    final rows = [
      _person(_a, [1, 2, 3], name: "Alex"),
      _edit(ImmichEdit.split(_b, _a, [_faceID(2), _faceID(3)])),
      _edit(ImmichEdit.split(_c, _b, [_faceID(3)])),
    ];
    var people = _resolve(rows);
    expect(_groups(people), {
      _a: {1},
      _b: {2},
      _c: {3},
    });
    expect(people.owners[_faceID(3)], _c);
    // Later photos of the same people still arrive.
    rows.add(_person(_a, [1, 2, 3, 4], name: "Alex", time: 90));
    expect(_groups(_resolve(rows))[_a], {1, 4});
    rows
      ..add(_edit(ImmichEdit.merge(_b, _a)))
      ..add(_edit(ImmichEdit.merge(_c, _a)));
    people = _resolve(rows);
    expect(people.persons.keys, [_a]);
    expect(people.personToClusters[_a], hasLength(3));
  });

  test("a merged person keeps what was known about either one", () {
    final people = _resolve([
      _person(_a, [1], name: "Alex"),
      _person(_b, [2]),
      _edit(ImmichEdit.birthDate(_b, "1990-02-03")),
      _edit(ImmichEdit.contact(_b, "a@example.org", 7)),
      _edit(ImmichEdit.pin(_b, true)),
      _edit(ImmichEdit.merge(_b, _a)),
    ]);
    final person = people.persons[_a]!;
    expect(
      (person.birthDate, person.email, person.userID, person.isPinned),
      ("1990-02-03", "a@example.org", 7, true),
    );
  });

  group("a person who was named in Ente before", () {
    PersonData native(String name, List<int> files) => PersonData(
      name: name,
      birthDate: "1980-05-06",
      isPinned: true,
      assigned: [
        ClusterInfo(
          id: "cluster_x",
          faces: {for (final id in files) "${id}_1_1_2_2"},
        ),
      ],
    );

    test("keeps the name and details if nearly all photos agree", () {
      final rows = [
        _person(_a, [1, 2, 3, 4, 5, 6]),
        _person(_b, [1, 2, 3, 20, 21]),
      ];
      final people = _resolve(rows, [
        _native("ente", native("Alex", [1, 2, 3, 4, 5])),
      ]);
      expect(people.persons.keys, [_a]);
      expect(people.persons[_a]!.birthDate, "1980-05-06");
      expect(people.personID("ente"), _a);
      // A choice made for the worker's profile wins.
      rows
        ..add(_edit(ImmichEdit.birthDate(_a, null)))
        ..add(_edit(ImmichEdit.pin(_a, false)));
      final edited = _resolve(rows, [
        _native("ente", native("Alex", [1, 2, 3, 4, 5])),
      ]);
      expect(edited.persons[_a]!.birthDate, isNull);
      expect(edited.persons[_a]!.isPinned, isFalse);
    });

    test("is found by a unique name, but not by a few shared photos", () {
      final people = _resolve(
        [
          _person(_a, [1, 2], name: "Alex"),
          _person(_b, [3, 4, 5]),
        ],
        [
          _native("alex", native("alex ", [90])),
          _native("bo", native("Bo", [3, 4, 5])),
        ],
      );
      expect(people.aliases, {"alex": _a});
      expect(people.persons[_a]!.birthDate, "1980-05-06");
    });
  });

  test("the worker asks about groups that look alike", () {
    final rows = [
      _person(_a, [1, 2], name: "Alex"),
      _person(
        _b,
        [3, 4, 5],
        similar: [
          [_a, 400],
          [_absent, 100],
        ],
      ),
      _person(
        _c,
        [1, 2, 6],
        similar: [
          [_a, 300],
        ],
      ),
      _person(
        _d,
        [7],
        similar: [
          [_a, 200],
        ],
      ),
    ];
    final people = _resolve(rows);
    // Together in a photo, or too few photos to tell.
    expect(people.suggestions, [
      (personID: _a, clusterID: "cluster_$_b", distance: 0.4),
    ]);
    expect(people.distances[_d], {_a: 0.2});
    rows.add(_edit(ImmichEdit.reject(_a, _b, true)));
    final rejected = _resolve(rows);
    expect(rejected.suggestions, isEmpty);
    expect(rejected.rejections[_a], {"cluster_$_b"});
  });

  test("a portrait of a removed photo is not shown", () {
    final rows = [
      _person(_a, [1, 2], name: "Alex", avatarID: 2),
    ];
    expect(_resolve(rows).portraits[_a]!.fileID, 2);
    rows.add(_edit(ImmichEdit.exclude(_a, 2, true)));
    expect(_resolve(rows).portraits, isEmpty);
  });

  test("an earlier worker without faces still groups photos", () {
    final data = jsonDecode(_person(_a, [1, 2], name: "Alex").data) as Map;
    final people = _resolve([
      _row({...data.cast()}..remove("faces")),
    ]);
    expect(people.hasFaces, isFalse);
    expect(people.fileToClusters.keys, {1, 2});
    expect(people.persons[_a]!.name, "Alex");
  });
}
