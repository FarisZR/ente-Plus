import "dart:async";
import "dart:math";
import "dart:typed_data";

import 'package:ente_pure_utils/ente_pure_utils.dart';
import 'package:logging/logging.dart';
import 'package:material_ui/material_ui.dart';
import 'package:photos/core/cache/thumbnail_in_memory_cache.dart';
import 'package:photos/core/constants.dart';
import 'package:photos/core/errors.dart';
import 'package:photos/core/event_bus.dart';
import 'package:photos/db/files_db.dart';
import 'package:photos/db/trash_db.dart';
import 'package:photos/events/files_updated_event.dart';
import 'package:photos/events/local_photos_updated_event.dart';
import 'package:photos/models/file/extensions/file_props.dart';
import 'package:photos/models/file/file.dart';
import 'package:photos/models/file/file_type.dart';
import 'package:photos/models/gallery_type.dart';
import 'package:photos/module/download/file.dart';
import 'package:photos/module/download/thumbnail.dart';
import 'package:photos/service_locator.dart';
import 'package:photos/services/collections_service.dart';
import 'package:photos/services/favorites_service.dart';
import "package:photos/ui/sharing/user_avatar_widget.dart";
import 'package:photos/ui/viewer/file/file_icons_widget.dart';
import 'package:photos/ui/viewer/gallery/component/group/type.dart';
import 'package:photos/ui/viewer/gallery/state/gallery_context_state.dart';
import 'package:photos/ui/viewer/gallery/state/selection_state.dart';
import "package:photos/utils/avatar_util.dart";

class ThumbnailWidget extends StatefulWidget {
  final EnteFile file;
  final BoxFit fit;
  final Alignment alignment;

  final bool rawThumbnail;
  final bool shouldShowSyncStatus;
  final bool showFavForAlbumOnly;
  final bool shouldShowLivePhotoOverlay;
  final bool shouldShowRawLabel;
  final Duration? diskLoadDeferDuration;
  final Duration? serverLoadDeferDuration;
  final int thumbnailSize;
  final bool useRequestedThumbnailSizeForLocalCache;
  final bool useCachedThumbnailAsPlaceholder;
  final bool gaplessPlayback;
  final bool shouldShowOwnerAvatar;
  final AvatarType ownerAvatarType;
  final bool shouldShowFavoriteIcon;
  final Color? placeholderColor;

  final bool shouldShowVideoDuration;
  final bool shouldShowVideoOverlayIcon;
  final VoidCallback? onLoadFailed;
  final ValueChanged<ImageProvider>? onThumbnailLoaded;
  final ValueChanged<int?>? onLocalVideoDuration;

  ThumbnailWidget(
    this.file, {
    Key? key,
    this.fit = BoxFit.cover,
    this.alignment = Alignment.center,
    this.rawThumbnail = false,
    this.shouldShowSyncStatus = true,
    this.shouldShowLivePhotoOverlay = false,
    this.shouldShowRawLabel = false,
    this.showFavForAlbumOnly = false,
    this.shouldShowOwnerAvatar = false,
    this.ownerAvatarType = AvatarType.small,
    this.diskLoadDeferDuration,
    this.serverLoadDeferDuration,
    this.thumbnailSize = thumbnailSmallSize,
    this.useRequestedThumbnailSizeForLocalCache = false,
    this.useCachedThumbnailAsPlaceholder = false,
    this.gaplessPlayback = false,
    this.shouldShowFavoriteIcon = true,
    this.placeholderColor,
    this.shouldShowVideoDuration = false,
    this.shouldShowVideoOverlayIcon = true,
    this.onLoadFailed,
    this.onThumbnailLoaded,
    this.onLocalVideoDuration,
  }) : super(key: key ?? Key(file.tag));

  @override
  State<ThumbnailWidget> createState() => _ThumbnailWidgetState();
}

