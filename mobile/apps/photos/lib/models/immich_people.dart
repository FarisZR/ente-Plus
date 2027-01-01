import "dart:convert";
import "dart:typed_data";

import "package:photos/gateways/entity/models/type.dart";
import "package:photos/models/local_entity_data.dart";

final _sourceId = RegExp(
  r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$",
  caseSensitive: false,
);

/// A correction is its own encrypted entity. Never overwrite the worker's
/// snapshot or an unrelated edit from another client.
class ImmichEdit {
  final String sourceId;
  final Map<String, Object?> _change;

  ImmichEdit.rename(this.sourceId, String name)
    : _change = {"name": name.trim()};
  ImmichEdit.hide(this.sourceId, bool hidden) : _change = {"hidden": hidden};
  ImmichEdit.merge(this.sourceId, String? target)
    : _change = {"mergeInto": target};
  ImmichEdit.exclude(this.sourceId, int fileID, bool excluded)
    : _change = {"fileID": fileID, "excluded": excluded};

  Map<String, dynamic> toJson() => {
    "namespace": ImmichPeople.namespace,
    "v": 1,
    "kind": "edit",
    "sourceId": sourceId,
    ..._change,
  };
}

/// A projected group only contains IDs in the user's searchable library.
class ImmichPerson {
  final String sourceId;
  final String name;
  final Set<int> fileIDs;
  final Uint8List? avatar;
  final bool hidden;
  final Set<int> excluded;
  final List<ImmichPerson> merged;

  const ImmichPerson({
    required this.sourceId,
    required this.name,
    required this.fileIDs,
    this.avatar,
    this.hidden = false,
    this.excluded = const {},
    this.merged = const [],
  });
}

class ImmichPeople {
  static const namespace = "ente-plus.people";

  // "person" is shared with historical Ente records. Never infer ownership
  // from a familiar-looking name, UUID or list of photos.
  static bool _validEnvelope(Map<String, dynamic> data) =>
      data["namespace"] == namespace &&
      data["v"] is int &&
      data["v"] == 1 &&
      data["sourceId"] is String &&
      _sourceId.hasMatch(data["sourceId"] as String);

  static bool supports(Object? data) {
    if (data is! Map<String, dynamic>) return false;
    if (data["kind"] == "person") return isWorkerProfile(data);
    if (data["kind"] != "edit" || !_validEnvelope(data)) return false;
    // Exactly one change in addition to the four envelope fields.
    return switch (data) {
      {"name": String()} || {"hidden": bool()} => data.length == 5,
      {"mergeInto": final String? target} =>
        data.length == 5 && (target == null || _sourceId.hasMatch(target)),
      {"fileID": final int id, "excluded": bool()} =>
        data.length == 6 && id > 0,
      _ => false,
    };
  }

  final List<ImmichPerson> visible;
  final List<ImmichPerson> hidden;
  final List<ImmichPerson> removed;

  final _byFileID = <int, List<ImmichPerson>>{};

  ImmichPeople({
    required this.visible,
    required this.hidden,
    required this.removed,
  }) {
    // Build the reverse lookup once, on the same isolate as the projection.
    for (final person in visible) {
      // Most photos have a single matched person. Reuse an immutable
      // list across all of their single-person photos.
      final single = List<ImmichPerson>.unmodifiable([person]);
      for (final id in person.fileIDs) {
        final previous = _byFileID[id];
        _byFileID[id] = previous == null ? single : [...previous, person];
      }
    }
  }

  List<ImmichPerson> forFile(int fileID) => _byFileID[fileID] ?? const [];

  /// Ungrouped faces are absent from this index. Only compare visible profiles.
  Set<int> onlyThesePeople(Set<String> selected) {
    final groups = visible.where((p) => selected.contains(p.sourceId)).toList();
    if (groups.isEmpty || groups.length != selected.length) return {};
    final first = groups.reduce(
      (a, b) => a.fileIDs.length <= b.fileIDs.length ? a : b,
    );
    return {
      for (final id in first.fileIDs)
        if (forFile(id).length == selected.length &&
            forFile(id).every((p) => selected.contains(p.sourceId)))
          id,
    };
  }

