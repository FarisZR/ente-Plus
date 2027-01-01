import "dart:convert";

import "package:flutter_test/flutter_test.dart";
import "package:photos/gateways/entity/models/type.dart";
import "package:photos/models/immich_people.dart";
import "package:photos/models/local_entity_data.dart";

const _a = "00000000-0000-4000-8000-00000000000a";
const _b = "00000000-0000-4000-8000-00000000000b";
const _c = "00000000-0000-4000-8000-00000000000c";
const _d = "00000000-0000-4000-8000-00000000000d";
const _e = "00000000-0000-4000-8000-00000000000e";
const _f = "00000000-0000-4000-8000-00000000000f";
const _absent = "10000000-0000-4000-8000-000000000000";

LocalEntityData row(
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

LocalEntityData person(
  String id,
  List<int> files, {
  String name = "",
  int time = 1,
  int? avatarID,
  String avatar = "AQID",
  Object? suggested,
}) => row({
  "v": 1,
  "namespace": "ente-plus.people",
  "kind": "person",
  "sourceId": id,
  "name": name,
  "avatar": avatar,
  "avatarMime": "image/webp",
  "avatarFileID": ?avatarID,
  "fileIDs": files,
  "suggestedMergeInto": ?suggested,
}, time: time);

LocalEntityData edit(ImmichEdit change, {int time = 2, String? id}) =>
    row(change.toJson(), time: time, id: id);

void main() {
  test(
    "wire format uses ordinary person JSON with a namespaced single edit",
    () {
      expect(entityTypeFromString("immich"), EntityType.unknown);
      expect(EntityType.person.isZipped, isFalse);
      expect(ImmichEdit.rename(_a, " Sam ").toJson(), {
        "v": 1,
        "namespace": "ente-plus.people",
        "kind": "edit",
        "sourceId": _a,
        "name": "Sam",
      });
      expect(ImmichEdit.merge(_b, null).toJson(), {
        "v": 1,
        "namespace": "ente-plus.people",
        "kind": "edit",
        "sourceId": _b,
        "mergeInto": null,
      });
      expect(ImmichEdit.exclude(_b, 30, true).toJson(), {
        "v": 1,
        "namespace": "ente-plus.people",
        "kind": "edit",
        "sourceId": _b,
        "fileID": 30,
        "excluded": true,
      });
    },
  );

  test(
    "restoring a former child's match after a merge edits the correct source",
    () {
      final rows = [
        person(_a, [1]),
        person(_b, [2]),
        edit(ImmichEdit.exclude(_b, 2, true)),
        edit(ImmichEdit.merge(_b, _a), time: 3),
      ];
      final before = ImmichPeople.resolve(rows, 42, {1, 2})!;
      expect(before.visible.single.fileIDs, {1});
      final target = before.removed.single;
      expect(target.sourceId, _b);
      expect(target.excluded, {2});
      rows.add(edit(ImmichEdit.exclude(target.sourceId, 2, false), time: 4));
      final after = ImmichPeople.resolve(rows, 42, {1, 2})!;
      expect(after.visible.single.fileIDs, {1, 2});
      expect(after.removed, isEmpty);
    },
  );

  test("automatic groups respect names, hides and permanent separation", () {
    final rows = [
      person(_a, [1]),
      person(_b, [2], suggested: _a),
      edit(ImmichEdit.rename(_a, "Alex")),
    ];
    ImmichPeople result() => ImmichPeople.resolve(rows, 42, {1, 2, 3})!;
    final combined = result().visible.single;
    expect(combined.sourceId, _a);
    expect(combined.name, "Alex");
    expect(combined.fileIDs, {1, 2});
    expect(combined.merged.single.sourceId, _b);
    rows.add(edit(ImmichEdit.hide(_a, true), time: 3));
    expect(result().visible, isEmpty);
    expect(result().hidden.single.fileIDs, {1, 2});
    rows.add(edit(ImmichEdit.hide(_a, false), time: 4));
    rows.add(edit(ImmichEdit.merge(_b, null), time: 5));
    rows.add(person(_b, [2, 3], suggested: _a, time: 6));
    expect(result().visible.map((p) => p.sourceId), [_a, _b]);
    expect(result().visible.last.fileIDs, {2, 3});
  });

  test("manual merge history on either end protects the source forever", () {
    final rows = [
      person(_a, [1], suggested: _f),
      person(_b, [2], suggested: _f),
      person(_c, [3], suggested: _f),
      person(_d, [4], suggested: _f),
      person(_e, [5], suggested: _f),
      person(_f, [6]),
      edit(ImmichEdit.merge(_a, _b)),
      edit(ImmichEdit.merge(_a, null), time: 3),
      edit(ImmichEdit.merge(_c, _absent)),
      edit(ImmichEdit.rename(_d, "Pat")),
      edit(ImmichEdit.hide(_e, true)),
    ];
    final people = ImmichPeople.resolve(rows, 42, {1, 2, 3, 4, 5, 6})!;
    expect(people.visible.map((p) => p.sourceId), [_d, _a, _b, _c, _f]);
    expect(people.hidden.single.sourceId, _e);
    expect(people.visible.every((p) => p.fileIDs.length == 1), isTrue);
  });

  test(
    "suggestions follow manual roots and reject raw and sibling overlaps",
    () {
      final rows = [
        person(_f, [6, 90]),
        person(_e, [5, 91]),
        edit(ImmichEdit.merge(_e, _f)),
        person(_a, [1, 9], suggested: _e),
        person(_b, [2, 9], suggested: _f),
        person(_c, [3, 90], suggested: _e),
        person(_d, [4, 91], suggested: _f),
      ];
      for (final input in [rows, rows.reversed.toList()]) {
        final people = ImmichPeople.resolve(input, 42, {1, 2, 3, 4, 5, 6})!;
        expect(people.visible.map((p) => p.sourceId), [_f, _b, _c, _d]);
        expect(people.visible.first.fileIDs, {1, 5, 6});
        expect(people.visible.first.merged.map((p) => p.sourceId).toSet(), {
          _a,
          _e,
        });
      }
    },
  );

  test(
    "suggestions cannot form cycles or chains, malformed fields are inert",
    () {
      final people = ImmichPeople.resolve(
        [
          person(_a, [1], suggested: _b),
          person(_b, [2], suggested: _c),
          person(_c, [3], suggested: 42),
          person(_d, [4], suggested: _e),
          person(_e, [5], suggested: _d),
          person(_f, [6], suggested: _f),
          person(_absent, [7], suggested: "not-a-uuid"),
        ],
        42,
        {1, 2, 3, 4, 5, 6, 7},
      )!;
      expect(people.visible.map((p) => p.sourceId), [
        _c,
        _a,
        _d,
        _e,
        _f,
        _absent,
      ]);
      expect(people.visible.first.fileIDs, {2, 3});
    },
  );

  test("Only them matches exactly the selected visible profiles", () {
    final index = ImmichPeople.resolve(
      [
        person(_a, [1, 2, 3, 4, 5, 6]),
        person(_b, [2, 3]),
        person(_c, [3]),
        person(_d, [4]),
        edit(ImmichEdit.hide(_d, true)),
        edit(ImmichEdit.exclude(_a, 5, true)),
      ],
      42,
      {1, 2, 3, 4, 5},
    )!;
    expect(index.forFile(3).map((person) => person.sourceId), [_a, _b, _c]);
    expect(index.onlyThesePeople({_a}), {1, 4});
    expect(index.onlyThesePeople({_a, _b}), {2});
    expect(index.onlyThesePeople({_a, _b, _c}), {3});
    expect(index.onlyThesePeople({_a, _d}), isEmpty);
    expect(index.onlyThesePeople({}), isEmpty);
    expect(index.forFile(5), isEmpty);
    expect(index.forFile(6), isEmpty);
  });

  test("foreign, malformed and future rows cannot replace native People", () {
    final payload = jsonDecode(person(_a, [1]).data) as Map<String, dynamic>;
    expect(
      ImmichPeople.resolve(
        [
          row(payload, owner: 7),
          row({...payload}..remove("namespace")),
          row({...payload, "namespace": "ente-plus.people "}),
          row({...payload, "namespace": "other"}),
          row(payload, type: EntityType.cgroup),
          row({...payload, "v": 2}),
          row({...payload, "fileIDs": "oops"}),
          row({...payload, "sourceId": ""}),
          LocalEntityData(
            id: "broken",
            type: EntityType.person,
            data: "{",
            ownerID: 42,
            updatedAt: 1,
          ),
          edit(ImmichEdit.rename(_a, "Rob")),
        ],
        42,
        {1},
      ),
      isNull,
    );
  });

  test("unmarked and future edits cannot rename or hide a Plus profile", () {
    final ignored = ImmichEdit.hide(_a, true).toJson();
    final index = ImmichPeople.resolve(
      [
        person(_a, [1], name: "Pat"),
        row({...ignored}..remove("namespace")),
        row({...ignored, "v": 2}),
        row({...ignored, "namespace": "ente-plus.people.x"}),
        row({...ImmichEdit.rename(_a, "Alex").toJson()}..remove("namespace")),
      ],
      42,
      {1},
    )!;
    expect(index.visible.single.name, "Pat");
  });

  test("worker refresh never overwrites user edits, ties use entity ID", () {
    final people = ImmichPeople.resolve(
      [
        person(_a, [2, 3], name: "Original", time: 8),
        edit(ImmichEdit.rename(_a, ""), id: "z"),
        edit(ImmichEdit.rename(_a, "Rob"), id: _a),
        edit(ImmichEdit.hide(_a, false), time: 5),
        edit(ImmichEdit.hide(_a, true), time: 3),
        edit(ImmichEdit.exclude(_a, 3, true), time: 6),
        edit(ImmichEdit.exclude(_a, 3, false), time: 7),
        person(_a, [1, 2], name: "Original"),
        row({
          ...ImmichEdit.rename(_a, "bad").toJson(),
          "hidden": true,
        }, time: 99),
      ],
      42,
      {1, 2, 3},
    )!;
    expect(people.visible.single.name, isEmpty);
    expect(people.visible.single.fileIDs, {2, 3});
  });

  test("resolve chains, cycles, absent targets, self-merges and undo", () {
    final rows = [
      for (final (index, id) in [_a, _b, _c, _d, _e, _f].indexed)
        person(id, [index + 1]),
      edit(ImmichEdit.merge(_a, _c)),
      edit(ImmichEdit.merge(_c, _b)),
      edit(ImmichEdit.merge(_b, _c)),
      edit(ImmichEdit.merge(_d, _absent)),
      edit(ImmichEdit.merge(_e, _e)),
      edit(ImmichEdit.merge(_f, _b)),
      edit(ImmichEdit.merge(_f, null), time: 3),
    ];
    for (final input in [rows, rows.reversed.toList()]) {
      final result = ImmichPeople.resolve(input, 42, {1, 2, 3, 4, 5, 6})!;
      expect(result.visible.map((p) => p.sourceId), [_b, _d, _e, _f]);
      expect(result.visible.first.fileIDs, {1, 2, 3});
    }
  });

  test(
    "merge applies both source and root exclusions and skips hidden children",
    () {
      final rows = [
        person(_a, [1, 2, 2, 9], name: "A"),
        person(_b, [2, 3, 4, 5], name: "B"),
        person(_c, [6], name: "C"),
        edit(ImmichEdit.merge(_b, _a)),
        edit(ImmichEdit.merge(_c, _b)),
        edit(ImmichEdit.exclude(_b, 2, true)),
        edit(ImmichEdit.exclude(_b, 3, true)),
        edit(ImmichEdit.exclude(_a, 4, true)),
        edit(ImmichEdit.hide(_c, true)),
      ];
      final people = ImmichPeople.resolve(rows, 42, {1, 2, 3, 4, 5, 6})!;
      expect(people.visible.single.name, "A");
      expect(people.visible.single.fileIDs, {1, 2, 5});
      expect(people.visible.single.excluded, {4});
      expect(people.hidden.single.sourceId, _c);
      rows.add(edit(ImmichEdit.hide(_a, true)));
      expect(
        ImmichPeople.resolve(rows, 42, {1, 2, 3, 4, 5, 6})!.visible,
        isEmpty,
      );
    },
  );

  test("hidden and deleted files cannot supply photos or stale covers", () {
    final people = ImmichPeople.resolve(
      [
        person(_a, [1, 2]),
        person(_b, [1, 2], avatarID: 2),
        person(_c, [1, 2], avatarID: 1),
        person(_d, [1]),
        person(_e, [2], avatar: "!!"),
        person(_f, [2]),
        edit(ImmichEdit.exclude(_f, 2, true)),
      ],
      42,
      {2},
    )!;
    final avatars = {for (final p in people.visible) p.sourceId: p.avatar};
    expect(avatars.keys, [_a, _b, _c, _e]);
    expect(avatars[_a], isNull);
    expect(avatars[_b], [1, 2, 3]);
    expect(avatars[_c], isNull);
    expect(avatars[_e], isNull);
    expect(people.removed.single.sourceId, _f);
    expect(people.removed.single.excluded, {2});
    expect(people.removed.single.avatar, isNull);
  });
}
