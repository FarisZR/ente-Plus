import "dart:math" show max;
import "dart:typed_data";

import "package:photos/db/ml/db.dart";
import "package:photos/models/immich_people.dart";
import "package:photos/models/ml/face/detection.dart";
import "package:photos/models/ml/face/face.dart";
import "package:photos/models/ml/face/face_with_embedding.dart";
import "package:photos/services/immich_people_service.dart";
import "package:photos/src/rust/api/memories_api.dart" show RecognizedFace;
import "package:photos/src/rust/api/ml_db_api.dart" as rust;
import "package:uuid/uuid.dart";

/// Answers every question about people from the trusted worker's index, in the
/// place of the faces this device found. Changes become encrypted edits.
///
/// Photos which the worker has not seen yet keep the faces found here, and
/// everything else (such as the cache of cover faces) stays in Ente's database.
class WorkerFacesDB extends MLDataDB {
  WorkerFacesDB(this._service) : super.overlay();

  final ImmichPeopleService _service;

  @override
  Future<rust.MlStore> get store => MLDataDB.instance.store;

  Future<ImmichPeople?> get _people => _service.read();

  @override
  Future<Map<String, int>> clusterIdToFaceCount() async {
    final people = await _people;
    if (people == null) return super.clusterIdToFaceCount();
    return {
      for (final MapEntry(:key, :value) in people.clusters.entries)
        key: value.length,
    };
  }

  @override
  Future<Set<String>> getBadFaceSingletonClusterIDs() async =>
      await _people == null ? super.getBadFaceSingletonClusterIDs() : {};

  @override
  Future<Set<String>> getClustersWithThreeOrMoreNotPersonFeedback() async =>
      await _people == null
      ? super.getClustersWithThreeOrMoreNotPersonFeedback()
      : {};

  @override
  Future<Set<String>> getPersonIgnoredClusters(String personID) async {
    final people = await _people;
    final id = people?.personID(personID);
    if (id == null) return super.getPersonIgnoredClusters(personID);
    return {
      ...?people!.rejections[id],
      for (final MapEntry(key: cluster, value: person)
          in people.clusterToPerson.entries)
        if (person != id) cluster,
    };
  }

  @override
  Future<Map<String, Set<String>>> getPersonToRejectedSuggestions() async =>
      (await _people)?.rejections ??
      await super.getPersonToRejectedSuggestions();

  @override
  Future<Set<String>> getPersonClusterIDs(String personID) async {
    final people = await _people;
    final id = people?.personID(personID);
    return id == null
        ? super.getPersonClusterIDs(personID)
        : {...people!.personToClusters[id]!};
  }

  @override
  Future<Set<String>> getPersonsClusterIDs(List<String> personID) async => {
    for (final id in personID) ...await getPersonClusterIDs(id),
  };

  @override
  Future<FaceWithoutEmbedding?> getCoverFaceForPerson({
    required int recentFileID,
    String? personID,
    String? avatarFaceId,
    String? clusterID,
  }) async {
    final people = await _people;
    final id = personID == null ? null : people?.personID(personID);
    final clusters = id != null
        ? people!.personToClusters[id]!
        : people?.clusters.containsKey(clusterID) == true
        ? {clusterID!}
        : null;
    if (clusters == null) {
      return super.getCoverFaceForPerson(
        recentFileID: recentFileID,
        personID: personID,
        avatarFaceId: avatarFaceId,
        clusterID: clusterID,
      );
    }
    final cover = avatarFaceId == null
        ? null
        : ImmichFace.fromID(avatarFaceId)?.fileID;
    final faces = [
      for (final fileID in {?cover, recentFileID})
        for (final faceID in people!.facesByFile[fileID] ?? const <String>[])
          if (clusters.contains(people.faceToCluster[faceID]))
            ?people.faces[faceID],
    ]..sort(ImmichFace.byQuality);
    if (faces.isEmpty) return null;
    final face =
        faces.where((face) => face.id == avatarFaceId).firstOrNull ??
        faces.where((face) => face.fileID == cover).firstOrNull ??
        faces.first;
    return (await _describe([face])).single;
  }

