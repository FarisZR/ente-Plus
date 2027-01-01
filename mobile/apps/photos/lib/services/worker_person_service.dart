import "dart:convert";
import "dart:math" show max;

import "package:collection/collection.dart";
import "package:photos/core/configuration.dart";
import "package:photos/db/ml/db.dart";
import "package:photos/db/ml/worker_faces_db.dart";
import "package:photos/gateways/entity/entity_gateway.dart";
import "package:photos/gateways/entity/models/type.dart";
import "package:photos/models/immich_people.dart";
import "package:photos/models/local_entity_data.dart";
import "package:photos/models/ml/face/person.dart";
import "package:photos/service_locator.dart";
import "package:photos/services/entity_service.dart";
import "package:photos/services/immich_people_service.dart";
import "package:photos/services/machine_learning/face_ml/person/person_service.dart";
import "package:uuid/uuid.dart";

/// Ente's own [PersonService] on top of the trusted worker's people.
class WorkerPersonService extends PersonService {
  WorkerPersonService(this._service)
    : super(
        WorkerEntityService(_service),
        MLDataDB.worker!,
        ServiceLocator.instance.prefs,
      );

  final ImmichPeopleService _service;

  /// Ente's own people stay up to date for when the worker is gone, and the
  /// worker's people take over their birthdays and other details.
  @override
  Future<void> sync() async {
    await PersonService.native.sync();
    await _service.sync();
  }

  /// Ignores any number of groups at once.
  Future<List<PersonEntity>> ignore(Iterable<String> clusterIDs) async {
    final people = await _service.read();
    if (people == null) throw StateError("People index unavailable");
    final ignored = {
      for (final id in clusterIDs)
        WorkerEntityService.create(
          people,
          PersonData(
            name: "",
            isHidden: true,
            assigned: [
              ClusterInfo(id: id, faces: people.clusters[id] ?? const {}),
            ],
          ),
        ),
    };
    await _service.save([for (final (_, edits) in ignored) ...edits]);
    final persons = await getPersonsMap();
    return [for (final (id, _) in ignored) ?persons[id]];
  }
}

/// Stores the worker's people where Ente expects the "cgroup" entities. What
/// changed in a person becomes separate edits, so that two devices can change
/// different details of the same person.
class WorkerEntityService extends EntityService {
  WorkerEntityService(this._service, {EntityGateway? gateway})
    : super(
        ServiceLocator.instance.prefs,
        gateway ?? EntityGateway(ServiceLocator.instance.enteDio),
      );

  final ImmichPeopleService _service;

  Future<ImmichPeople?> _people(EntityType type) async =>
      type == EntityType.cgroup ? await _service.read() : null;

  @override
  Future<List<LocalEntityData>> getEntities(EntityType type) async =>
      (await _people(type))?.entities.values.toList() ??
      await super.getEntities(type);

  @override
  Future<LocalEntityData?> getEntity(EntityType type, String id) async {
    final people = await _people(type);
    return people == null
        ? super.getEntity(type, id)
        : people.entities[people.personID(id)];
  }

  @override
  Future<List<LocalEntityData>> getCertainEntities(
    EntityType type,
    List<String> ids,
  ) async {
    final people = await _people(type);
    if (people == null) return super.getCertainEntities(type, ids);
    return [
      for (final id in {...ids.map(people.personID).nonNulls})
        people.entities[id]!,
    ];
  }

  @override
  int lastSyncTime(EntityType type) =>
      type == EntityType.cgroup ? _service.version : super.lastSyncTime(type);

  @override
  Future<int> syncEntity(EntityType type) async {
    if (await _people(type) == null) return super.syncEntity(type);
    final before = _service.version;
    await _service.sync();
    return _service.version == before ? 0 : 1;
  }

  @override
  Future<Map<String, int>> getUpdatedAts(
    EntityType type,
    List<String> personIds,
  ) async {
    final people = await _people(type);
    if (people == null) return super.getUpdatedAts(type, personIds);
    return {
      for (final id in personIds)
        if (people.entities[people.personID(id)] case final entity?)
          id: entity.updatedAt,
    };
  }

  @override
  Future<String?> getPreHashForEntities(
    EntityType type,
    List<String> ids,
  ) async {
    final people = await _people(type);
    if (people == null) return super.getPreHashForEntities(type, ids);
    final times = await getUpdatedAts(type, ids);
    if (times.isEmpty) return null;
    return times.entries.map((e) => "${e.key}:${e.value}").join(",");
  }

  @override
  Future<LocalEntityData> addOrUpdate(
    EntityType type,
    Map<String, dynamic> jsonMap, {
    String? id,
    bool addWithCustomID = false,
    int? expectedUpdatedAt,
  }) async {
    final people = await _people(type);
    final known = id == null ? null : people?.personID(id);
    if (people == null || (id != null && known == null)) {
      return super.addOrUpdate(
        type,
        jsonMap,
        id: id,
        addWithCustomID: addWithCustomID,
        expectedUpdatedAt: expectedUpdatedAt,
      );
    }
    final data = PersonData.fromJson(jsonMap);
    final (person, edits) = known == null
        ? create(people, data)
        : (known, changes(people, known, data));
    await _service.save(edits);
    return (await _service.read())?.entities[person] ??
        LocalEntityData(
          id: person,
          type: type,
          data: jsonEncode(jsonMap),
          ownerID: Configuration.instance.getUserID()!,
          updatedAt: max(0, _service.version),
        );
  }

