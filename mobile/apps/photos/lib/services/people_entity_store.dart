import "dart:convert";

import "package:collection/collection.dart";
import "package:ente_crypto/ente_crypto.dart";
import "package:flutter/foundation.dart";
import "package:photos/core/constants.dart";
import "package:photos/db/files_db.dart";
import "package:photos/db/people_entities.dart";
import "package:photos/gateways/entity/entity_gateway.dart";
import "package:photos/gateways/entity/models/data.dart";
import "package:photos/gateways/entity/models/type.dart";
import "package:photos/models/immich_people.dart";
import "package:photos/models/local_entity_data.dart";

typedef _Removed = ({String id, int updatedAt});
typedef _Page = ({
  List<LocalEntityData> upserts,
  List<LocalEntityData> scenes,
  List<_Removed> removals,
});

// The same secretstream helpers as EntityService. Batch the work off the UI
// thread, including UTF-8 conversion and filtering unrelated historical rows.
_Page _decryptPage(({List<EntityData> rows, Uint8List? key}) input) {
  final upserts = <LocalEntityData>[];
  final scenes = <LocalEntityData>[];
  final removals = <_Removed>[];
  if (input.key != null) CryptoUtil.init();
  for (final row in input.rows) {
    final removal = (id: row.id, updatedAt: row.updatedAt);
    if (row.isDeleted) {
      removals.add(removal);
      continue;
    }
    // Authentication failure must leave this page and its cursor unchanged.
    final bytes = chachaDecryptData({
      "source": CryptoUtil.base642bin(row.encryptedData!),
      "header": CryptoUtil.base642bin(row.header!),
      "key": input.key!,
    });
    try {
      final text = utf8.decode(bytes);
      final data = jsonDecode(text);
      final isScenes = ImmichPeople.isScenes(data);
      if (isScenes || ImmichPeople.supports(data)) {
        (isScenes ? scenes : upserts).add(
          LocalEntityData(
            id: row.id,
            ownerID: row.userID,
            type: EntityType.person,
            data: text,
            updatedAt: row.updatedAt,
          ),
        );
        continue;
      }
    } on FormatException {
      // Historical payloads can use other formats.
    }
    // A formerly supported profile may have changed format. The database
    // verifies namespace, version, account and type before removing anything.
    removals.add(removal);
  }
  return (upserts: upserts, scenes: scenes, removals: removals);
}

/// Stock Museum's encrypted "person" bucket is shared with older clients.
/// This adapter has no key creation, update, delete or native cgroup path.
class PeopleEntityStore {
  PeopleEntityStore({
    required EntityGateway gateway,
    required FilesDB database,
    required Uint8List? Function() masterKey,
  }) : _gateway = gateway,
       _db = database,
       _masterKey = masterKey;

  static final _officialHosts = {
    Uri.parse(kDefaultProductionEndpoint).host,
    Uri.parse(kLegacyProductionEndpoint).host,
  };

  static bool isSelfHosted(String endpoint) {
    final uri = Uri.tryParse(endpoint);
    if (uri == null || (uri.scheme != "https" && uri.scheme != "http")) {
      return false;
    }
    final host = uri.host.replaceFirst(RegExp(r"\.+$"), "");
    return host.isNotEmpty && !_officialHosts.contains(host);
  }

  static const _type = EntityType.person;
  // A record about scenes takes up to 90 kB.
  static const _pageSize = 100;
  static const _maxLimit = 5000;
  static const _parallelEdits = 8;

  final EntityGateway _gateway;
  final FilesDB _db;
  final Uint8List? Function() _masterKey;

  Future<List<LocalEntityData>> read(int owner) => _db.peopleRows(owner);

  Future<bool> hasProfile(int owner) => _db.hasPeopleProfile(owner);

  Future<Map<String, int>> sceneRecords(int owner) => _db.sceneRecords(owner);

  Future<({int updatedAt, String data})?> sceneRecord(int owner, String id) =>
      _db.sceneRecord(owner, id);

  Future<Uint8List> _existingKey(int owner, VoidCallback checkSession) async {
    checkSession();
    final wrapped = await _gateway.getKey(_type);
    checkSession();
    if (wrapped.userID != owner || wrapped.type != _type) {
      throw StateError("Unexpected People key owner or type");
    }
    return CryptoUtil.decryptSync(
      CryptoUtil.base642bin(wrapped.encryptedKey),
      _masterKey()!,
      CryptoUtil.base642bin(wrapped.header),
    );
  }

