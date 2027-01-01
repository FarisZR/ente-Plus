import "dart:async";

import "package:flutter/foundation.dart";
import "package:logging/logging.dart";
import "package:photos/core/configuration.dart";
import "package:photos/core/event_bus.dart";
import "package:photos/db/entities_db.dart";
import "package:photos/db/files_db.dart";
import "package:photos/db/ml/db.dart";
import "package:photos/db/ml/worker_faces_db.dart";
import "package:photos/events/people_changed_event.dart";
import "package:photos/gateways/entity/entity_gateway.dart";
import "package:photos/gateways/entity/models/type.dart";
import "package:photos/models/file/file.dart";
import "package:photos/models/immich_people.dart";
import "package:photos/models/local_entity_data.dart";
import "package:photos/service_locator.dart";
import "package:photos/services/machine_learning/face_ml/person/person_service.dart";
import "package:photos/services/people_entity_store.dart";
import "package:photos/services/search_service.dart";
import "package:photos/services/worker_person_service.dart";
import "package:photos/services/worker_scenes_service.dart";
import "package:photos/src/rust/api/memories_api.dart" show RecognizedFace;

typedef _Projection = ({
  List<LocalEntityData> rows,
  List<LocalEntityData> native,
  int owner,
});

ImmichPeople? _project(_Projection input) =>
    ImmichPeople.resolve(input.rows, input.owner, native: input.native);

/// Memories and Rewind need an index, made here or by the trusted worker.
bool get hasMlIndex =>
    hasGrantedMLConsent &&
    (localSettings.isMLLocalIndexingEnabled ||
        ImmichPeopleService.instance.isActive);

/// For the stories, which otherwise read the faces found on this device.
Future<List<RecognizedFace>?> recognizedFaces() async =>
    switch (MLDataDB.people) {
      final WorkerFacesDB worker => await worker.recognizedFaces(),
      _ => null,
    };

/// Keeps the trusted worker's people up to date and puts them in place of the
/// ones this device found, for every screen which shows or edits people.
///
/// The encrypted entity diff is the only network dependency. Browsing and
/// typing in Search never wait for a request or connect to the worker.
class ImmichPeopleService {
  ImmichPeopleService({
    required PeopleEntityStore Function() entities,
    required int? Function() owner,
    Future<Map<int, EnteFile>> Function()? files,
    Future<List<LocalEntityData>> Function()? nativePeople,
    int Function()? nativeSyncTime,
    void Function(ImmichPeopleService service, bool active)? activate,
    void Function()? onSwitch,
    WorkerScenesService? scenes,
  }) : _entities = entities,
       _scenes = scenes,
       _owner = owner,
       _files = files ?? SearchService.instance.getFilesByUploadedID,
       _nativePeople =
           nativePeople ??
           (() => FilesDB.instance.getEntities(EntityType.cgroup)),
       _nativeSyncTime =
           nativeSyncTime ??
           (() => entityService.lastSyncTime(EntityType.cgroup)),
       _activate = activate ?? _replaceNativePeople,
       _onSwitch = onSwitch ?? (() => memoriesCacheService.queueUpdateCache());

  static final instance = ImmichPeopleService(
    entities: () => PeopleEntityStore(
      gateway: EntityGateway(ServiceLocator.instance.enteDio),
      database: FilesDB.instance,
      masterKey: Configuration.instance.getKey,
    ),
    owner: () =>
        isLocalGalleryMode ||
            !Configuration.instance.hasConfiguredAccount() ||
            !PeopleEntityStore.isSelfHosted(endpointConfig.endpoint)
        ? null
        : Configuration.instance.getUserID(),
    scenes: WorkerScenesService.instance,
  );

  static void _replaceNativePeople(ImmichPeopleService service, bool active) {
    MLDataDB.worker = active ? WorkerFacesDB(service) : null;
    PersonService.worker = active ? WorkerPersonService(service) : null;
    WorkerScenesService.instance.enable(active);
  }

  static const _patience = Duration(days: 14);
  static const _waitingPhotos = 10;

  final _logger = Logger("ImmichPeople");
  final PeopleEntityStore Function() _entities;
  final int? Function() _owner;
  final Future<Map<int, EnteFile>> Function() _files;
  final Future<List<LocalEntityData>> Function() _nativePeople;
  final int Function() _nativeSyncTime;
  final void Function(ImmichPeopleService service, bool active) _activate;

  /// Stories were made from other people until now.
  final void Function() _onSwitch;
  final WorkerScenesService? _scenes;

  Future<ImmichPeople?>? _cached;
  ImmichPeople? _ready;
  int? _cachedOwner;
  bool _active = false;
  int _session = 0;
  int _version = 0;
  int? _projectedNative;
  Future<bool>? _syncing;
  DateTime? _lastSync;

  int? _currentOwner() {
    final id = _owner();
    if (_cachedOwner != id) _reset(id);
    return id;
  }

  void _reset(int? owner) {
    _cachedOwner = owner;
    _session++;
    _invalidate();
    _ready = null;
    _lastSync = null;
    _syncing = null;
    _setActive(false);
  }

  void _invalidate() {
    _cached = null;
    // Callers compare this with a value from an earlier launch.
    final now = DateTime.now().microsecondsSinceEpoch;
    _version = now > _version ? now : _version + 1;
  }

  bool _setActive(bool active) {
    if (_active == active) return false;
    _active = active;
    _activate(this, active);
    return true;
  }

  /// Invalidate in-flight pages and edits even on a quick logout and
  /// re-login to another server that happens to assign the same user ID.
  void clearSession() => _reset(null);

