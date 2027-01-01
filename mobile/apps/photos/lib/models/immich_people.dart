import "dart:convert";
import "dart:math" show max, min;
import "dart:typed_data";

import "package:photos/gateways/entity/models/type.dart";
import "package:photos/models/local_entity_data.dart";
import "package:photos/models/ml/face/box.dart";
import "package:photos/models/ml/face/person.dart";

final _sourceId = RegExp(
  r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$",
  caseSensitive: false,
);

final _date = RegExp(r"^\d{4}-\d{2}-\d{2}$");

/// Dart reads "1990-02-31" as a day in March.
bool _isDate(String text) =>
    _date.hasMatch(text) &&
    DateTime.tryParse(text)?.toIso8601String().startsWith(text) == true;

/// Ente's own cluster IDs start the same way, and some screens rely on it.
const _clusterPrefix = "cluster_";

/// A correction is its own encrypted entity. Never overwrite the worker's
/// snapshot or an unrelated edit from another client.
class ImmichEdit {
  final String sourceId;
  final Map<String, Object?> _change;

  ImmichEdit.rename(this.sourceId, String name)
    : _change = {"name": name.trim()};
  ImmichEdit.hide(this.sourceId, bool hidden) : _change = {"hidden": hidden};
  ImmichEdit.pin(this.sourceId, bool pinned) : _change = {"pinned": pinned};
  ImmichEdit.merge(this.sourceId, String? target)
    : _change = {"mergeInto": target};
  ImmichEdit.exclude(this.sourceId, int fileID, bool excluded)
    : _change = {"fileID": fileID, "excluded": excluded};

  /// Adds a photo the worker did not find this person in. Without [face] the
  /// photo belongs to the person, but shows no face of them.
  ImmichEdit.include(
    this.sourceId,
    int fileID,
    bool included, [
    List<int>? face,
  ]) : _change = {"fileID": fileID, "included": included, "face": face};

  /// Remembers that someone said these are two different people.
  ImmichEdit.reject(this.sourceId, String other, bool rejected)
    : _change = {"notPerson": other, "rejected": rejected};
  ImmichEdit.birthDate(this.sourceId, String? date)
    : _change = {"birthDate": date};
  ImmichEdit.contact(this.sourceId, String? email, int? userID)
    : _change = {"email": email, "userID": userID};
  ImmichEdit.cover(this.sourceId, String? faceID)
    : _change = {"avatarFaceID": faceID};
  ImmichEdit.hideFromMemories(this.sourceId, bool hide)
    : _change = {"hideFromMemories": hide};

  /// Gives [faceIDs] a profile of their own if one contains several people.
  ImmichEdit.split(this.sourceId, String from, List<String> faceIDs)
    : _change = {"splitFrom": from, "faces": faceIDs};

  /// A person the worker has no profile of, such as someone in one photo.
  ImmichEdit.create(this.sourceId, bool created)
    : _change = {"created": created};

  bool get isNewPerson =>
      _change["created"] == true || _change.containsKey("splitFrom");

  Map<String, dynamic> toJson() => {
    "namespace": ImmichPeople.namespace,
    "v": 1,
    "kind": "edit",
    "sourceId": sourceId,
    ..._change,
  };
}

List<int>? _parseEdges(Object? data) => switch (data) {
  [final int left, final int top, final int right, final int bottom]
      when left >= 0 &&
          top >= 0 &&
          left < right &&
          top < bottom &&
          right <= ImmichFace.scale &&
          bottom <= ImmichFace.scale =>
    [left, top, right, bottom],
  _ => null,
};

/// Where a person appears in a photo, as published by the worker.
class ImmichFace {
  const ImmichFace(
    this.fileID,
    this.edges,
    this.sharpness,
    this.facesInPhoto, [
    this.part = 0,
  ]);

  final int fileID;

  /// Left, top, right and bottom in units of 1/100000 of the image size.
  final List<int> edges;
  final int sharpness;

  /// Includes the faces which do not belong to any person.
  final int facesInPhoto;