  Future<void> sync(
    int owner, {
    required VoidCallback checkSession,
    required VoidCallback onChange,
  }) async {
    final initial = await _db.peopleCursor(owner);
    // Replay the last microsecond on a later sync. A concurrent transaction
    // may commit after the first response with the same server timestamp.
    var since = initial.time > 0 ? initial.time - 1 : 0;
    var limit = _pageSize;
    Uint8List? key;
    while (true) {
      checkSession();
      final rows = await _gateway.getDiff(_type, since, limit: limit);
      checkSession();
      if (rows.isEmpty) return;
      var last = since;
      for (final row in rows) {
        if (row.userID != owner ||
            row.updatedAt <= since ||
            row.updatedAt < last) {
          throw StateError("Unexpected People diff owner or timestamp");
        }
        last = row.updatedAt;
      }

      // Older Museum returns LIMIT rows and uses a strict timestamp cursor.
      // Replay the last timestamp on a full page, widening the request if all
      // rows tie. Newer Museum can return more than the limit WITH TIES.
      var end = rows.length;
      if (end == limit) {
        while (end > 0 && rows[end - 1].updatedAt == last) {
          end--;
        }
        if (end == 0) {
          if (limit == _maxLimit) {
            throw StateError(
              "People diff exceeds Museum's timestamp page limit",
            );
          }
          limit = _maxLimit;
          continue;
        }
      }
      since = rows[end - 1].updatedAt;
      final boundary = <String>{};
      final records = <EntityData>[];
      for (final row in rows.take(end)) {
        final marker = "${row.id}:${row.isDeleted ? "-" : row.header}";
        if (row.updatedAt == since) boundary.add(marker);
        if (row.updatedAt != initial.time ||
            !initial.boundary.contains(marker)) {
          records.add(row);
        }
      }
      if (records.isNotEmpty) {
        if (records.any((row) => !row.isDeleted)) {
          key ??= await _existingKey(owner, checkSession);
        }
        final page = await compute(_decryptPage, (
          rows: records,
          key: key,
        ), debugLabel: "People entity sync");
        await _db.cachePeoplePage(
          owner,
          upserts: page.upserts,
          scenes: page.scenes,
          removals: page.removals,
          cursor: (time: since, boundary: boundary),
          checkSession: checkSession,
        );
        onChange();
      }
      if (rows.length < limit) return;
      limit = _pageSize;
    }
  }

  Future<void> append(
    int owner,
    Iterable<ImmichEdit> edits, {
    required VoidCallback checkSession,
    required VoidCallback onChange,
  }) async {
    final records = [for (final edit in edits) edit.toJson()];
    for (final record in records) {
      if (!ImmichPeople.supports(record) || record["kind"] != "edit") {
        throw ArgumentError("Invalid People edit");
      }
    }
    if (records.isEmpty) return;
    final key = await _existingKey(owner, checkSession);
    Future<void> post(Map<String, dynamic> record) async {
      checkSession();
      final text = jsonEncode(record);
      final encrypted = chachaEncryptData({
        "source": utf8.encode(text),
        "key": key,
      });
      final created = await _gateway.createEntity(
        _type,
        null,
        CryptoUtil.bin2base64(encrypted.encryptedData!),
        CryptoUtil.bin2base64(encrypted.header!),
      );
      checkSession();
      if (created.userID != owner || created.isDeleted) {
        throw StateError("Unexpected People edit response");
      }
      // Never advance the pull cursor from a POST. Unseen edits from other
      // devices may precede this timestamp.
      await _db.cachePeoplePage(
        owner,
        upserts: [
          LocalEntityData(
            id: created.id,
            ownerID: owner,
            type: _type,
            data: text,
            updatedAt: created.updatedAt,
          ),
        ],
        removals: const [],
        checkSession: checkSession,
      );
      onChange();
    }

    // Each change in a bulk edit is for another profile or photo, so their
    // order does not matter. Finish a started group even if one of it fails.
    for (final group in records.slices(_parallelEdits)) {
      await Future.wait(group.map(post));
    }
  }
}