  void _checkSession(int owner, int session) {
    if (_currentOwner() != owner || session != _session) {
      throw StateError("Account changed during People sync");
    }
  }

  /// Whether the worker's people replace the ones this device found.
  bool get isActive => _currentOwner() != null && _active;

  /// Changes whenever the result of [read] does.
  int get version {
    if (_projectedNative != null && _projectedNative != _nativeSyncTime()) {
      _projectedNative = null;
      _invalidate();
    }
    return _version;
  }

  /// Searchable files, by the ID that faces refer to.
  Future<Map<int, EnteFile>> files() => _files();

  /// Decide which people to show before anything reads them.
  Future<void> init() => hasWorkerIndex();

  Future<bool> hasWorkerIndex() async {
    final owner = _currentOwner();
    if (owner == null) return false;
    final session = _session;
    try {
      final found = await _entities().hasProfile(owner);
      if (_currentOwner() != owner || _session != session) return false;
      _setActive(found);
      return found;
    } catch (error, stack) {
      _logger.warning("Could not verify the People index", error, stack);
      return false;
    }
  }

  /// Whether this device can leave the recognition of photos to the worker,
  /// unless new ones have waited for so long that it must be gone.
  Future<bool> isWorkerInCharge() async {
    if (!await hasWorkerIndex()) return false;
    final people = await read();
    if (people == null || !people.hasFaces) return true;
    final deadline = DateTime.now().subtract(_patience).microsecondsSinceEpoch;
    // It can skip a few photos, for example if they are damaged.
    final waiting = (await files()).entries.where((entry) {
      final uploaded = entry.value.updationTime ?? 0;
      return uploaded > people.updatedAt &&
          uploaded < deadline &&
          !people.isAnalyzed(entry.key);
    });
    return waiting.take(_waitingPhotos).length < _waitingPhotos;
  }

  Future<ImmichPeople?> read() async {
    final owner = _currentOwner();
    if (owner == null) return null;
    final session = _session;
    final version = this.version;
    final future = _cached ??= _read(owner);
    try {
      final result = await future;
      if (_currentOwner() != owner || _session != session) return null;
      // Re-read after corrections while projecting.
      if (version != this.version) return await read();
      _ready = result;
      return result;
    } catch (error, stack) {
      if (_cached == future) _cached = null;
      _logger.warning("Could not read the cached people index", error, stack);
      // Never fall back to other people because of a passing problem.
      return _currentOwner() == owner && _session == session ? _ready : null;
    }
  }

  Future<ImmichPeople?> _read(int owner) async {
    _projectedNative = _nativeSyncTime();
    final rows = await _entities().read(owner);
    if (rows.isEmpty) return null;
    return compute(_project, (
      rows: rows,
      native: await _nativePeople(),
      owner: owner,
    ), debugLabel: "People");
  }

  Future<bool> sync({bool force = false}) async {
    final owner = _currentOwner();
    if (owner == null) return false;
    if (_syncing != null) return _syncing!;
    if (!force &&
        _lastSync != null &&
        DateTime.now().difference(_lastSync!) < const Duration(seconds: 30)) {
      return true;
    }
    final session = _session;
    final operation = _pull(owner, session);
    _syncing = operation;
    try {
      return await operation;
    } finally {
      if (_syncing == operation) _syncing = null;
      // People do not wait for this, it takes a while on a new device.
      if (_active && session == _session) {
        unawaited(_scenes?.sync(owner, () => _checkSession(owner, session)));
      }
    }
  }

  Future<bool> _pull(int owner, int session) async {
    var changed = false;
    try {
      await _entities().sync(
        owner,
        checkSession: () => _checkSession(owner, session),
        onChange: () => changed = true,
      );
      _checkSession(owner, session);
      _lastSync = DateTime.now();
      return true;
    } on EntityKeyNotFound {
      // Only the trusted worker can initialize the shared key.
      return false;
    } catch (error) {
      _logger.fine("People diff unavailable", error);
      return false;
    } finally {
      // Include committed pages when a later page failed and count deletes.
      if (changed && _currentOwner() == owner && _session == session) {
        _invalidate();
        final people = await read();
        if (_currentOwner() == owner && _session == session) {
          if (_setActive(people != null)) _onSwitch();
          Bus.instance.fire(
            PeopleChangedEvent(
              type: PeopleEventType.syncDone,
              source: "ImmichPeopleService",
            ),
          );
        }
      }
    }
  }

  /// Saves corrections and projects them before returning, like a write to
  /// Ente's own database. Callers tell the screens what changed.
  Future<void> save(Iterable<ImmichEdit> edits) async {
    final changes = edits.toList(growable: false);
    if (changes.isEmpty) return;
    final owner = _currentOwner();
    if (owner == null) throw StateError("Account changed during People edit");
    final session = _session;
    final people = await read();
    _checkSession(owner, session);
    if (people == null) throw StateError("People index unavailable");
    final known = {
      ...people.roots.keys,
      for (final edit in changes)
        if (edit.isNewPerson) edit.sourceId,
    };
    if (changes.any((edit) => !known.contains(edit.sourceId))) {
      throw StateError("The selected profile is no longer available");
    }
    var changed = false;
    try {
      await _entities().append(
        owner,
        changes,
        checkSession: () => _checkSession(owner, session),
        onChange: () => changed = true,
      );
    } finally {
      if (changed && _currentOwner() == owner && _session == session) {
        _invalidate();
        await read();
      }
    }
  }
}