  /// Faces of a profile with another number look less alike. That hardly ever
  /// matters, unless someone says that the profile mixes several people.
  final int part;

  static ImmichFace? parse(Object? data) => switch (data) {
    [
      final int fileID,
      final List<dynamic> box,
      final int sharpness,
      final int count,
      final int part,
    ] =>
      switch (_parseEdges(box)) {
        final edges? => ImmichFace(fileID, edges, sharpness, count, part),
        null => null,
      },
    _ => null,
  };

  static const scale = 100000;

  /// The same shape as the IDs of Ente's own faces.
  String get id => "${fileID}_${edges.join("_")}";

  /// Null for an ID which does not say where the face is.
  static ImmichFace? fromID(String id) {
    final parts = id.split("_").map(int.tryParse).nonNulls.toList();
    if (parts.length != 5) return null;
    final edges = _parseEdges(parts.sublist(1));
    return edges == null ? null : ImmichFace(parts[0], edges, 0, 1);
  }

  FaceBox get box => FaceBox(
    x: edges[0] / scale,
    y: edges[1] / scale,
    width: (edges[2] - edges[0]) / scale,
    height: (edges[3] - edges[1]) / scale,
  );

  double get _area =>
      (edges[2] - edges[0]).toDouble() * (edges[3] - edges[1]).toDouble();

  /// Detectors place the box of the same face a little differently.
  bool isSameAs(ImmichFace other) {
    if (fileID != other.fileID) return false;
    final width = min(edges[2], other.edges[2]) - max(edges[0], other.edges[0]);
    final height =
        min(edges[3], other.edges[3]) - max(edges[1], other.edges[1]);
    if (width <= 0 || height <= 0) return false;
    final shared = width.toDouble() * height;
    return shared > (_area + other._area - shared) / 2;
  }

  static const _sharp = 30;

  /// Sorts the best faces for a cover first: large and not blurry.
  static int byQuality(ImmichFace a, ImmichFace b) {
    if ((a.sharpness >= _sharp) != (b.sharpness >= _sharp)) {
      return a.sharpness >= _sharp ? -1 : 1;
    }
    final area = b._area.compareTo(a._area);
    return area != 0 ? area : b.fileID.compareTo(a.fileID);
  }
}

/// The portrait the worker published, and the photo it was cut from.
typedef ImmichPortrait = ({int? fileID, Uint8List bytes});

/// Two profiles which could be the same person, closest first.
typedef ImmichSuggestion = ({
  String personID,
  String clusterID,
  double distance,
});

/// The worker's index in the shape of Ente's own: persons with clusters of
/// faces. Every screen which shows or edits people reads it through
/// `WorkerFacesDB` and `WorkerEntityService`.
class ImmichPeople {
  static const namespace = "ente-plus.people";

