import "package:ente_components/ente_components.dart";
import "package:ente_pure_utils/ente_pure_utils.dart";
import "package:ente_strings/ente_strings.dart";
import "package:material_ui/material_ui.dart";
import "package:photos/models/file/file.dart";
import "package:photos/models/immich_people.dart";
import "package:photos/models/search/generic_search_result.dart";
import "package:photos/models/search/hierarchical/hierarchical_search_filter.dart";
import "package:photos/models/search/hierarchical/immich_face_filter.dart";
import "package:photos/models/search/search_types.dart";
import "package:photos/models/selected_files.dart";
import "package:photos/services/immich_people_service.dart";
import "package:photos/ui/viewer/file/thumbnail_widget.dart";
import "package:photos/ui/viewer/people/immich/immich_people_page.dart";
import "package:photos/ui/viewer/people/immich/immich_widgets.dart";
import "package:photos/ui/viewer/search/result/search_result_page.dart";

class ImmichSearchResult extends GenericSearchResult {
  ImmichSearchResult(ImmichDirectory directory, this.person, String label)
    : _directory = directory,
      super(
        ResultType.faces,
        label,
        const [],
        hierarchicalSearchFilter: ImmichFaceFilter(
          person,
          occurrence: kMostRelevantFilter,
          faceFile: directory.files[person.fileIDs.firstOrNull],
        ),
        onResultTap: (context) =>
            routeToPage(context, ImmichPersonPage(person.sourceId)),
      );

  final ImmichDirectory _directory;
  final ImmichPerson person;

  // Name suggestions only need a portrait and a count. Delay resolving and
  // sorting potentially thousands of files until the gallery actually opens.
  late final List<EnteFile> _matches = _directory.filesFor(person);

  @override
  List<EnteFile> resultFiles() => _matches;

  @override
  int fileCount() => person.fileIDs.length;

  @override
  EnteFile? previewThumbnail() => _directory.files[person.fileIDs.firstOrNull];

  @override
  String heroTag() => "immich_${person.sourceId}";
}

enum _Action { clear, merge, separate, hide, remove, restore }

class ImmichPersonPage extends StatelessWidget {
  const ImmichPersonPage(this.sourceId, {super.key});

  final String sourceId;

  @override
  Widget build(BuildContext context) => ImmichDirectoryBuilder(
    service: ImmichPeopleService.instance,
    builder: (directory) {
      final person = directory.people.visible
          .where((p) => p.sourceId == sourceId)
          .firstOrNull;
      if (person == null) {
        return Scaffold(
          appBar: AppBar(),
          body: Center(child: Text(context.strings.immichNoPeople)),
        );
      }
      final name = person.name.isEmpty
          ? context.strings.immichUnnamedPerson
          : person.name;
      return SearchResultPage(
        ImmichSearchResult(directory, person, name),
        key: ObjectKey(person),
        actionsBuilder: (selection) =>
            _actions(context, directory, person, selection),
      );
    },
  );

  List<Widget> _actions(
    BuildContext context,
    ImmichDirectory directory,
    ImmichPerson person,
    SelectedFiles selection,
  ) {
    final strings = context.strings;
    if (selection.files.isNotEmpty) {
      return [
        IconButtonComponent(
          tooltip: strings.notThisPerson,
          icon: const Icon(Icons.person_remove_outlined),
          shouldSurfaceExecutionStates: false,
          onTap: () async {
            final ids = selection.files
                .map((file) => file.uploadedFileID)
                .whereType<int>()
                .where(person.fileIDs.contains)
                .toSet();
            if (ids.isEmpty) return;
            final saved = await _remove(context, directory.ownerID, ids);
            if (saved &&
                ids.length == person.fileIDs.length &&
                context.mounted) {
              Navigator.of(context).pop();
            }
          },
        ),
      ];
    }
    final rename = person.name.isEmpty ? strings.addName : strings.rename;
    return [
      IconButtonComponent(
        tooltip: rename,
        icon: const Icon(Icons.edit_outlined),
        shouldSurfaceExecutionStates: false,
        onTap: () async {
          var name = person.name;
          await confirmImmichEdit(
            context,
            directory.ownerID,
            title: rename,
            action: strings.save,
            content: TextInputComponent(
              initialValue: name,
              hintText: strings.name,
              textCapitalization: TextCapitalization.words,
              autofocus: true,
              autocorrect: false,
              onChanged: (value) => name = value,
            ),
            edits: () => [ImmichEdit.rename(sourceId, name)],
          );
        },
      ),
      EntePopupMenuButton<_Action>(
        menuWidth: 228,
        optionsBuilder: () => [
          if (person.name.isNotEmpty)
            EntePopupMenuOption(
              value: _Action.clear,
              label: strings.immichClearName,
            ),
          if (directory.people.visible.length > 1)
            EntePopupMenuOption(
              value: _Action.merge,
              label: strings.mergeWithExisting,
            ),
          if (person.merged.isNotEmpty)
            EntePopupMenuOption(
              value: _Action.separate,
              label: strings.immichUnmerge,
            ),
          EntePopupMenuOption(
            value: _Action.remove,
            label: strings.notThisPerson,
          ),
          if (person.excluded.isNotEmpty)
            EntePopupMenuOption(
              value: _Action.restore,
              label: strings.immichRemovedMatches,
            ),
          EntePopupMenuOption(value: _Action.hide, label: strings.ignorePerson),
        ],
        onSelected: (action) => _select(context, directory, person, action),
      ),
    ];
  }

