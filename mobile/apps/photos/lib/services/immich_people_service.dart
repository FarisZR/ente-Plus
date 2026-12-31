import "dart:async";

import "package:flutter/foundation.dart";
import "package:logging/logging.dart";
import "package:photos/core/configuration.dart";
import "package:photos/gateways/entity/models/type.dart";
import "package:photos/models/file/file.dart";
import "package:photos/models/immich_people.dart";
import "package:photos/models/local_entity_data.dart";
import "package:photos/service_locator.dart";
import "package:photos/services/entity_service.dart";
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
/// typing in Search never wait for a request or connect to Immich directly.
class ImmichPeopleService extends ChangeNotifier {
  ImmichPeopleService({
    required EntityService Function() entities,
    required int? Function() owner,
    required Future<Map<int, EnteFile>> Function() visibleFiles,
  }) : _entities = entities,
       _owner = owner,
       _visibleFiles = visibleFiles;

  static final instance = ImmichPeopleService(
    entities: () => entityService,
    owner: () =>
        isLocalGalleryMode ||
            endpointConfig.isProduction ||
            !Configuration.instance.hasConfiguredAccount()
        ? null
        : Configuration.instance.getUserID(),
    visibleFiles: () => SearchService.instance.getFilesByUploadedID(),
  );

  static const _type = EntityType.immich;
  final _logger = Logger("ImmichPeople");
  final EntityService Function() _entities;
  final int? Function() _owner;
  final Future<Map<int, EnteFile>> Function() _visibleFiles;
  Future<ImmichDirectory?>? _cached;
  ImmichDirectory? _ready;
  int? _cachedOwner;
  ({int cursor, bool found})? _workerPresence;
  int _revision = 0;
  Future<bool>? _syncing;
  DateTime? _lastSync;

  int? _currentOwner() {
    final id = _owner();
    if (_cachedOwner != id) {
      _cachedOwner = id;
      _workerPresence = null;
      _revision++;
      _clearCache();
      _lastSync = null;
      _syncing = null;
    }
    return id;
  }

  /// Invalidate with the native Search file cache, including on logout.
  void invalidateFiles({bool refreshViews = true}) {
    if (_cachedOwner == null) return;
    if (refreshViews && (_cached != null || hasLocalIndex)) {
      _changed();
    } else {
      _clearCache();
    }
  }

  /// A warm gallery can render its first frame without a loading screen.
  ImmichDirectory? get cached => _currentOwner() == null ? null : _ready;

  bool get hasLocalIndex =>
      _currentOwner() != null && _entities().lastSyncTime(_type) > 0;

  Future<bool> hasWorkerIndex() async {
    final owner = _currentOwner();
    if (owner == null) return false;
    final cursor = _entities().lastSyncTime(_type);
    if (cursor == 0) return false;
    final presence = _workerPresence;
    if (presence != null && presence.cursor == cursor) return presence.found;
    try {
      final found = await _entities().hasImmichPerson(owner);
      if (_currentOwner() != owner) return false;
      if (_entities().lastSyncTime(_type) != cursor) {
        return await hasWorkerIndex();
      }
      _workerPresence = (cursor: cursor, found: found);
      return found;
    } catch (error, stack) {
      _logger.warning("Could not verify the Immich index", error, stack);
      return false;
    }
  }

  Future<ImmichDirectory?> read() async {
    final owner = _currentOwner();
    if (owner == null || _entities().lastSyncTime(_type) == 0) return null;
    final revision = _revision;
    final future = _cached ??= _read(owner);
    try {
      final result = await future;
      if (_currentOwner() != owner) return null;
      // Re-read after hides or corrections while projecting. An unrelated
      // upload can wait for the next read, even during a continuous backup.
      if (revision != _revision) return await read();
      if (_cached == future) _ready = result;
      return result;
    } catch (error, stack) {
      if (_cached == future) _clearCache();
      _logger.warning("Could not read the cached people index", error, stack);
      return null;
    }
  }

  Future<ImmichDirectory?> _read(int owner) async {
    final rows = await _entities().getEntities(_type);
    if (rows.isEmpty) return null;
    final files = await _visibleFiles();
    final index = await compute(_project, (
      rows: rows,
      owner: owner,
      visibleIDs: files.keys.toList(growable: false),
    ), debugLabel: "Immich People");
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
    try {
      return await (_syncing = _pull(owner));
    } finally {
      if (_cachedOwner == owner) _syncing = null;
    }
  }

  Future<bool> _pull(int owner) async {
    final entities = _entities();
    final before = entities.lastSyncTime(_type);
    try {
      await entities.syncEntity(_type);
      if (_currentOwner() != owner) return false;
      _lastSync = DateTime.now();
      return true;
    } catch (error) {
      // Offline or an older Museum without this optional entity type.
      _logger.fine("Immich diff unavailable", error);
      return false;
    } finally {
      // A diff of only tombstones advances the cursor but returns zero rows.
      if (_currentOwner() == owner && before != entities.lastSyncTime(_type)) {
        _changed();
      }
    }
  }

  Future<void> save(int owner, Iterable<ImmichEdit> edits) async {
    var changed = false;
    try {
      for (final edit in edits) {
        if (_currentOwner() != owner) {
          throw StateError("Account changed during people edit");
        }
        await _entities().addOrUpdate(_type, edit.toJson());
        changed = true;
      }
    } finally {
      if (changed && _currentOwner() == owner) {
        // Finish projecting the correction while the confirmation sheet is
        // open, so the grid need not flash a spinner after every correction.
        _revision++;
        _clearCache();
        await read();
        if (_currentOwner() == owner) notifyListeners();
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