  /// Derived data which only the worker writes. Kept apart because earlier
  /// workers refuse to touch an unknown kind of record in [namespace].
  static const indexNamespace = "ente-plus.index";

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
    if (isLooseFaces(data)) return true;
    if (data["kind"] == "person") return isWorkerProfile(data);
    if (data["kind"] != "edit" || !_validEnvelope(data)) return false;
    // Exactly one change in addition to the four envelope fields.
    return switch (data) {
      {"name": String()} ||
      {"hidden": bool()} ||
      {"pinned": bool()} ||
      {"created": bool()} ||
      {"avatarFaceID": String? _} ||
      {"hideFromMemories": bool()} => data.length == 5,
      {"birthDate": final String? date} =>
        data.length == 5 && (date == null || _isDate(date)),
      {"email": String? _, "userID": int? _} => data.length == 6,
      {"mergeInto": final String? target} =>
        data.length == 5 && (target == null || _sourceId.hasMatch(target)),
      {"notPerson": final String other, "rejected": bool()} =>
        data.length == 6 && _sourceId.hasMatch(other),
      {"splitFrom": final String from, "faces": final List<dynamic> faces} =>
        data.length == 6 &&
            _sourceId.hasMatch(from) &&
            faces.every((id) => id is String && ImmichFace.fromID(id) != null),
      {"fileID": final int id, "excluded": bool()} =>
        data.length == 6 && id > 0,
      {
        "fileID": final int id,
        "included": bool(),
        "face": final Object? face,
      } =>
        data.length == 7 &&
            id > 0 &&
            (face == null || _parseEdges(face) != null),
      _ => false,
    };
  }

  /// Faces which do not belong to any profile, so they can still be named.
  static bool isLooseFaces(Object? data) =>
      data is Map<String, dynamic> &&
      data["namespace"] == indexNamespace &&
      data["v"] == 1 &&
      data["kind"] == "faces" &&
      data["faces"] is List;

  /// What up to a hundred photos show. Only Ente's engine reads the contents.
  static bool isScenes(Object? data) =>
      data is Map<String, dynamic> &&
      data["namespace"] == indexNamespace &&
      data["v"] == 1 &&
      data["kind"] == "scenes";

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

  static String clusterID(String id) => "$_clusterPrefix$id";

  /// The worker's profile behind a cluster. Null for a cluster with one face.
  static String? sourceOf(String clusterID) {
    if (!clusterID.startsWith(_clusterPrefix)) return null;
    final id = clusterID.substring(_clusterPrefix.length);
    return _sourceId.hasMatch(id) ? id : null;
  }

  /// The face behind a cluster which consists of only this face.
  static ImmichFace? looseFaceOf(String clusterID) =>
      clusterID.startsWith(_clusterPrefix)
      ? ImmichFace.fromID(clusterID.substring(_clusterPrefix.length))
      : null;

  ImmichPeople._();

  /// People who have a name or were ignored, as Ente stores them.
  final entities = <String, LocalEntityData>{};
  final persons = <String, PersonData>{};

  /// Every group and every single face which someone added to a person.
  final clusters = <String, Set<String>>{};
  final clusterToPerson = <String, String>{};
  final personToClusters = <String, Set<String>>{};
  final faceToCluster = <String, String>{};
  final faces = <String, ImmichFace>{};
  final facesByFile = <int, List<String>>{};
  final fileToClusters = <int, Set<String>>{};

  /// By person ID, or by cluster ID for people without a name.
  final portraits = <String, ImmichPortrait>{};
  final rejections = <String, Set<String>>{};
  final suggestions = <ImmichSuggestion>[];

  /// How much two groups differ, for the closest ones of each.
  final distances = <String, Map<String, double>>{};

  /// The ID of each group by the ID of any profile merged into it.
  final roots = <String, String>{};

  /// What [WorkerFacesDB] needs to undo or change an earlier correction: the
  /// profile the worker found each face for, and the photos people removed
  /// from or added to each profile and the profiles they kept apart.
  final owners = <String, String>{};
  final excluded = <String, Set<int>>{};
  final included = <String, Set<int>>{};
  final rejected = <String, Set<String>>{};

  /// Ente's own people by the worker's profile of the same person.
  final aliases = <String, String>{};

  /// Workers before 1.3.74-plus.4 only say which photos a person is in.
  bool hasFaces = false;

  /// When the worker last published something, in microseconds.
  int updatedAt = 0;

  /// Photos the worker looked at without finding anyone.
  final _empty = <int>{};

  /// Finds a person by the ID of the worker's or of Ente's own profile.
  String? personID(String id) => persons.containsKey(id) ? id : aliases[id];

  bool isAnalyzed(int fileID) =>
      facesByFile.containsKey(fileID) || _empty.contains(fileID);

  static int fileIDOf(String faceID) =>
      int.parse(faceID.substring(0, faceID.indexOf("_")));

  Iterable<String> sourcesOf(String root) => [
    for (final MapEntry(:key, :value) in roots.entries)
      if (value == root) key,
  ];

  /// Called off the UI isolate. Entity order in SQLite is not guaranteed.
  /// A null result means no supported worker index, so use native People.
  static ImmichPeople? resolve(
    List<LocalEntityData> rows,
    int ownerID, {
    List<LocalEntityData> native = const [],
  }) {
    final snapshots = <String, _Snapshot>{};
    final edits = <String, _Edits>{};
    final manualEndpoints = <String>{};
    final splits = <(String, String, List<dynamic>)>[];
    final loose = <ImmichFace>[];
    final empty = <int>{};
    var updatedAt = 0;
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
      if (data["kind"] != "edit") updatedAt = row.updatedAt;
      if (data["kind"] == "faces") {
        loose.addAll((data["faces"] as List).map(ImmichFace.parse).nonNulls);
        if (data["noFaces"] case final List<dynamic> files) {
          empty.addAll(files.whereType<int>());
        }
        continue;
      }
      final id = data["sourceId"] as String;
      if (data["kind"] == "person") {
        snapshots[id] = _Snapshot(data, row.updatedAt);
      } else {
        edits
            .putIfAbsent(id, _Edits.new)
            .apply(data, row.updatedAt, manualEndpoints);
        if (data case {
          "splitFrom": final String from,
          "faces": final List<dynamic> faces,
        }) {
          splits.add((id, from, faces));
          manualEndpoints.add(id);
        }
      }
    }
    if (snapshots.isEmpty) return null;
    for (final (id, from, faceIDs) in splits) {
      final moved = snapshots[from]?.take({
        for (final faceID in faceIDs) ?ImmichFace.fromID(faceID as String),
      });
      if (moved == null || moved.isEmpty) continue;
      snapshots[id] = _Snapshot.of(id, [...?snapshots[id]?.faces, ...moved]);
    }
    for (final MapEntry(key: id, value: edit) in edits.entries) {
      if (edit.created) snapshots[id] ??= _Snapshot.empty(id);
    }

    final roots = _resolveRoots(snapshots.keys.toSet(), edits);
    _applySuggestions(snapshots, edits, manualEndpoints, roots);
    final result = ImmichPeople._()
      ..roots.addAll(roots)
      .._empty.addAll(empty)
      ..updatedAt = updatedAt;
    result.hasFaces = snapshots.values.any((snapshot) => snapshot.hasFaces);
    for (final MapEntry(key: id, value: edit) in edits.entries) {
      result.excluded[id] = edit.excluded;
      result.included[id] = edit.included.keys.toSet();
      result.rejected[id] = edit.rejected;
    }
    final included = result._placeFaces(snapshots, edits, loose);
    final groups = <String, List<String>>{};
    for (final entry in roots.entries) {
      (groups[entry.value] ??= []).add(entry.key);
    }
    final matches = _matchNative(groups, snapshots, edits, native);
    for (final MapEntry(key: root, value: sources) in groups.entries) {
      // The profile everything else was merged into comes first.
      sources.sort((a, b) => a == root ? -1 : (b == root ? 1 : a.compareTo(b)));
      result._addGroup(
        root,
        [for (final id in sources) (snapshots[id]!, edits[id])],
        included[root] ?? const {},
        matches[root],
        ownerID,
      );
    }
    for (final MapEntry(:key, :value) in matches.entries) {
      if (result.persons.containsKey(key)) {
        result.aliases[value.entity.id] = key;
      }
    }
    result._indexFiles();
    for (final MapEntry(key: id, value: edit) in edits.entries) {
      final person = roots[id];
      if (person == null) continue;
      for (final other in edit.rejected) {
        final root = roots[other];
        if (root != null && root != person) {
          (result.rejections[person] ??= {}).add(clusterID(root));
          (result.rejections[root] ??= {}).add(clusterID(person));
        }
      }
    }
    result._suggest(snapshots);
    return result;
  }

  /// Finds out which profile or person each face belongs to. Returns the
  /// photos that someone added to each group.
  Map<String, Map<int, String?>> _placeFaces(
    Map<String, _Snapshot> snapshots,
    Map<String, _Edits> edits,
    List<ImmichFace> loose,
  ) {
    for (final face in loose) {
      _addFace(face, clusterID(face.id));
    }
    for (final MapEntry(key: id, value: snapshot) in snapshots.entries) {
      final root = edits[roots[id]];
      bool excluded(int fileID) =>
          edits[id]?.excluded.contains(fileID) == true ||
          root?.excluded.contains(fileID) == true;
      for (final face in snapshot.faces) {
        _addFace(face, clusterID(excluded(face.fileID) ? face.id : id));
        owners[face.id] = id;
      }
      // The list of photos is complete even if a face could not be read.
      final located = {for (final face in snapshot.faces) face.fileID};
      for (final fileID in snapshot.fileIDs) {
        if (located.contains(fileID) || excluded(fileID)) continue;
        final faceID = "${fileID}_$id";
        owners[faceID] = id;
        faceToCluster[faceID] = clusterID(id);
        (facesByFile[fileID] ??= []).add(faceID);
      }
    }

    // Photos added by hand. Another profile may have claimed that face since.
    final included = <String, Map<int, String?>>{};
    for (final MapEntry(key: id, value: edit) in edits.entries) {
      final root = roots[id];
      if (root == null) continue;
      for (final MapEntry(key: fileID, value: edges) in edit.included.entries) {
        final present = facesByFile[fileID] ?? const <String>[];
        bool belongs(String faceID) {
          final source = sourceOf(faceToCluster[faceID]!);
          return source != null && roots[source] == root;
        }

        if (present.any(belongs)) continue;
        String? faceID;
        if (edges != null) {
          final added = ImmichFace(fileID, edges, 0, max(1, present.length));
          faceID = present
              .where((other) => faces[other]?.isSameAs(added) ?? false)
              .firstOrNull;
          if (faceID == null) {
            _addFace(added, clusterID(added.id));
            faceID = added.id;
          }
          faceToCluster[faceID] = clusterID(faceID);
        }
        (included[root] ??= {})[fileID] = faceID;
      }
    }
    for (final MapEntry(key: faceID, value: cluster) in faceToCluster.entries) {
      (clusters[cluster] ??= {}).add(faceID);
    }
    return included;
  }

  void _addFace(ImmichFace face, String cluster) {
    if (faces.containsKey(face.id)) return;
    faces[face.id] = face;
    faceToCluster[face.id] = cluster;
    (facesByFile[face.fileID] ??= []).add(face.id);
  }

  void _addGroup(
    String root,
    List<(_Snapshot, _Edits?)> sources,
    Map<int, String?> included,
    _Native? native,
    int ownerID,
  ) {
    final edit = sources.first.$2;
    final inherited = native?.person;
    final published = sources.first.$1.name;
    final name =
        edit?.name ?? (published.isEmpty ? inherited?.name ?? "" : published);
    final hidden = edit?.hidden ?? false;
    // A merged profile keeps what was known about either one.
    T? known<T extends Object>(T? Function(_Edits edit) value) => sources
        .map((source) => source.$2)
        .nonNulls
        .map(value)
        .nonNulls
        .firstOrNull;

    final portrait = sources
        .map(
          (source) => source.$1.portrait(
            (fileID) =>
                facesByFile[fileID]?.any(
                  (faceID) => faceToCluster[faceID] == clusterID(source.$1.id),
                ) ??
                false,
          ),
        )
        .nonNulls
        .firstOrNull;
    // Ente has no person without a name, unless someone ignored them.
    if (name.isEmpty && !hidden) {
      // One cluster, so that a merge is visible before anyone named it.
      final all = <String>{};
      for (final id in [
        for (final (source, _) in sources) source.id,
        ...included.values.nonNulls,
      ]) {
        all.addAll(clusters.remove(clusterID(id)) ?? const {});
      }
      if (all.isEmpty) return;
      final cluster = clusterID(root);
      clusters[cluster] = all;
      for (final faceID in all) {
        faceToCluster[faceID] = cluster;
      }
      if (portrait != null) portraits[cluster] = portrait;
      return;
    }

    final assigned = [
      for (final (source, _) in sources)
        if (clusters[clusterID(source.id)] case final faces?)
          ClusterInfo(id: clusterID(source.id), faces: faces),
      for (final faceID in included.values.nonNulls)
        ClusterInfo(id: clusterID(faceID), faces: {faceID}),
    ];
    final excluded = {for (final (_, edit) in sources) ...?edit?.excluded};
    final contact = known((edit) => edit.contact);
    final birthday = known((edit) => edit.birthday);
    final person = PersonData(
      name: name,
      assigned: assigned,
      rejectedFaceIDs: [
        for (final (source, _) in sources)
          for (final face in source.faces)
            if (excluded.contains(face.fileID) &&
                !included.containsKey(face.fileID) &&
                faceToCluster[face.id] == clusterID(face.id))
              face.id,
      ],
      manuallyAssigned: [
        for (final MapEntry(key: fileID, value: faceID) in included.entries)
          if (faceID == null) fileID,
      ],
      avatarFaceID: edit?.cover == null
          ? _coverFrom(inherited, root)
          : edit!.cover!.faceID,
      isHidden: hidden,
      isPinned: known((edit) => edit.pinned) ?? inherited?.isPinned ?? false,
      hideFromMemories:
          known((edit) => edit.hideFromMemories) ??
          inherited?.hideFromMemories ??
          false,
      birthDate: birthday == null ? inherited?.birthDate : birthday.date,
      email: contact == null ? inherited?.email : contact.email,
      userID: contact == null ? inherited?.userID : contact.userID,
    );
    persons[root] = person;
    for (final cluster in assigned) {
      clusterToPerson[cluster.id] = root;
    }
    personToClusters[root] = {for (final cluster in assigned) cluster.id};
    if (portrait != null) portraits[root] = portrait;
    entities[root] = LocalEntityData(
      id: root,
      type: EntityType.cgroup,
      data: jsonEncode(person.toJson()),
      ownerID: ownerID,
      updatedAt: [
        for (final (source, edit) in sources) ...[
          source.updatedAt,
          ?edit?.updatedAt,
        ],
        ?native?.entity.updatedAt,
      ].reduce(max),
    );
  }

  /// A cover chosen from Ente's own faces, if the worker found the same face.
  String? _coverFrom(PersonData? native, String root) {
    final id = native?.avatarFaceID;
    final cover = id == null ? null : ImmichFace.fromID(id);
    if (cover == null) return null;
    return facesByFile[cover.fileID]?.where((faceID) {
      final source = sourceOf(faceToCluster[faceID]!);
      return source != null &&
          roots[source] == root &&
          (faces[faceID]?.isSameAs(cover) ?? false);
    }).firstOrNull;
  }

  void _indexFiles() {
    for (final MapEntry(key: fileID, value: faceIDs) in facesByFile.entries) {
      for (final faceID in faceIDs) {
        final cluster = faceToCluster[faceID]!;
        // Single faces are only worth showing once they have a person.
        if (sourceOf(cluster) == null &&
            !clusterToPerson.containsKey(cluster)) {
          continue;
        }
        (fileToClusters[fileID] ??= {}).add(cluster);
      }
    }
  }

  static const _smallestSuggestion = 3;

  /// Questions like "Is this Anna?" from how close the worker's profiles are.
  void _suggest(Map<String, _Snapshot> snapshots) {
    final best = <(String, String), double>{};
    for (final MapEntry(key: id, value: snapshot) in snapshots.entries) {
      for (final (other, distance) in snapshot.similar) {
        final a = roots[id]!;
        final b = roots[other];
        if (b == null || a == b) continue;
        for (final (person, cluster) in [(a, b), (b, a)]) {
          final known = distances[person] ??= {};
          known[cluster] = min(known[cluster] ?? distance, distance);
          final candidate = clusterID(cluster);
          if ((persons[person]?.isIgnored ?? true) ||
              persons.containsKey(cluster) ||
              (clusters[candidate]?.length ?? 0) < _smallestSuggestion ||
              rejections[person]?.contains(candidate) == true) {
            continue;
          }
          final previous = best[(person, cluster)];
          if (previous == null || distance < previous) {
            best[(person, cluster)] = distance;
          }
        }
      }
    }
    final filesOf = <String, Set<int>>{};
    Set<int> files(Iterable<String> ids) => {
      for (final id in ids)
        for (final faceID in clusters[id] ?? const <String>{}) fileIDOf(faceID),
    };
    for (final MapEntry(key: (person, cluster), value: distance)
        in best.entries) {
      // Two people in the same photo are not the same person.
      final candidate = files([clusterID(cluster)]);
      final mine = filesOf[person] ??= files(personToClusters[person]!);
      if (candidate.intersection(mine).length * 10 > candidate.length) continue;
      suggestions.add((
        personID: person,
        clusterID: clusterID(cluster),
        distance: distance,
      ));
    }
    suggestions.sort((a, b) => a.distance.compareTo(b.distance));
  }
}