  /// Use the same validation for the indexing preference and the gallery.
  /// A diff cursor alone can represent tombstones or user edits.
  static bool isWorkerProfile(Object? data) {
    if (data is! Map<String, dynamic> ||
        !_validEnvelope(data) ||
        data["kind"] != "person") {
      return false;
    }
    final ids = data["fileIDs"];
    final cover = data["avatarFileID"];
    return ids is List &&
        ids.every((id) => id is int && id > 0) &&
        data["name"] is String &&
        data["avatar"] is String &&
        data["avatarMime"] is String &&
        (cover == null || (cover is int && cover > 0));
  }

  /// Called off the UI isolate. Entity order in SQLite is not guaranteed.
  /// A null result means no supported worker index, so use native People.
  static ImmichPeople? resolve(
    List<LocalEntityData> rows,
    int ownerID,
    Set<int> visibleIDs,
  ) {
    final snapshots = <String, _Snapshot>{};
    final edits = <String, _Edits>{};
    final manualEndpoints = <String>{};
    final ordered =
        rows
            .where(
              (row) => row.type == EntityType.person && row.ownerID == ownerID,
            )
            .toList()
          ..sort((a, b) {
            final time = a.updatedAt.compareTo(b.updatedAt);
            return time != 0 ? time : a.id.compareTo(b.id);
          });
    for (final row in ordered) {
      final Object? data;
      try {
        data = jsonDecode(row.data);
      } on FormatException {
        continue;
      }
      if (data is! Map<String, dynamic> || !supports(data)) continue;
      final id = data["sourceId"] as String;
      switch (data["kind"]) {
        case "person":
          snapshots[id] = _Snapshot(data);
        case "edit":
          edits.putIfAbsent(id, _Edits.new).apply(data, manualEndpoints);
      }
    }
    if (snapshots.isEmpty) return null;

    final roots = _resolveRoots(snapshots.keys.toSet(), edits);
    _applySuggestions(snapshots, edits, manualEndpoints, roots);
    final groups = <String, List<String>>{};
    for (final entry in roots.entries) {
      (groups[entry.value] ??= []).add(entry.key);
    }
    final visible = <ImmichPerson>[];
    final hidden = <ImmichPerson>[];
    final removed = <ImmichPerson>[];
    for (final group in groups.entries) {
      final root = group.key;
      final edit = edits[root];
      final excluded = edit?.excluded ?? const <int>{};
      final files = <int>{};
      final merged = <ImmichPerson>[];
      for (final id in group.value) {
        final snapshot = snapshots[id]!;
        final childEdit = edits[id];
        final ids = snapshot.fileIDs.where(visibleIDs.contains).toSet();
        if (ids.isEmpty) continue;
        if (id == root) {
          files.addAll(ids);
          continue;
        }
        final rejected = ids.intersection(childEdit?.excluded ?? const <int>{});
        ids.removeAll(rejected);
        final childHidden = childEdit?.hidden ?? false;
        if (!childHidden) files.addAll(ids);
        ids.removeAll(excluded);
        final child = ImmichPerson(
          sourceId: id,
          name: childEdit?.name ?? snapshot.name,
          fileIDs: ids,
          avatar: snapshot.avatarFor(ids),
          hidden: childHidden,
          excluded: rejected,
        );
        if (childHidden) {
          if (ids.isNotEmpty || rejected.isNotEmpty) hidden.add(child);
        } else {
          if (ids.isNotEmpty) merged.add(child);
          // Keep the original source for undo, including a rejection made
          // before the user merged this profile into another one.
          if (rejected.isNotEmpty && edit?.hidden != true) removed.add(child);
        }
      }
      if (files.isEmpty) continue;
      final rejected = files.intersection(excluded);
      files.removeAll(excluded);
      final snapshot = snapshots[root]!;
      final person = ImmichPerson(
        sourceId: root,
        name: edit?.name ?? snapshot.name,
        fileIDs: files,
        avatar: snapshot.avatarFor(files),
        hidden: edit?.hidden ?? false,
        merged: merged,
        excluded: rejected,
      );
      if (person.hidden) {
        hidden.add(person);
      } else if (person.fileIDs.isEmpty) {
        removed.add(person);
      } else {
        visible.add(person);
      }
    }

    int byCount(ImmichPerson a, ImmichPerson b) {
      if (a.name.isEmpty != b.name.isEmpty) return a.name.isEmpty ? 1 : -1;
      final count = b.fileIDs.length.compareTo(a.fileIDs.length);
      return count != 0 ? count : a.sourceId.compareTo(b.sourceId);
    }

    return ImmichPeople(
      visible: visible..sort(byCount),
      hidden: hidden..sort(byCount),
      removed: removed..sort(byCount),
    );
  }
}