class _ThumbnailWidgetState extends State<ThumbnailWidget> {
  static final _logger = Logger("ThumbnailWidget");
  bool _hasLoadedThumbnail = false;
  bool _isLoadingLocalThumbnail = false;
  bool _errorLoadingLocalThumbnail = false;
  bool _isLoadingRemoteThumbnail = false;
  bool _errorLoadingRemoteThumbnail = false;
  ImageProvider? _imageProvider;
  int? optimizedImageHeight;
  int? optimizedImageWidth;
  String? _localThumbnailQueueTaskId;
  TaskQueue<String, Uint8List?>? _localQueue;
  ThumbnailRequest? _remoteRequest;
  Timer? _loadTimer;
  int _requestGeneration = 0;
  static const _maxLocalThumbnailRetries = 8;

  int get _localCacheThumbnailSize {
    if (widget.useRequestedThumbnailSizeForLocalCache) {
      return widget.thumbnailSize;
    }
    return thumbnailSmallSize;
  }

  @override
  void initState() {
    super.initState();
    assignOptimizedImageDimensions();
  }

  @override
  void dispose() {
    _cancelLoads();
    super.dispose();
  }

  void _cancelLoads() {
    _requestGeneration++;
    _loadTimer?.cancel();
    _loadTimer = null;
    _remoteRequest?.release();
    _remoteRequest = null;
    final taskId = _localThumbnailQueueTaskId;
    if (taskId != null) _localQueue?.removeTask(taskId);
    _localThumbnailQueueTaskId = null;
    _localQueue = null;
  }