  Future<List<FaceWithoutEmbedding>> _describe(List<ImmichFace> faces) async {
    final files = await _service.files();
    return [
      for (final face in faces)
        FaceWithoutEmbedding(
          face.id,
          face.fileID,
          // The worker only publishes confident detections.
          1,
          Detection(box: face.box, landmarks: const []),
          face.sharpness.toDouble(),
          fileInfo: FileInfo(
            imageWidth: files[face.fileID]?.width,
            imageHeight: files[face.fileID]?.height,
          ),
        ),
    ];
  }

  /// Null if the worker did not say where the faces in this photo are.
  static List<ImmichFace>? _facesIn(ImmichPeople? people, int fileID) {
    final ids = people?.facesByFile[fileID];
    if (ids == null) {
      return people?.isAnalyzed(fileID) == true ? const [] : null;
    }
    final faces = [for (final id in ids) ?people!.faces[id]];
    return faces.isEmpty ? null : faces;
  }

  @override
  Future<List<FaceWithoutEmbedding>?> getFacesForGivenFileID(
    int fileUploadID,
  ) async {
    final faces = _facesIn(await _people, fileUploadID);
    return faces == null
        ? super.getFacesForGivenFileID(fileUploadID)
        : _describe([...faces]..sort(ImmichFace.byQuality));
  }

  @override
  Future<Map<int, rust.ImageFaceBoxes>> getFaceBoxesForFileIDs(
    Iterable<int> fileIDs, {
    Set<String> hiddenPeople = const {},
  }) async {
    final people = await _people;
    final ids = fileIDs.toSet();
    final files = await _service.files();
    final boxes = <int, rust.ImageFaceBoxes>{};
    for (final id in ids) {
      final faces = _facesIn(people, id);
      if (faces == null || faces.isEmpty) continue;
      String? personOf(ImmichFace face) {
        final cluster = people!.faceToCluster[face.id];
        return people.clusterToPerson[cluster];
      }

      final shown = [
        for (final face in faces)
          if (!hiddenPeople.contains(personOf(face))) face,
      ];
      boxes[id] = rust.ImageFaceBoxes(
        imageWidth: files[id]?.width ?? 0,
        imageHeight: files[id]?.height ?? 0,
        boxes: [
          for (final face in shown)
            rust.FaceBox(
              x: face.box.x,
              y: face.box.y,
              width: face.box.width,
              height: face.box.height,
            ),
        ],
        people: [for (final face in shown) personOf(face)],
      );
    }
    final missing = ids.where((id) => !boxes.containsKey(id)).toList();
    if (missing.isEmpty) return boxes;
    return {
      ...await super.getFaceBoxesForFileIDs(
        missing,
        hiddenPeople: {
          ...hiddenPeople,
          if (people != null)
            for (final MapEntry(key: native, value: id)
                in people.aliases.entries)
              if (hiddenPeople.contains(id)) native,
        },
      ),
      ...boxes,
    };
  }

  @override
  Future<Map<String, Iterable<String>>> getClusterToFaceIDs(
    Set<String> clusterIDs,
  ) async {
    final people = await _people;
    final unknown = {
      for (final id in clusterIDs)
        if (people?.clusters.containsKey(id) != true) id,
    };
    return {
      if (unknown.isNotEmpty) ...await super.getClusterToFaceIDs(unknown),
      for (final id in clusterIDs) id: ?people?.clusters[id],
    };
  }

  @override
  Future<String?> getClusterIDForFaceID(String faceID) async =>
      (await _people)?.faceToCluster[faceID] ??
      await super.getClusterIDForFaceID(faceID);

