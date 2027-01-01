import "package:ente_components/ente_components.dart";
import "package:ente_pure_utils/ente_pure_utils.dart";
import "package:ente_strings/ente_strings.dart";
import "package:material_ui/material_ui.dart";
import "package:photos/models/immich_people.dart";
import "package:photos/services/immich_people_service.dart";
import "package:photos/ui/viewer/people/immich/immich_person_page.dart";
import "package:photos/ui/viewer/people/immich/immich_widgets.dart";

/// The worker publishes group portraits, not per-file bounding boxes. Link
/// each portrait to its group and allow correcting this file's membership.
class ImmichPhotoPeople extends StatefulWidget {
  const ImmichPhotoPeople({
    required this.directory,
    required this.fileID,
    this.service,
    super.key,
  });

  final ImmichDirectory directory;
  final int fileID;
  final ImmichPeopleService? service;

  @override
  State<ImmichPhotoPeople> createState() => _ImmichPhotoPeopleState();
}

class _ImmichPhotoPeopleState extends State<ImmichPhotoPeople> {
  bool _editing = false;

  @override
  Widget build(BuildContext context) {
    final directory = widget.directory;
    final matches = directory.people.forFile(widget.fileID);
    if (matches.isEmpty) return const SizedBox.shrink();
    final strings = context.strings;
    return Padding(
      padding: const EdgeInsets.only(bottom: Spacing.xxl),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(child: Text(strings.people, style: TextStyles.h2)),
              IconButtonComponent(
                icon: Icon(
                  _editing ? Icons.check_rounded : Icons.edit_outlined,
                ),
                tooltip: _editing ? strings.done : strings.edit,
                shouldSurfaceExecutionStates: false,
                onTap: () => setState(() => _editing = !_editing),
              ),
            ],
          ),
          const SizedBox(height: Spacing.lg),
          Wrap(
            spacing: Spacing.md,
            runSpacing: Spacing.lg,
            children: [for (final person in matches) _tile(person)],
          ),
        ],
      ),
    );
  }

  Widget _tile(ImmichPerson person) {
    final strings = context.strings;
    final directory = widget.directory;
    return Semantics(
      button: true,
      label: _editing
          ? strings.removeFromPersonQuestion
          : person.name.isEmpty
          ? strings.immichUnnamedPerson
          : null,
      child: GestureDetector(
        onTap: () async {
          if (!_editing) {
            await routeToPage(context, ImmichPersonPage(person.sourceId));
            return;
          }
          await confirmImmichEdit(
            context,
            directory.ownerID,
            service: widget.service,
            title: strings.removeFromPersonQuestion,
            message: strings.selectedItemsWillBeRemovedFromThisPerson,
            action: strings.remove,
            illustration: ImmichAvatar(
              person,
              directory.files[widget.fileID],
              80,
            ),
            edits: () => [
              ImmichEdit.exclude(person.sourceId, widget.fileID, true),
            ],
          );
        },
        child: SizedBox(
          width: 76,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Stack(
                alignment: Alignment.topRight,
                children: [
                  ImmichAvatar(person, directory.files[widget.fileID], 64),
                  if (_editing)
                    const CircleAvatar(
                      radius: 11,
                      child: Icon(Icons.remove_rounded, size: 18),
                    ),
                ],
              ),
              if (person.name.isNotEmpty) ...[
                const SizedBox(height: Spacing.xs),
                Text(
                  person.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyles.mini,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
