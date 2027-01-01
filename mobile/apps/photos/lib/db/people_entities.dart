import "dart:convert";

import "package:photos/db/files_db.dart";
import "package:photos/gateways/entity/models/type.dart";
import "package:photos/models/immich_people.dart";
import "package:photos/models/local_entity_data.dart";

// A local-only cursor, separate from the deprecated "person" cursor and the
// earlier Plus cache. It commits with the page and is cleared by normal logout.
// Raise the number when ImmichPeople.supports accepts more, to fetch the edits
// from other devices which an older version of the app skipped.
const _cursorType = "${ImmichPeople.namespace}.cursor.4";
String _cursorID(int owner) => "$_cursorType/$owner";

// This predicate also guards writes. A tombstone contains no payload, so only
// delete a row previously recognized as a Plus record for this same account.
const _owned =
    """
  type = ? AND ownerID = ? AND CASE WHEN json_valid(data) THEN
    json_type(data, '\$.v') = 'integer' AND json_extract(data, '\$.v') = 1
    AND (json_extract(data, '\$.namespace'), json_extract(data, '\$.kind')) IN (
      VALUES ('${ImmichPeople.namespace}', 'person'),
             ('${ImmichPeople.namespace}', 'edit'),
             ('${ImmichPeople.indexNamespace}', 'faces')
    )
  END
""";

List<Object> _scope(int owner) => [EntityType.person.name, owner];

/// Much larger than everything else, so reading people must not touch them.
const _scenesType = "${ImmichPeople.indexNamespace}.scenes";

typedef PeopleCursor = ({int time, Set<String> boundary});

extension PeopleEntities on FilesDB {
  Future<PeopleCursor> peopleCursor(int owner) async {
    final db = await sqliteAsyncDB;
    final row = await db.getOptional(
      "SELECT updatedAt, data FROM entities WHERE id = ? AND type = ? AND ownerID = ?",
      [_cursorID(owner), _cursorType, owner],
    );
    if (row != null) {
      try {
        final markers = jsonDecode(row["data"] as String);
        if (markers is List && markers.every((item) => item is String)) {
          return (
            time: row["updatedAt"] as int,
            boundary: markers.cast<String>().toSet(),
          );
        }
      } on FormatException {
        // A bad local cursor must not hide valid offline profiles.
      }
    }
    return (time: 0, boundary: <String>{});
  }

  Future<List<LocalEntityData>> peopleRows(int owner) async {
    final db = await sqliteAsyncDB;
    final rows = await db.getAll(
      "SELECT * FROM entities WHERE $_owned",
      _scope(owner),
    );
    return rows.map(LocalEntityData.fromJson).toList(growable: false);
  }

  // Check for a real profile before pausing local face recognition without
  // loading every portrait or the current gallery in a background process.
  Future<bool> hasPeopleProfile(int owner) async {
    final db = await sqliteAsyncDB;
    const limit = 4;
    var after = "";
    while (true) {
      final rows = await db.getAll(
        """
          SELECT id, data FROM entities
          WHERE $_owned AND id > ?
            AND CASE WHEN json_valid(data)
                     THEN json_extract(data, '\$.kind') = 'person' END
          ORDER BY id LIMIT ?
        """,
        [..._scope(owner), after, limit],
      );
      for (final row in rows) {
        if (ImmichPeople.isWorkerProfile(jsonDecode(row["data"] as String))) {
          return true;
        }
      }
      if (rows.length < limit) return false;
      after = rows.last["id"] as String;
    }
  }

  /// Each record about what photos show, with the time of its last change.
  Future<Map<String, int>> sceneRecords(int owner) async {
    final db = await sqliteAsyncDB;
    final rows = await db.getAll(
      "SELECT id, updatedAt FROM entities WHERE type = ? AND ownerID = ?",
      [_scenesType, owner],
    );
    return {
      for (final row in rows) row["id"] as String: row["updatedAt"] as int,
    };
  }

  Future<({int updatedAt, String data})?> sceneRecord(
    int owner,
    String id,
  ) async {
    final db = await sqliteAsyncDB;
    final row = await db.getOptional(
      "SELECT updatedAt, data FROM entities WHERE id = ? AND type = ? AND ownerID = ?",
      [id, _scenesType, owner],
    );
    return row == null
        ? null
        : (updatedAt: row["updatedAt"] as int, data: row["data"] as String);
  }

  Future<void> cachePeoplePage(
    int owner, {
    required List<LocalEntityData> upserts,
    List<LocalEntityData> scenes = const [],
    required List<({String id, int updatedAt})> removals,
    required void Function() checkSession,
    PeopleCursor? cursor,
  }) async {
    final db = await sqliteAsyncDB;
    final scope = _scope(owner);
    await db.writeTransaction((tx) async {
      checkSession();
      if (removals.isNotEmpty) {
        await tx.executeBatch(
          "DELETE FROM entities WHERE id = ? AND $_owned AND updatedAt <= ?",
          [
            for (final row in removals) [row.id, ...scope, row.updatedAt],
          ],
        );
        await tx.executeBatch(
          "DELETE FROM entities WHERE id = ? AND type = ? AND ownerID = ? AND updatedAt <= ?",
          [
            for (final row in removals)
              [row.id, _scenesType, owner, row.updatedAt],
          ],
        );
      }
      if (scenes.isNotEmpty) {
        await tx.executeBatch(
          """
          INSERT INTO entities (id, type, ownerID, data, updatedAt)
          VALUES (?, ?, ?, ?, ?)
          ON CONFLICT(id) DO UPDATE SET data = excluded.data, updatedAt = excluded.updatedAt
          WHERE type = excluded.type AND ownerID = excluded.ownerID
            AND updatedAt <= excluded.updatedAt
          """,
          [
            for (final row in scenes)
              [row.id, _scenesType, owner, row.data, row.updatedAt],
          ],
        );
      }
      if (upserts.isNotEmpty) {
        await tx.executeBatch(
          """
          INSERT INTO entities (id, type, ownerID, data, updatedAt)
          VALUES (?, ?, ?, ?, ?)
          ON CONFLICT(id) DO UPDATE SET data = excluded.data, updatedAt = excluded.updatedAt
          WHERE $_owned AND updatedAt <= excluded.updatedAt
          """,
          [
            for (final row in upserts)
              [
                row.id,
                EntityType.person.name,
                owner,
                row.data,
                row.updatedAt,
                ...scope,
              ],
          ],
        );
      }
      if (cursor != null) {
        await tx.execute(
          """
          INSERT INTO entities (id, type, ownerID, updatedAt, data) VALUES (?, ?, ?, ?, ?)
          ON CONFLICT(id) DO UPDATE SET updatedAt = excluded.updatedAt, data = excluded.data
          WHERE type = excluded.type AND ownerID = excluded.ownerID
            AND updatedAt <= excluded.updatedAt
          """,
          [
            _cursorID(owner),
            _cursorType,
            owner,
            cursor.time,
            jsonEncode(cursor.boundary.toList()..sort()),
          ],
        );
      }
      checkSession();
    });
  }
}