  @override
  Future<Iterable<String>> getFaceIDsForCluster(String clusterID) async {
    final faces = (await _people)?.clusters[clusterID];
    return faces == null ? super.getFaceIDsForCluster(clusterID) : {...faces};
  }

  static List<String> _best(
    ImmichPeople people,
    Iterable<String> faceIDs,
    int limit,
  ) {
    final faces = [for (final id in faceIDs) ?people.faces[id]]
      ..sort(ImmichFace.byQuality);
    return [for (final face in faces.take(limit)) face.id];
  }

  @override
  Future<List<String>> getFaceIDsForClusterOrderedByScore(
    String clusterID, {
    int limit = 10,
  }) async {
    final people = await _people;
    final faces = people?.clusters[clusterID];
    return faces == null
        ? super.getFaceIDsForClusterOrderedByScore(clusterID, limit: limit)
        : _best(people!, faces, limit);
  }

  @override
  Future<Map<String, Map<String, Set<String>>>>
  getPersonToClusterIdToFaceIds() async {
    final people = await _people;
    if (people == null) return super.getPersonToClusterIdToFaceIds();
    return {
      for (final MapEntry(key: person, value: clusters)
          in people.personToClusters.entries)
        person: {
          for (final id in clusters) id: {...people.clusters[id]!},
        },
    };
  }

  @override
  Future<Map<String, Set<String>>> getPersonToClusterIDs() async =>
      (await _people)?.personToClusters ?? await super.getPersonToClusterIDs();

  @override
  Future<Set<String>> getFaceIDsForPerson(String personID) async {
    final people = await _people;
    final id = people?.personID(personID);
    if (id == null) return super.getFaceIDsForPerson(personID);
    return {
      for (final cluster in people!.personToClusters[id]!)
        ...people.clusters[cluster]!,
    };
  }

  @override
  Future<List<String>> getFaceIDsForPersonOrderedByScore(
    String personID, {
    int limit = 10,
  }) async {
    final people = await _people;
    return people?.personID(personID) == null
        ? super.getFaceIDsForPersonOrderedByScore(personID, limit: limit)
        : _best(people!, await getFaceIDsForPerson(personID), limit);
  }

  @override
  Future<Map<String, String?>> getFaceIdsToClusterIds(
    Iterable<String> faceIds,
  ) async {
    final people = await _people;
    final unknown = [
      for (final id in faceIds)
        if (people?.faceToCluster.containsKey(id) != true) id,
    ];
    return {
      if (unknown.isNotEmpty) ...await super.getFaceIdsToClusterIds(unknown),
      for (final id in faceIds) id: ?people?.faceToCluster[id],
    };
  }

  @override
  Future<Map<int, Set<String>>> getFileIdToClusterIds() async =>
      (await _people)?.fileToClusters ?? await super.getFileIdToClusterIds();

  static Map<int, Set<String>> _clustersByFile(
    ImmichPeople people,
    Iterable<String> clusterIDs,
  ) {
    final result = <int, Set<String>>{};
    for (final cluster in clusterIDs) {
      for (final faceID in people.clusters[cluster] ?? const <String>{}) {
        (result[ImmichPeople.fileIDOf(faceID)] ??= {}).add(cluster);
      }
    }
    return result;
  }

  @override
  Future<Map<int, Set<String>>> getFileIdToClusterIDSet(String personID) async {
    final people = await _people;
    final id = people?.personID(personID);
    return id == null
        ? super.getFileIdToClusterIDSet(personID)
        : _clustersByFile(people!, people.personToClusters[id]!);
  }

  @override
  Future<Map<int, Set<String>>> getFileIdToClusterIDSetForCluster(
    Set<String> clusterIDs,
  ) async {
    final people = await _people;
    return people == null || !clusterIDs.any(people.clusters.containsKey)
        ? super.getFileIdToClusterIDSetForCluster(clusterIDs)
        : _clustersByFile(people, clusterIDs);
  }