  @override
  void didUpdateWidget(ThumbnailWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.file != oldWidget.file ||
        widget.thumbnailSize != oldWidget.thumbnailSize ||
        widget.useRequestedThumbnailSizeForLocalCache !=
            oldWidget.useRequestedThumbnailSizeForLocalCache) {
      _reset();
      assignOptimizedImageDimensions();
    }
  }

  static final TaskQueue<String, Uint8List?> smallLocalThumbnailQueue =
      _initSmallQueue();
  static final TaskQueue<String, Uint8List?> largeLocalThumbnailQueue =
      _initLargeQueue();

  static TaskQueue<String, Uint8List?> _initSmallQueue() {
    final maxConcurrent = flagService.internalUser ? 45 : 15;
    const timeoutSeconds = 60;
    const maxSize = 200;

    _logger.info(
      "Initializing Small Local Thumbnail Queue - "
      "MaxConcurrent: $maxConcurrent, Timeout: ${timeoutSeconds}s, MaxSize: $maxSize",
    );

    return TaskQueue<String, Uint8List?>(
      maxConcurrentTasks: maxConcurrent,
      taskTimeout: const Duration(seconds: timeoutSeconds),
      maxQueueSize: maxSize,
    );
  }

  static TaskQueue<String, Uint8List?> _initLargeQueue() {
    final maxConcurrent = flagService.internalUser ? 15 : 5;
    const timeoutSeconds = 60;
    const maxSize = 200;

    _logger.info(
      "Initializing Large Local Thumbnail Queue - "
      "MaxConcurrent: $maxConcurrent, Timeout: ${timeoutSeconds}s, MaxSize: $maxSize",
    );

    return TaskQueue<String, Uint8List?>(
      maxConcurrentTasks: maxConcurrent,
      taskTimeout: const Duration(seconds: timeoutSeconds),
      maxQueueSize: maxSize,
    );
  }

  void assignOptimizedImageDimensions() {
    optimizedImageWidth = null;
    optimizedImageHeight = null;
    if (widget.file.width == 0 || widget.file.height == 0) {
      return;
    }
    if (widget.file.width < widget.file.height) {
      optimizedImageWidth = widget.thumbnailSize;
    } else {
      optimizedImageHeight = widget.thumbnailSize;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.file.isRemoteOnlyFile) {
      _loadNetworkImage();
    } else {
      _loadLocalImage();
    }
    // Avoid painting a full, opaque placeholder behind every decoded image.
    // Preserve the background for letterboxed images and explicit previews.
    final placeholderWhileLoading =
        !widget.rawThumbnail &&
        !widget.useCachedThumbnailAsPlaceholder &&
        widget.placeholderColor == null &&
        widget.fit == BoxFit.cover;
    Widget? image;
    if (_imageProvider != null) {
      image = Image(
        image: _imageProvider!,
        fit: widget.fit,
        alignment: widget.alignment,
        filterQuality: FilterQuality.low,
        frameBuilder: placeholderWhileLoading
            ? (_, child, frame, _) => frame == null
                  ? Stack(
                      fit: StackFit.expand,
                      children: [const ThumbnailPlaceHolder(), child],
                    )
                  : child
            : null,
        gaplessPlayback:
            widget.gaplessPlayback || widget.useCachedThumbnailAsPlaceholder,
      );
    }
    if (widget.rawThumbnail) {
      return image ?? ThumbnailPlaceHolder(color: widget.placeholderColor);
    }
    final galleryContext = GalleryContextState.of(context);
    // todo: [2ndJuly22] pref-review if the content Widget which depends on
    // thumbnail fetch logic should be part of separate stateFull widget.
    // If yes, parent thumbnail widget can be stateless
    Widget? content;
    if (image != null) {
      final shouldShowOwnerAvatar =
          widget.shouldShowOwnerAvatar &&
          galleryContext?.galleryType != GalleryType.sharedPublicCollection;
      final List<Widget> contentChildren = [image];
      if (widget.shouldShowFavoriteIcon) {
        if (FavoritesService.instance.isFavoriteCache(
          widget.file,
          checkOnlyAlbum: widget.showFavForAlbumOnly,
        )) {
          contentChildren.add(const FavoriteOverlayIcon());
        }
      }

      if (widget.file.fileType != FileType.video &&
          widget.shouldShowLivePhotoOverlay &&
          widget.file.isLiveOrMotionPhoto) {
        contentChildren.add(const LivePhotoOverlayIcon());
      }
      if (widget.shouldShowRawLabel && widget.file.isRawImage) {
        contentChildren.add(const RawOverlayLabel());
      }
      if (shouldShowOwnerAvatar) {
        if (!widget.file.isOwner) {
          final owner = CollectionsService.instance.resolveUserIdentity(
            widget.file.ownerID!,
            widget.file.collectionID,
          );
          contentChildren.add(
            OwnerAvatarOverlayIcon(owner, type: widget.ownerAvatarType),
          );
        } else if (widget.file.isCollect) {
          contentChildren.add(
            OwnerAvatarOverlayIcon.identity(
              AvatarIdentity.publicUploader(widget.file.uploaderName!),
              type: widget.ownerAvatarType,
            ),
          );
        }
      }
      content = contentChildren.length == 1
          ? contentChildren.first
          : Stack(fit: StackFit.expand, children: contentChildren);
    }
    final List<Widget> viewChildren = [
      if (content == null || !placeholderWhileLoading)
        ThumbnailPlaceHolder(color: widget.placeholderColor),
      ?content,
    ];
    if (!widget.rawThumbnail && widget.file.fileType == FileType.video) {
      if (widget.shouldShowVideoDuration) {
        viewChildren.add(VideoOverlayDuration(duration: widget.file.duration));
      } else if (widget.shouldShowVideoOverlayIcon) {
        viewChildren.add(const VideoOverlayIcon());
      }
    }
    if (widget.shouldShowSyncStatus &&
        !widget.file.isUploaded &&
        !isLocalGalleryMode) {
      viewChildren.add(const UnSyncedIcon());
    }

    if (widget.file.isTrash) {
      viewChildren.add(TrashedFileOverlayText(widget.file.asTrashFile!));
    } else if (galleryContext?.type == GroupType.size) {
      viewChildren.add(FileSizeOverlayText(widget.file));
    } else if (widget.file.debugCaption != null) {
      viewChildren.add(FileOverlayText(widget.file.debugCaption!));
    }
    if (localSettings.showLocalIDOverThumbnails &&
        widget.file.localID != null) {
      viewChildren.add(
        Positioned(
          bottom: 4,
          left: 4,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            decoration: BoxDecoration(
              color: const Color.fromRGBO(0, 0, 0, 0.8),
              borderRadius: BorderRadius.circular(4),
            ),
            child: FittedBox(
              child: Text(
                "${widget.file.localID}",
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 8,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        ),
      );
    }

    if (viewChildren.length == 1) {
      return SizedBox.expand(child: viewChildren.single);
    }
    return Stack(
      clipBehavior: Clip.none,
      fit: StackFit.expand,
      children: viewChildren,
    );
  }

  // Stationary and slow-moving cells should begin loading immediately. During
  // a fling most newly built rows disappear before a thumbnail can be shown.
  void _scheduleLoad(Duration? delay, Future<void> Function() load) {
    if (delay != null &&
        Scrollable.recommendDeferredLoadingForContext(context)) {
      _loadTimer = Timer(delay, () {
        _loadTimer = null;
        unawaited(load());
      });
    } else {
      unawaited(load());
    }
  }

  void _loadLocalImage() {
    if (_hasLoadedThumbnail ||
        _errorLoadingLocalThumbnail ||
        _isLoadingLocalThumbnail) {
      return;
    }
    _isLoadingLocalThumbnail = true;
    final cached = ThumbnailInMemoryLruCache.get(
      widget.file,
      _localCacheThumbnailSize,
    );
    if (cached != null) {
      _render(cached, duringBuild: true);
      return;
    }
    if (widget.useCachedThumbnailAsPlaceholder &&
        _localCacheThumbnailSize != thumbnailSmallSize) {
      final preview = ThumbnailInMemoryLruCache.get(
        widget.file,
        thumbnailSmallSize,
      );
      if (preview != null) {
        _imageProvider = ResizeImage.resizeIfNeeded(
          optimizedImageWidth == null ? null : thumbnailSmallSize,
          optimizedImageHeight == null ? null : thumbnailSmallSize,
          MemoryImage(preview),
        );
      }
    }
    _scheduleLoad(widget.diskLoadDeferDuration, _getThumbnailFromDisk);
  }

  Future<void> _getThumbnailFromDisk() async {
    final generation = _requestGeneration;
    final file = widget.file;
    final selectedFiles = SelectionState.maybeOf(context)?.selectedFiles;
    try {
      final data = await _loadWithRetry(generation);
      if (generation != _requestGeneration) return;
      if (data != null) {
        // getThumbnailFromLocal has already cached the requested size.
        if (_localCacheThumbnailSize != widget.thumbnailSize) {
          ThumbnailInMemoryLruCache.put(file, data, _localCacheThumbnailSize);
        }
        _render(data);
        return;
      }

      widget.onLocalVideoDuration?.call(null);
      if (file.isUploaded) {
        _logger.info("Removing localID reference for ${file.tag}");
        if (file.isTrash) {
          if (file.isEnteTrash) {
            file.localID = null;
            unawaited(TrashDB.instance.update(file.asEnteTrashFile!));
          }
        } else {
          if (selectedFiles?.dedupeByUploadID ?? false) {
            selectedFiles!.mutateFile(file, () => file.localID = null);
          } else {
            file.localID = null;
          }
          unawaited(FilesDB.instance.update(file));
        }
        _loadNetworkImage(duringBuild: false);
      } else if (await doesLocalFileExist(file) == false &&
          generation == _requestGeneration &&
          !file.isUploaded) {
        _logger.info("Deleting file ${file.tag}");
        await FilesDB.instance.deleteLocalFile(file);
        Bus.instance.fire(
          LocalPhotosUpdatedEvent(
            [file],
            type: EventType.deletedFromDevice,
            source: "thumbFileDeleted",
          ),
        );
      }
    } catch (e) {
      if (generation != _requestGeneration) return;
      _errorLoadingLocalThumbnail = true;
      _logger.warning(
        "Could not load thumbnail from disk for localID: ${file.localID}",
        e,
      );
      widget.onLoadFailed?.call();
    }
  }

  Future<Uint8List?> _loadWithRetry(int generation) async {
    int retryAttempts = 0;
    while (generation == _requestGeneration &&
        retryAttempts <= _maxLocalThumbnailRetries) {
      try {
        return await _getLocalThumbnailUsingHeapPriorityQueue(generation);
      } catch (e) {
        if (e is! TaskQueueTimeoutException &&
            e is! TaskQueueOverflowException &&
            e is! TaskQueueCancelledException) {
          rethrow;
        }
        if (generation != _requestGeneration) return null;

        retryAttempts++;
        final backoff = Duration(
          milliseconds: 100 * pow(2, retryAttempts).toInt(),
        );
        if (retryAttempts <= _maxLocalThumbnailRetries) {
          _logger.warning(
            "Error getting local thumbnail for ${widget.file.displayName} (localID: ${widget.file.localID}) due to ${e.runtimeType}, retrying (attempt $retryAttempts) in ${backoff.inMilliseconds} ms",
            e,
          );
          await Future.delayed(backoff);
        } else {
          rethrow;
        }
      }
    }

    return null;
  }

  Future<Uint8List?> _getLocalThumbnailUsingHeapPriorityQueue(
    int generation,
  ) async {
    final file = widget.file;
    final localID = file.localID;
    if (localID == null) return null;
    final size = widget.thumbnailSize;
    final queue = size == thumbnailLargeSize
        ? largeLocalThumbnailQueue
        : smallLocalThumbnailQueue;
    final onVideoDuration = widget.onLocalVideoDuration;
    // The queues are separate, so the local ID alone identifies a task.
    _localThumbnailQueueTaskId = localID;
    _localQueue = queue;
    try {
      return await queue.runTask(
        localID,
        () => getThumbnailFromLocal(
          file,
          size: size,
          onVideoDuration: onVideoDuration == null
              ? null
              : (duration) {
                  if (generation == _requestGeneration) {
                    onVideoDuration(duration);
                  }
                },
        ),
      );
    } finally {
      if (generation == _requestGeneration) {
        _localThumbnailQueueTaskId = null;
        _localQueue = null;
      }
    }
  }

  void _loadNetworkImage({bool duringBuild = true}) {
    if (_hasLoadedThumbnail ||
        _errorLoadingRemoteThumbnail ||
        _isLoadingRemoteThumbnail) {
      return;
    }
    _isLoadingRemoteThumbnail = true;
    final cached = ThumbnailInMemoryLruCache.get(widget.file);
    if (cached != null) {
      _render(cached, duringBuild: duringBuild);
      return;
    }
    _scheduleLoad(widget.serverLoadDeferDuration, _getThumbnailFromServer);
  }

  Future<void> _getThumbnailFromServer() async {
    final generation = _requestGeneration;
    try {
      final request = requestThumbnailFromServer(widget.file);
      _remoteRequest = request;
      final data = await request.future;
      if (generation == _requestGeneration) _render(data);
    } catch (e) {
      if (generation != _requestGeneration) return;
      if (e is RequestCancelledError) {
        setState(_reset);
      } else {
        _logger.severe("Could not load image ${widget.file}", e);
        _errorLoadingRemoteThumbnail = true;
        widget.onLoadFailed?.call();
      }
    } finally {
      if (generation == _requestGeneration) _remoteRequest = null;
    }
  }

  void _render(Uint8List data, {bool duringBuild = false}) {
    final provider = ResizeImage.resizeIfNeeded(
      optimizedImageWidth,
      optimizedImageHeight,
      MemoryImage(data),
    );
    // While a fling is in progress Image defers uncached decodes. Start those
    // explicitly for tiles that survived the delay so the grid stays populated.
    // In ordinary scrolling Image resolves the provider on its own.
    if (Scrollable.recommendDeferredLoadingForContext(context)) {
      unawaited(precacheImage(provider, context));
    }
    _imageProvider = provider;
    _hasLoadedThumbnail = true;
    if (!duringBuild) setState(() {});
    widget.onThumbnailLoaded?.call(provider);
  }

  void _reset() {
    _cancelLoads();
    _hasLoadedThumbnail = false;
    _isLoadingLocalThumbnail = false;
    _isLoadingRemoteThumbnail = false;
    _errorLoadingLocalThumbnail = false;
    _errorLoadingRemoteThumbnail = false;
    _imageProvider = null;
  }
}