/// Follow chains once, without recursion. Concurrent merges can form cycles.
/// Resolve the cycle to its smallest ID, excluding the path leading into it.
Map<String, String> _resolveRoots(Set<String> ids, Map<String, _Edits> edits) {
  final roots = <String, String>{};
  for (final start in ids) {
    if (roots.containsKey(start)) continue;
    final path = <String>{};
    var next = start;
    while (!roots.containsKey(next) && path.add(next)) {
      final target = edits[next]?.mergeInto;
      if (target == null || !ids.contains(target)) break;
      next = target;
    }
    final root =
        roots[next] ??
        path
            .skipWhile((id) => id != next)
            .reduce((a, b) => a.compareTo(b) < 0 ? a : b);
    for (final id in path) {
      roots[id] = root;
    }
  }
  return roots;
}

/// Only a never-merged unnamed fragment can be moved automatically. Build
/// manual groups first so that merging a combined profile moves its fragments,
/// and use raw file IDs so hiding a photo cannot make two faces seem identical.
void _applySuggestions(
  Map<String, _Snapshot> snapshots,
  Map<String, _Edits> edits,
  Set<String> manualEndpoints,
  Map<String, String> roots,
) {
  final candidates = <String, String>{};
  final occupied = <String, Set<int>>{};
  for (final entry in snapshots.entries) {
    final source = entry.key;
    final target = entry.value.data["suggestedMergeInto"];
    if (target is! String ||
        target == source ||
        manualEndpoints.contains(source)) {
      continue;
    }
    // A key in roots is already a validated worker UUID.
    final root = roots[target];
    if (root == null) continue;
    final edit = edits[source];
    if (edit?.hidden == true || (edit?.name ?? entry.value.name).isNotEmpty) {
      continue;
    }
    candidates[source] = root;
    occupied[root] ??= <int>{};
  }
  if (candidates.isEmpty) return;
  for (final entry in roots.entries) {
    occupied[entry.value]?.addAll(snapshots[entry.key]!.fileIDs);
  }
  bool overlaps(String source, String root) =>
      snapshots[source]!.fileIDs.any(occupied[root]!.contains);
  candidates.removeWhere(overlaps);

  // The original candidate set is fixed here, so cycles and automatic
  // chains are suppressed independently of SQLite's read order. In a
  // sibling conflict the lexicographically first UUID wins on every client.
  final ordered = candidates.keys.toList()..sort();
  for (final source in ordered) {
    final root = candidates[source]!;
    if (candidates.containsKey(root) || overlaps(source, root)) continue;
    roots[source] = root;
    occupied[root]!.addAll(snapshots[source]!.fileIDs);
  }
}

class _Edits {
  String? name;
  bool? hidden;
  String? mergeInto;
  final excluded = <int>{};

  void apply(Map<String, dynamic> data, Set<String> manualEndpoints) {
    switch (data) {
      case {"name": final String value}:
        name = value.trim();
      case {"hidden": final bool value}:
        hidden = value;
      case {"mergeInto": final String? value}:
        final source = data["sourceId"] as String;
        if (value == source) return;
        // A previous separation is a durable veto, including after the
        // worker refreshes a record or the former target disappears.
        manualEndpoints.add(source);
        if (value != null) manualEndpoints.add(value);
        mergeInto = value;
      case {"fileID": final int id, "excluded": final bool value}:
        if (value) {
          excluded.add(id);
        } else {
          excluded.remove(id);
        }
    }
  }
}

class _Snapshot {
  final Map<String, dynamic> data;
  final Set<int> fileIDs;

  _Snapshot(this.data)
    : fileIDs = (data["fileIDs"] as List).cast<int>().toSet();

  String get name => (data["name"] as String).trim();

  Uint8List? avatarFor(Set<int> allowed) {
    // Older snapshots may lack provenance. Do not retain a crop from a
    // file which may since have been hidden, deleted or rejected.
    if (fileIDs.isEmpty) return null;
    final id = data["avatarFileID"];
    if (id == null
        ? !allowed.containsAll(fileIDs)
        : (!fileIDs.contains(id) || !allowed.contains(id))) {
      return null;
    }
    final value = data["avatar"];
    if (value is! String ||
        value.isEmpty ||
        !const {"image/jpeg", "image/webp"}.contains(data["avatarMime"])) {
      return null;
    }
    try {
      return base64Decode(value);
    } on FormatException {
      return null;
    }
  }
}