  @override
  Future<Map<String, String>> getClusterIDToPersonID() async {
    final people = await _people;
    final native = await super.getClusterIDToPersonID();
    if (people == null) return native;
    return {
      // For the photos which only this device has looked at.
      for (final MapEntry(key: cluster, value: person) in native.entries)
        cluster: ?people.aliases[person],
      ...people.clusterToPerson,
    };
  }

  @override
  Future<List<int>> getFileIDsOfPersonID(String personID) async {
    final people = await _people;
    return people?.personID(personID) == null
        ? super.getFileIDsOfPersonID(personID)
        : (await getFileIdToClusterIDSet(personID)).keys.toList();
  }

  @override
  Future<List<int>> getFileIDsOfClusterID(String clusterID) async {
    final people = await _people;
    return people?.clusters.containsKey(clusterID) == true
        ? _clustersByFile(people!, [clusterID]).keys.toList()
        : super.getFileIDsOfClusterID(clusterID);
  }

  @override
  Future<Set<int>> getAllFileIDsOfFaceIDsNotInAnyCluster() async {
    final people = await _people;
    if (people == null) return super.getAllFileIDsOfFaceIDsNotInAnyCluster();
    // The worker counted more faces than it told us about.
    return {
      for (final MapEntry(key: fileID, value: faceIDs)
          in people.facesByFile.entries)
        if (faceIDs.any(
          (id) => (people.faces[id]?.facesInPhoto ?? 0) > faceIDs.length,
        ))
          fileID,
    };
  }

  @override
  Future<Set<int>> getAllFilesAssociatedWithAllClusters({
    List<String>? exceptClusters,
  }) async {
    final people = await _people;
    if (people == null) {
      return super.getAllFilesAssociatedWithAllClusters(
        exceptClusters: exceptClusters,
      );
    }
    final except = {...?exceptClusters};
    return {
      for (final MapEntry(key: fileID, value: faceIDs)
          in people.facesByFile.entries)
        if (faceIDs.any((id) => !except.contains(people.faceToCluster[id])))
          fileID,
    };
  }

  static const _memoryLaneClusters = 20;

  @override
  Future<Set<String>> getClustersForMemoryLane(Set<String> assigned) async {
    final people = await _people;
    if (people == null) return super.getClustersForMemoryLane(assigned);
    final largest =
        people.clusters.keys.where((id) => !assigned.contains(id)).toList()
          ..sort((a, b) {
            final size = people.clusters[b]!.length.compareTo(
              people.clusters[a]!.length,
            );
            return size != 0 ? size : a.compareTo(b);
          });
    return largest.take(_memoryLaneClusters).toSet();
  }

  /// Questions like "Is this Anna?", closest first. Null without an index.
  Future<List<ImmichSuggestion>?> suggestions() async =>
      (await _people)?.suggestions;

  /// How much each of these people looks like the one in a group.
  Future<Map<String, double>> similarities(
    String clusterID,
    Iterable<String> personIDs,
  ) async {
    final people = await _people;
    final root = ImmichPeople.sourceOf(clusterID);
    final distances = people?.distances[people.roots[root]];
    return {
      for (final id in personIDs)
        if (distances?[people!.personID(id)] case final distance?)
          id: 1 - distance,
    };
  }

  /// The portrait the worker already made, unless its photo is not shown here.
  Future<Uint8List?> portrait(String personOrClusterID) async {
    final people = await _people;
    final portrait = people
        ?.portraits[people.personID(personOrClusterID) ?? personOrClusterID];
    final fileID = portrait?.fileID;
    return fileID != null && (await _service.files()).containsKey(fileID)
        ? portrait!.bytes
        : null;
  }