  /// Names or ignores a group or a single face.
  static (String, List<ImmichEdit>) create(
    ImmichPeople people,
    PersonData data,
  ) {
    final clusterID = data.assigned.firstOrNull?.id ?? "";
    final source = people.roots[ImmichPeople.sourceOf(clusterID)];
    final person = source ?? const Uuid().v4();
    return (
      person,
      [
        if (source == null) ...[
          ImmichEdit.create(person, true),
          ...WorkerFacesDB.addFace(people, person, clusterID),
          for (final fileID in data.manuallyAssigned)
            ImmichEdit.include(person, fileID, true),
        ],
        ..._details(person, PersonData(name: ""), data),
      ],
    );
  }

  static Iterable<ImmichEdit> _details(
    String person,
    PersonData before,
    PersonData after,
  ) => [
    if (after.name.trim() != before.name) ImmichEdit.rename(person, after.name),
    if (after.isHidden != before.isHidden)
      ImmichEdit.hide(person, after.isHidden),
    if (after.isPinned != before.isPinned)
      ImmichEdit.pin(person, after.isPinned),
    if (after.hideFromMemories != before.hideFromMemories)
      ImmichEdit.hideFromMemories(person, after.hideFromMemories),
    if (after.birthDate != before.birthDate)
      ImmichEdit.birthDate(
        person,
        // Ente clears a birthday with an empty text.
        (after.birthDate ?? "").isEmpty ? null : after.birthDate,
      ),
    if (after.email != before.email || after.userID != before.userID)
      ImmichEdit.contact(person, after.email, after.userID),
    if (after.avatarFaceID != before.avatarFaceID)
      ImmichEdit.cover(person, after.avatarFaceID),
  ];

  static List<ImmichEdit> changes(
    ImmichPeople people,
    String person,
    PersonData after,
  ) {
    final before = people.persons[person]!;
    final manual = before.manuallyAssigned.toSet();
    final edits = [
      ..._details(person, before, after),
      for (final fileID in after.manuallyAssigned)
        if (!manual.contains(fileID)) ..._addPhoto(people, person, fileID),
      for (final fileID in manual.difference({...after.manuallyAssigned}))
        for (final source in people.sourcesOf(person))
          if (people.included[source]?.contains(fileID) == true)
            ImmichEdit.include(source, fileID, false),
    ];

    final rejected = after.rejectedFaceIDs.toSet();
    final kept = {for (final cluster in after.assigned) cluster.id};
    final removed = rejected.difference({...before.rejectedFaceIDs});
    for (final cluster in before.assigned) {
      // Callers can hold an older copy of a person. Only leave a whole
      // profile out if they also said that none of its faces belong.
      if (kept.contains(cluster.id) || !removed.containsAll(cluster.faces)) {
        continue;
      }
      edits.addAll(WorkerFacesDB.separate(people, person, cluster.id));
      removed.removeAll(cluster.faces);
    }
    for (final faceID in removed) {
      final owner = people.owners[faceID];
      if (owner != null &&
          people.roots[owner] == person &&
          people.clusterToPerson[people.faceToCluster[faceID]] == person) {
        edits.add(
          ImmichEdit.exclude(owner, ImmichPeople.fileIDOf(faceID), true),
        );
      }
    }
    for (final faceID in before.rejectedFaceIDs) {
      if (rejected.contains(faceID)) continue;
      edits.addAll(
        WorkerFacesDB.addFace(people, person, ImmichPeople.clusterID(faceID)),
      );
    }
    return edits;
  }

  static Iterable<ImmichEdit> _addPhoto(
    ImmichPeople people,
    String person,
    int fileID,
  ) {
    // Someone removed this photo earlier and wants it back.
    final removed = [
      for (final source in people.sourcesOf(person))
        if (people.excluded[source]?.contains(fileID) == true)
          ImmichEdit.exclude(source, fileID, false),
    ];
    return removed.isNotEmpty
        ? removed
        : [ImmichEdit.include(person, fileID, true)];
  }

  @override
  Future<void> deleteEntry(String id) async {
    final people = await _service.read();
    final person = people?.personID(id);
    if (person == null) return super.deleteEntry(id);
    await _service.save(remove(people!, person));
  }

  /// Forgets what people said about someone. Their photos stay grouped the
  /// way the worker found them.
  static List<ImmichEdit> remove(ImmichPeople people, String person) => [
    ..._details(person, people.persons[person]!, PersonData(name: "")),
    for (final source in people.sourcesOf(person)) ...[
      if (source != person) ImmichEdit.merge(source, null),
      for (final fileID in people.included[source] ?? const <int>{})
        ImmichEdit.include(source, fileID, false),
    ],
  ];
}