typedef _Native = ({LocalEntityData entity, PersonData person});

const _minimumSharedPhotos = 5;
const _minimumSharedFraction = 0.8;

/// Finds the worker's profile of a person who was already named in Ente, to
/// keep their name, birthday and other details. The same name is enough if
/// nobody else has it. Otherwise nearly all of their photos have to agree,
/// because people who are often together share many photos.
Map<String, _Native> _matchNative(
  Map<String, List<String>> groups,
  Map<String, _Snapshot> snapshots,
  Map<String, _Edits> edits,
  List<LocalEntityData> native,
) {
  if (native.isEmpty) return const {};
  final photos = <String, Set<int>>{};
  final byName = <String, List<String>>{};
  for (final MapEntry(key: root, value: sources) in groups.entries) {
    photos[root] = {for (final id in sources) ...snapshots[id]!.fileIDs};
    final name = (edits[root]?.name ?? snapshots[root]!.name).toLowerCase();
    if (name.isNotEmpty) (byName[name] ??= []).add(root);
  }
  final recognized = {for (final ids in photos.values) ...ids};
  final matches = <String, (_Native, double)>{};
  for (final entity in native) {
    final PersonData person;
    try {
      person = PersonData.fromJson(
        jsonDecode(entity.data) as Map<String, dynamic>,
      );
    } catch (_) {
      // Written by another version of Ente.
      continue;
    }
    if (person.isIgnored) continue;
    final namesakes = byName[person.name.trim().toLowerCase()] ?? const [];
    (String, double)? best;
    if (namesakes.length == 1) {
      best = (namesakes.single, 2);
    } else {
      final seen = {
        ...person.manuallyAssigned,
        for (final cluster in person.assigned)
          for (final faceID in cluster.faces)
            ?int.tryParse(faceID.split("_").first),
      }.intersection(recognized);
      for (final MapEntry(key: root, value: files) in photos.entries) {
        final shared = seen.where(files.contains).length;
        if (shared < _minimumSharedPhotos ||
            shared < seen.length * _minimumSharedFraction) {
          continue;
        }
        final score = shared / (seen.length + files.length - shared);
        if (best == null || score > best.$2) best = (root, score);
      }
    }
    if (best == null) continue;
    final (root, score) = best;
    final previous = matches[root];
    if (previous == null || score > previous.$2) {
      matches[root] = ((entity: entity, person: person), score);
    }
  }
  return {for (final MapEntry(:key, :value) in matches.entries) key: value.$1};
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
      final edit = edits[next];
      final target = edit?.mergeInto;
      // Someone ignored this profile on its own, such as on another device.
      if (target == null || edit!.hidden == true || !ids.contains(target)) {
        break;
      }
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
    if (edit?.hidden == true ||
        (edit?.name ?? entry.value.name).isNotEmpty ||
        edits[root]?.rejected.contains(source) == true ||
        edits[target]?.rejected.contains(source) == true) {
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

/// What people decided about a profile. Most values stay null until then, so
/// that the details of the same person in Ente can apply.
class _Edits {
  int updatedAt = 0;
  String? name;
  bool? hidden;
  bool? pinned;
  String? mergeInto;
  ({String? date})? birthday;
  ({String? email, int? userID})? contact;
  ({String? faceID})? cover;
  bool? hideFromMemories;
  bool created = false;
  final excluded = <int>{};
  final included = <int, List<int>?>{};
  final rejected = <String>{};

  void apply(Map<String, dynamic> data, int time, Set<String> manualEndpoints) {
    updatedAt = time;
    switch (data) {
      case {"name": final String value}:
        name = value.trim();
      case {"hidden": final bool value}:
        hidden = value;
      case {"pinned": final bool value}:
        pinned = value;
      case {"created": final bool value}:
        created = value;
      case {"birthDate": final String? date}:
        birthday = (date: date);
      case {"email": final String? email, "userID": final int? userID}:
        contact = (email: email, userID: userID);
      case {"avatarFaceID": final String? faceID}:
        cover = (faceID: faceID);
      case {"hideFromMemories": final bool value}:
        hideFromMemories = value;
      case {"mergeInto": final String? value}:
        final source = data["sourceId"] as String;
        if (value == source) return;
        // A previous separation is a durable veto, including after the
        // worker refreshes a record or the former target disappears.
        manualEndpoints.add(source);
        if (value != null) manualEndpoints.add(value);
        mergeInto = value;
      case {"notPerson": final String other, "rejected": final bool value}:
        value ? rejected.add(other) : rejected.remove(other);
      case {"fileID": final int id, "excluded": final bool value}:
        value ? excluded.add(id) : excluded.remove(id);
      case {"fileID": final int id, "included": final bool value}:
        value ? included[id] = _parseEdges(data["face"]) : included.remove(id);
    }
  }
}

class _Snapshot {
  final Map<String, dynamic> data;
  final int updatedAt;
  final Set<int> fileIDs;

  _Snapshot(this.data, this.updatedAt)
    : fileIDs = (data["fileIDs"] as List).cast<int>().toSet();

  _Snapshot.empty(String id) : this.of(id, const []);

  _Snapshot.of(String id, List<ImmichFace> faces)
    : data = {"sourceId": id, "name": "", "avatar": ""},
      updatedAt = 0,
      fileIDs = {for (final face in faces) face.fileID} {
    this.faces = faces;
  }

  String get id => data["sourceId"] as String;

  String get name => (data["name"] as String).trim();

  bool get hasFaces => data["faces"] is List;

  /// Removes these faces. The detector may have moved their boxes since.
  List<ImmichFace> take(Set<ImmichFace> selected) {
    final byFile = <int, List<ImmichFace>>{};
    for (final face in selected) {
      (byFile[face.fileID] ??= []).add(face);
    }
    bool isSelected(ImmichFace face) =>
        byFile[face.fileID]?.any(face.isSameAs) ?? false;
    final taken = faces.where(isSelected).toList();
    faces = faces.where((face) => !isSelected(face)).toList();
    final left = {for (final face in faces) face.fileID};
    fileIDs.removeWhere(
      (fileID) => byFile.containsKey(fileID) && !left.contains(fileID),
    );
    return taken;
  }

  late List<ImmichFace> faces = [
    if (data["faces"] case final List<dynamic> items)
      for (final item in items)
        if (ImmichFace.parse(item) case final face?
            when fileIDs.contains(face.fileID))
          face,
  ];

  /// How far other profiles are, as `[sourceId, distance * 1000]`.
  Iterable<(String, double)> get similar sync* {
    final pairs = data["similar"];
    if (pairs is! List) return;
    for (final pair in pairs) {
      if (pair case [final String id, final int distance]) {
        yield (id, distance / 1000);
      }
    }
  }

  ImmichPortrait? portrait(bool Function(int fileID) shows) {
    // Older snapshots may lack provenance. Do not retain a crop from a
    // file which may since have been rejected.
    final fileID = data["avatarFileID"] as int?;
    if (fileID == null ? !fileIDs.every(shows) : !shows(fileID)) return null;
    final value = data["avatar"];
    if (value is! String ||
        value.isEmpty ||
        !const {"image/jpeg", "image/webp"}.contains(data["avatarMime"])) {
      return null;
    }
    try {
      return (fileID: fileID, bytes: base64Decode(value));
    } on FormatException {
      return null;
    }
  }
}