  /// For the features which read Ente's own database outside of Dart.
  Future<List<RecognizedFace>?> recognizedFaces() async {
    final people = await _people;
    if (people == null || !people.hasFaces) return null;
    return [
      for (final MapEntry(key: faceID, value: face) in people.faces.entries)
        if (_shownPerson(people, faceID) case final person?)
          RecognizedFace(
            faceId: faceID,
            personId: person,
            facesInPhoto: max(
              face.facesInPhoto,
              people.facesByFile[face.fileID]!.length,
            ),
            blur: face.sharpness.toDouble(),
          ),
    ];
  }

  static String? _shownPerson(ImmichPeople people, String faceID) {
    final cluster = people.faceToCluster[faceID]!;
    final person = people.clusterToPerson[cluster];
    if (person != null) {
      return people.persons[person]!.isIgnored ? null : person;
    }
    return ImmichPeople.sourceOf(cluster) == null ? null : cluster;
  }

  // Changes

  @override
  Future<void> assignClusterToPerson({
    required String personID,
    required String clusterID,
  }) => assignClustersToPerson(personID: personID, clusterIDs: [clusterID]);

  Future<void> assignClustersToPerson({
    required String personID,
    required Iterable<String> clusterIDs,
  }) async {
    final people = await _people;
    final person = people?.personID(personID);
    if (people == null || person == null) {
      for (final id in clusterIDs) {
        await super.assignClusterToPerson(personID: personID, clusterID: id);
      }
      return;
    }
    await _service.save([
      for (final clusterID in clusterIDs) ..._assign(people, person, clusterID),
    ]);
  }

  /// Makes one person out of several who already have a name.
  Future<void> mergePersons(String personID, Iterable<String> others) async {
    final people = await _people;
    final person = people?.personID(personID);
    if (people == null || person == null) return;
    await _service.save([
      for (final id in {...others.map(people.personID).nonNulls})
        if (id != person) ...[
          ImmichEdit.merge(id, person),
          ..._unreject(people, person, id),
        ],
    ]);
  }

  Iterable<ImmichEdit> _assign(
    ImmichPeople people,
    String person,
    String clusterID,
  ) sync* {
    final previous = people.clusterToPerson[clusterID];
    if (previous == person || !people.clusters.containsKey(clusterID)) return;
    final source = ImmichPeople.sourceOf(clusterID);
    if (source != null) {
      yield ImmichEdit.merge(source, person);
      if (people.persons[source]?.isHidden == true) {
        yield ImmichEdit.hide(source, false);
      }
      yield* _unreject(people, person, source);
      return;
    }
    yield* addFace(people, person, clusterID);
  }

  /// Gives a single face to a person, or back to the one it was removed from.
  static Iterable<ImmichEdit> addFace(
    ImmichPeople people,
    String person,
    String clusterID,
  ) sync* {
    final face = ImmichPeople.looseFaceOf(clusterID);
    if (face == null) return;
    final previous = people.clusterToPerson[clusterID];
    if (previous != null) yield* _dropPhoto(people, previous, face.fileID);
    final owner = people.owners[face.id];
    if (owner != null && people.roots[owner] == person) {
      for (final source in {owner, person}) {
        if (people.excluded[source]?.contains(face.fileID) == true) {
          yield ImmichEdit.exclude(source, face.fileID, false);
        }
      }
      return;
    }
    yield ImmichEdit.include(person, face.fileID, true, face.edges);
  }

  static Iterable<ImmichEdit> _dropPhoto(
    ImmichPeople people,
    String person,
    int fileID,
  ) => [
    for (final source in people.sourcesOf(person))
      if (people.included[source]?.contains(fileID) == true)
        ImmichEdit.include(source, fileID, false),
  ];

  static Iterable<ImmichEdit> _unreject(
    ImmichPeople people,
    String person,
    String other,
  ) => [
    for (final (a, b) in [(person, other), (other, person)])
      for (final source in people.sourcesOf(people.roots[a] ?? a))
        for (final rejected in people.rejected[source] ?? const <String>{})
          if (people.roots[rejected] == (people.roots[b] ?? b))
            ImmichEdit.reject(source, rejected, false),
  ];

