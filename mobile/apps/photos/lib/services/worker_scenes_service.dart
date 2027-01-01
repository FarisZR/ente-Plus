import "dart:async";

import "package:logging/logging.dart";
import "package:photos/core/configuration.dart";
import "package:photos/db/files_db.dart";
import "package:photos/db/ml/db.dart";
import "package:photos/gateways/entity/entity_gateway.dart";
import "package:photos/models/file/file.dart";
import "package:photos/service_locator.dart";
import "package:photos/services/machine_learning/similar_images_service.dart";
import "package:photos/services/people_entity_store.dart";
import "package:photos/services/search_service.dart";
import "package:synchronized/synchronized.dart";

/// Turns the encrypted records about what the trusted worker saw in each photo
/// into an index like Ente's own. Search, Discover, memories, Rewind and
/// similar photos read it through [MLDataDB.scenes].
class WorkerScenesService {
  WorkerScenesService({
    required PeopleEntityStore Function() entities,
    Future<Map<int, EnteFile>> Function()? files,
    void Function()? onSwitch,
  }) : _entities = entities,
       _files = files ?? SearchService.instance.getFilesByUploadedID,
       _onSwitch = onSwitch ?? _refreshStories;

  static final instance = WorkerScenesService(
    entities: () => PeopleEntityStore(
      gateway: EntityGateway(ServiceLocator.instance.enteDio),
      database: FilesDB.instance,
      masterKey: Configuration.instance.getKey,
    ),
  );

  /// How much of the photos known to this device the worker has to know too.
  static const _enough = 0.9;

  final _logger = Logger("WorkerScenes");
  final PeopleEntityStore Function() _entities;
  final Future<Map<int, EnteFile>> Function() _files;

  /// Everything was made from other results until now.
  final void Function() _onSwitch;
  final _lock = Lock();
  bool _enabled = false;

  /// Whether [_isEnough] is settled until something changes.
  bool _compared = false;

  static void _refreshStories() {
    unawaited(SimilarImagesService.instance.clearCache());
    magicCacheService.queueUpdate("Scenes come from another model");
    memoriesCacheService.queueUpdateCache();
  }

  /// Follows the worker's people. Uses the last choice until the next [sync],
  /// to not compare all photos whenever the app starts.
  void enable(bool enabled) {
    _enabled = enabled;
    _compared = false;
    MLDataDB.useWorkerScenes = enabled && localSettings.useWorkerScenes;
  }

  /// Reads the records which [PeopleEntityStore.sync] stored on this device.
  Future<void> sync(int owner, void Function() checkSession) =>
      _lock.synchronized(() async {
        try {
          final changed = await _import(owner, checkSession);
          if (!_enabled || (_compared && !changed)) return;
          final use = await _isEnough();
          checkSession();
          _compared = true;
          if (use == MLDataDB.useWorkerScenes) return;
          _logger.info("${use ? "Using" : "Leaving"} the scenes of the worker");
          await localSettings.setUseWorkerScenes(use);
          checkSession();
          MLDataDB.useWorkerScenes = use;
          _onSwitch();
        } catch (error, stack) {
          // Keeps what is there, and continues with the next sync.
          _logger.warning("Could not update the scenes", error, stack);
        }
      });

  /// Returns whether anything changed.
  Future<bool> _import(int owner, void Function() checkSession) async {
    final entities = _entities();
    final index = MLDataDB.workerScenes;
    var published = await entities.sceneRecords(owner);
    checkSession();
    if (published.isEmpty && !await index.exists()) return false;
    await index.checkMigrateFillClipVectorDB();
    final store = await index.store;
    final before = await index.getClipIndexedFileCount();
    var changed = false;
    while (true) {
      checkSession();
      final missing = await store.missingSceneRecords(published: published);
      if (missing.isEmpty) {
        return changed || await index.getClipIndexedFileCount() != before;
      }
      changed = true;
      for (final id in missing) {
        final record = await entities.sceneRecord(owner, id);
        checkSession();
        if (record == null) continue;
        await store.putSceneRecord(
          id: id,
          updatedAt: record.updatedAt,
          record: record.data,
        );
      }
      // The worker can change a record in the meantime.
      published = await entities.sceneRecords(owner);
    }
  }

  Future<bool> _isEnough() async {
    final index = MLDataDB.workerScenes;
    if (!await index.exists()) return false;
    final recognized = await index.clipIndexedFileWithVersion();
    if (recognized.isEmpty) return false;
    final native = await MLDataDB.instance.clipIndexedFileWithVersion();
    if (native.isEmpty) return true;
    // The worker never sees hidden photos, and search never shows them.
    final visible = (await _files()).keys.where(native.containsKey).toList();
    return visible.where(recognized.containsKey).length >=
        visible.length * _enough;
  }

  /// Waits for a running [sync], which notices the ended session.
  Future<void> clear() => _lock.synchronized(() async {
    enable(false);
    if (await MLDataDB.workerScenes.exists()) {
      await MLDataDB.workerScenes.clearTable();
    }
  });
}
