import "package:ente_components/ente_components.dart";
import "package:ente_strings/ente_strings.dart";
import "package:ente_ui/components/loading_widget.dart";
import "package:flutter/foundation.dart" show SynchronousFuture;
import "package:material_ui/material_ui.dart";
import "package:photos/models/file/file.dart";
import "package:photos/models/immich_people.dart";
import "package:photos/services/immich_people_service.dart";
import "package:photos/ui/notification/toast.dart";
import "package:photos/ui/viewer/file/thumbnail_widget.dart";
import "package:photos/ui/viewer/people/face_thumbnail_squircle.dart";

class ImmichAvatar extends StatelessWidget {
  const ImmichAvatar(this.person, this.fallback, this.size, {super.key});

  final ImmichPerson person;
  final EnteFile? fallback;
  final double size;

  @override
  Widget build(BuildContext context) {
    final bytes = person.avatar;
    Widget thumbnail() => fallback == null
        ? const Icon(Icons.person_outline_rounded)
        : ThumbnailWidget(fallback!, shouldShowSyncStatus: false);
    return SizedBox.square(
      dimension: size,
      child: FaceThumbnailSquircleClip(
        child: ColoredBox(
          color: context.componentColors.strokeFaint,
          child: bytes == null
              ? thumbnail()
              : Image.memory(
                  bytes,
                  fit: BoxFit.cover,
                  cacheWidth: (size * MediaQuery.devicePixelRatioOf(context))
                      .round(),
                  errorBuilder: (_, _, _) => thumbnail(),
                ),
        ),
      ),
    );
  }
}

/// Keep open pickers and galleries in sync with edits and library changes.
/// Do not keep a stale photo visible while a hidden file is being filtered.
class ImmichDirectoryBuilder extends StatefulWidget {
  const ImmichDirectoryBuilder({
    required this.builder,
    required this.service,
    this.fallback,
    this.initial,
    super.key,
  });

  final Widget Function(ImmichDirectory directory) builder;
  final ImmichPeopleService service;
  final Widget? fallback;
  final ImmichDirectory? initial;

  @override
  State<ImmichDirectoryBuilder> createState() => _ImmichDirectoryBuilderState();
}

class _ImmichDirectoryBuilderState extends State<ImmichDirectoryBuilder> {
  late Future<ImmichDirectory?> _directory;

  Future<ImmichDirectory?> _load([ImmichDirectory? initial]) {
    final ready = initial ?? widget.service.cached;
    return ready == null
        ? widget.service.read()
        : SynchronousFuture<ImmichDirectory?>(ready);
  }

  @override
  void initState() {
    super.initState();
    _directory = _load(widget.initial);
    widget.service.addListener(_refresh);
  }

  @override
  void didUpdateWidget(ImmichDirectoryBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.service != oldWidget.service) {
      oldWidget.service.removeListener(_refresh);
      widget.service.addListener(_refresh);
    }
    if (widget.service != oldWidget.service ||
        widget.initial != oldWidget.initial) {
      _directory = _load(widget.initial);
    }
  }

  void _refresh() {
    setState(() => _directory = _load());
  }

  @override
  void dispose() {
    widget.service.removeListener(_refresh);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<ImmichDirectory?>(
    future: _directory,
    builder: (context, snapshot) {
      final directory = snapshot.data;
      if (snapshot.connectionState == ConnectionState.done &&
          directory != null) {
        return widget.builder(directory);
      }
      if (widget.fallback != null) {
        return snapshot.connectionState == ConnectionState.done
            ? widget.fallback!
            : const SizedBox.shrink();
      }
      return Scaffold(
        appBar: AppBar(),
        body: Center(
          child: snapshot.connectionState == ConnectionState.done
              ? Text(context.strings.immichNoPeople)
              : const EnteLoadingWidget(),
        ),
      );
    },
  );
}

Future<bool> confirmImmichEdit(
  BuildContext context,
  int ownerID, {
  required String title,
  required String action,
  required Iterable<ImmichEdit> Function() edits,
  ImmichPeopleService? service,
  String? message,
  Widget? illustration,
  Widget? content,
}) async {
  final saved = await showBottomSheetComponent<bool>(
    context: context,
    builder: (sheetContext) => BottomSheetComponent(
      title: title,
      message: message,
      illustration: illustration,
      content: content,
      isKeyboardAware: content != null,
      actions: [
        ButtonComponent(
          label: action,
          shouldShowSuccessState: false,
          onTap: () async {
            try {
              await (service ?? ImmichPeopleService.instance).save(
                ownerID,
                edits(),
              );
              if (sheetContext.mounted) Navigator.of(sheetContext).pop(true);
            } catch (_) {
              if (sheetContext.mounted) {
                showToast(sheetContext, sheetContext.strings.immichSaveFailure);
              }
            }
          },
        ),
      ],
    ),
  );
  return saved ?? false;
}