  @override
  Future<void> bulkAssignClusterToPersonID(
    Map<String, String> clusterToPersonID,
  ) async {
    final people = await _people;
    if (people == null) {
      return super.bulkAssignClusterToPersonID(clusterToPersonID);
    }
    await _service.save([
      for (final MapEntry(key: cluster, value: personID)
          in clusterToPersonID.entries)
        if (people.personID(personID) case final person?)
          ..._assign(people, person, cluster),
    ]);
  }

  @override
  Future<void> removeClusterToPerson({
    required String personID,
    required String clusterID,
  }) async {
    final people = await _people;
    final person = people?.personID(personID);
    if (person == null) {
      return super.removeClusterToPerson(
        personID: personID,
        clusterID: clusterID,
      );
    }
    if (people!.clusterToPerson[clusterID] != person) return;
    await _service.save(separate(people, person, clusterID));
  }

  /// Undoes a merge. The rest keeps the name if the first profile leaves.
  static Iterable<ImmichEdit> separate(
    ImmichPeople people,
    String person,
    String clusterID,
  ) sync* {
    final source = ImmichPeople.sourceOf(clusterID);
    if (source == null) {
      final face = ImmichPeople.looseFaceOf(clusterID)!;
      yield* _dropPhoto(people, person, face.fileID);
      return;
    }
    yield ImmichEdit.merge(source, null);
    if (source != person) return;
    final rest = [
      for (final id in people.personToClusters[person]!)
        if (id != clusterID) ?ImmichPeople.sourceOf(id),
    ];
    if (rest.isEmpty) return;
    final data = people.persons[person]!;
    final first = rest.first;
    yield ImmichEdit.rename(source, "");
    yield ImmichEdit.rename(first, data.name);
    yield ImmichEdit.merge(first, null);
    yield ImmichEdit.birthDate(first, data.birthDate);
    yield ImmichEdit.contact(first, data.email, data.userID);
    yield ImmichEdit.pin(first, data.isPinned);
    yield ImmichEdit.hideFromMemories(first, data.hideFromMemories);
    for (final id in rest.skip(1)) {
      yield ImmichEdit.merge(id, first);
    }
  }

  /// Takes faces out of their group. Returns the cluster each one is in now.
  Future<Map<String, String>> detachFaces(Iterable<String> faceIDs) async {
    final people = await _people;
    if (people == null) throw StateError("People index unavailable");
    final selected = faceIDs.toSet();
    final result = <String, String>{};
    final edits = <ImmichEdit>[];
    final separated = <String>{};
    for (final faceID in selected) {
      final cluster = people.faceToCluster[faceID];
      final person = people.clusterToPerson[cluster];
      if (cluster == null) continue;
      result[faceID] = ImmichPeople.clusterID(faceID);
      if (ImmichPeople.sourceOf(cluster) == null) {
        if (person != null) edits.addAll(separate(people, person, cluster));
        continue;
      }
      if (people.persons.containsKey(person) &&
          cluster != ImmichPeople.clusterID(person!) &&
          selected.containsAll(people.clusters[cluster]!)) {
        // All of a merged profile, so it was not them in the first place.
        result[faceID] = cluster;
        if (separated.add(cluster)) {
          edits.addAll(separate(people, person, cluster));
        }
        continue;
      }
      final fileID = ImmichPeople.fileIDOf(faceID);
      final root = people.roots[ImmichPeople.sourceOf(cluster)!]!;
      final owner = people.owners[faceID];
      if (owner != null && people.roots[owner] == root) {
        edits.add(ImmichEdit.exclude(owner, fileID, true));
      } else {
        edits.addAll(_dropPhoto(people, root, fileID));
      }
    }
    await _service.save(edits);
    return result;
  }