  Future<void> _select(
    BuildContext context,
    ImmichDirectory directory,
    ImmichPerson person,
    _Action action,
  ) async {
    final strings = context.strings;
    final ownerID = directory.ownerID;
    switch (action) {
      case _Action.clear:
        await confirmImmichEdit(
          context,
          ownerID,
          title: strings.immichClearName,
          action: strings.remove,
          edits: () => [ImmichEdit.rename(sourceId, "")],
        );
      case _Action.merge:
      case _Action.separate:
        final merge = action == _Action.merge;
        final target = await routeToPage<ImmichPerson>(
          context,
          merge
              ? ImmichPeoplePage.merge(sourceId)
              : ImmichPeoplePage.separate(sourceId),
        );
        if (!context.mounted || target == null) return;
        final name = target.name.isEmpty
            ? strings.immichUnnamedPerson
            : target.name;
        final saved = await confirmImmichEdit(
          context,
          ownerID,
          title: merge
              ? strings.mergeWithPersonTitle(name: name)
              : strings.immichUnmergeQuestion,
          action: merge ? strings.merge : strings.immichUnmerge,
          message: merge
              ? strings.mergeWithPersonDescription(name: name)
              : strings.immichUnmergeDescription,
          illustration: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final p in [person, target])
                Padding(
                  padding: const EdgeInsets.all(Spacing.sm),
                  child: ImmichAvatar(
                    p,
                    directory.files[p.fileIDs.firstOrNull],
                    72,
                  ),
                ),
            ],
          ),
          edits: () => [
            if (merge)
              ImmichEdit.merge(sourceId, target.sourceId)
            else
              ImmichEdit.merge(target.sourceId, null),
          ],
        );
        if (context.mounted && saved && merge) {
          replacePage(context, ImmichPersonPage(target.sourceId));
        }
      case _Action.hide:
        final saved = await confirmImmichEdit(
          context,
          ownerID,
          title: strings.ignorePerson,
          message: strings.thePersonWillNotBeDisplayed,
          action: strings.hide,
          edits: () => [ImmichEdit.hide(sourceId, true)],
        );
        if (context.mounted && saved) Navigator.of(context).pop();
      case _Action.remove:
      case _Action.restore:
        final emptied = await routeToPage<bool>(
          context,
          ImmichRemovedMatchesPage(
            sourceId,
            restore: action == _Action.restore,
          ),
        );
        if (emptied == true && context.mounted) Navigator.of(context).pop();
    }
  }

  Future<bool> _remove(BuildContext context, int ownerID, Set<int> ids) =>
      confirmImmichEdit(
        context,
        ownerID,
        title: context.strings.removeFromPersonQuestion,
        message: context.strings.selectedItemsWillBeRemovedFromThisPerson,
        action: context.strings.remove,
        edits: () => ids.map((id) => ImmichEdit.exclude(sourceId, id, true)),
      );
}

/// Review exclusions even if the last photo was removed from a person.
class ImmichRemovedMatchesPage extends StatelessWidget {
  const ImmichRemovedMatchesPage(
    this.sourceId, {
    this.restore = true,
    super.key,
  });

  final String sourceId;
  final bool restore;

  @override
  Widget build(BuildContext context) => ImmichDirectoryBuilder(
    service: ImmichPeopleService.instance,
    builder: (directory) {
      final strings = context.strings;
      final people = directory.people;
      final person = [
        ...people.visible,
        ...people.removed,
      ].where((p) => p.sourceId == sourceId).firstOrNull;
      final ids =
          (restore ? person?.excluded : person?.fileIDs)?.toList() ?? [];
      return Scaffold(
        body: AppBarComponent(
          title: restore ? strings.immichRemovedMatches : strings.notThisPerson,
          subtitle: person?.name,
          slivers: [
            if (ids.isEmpty)
              SliverToBoxAdapter(
                child: Center(child: Text(strings.immichNoPeople)),
              )
            else
              SliverGrid.builder(
                gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                  maxCrossAxisExtent: 144,
                  mainAxisSpacing: 2,
                  crossAxisSpacing: 2,
                ),
                itemCount: ids.length,
                itemBuilder: (_, index) {
                  final id = ids[index];
                  final file = directory.files[id]!;
                  return GestureDetector(
                    onTap: () async {
                      final saved = await confirmImmichEdit(
                        context,
                        directory.ownerID,
                        title: restore
                            ? strings.immichRestoreMatch
                            : strings.removeFromPersonQuestion,
                        message: restore
                            ? null
                            : strings.selectedItemsWillBeRemovedFromThisPerson,
                        action: restore ? strings.restore : strings.remove,
                        illustration: SizedBox.square(
                          dimension: 144,
                          child: ThumbnailWidget(
                            file,
                            shouldShowSyncStatus: false,
                          ),
                        ),
                        edits: () => [
                          ImmichEdit.exclude(sourceId, id, !restore),
                        ],
                      );
                      if (context.mounted && saved && ids.length == 1) {
                        Navigator.of(context).pop(!restore);
                      }
                    },
                    child: ThumbnailWidget(file, shouldShowSyncStatus: false),
                  );
                },
              ),
          ],
        ),
      );
    },
  );
}
