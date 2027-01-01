import "dart:async";

import "package:flutter/foundation.dart";
import "package:logging/logging.dart";
import "package:photos/core/configuration.dart";
import "package:photos/db/files_db.dart";
import "package:photos/gateways/entity/entity_gateway.dart";
import "package:photos/models/file/file.dart";
import "package:photos/models/immich_people.dart";
import "package:photos/models/local_entity_data.dart";
import "package:photos/service_locator.dart";
import "package:photos/services/people_entity_store.dart";
import "package:photos/services/search_service.dart";
import "package:photos/utils/file_sort_util.dart";

class ImmichDirectory {
  const ImmichDirectory(this.ownerID, this.people, this.files);

  final int ownerID;
  final ImmichPeople people;
  final Map<int, EnteFile> files;

  List<EnteFile> filesFor(ImmichPerson person) {
    final result = <EnteFile>[for (final id in person.fileIDs) ?files[id]];
    sortFilesByGalleryTime(result);
    return result;
  }
}

typedef _Projection = ({
  List<LocalEntityData> rows,
  int owner,
  List<int> visibleIDs,
});

ImmichPeople? _project(_Projection input) =>
    ImmichPeople.resolve(input.rows, input.owner, input.visibleIDs.toSet());

/// The encrypted entity diff is the only network dependency. Browsing and
/// typing in Search never wait for a request or connect to the worker.
class ImmichPeopleService extends ChangeNotifier {
  ImmichPeopleService({
    required PeopleEntityStore Function() entities,
    required int? Function() owner,
    required Future<Map<int, EnteFile>> Function() visibleFiles,
  }) : _entities = entities,
       _owner = owner,
       _visibleFiles = visibleFiles;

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
    visibleFiles: () => SearchService.instance.getFilesByUploadedID(),
  );

  final _logger = Logger("ImmichPeople");
  final PeopleEntityStore Function() _entities;
  final int? Function() _owner;
  final Future<Map<int, EnteFile>> Function() _visibleFiles;
  Future<ImmichDirectory?>? _cached;
  ImmichDirectory? _ready;
  int? _cachedOwner;
  bool? _workerPresence;
  int _session = 0;
  int _revision = 0;
  Future<bool>? _syncing;
  DateTime? _lastSync;

  int? _currentOwner() {
    final id = _owner();
    if (_cachedOwner != id) {
      _reset(id);
    }
    return id;
  }

  void _reset(int? owner) {
    _cachedOwner = owner;
    _workerPresence = null;
    _session++;
    _revision++;
    _clearCache();
    _lastSync = null;
    _syncing = null;
  }

  /// Invalidate in-flight pages and edits even on a quick logout and
  /// re-login to another server that happens to assign the same user ID.
  void clearSession() {
    final active = _cachedOwner != null;
    _reset(null);
    if (active) notifyListeners();
  }

  void _checkSession(int owner, int session) {
    if (_currentOwner() != owner || session != _session) {
      throw StateError("Account changed during People sync");
    }
  }

  /// Invalidate with the native Search file cache, including on logout.
  void invalidateFiles({bool refreshViews = true}) {
    if (_cachedOwner == null) return;
    // An upload can clear the cached future while an existing view still
    // awaits it. Any subsequent hide must invalidate that view as well.
    if (refreshViews && _workerPresence != false) {
      _changed();
    } else {
      _clearCache();
    }
  }

  /// A warm gallery can render its first frame without a loading screen.
  ImmichDirectory? get cached => _currentOwner() == null ? null : _ready;

  bool get hasLocalIndex => _currentOwner() != null && _workerPresence == true;
  bool get canCheckIndex => _currentOwner() != null && _workerPresence != false;

  Future<bool> hasWorkerIndex() async {
    final owner = _currentOwner();
    if (owner == null) return false;
    final session = _session;
    final revision = _revision;
    try {
      final found = await _entities().hasProfile(owner);
      if (_currentOwner() != owner || _session != session) return false;
      if (_revision != revision) return await hasWorkerIndex();
      if (_workerPresence != null && _workerPresence != found) _clearCache();
      _workerPresence = found;
      return found;
    } catch (error, stack) {
      _logger.warning("Could not verify the People index", error, stack);
      return false;
    }
  }

  Future<ImmichDirectory?> read() async {
    final owner = _currentOwner();
    if (owner == null || _workerPresence == false) return null;
    final session = _session;
    final revision = _revision;
    final future = _cached ??= _read(owner);
    try {
      final result = await future;
      if (_currentOwner() != owner || _session != session) return null;
      // Re-read after hides or corrections while projecting. An unrelated
      // upload can wait for the next read, even during a continuous backup.
      if (revision != _revision) return await read();
      if (_cached == future) {
        _ready = result;
        _workerPresence = result != null;
      }
      return result;
    } catch (error, stack) {
      if (_cached == future) _clearCache();
      _logger.warning("Could not read the cached people index", error, stack);
      return null;
    }
  }

  Future<ImmichDirectory?> _read(int owner) async {
    final rows = await _entities().read(owner);
    if (rows.isEmpty) return null;
    final files = await _visibleFiles();
    final index = await compute(_project, (
      rows: rows,
      owner: owner,
      visibleIDs: files.keys.toList(growable: false),
    ), debugLabel: "People");
    return index == null ? null : ImmichDirectory(owner, index, files);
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
    final operation = _pull(owner, _session);
    _syncing = operation;
    try {
      return await operation;
    } finally {
      if (_syncing == operation) _syncing = null;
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
        _workerPresence = null;
        _changed();
      }
    }
  }

  Future<void> save(int owner, Iterable<ImmichEdit> edits) async {
    var changed = false;
    if (_currentOwner() != owner) {
      throw StateError("Account changed during People edit");
    }
    final session = _session;
    final directory = await read();
    _checkSession(owner, session);
    final changes = edits.toList(growable: false);
    if (directory == null) throw StateError("People index unavailable");
    final people = directory.people;
    final sources = <String>{
      for (final group in [
        ...people.visible,
        ...people.hidden,
        ...people.removed,
      ]) ...[group.sourceId, ...group.merged.map((child) => child.sourceId)],
    };
    if (changes.any((edit) => !sources.contains(edit.sourceId))) {
      throw StateError("The selected profile is no longer available");
    }
    try {
      await _entities().append(
        owner,
        changes,
        checkSession: () => _checkSession(owner, session),
        onChange: () => changed = true,
      );
    } finally {
      if (changed && _currentOwner() == owner && _session == session) {
        // Finish projecting the correction while the confirmation sheet is
        // open, so the grid need not flash a spinner after every correction.
        _revision++;
        _clearCache();
        await read();
        if (_currentOwner() == owner && _session == session) notifyListeners();
      }
    }
  }

  void _clearCache() {
    _cached = null;
    _ready = null;
  }

  void _changed() {
    _revision++;
    _clearCache();
    notifyListeners();
  }
}