  /// Separates the people in a mixed group. Returns the faces by cluster.
  Future<Map<String, List<String>>> split(String clusterID) async {
    final people = await _people;
    final faces = people?.clusters[clusterID];
    if (people == null || faces == null) return {};
    final root = ImmichPeople.sourceOf(clusterID);
    final parts = <(String, int), List<String>>{};
    for (final faceID in faces) {
      final owner = people.owners[faceID];
      if (owner == null) continue;
      (parts[(owner, people.faces[faceID]?.part ?? 0)] ??= []).add(faceID);
    }
    final largest = <String, List<String>>{};
    for (final MapEntry(key: (owner, _), value: part) in parts.entries) {
      if (part.length > (largest[owner]?.length ?? 0)) largest[owner] = part;
    }
    final edits = <ImmichEdit>[];
    final result = <String, List<String>>{};
    for (final MapEntry(key: (owner, _), value: part) in parts.entries) {
      if (identical(largest[owner], part)) {
        if (owner != root) edits.add(ImmichEdit.merge(owner, null));
        result[ImmichPeople.clusterID(owner)] = part;
      } else {
        final id = const Uuid().v4();
        edits.add(ImmichEdit.split(id, owner, part));
        result[ImmichPeople.clusterID(id)] = part;
      }
    }
    await _service.save(edits);
    return result;
  }

  @override
  Future<void> forceUpdateClusterIds(
    Map<String, String> faceIDToClusterID,
  ) async {
    final people = await _people;
    if (people == null) return super.forceUpdateClusterIds(faceIDToClusterID);
    await detachFaces(faceIDToClusterID.keys);
  }

  @override
  Future<void> captureNotPersonFeedback({
    required String personID,
    required String clusterID,
  }) async {
    if (await _people == null) {
      return super.captureNotPersonFeedback(
        personID: personID,
        clusterID: clusterID,
      );
    }
    await bulkCaptureNotPersonFeedback({clusterID: personID});
  }

  @override
  Future<void> bulkCaptureNotPersonFeedback(
    Map<String, String> clusterToPersonID,
  ) async {
    final people = await _people;
    if (people == null) {
      return super.bulkCaptureNotPersonFeedback(clusterToPersonID);
    }
    await _service.save([
      for (final MapEntry(key: cluster, value: personID)
          in clusterToPersonID.entries)
        if ((people.personID(personID), ImmichPeople.sourceOf(cluster)) case (
          final person?,
          final source?,
        ))
          if (person != source &&
              people.rejections[person]?.contains(cluster) != true)
            ImmichEdit.reject(person, source, true),
    ]);
  }

  @override
  Future<void> removeNotPersonFeedback({
    required String personID,
    required String clusterID,
  }) async {
    final people = await _people;
    final person = people?.personID(personID);
    final source = ImmichPeople.sourceOf(clusterID);
    if (people == null) {
      return super.removeNotPersonFeedback(
        personID: personID,
        clusterID: clusterID,
      );
    }
    if (person == null || source == null) return;
    await _service.save(_unreject(people, person, source));
  }

  // The worker's groups have no summaries, and every face has a cluster.
  // Deleting a person is an edit too, see `WorkerEntityService.deleteEntry`.

  Future<void> _nativeOnly(Future<void> Function() write) async {
    if (await _people == null) await write();
  }

  @override
  Future<void> updateFaceIdToClusterId(Map<String, String> faceIDToClusterID) =>
      _nativeOnly(() => super.updateFaceIdToClusterId(faceIDToClusterID));

  @override
  Future<void> removeFaceIdToClusterId(Map<String, String> faceIDToClusterID) =>
      _nativeOnly(() => super.removeFaceIdToClusterId(faceIDToClusterID));

  @override
  Future<void> removePerson(String personID) =>
      _nativeOnly(() => super.removePerson(personID));

  @override
  Future<void> ungroupPerson(String personID) =>
      _nativeOnly(() => super.ungroupPerson(personID));

  @override
  Future<void> deleteClusterSummary(String clusterID) =>
      _nativeOnly(() => super.deleteClusterSummary(clusterID));
}
