import "dart:math" as math;

import "package:ente_components/ente_components.dart";
import "package:ente_pure_utils/ente_pure_utils.dart";
import "package:ente_strings/ente_strings.dart";
import "package:material_ui/material_ui.dart";
import "package:photos/models/immich_people.dart";
import "package:photos/models/search/search_types.dart";
import "package:photos/services/immich_people_service.dart";
import "package:photos/ui/notification/toast.dart";
import "package:photos/ui/viewer/actions/select_all_status_icon.dart";
import "package:photos/ui/viewer/people/immich/immich_person_page.dart";
import "package:photos/ui/viewer/people/immich/immich_widgets.dart";
import "package:photos/ui/viewer/search/result/people_section_all_page.dart";
import "package:photos/ui/viewer/search_tab/search_tab_horizontal_scroll.dart";
import "package:photos/ui/viewer/search_tab/section_header.dart";

class ImmichPeopleSection extends StatelessWidget {
  const ImmichPeopleSection({
    required this.directory,
    required this.resultLimit,
    super.key,
  });
  final ImmichDirectory directory;
  final int resultLimit;

  @override
  Widget build(BuildContext context) {
    final visible = directory.people.visible;
    void viewAll() => routeToPage(context, const ImmichPeoplePage());
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SectionHeader(SectionType.face, hasMore: true, onTap: viewAll),
        const SizedBox(height: 4),
        if (visible.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: searchTabSectionHorizontalPadding,
            ),
            child: TextButton(
              onPressed: viewAll,
              child: Text(
                directory.people.hidden.isNotEmpty
                    ? context.strings.immichHiddenPeople
                    : directory.people.removed.isNotEmpty
                    ? context.strings.immichRemovedMatches
                    : context.strings.immichNoPeople,
              ),
            ),
          )
        else
          SearchTabHorizontalRow(
            spacing: 10,
            children: [
              for (final person in visible.take(resultLimit))
                _PersonTile(
                  directory: directory,
                  person: person,
                  size: 108,
                  onTap: () =>
                      routeToPage(context, ImmichPersonPage(person.sourceId)),
                ),
            ],
          ),
        const SizedBox(height: 20),
      ],
    );
  }
}

enum _View { people, hidden, removed, original, merge, separate }

class ImmichPeoplePage extends StatefulWidget {
  const ImmichPeoplePage({super.key, this.service})
    : _view = _View.people,
      _sourceId = null;

  const ImmichPeoplePage.merge(String sourceId, {super.key})
    : _view = _View.merge,
      _sourceId = sourceId,
      service = null;

  const ImmichPeoplePage.separate(String sourceId, {super.key})
    : _view = _View.separate,
      _sourceId = sourceId,
      service = null;

  const ImmichPeoplePage._(this._view, this.service) : _sourceId = null;

  final _View _view;
  final String? _sourceId;
  final ImmichPeopleService? service;

  @override
  State<ImmichPeoplePage> createState() => _ImmichPeoplePageState();
}

class _ImmichPeoplePageState extends State<ImmichPeoplePage> {
  final _search = TextEditingController();
  final _selected = <String>{};

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  ImmichPeopleService get _service =>
      widget.service ?? ImmichPeopleService.instance;

  @override
  Widget build(BuildContext context) => ImmichDirectoryBuilder(
    service: _service,
    builder: (directory) => _buildDirectory(context, directory),
  );

  Widget _buildDirectory(BuildContext context, ImmichDirectory directory) {
    final strings = context.strings;
    final people = directory.people;
    final removed = [
      ...people.removed,
      ...people.visible.where((p) => p.excluded.isNotEmpty),
    ];
    final view = widget._view;
    final source = widget._sourceId;
    final profiles = switch (view) {
      _View.people => people.visible,
      _View.merge => people.visible.where((p) => p.sourceId != source),
      _View.separate =>
        people.visible
            .where((p) => p.sourceId == source)
            .expand((p) => p.merged),
      _View.hidden => people.hidden,
      _View.removed => removed,
      _View.original => throw StateError("Native People opens its own page"),
    };
    final query = _search.text.trim().toLowerCase();
    final named = profiles
        .where((p) => p.name.isNotEmpty && p.name.toLowerCase().contains(query))
        .toList();
    final unnamed = query.isEmpty
        ? profiles.where((p) => p.name.isEmpty).toList()
        : <ImmichPerson>[];

    String label(_View item) => switch (item) {
      _View.people => strings.people,
      _View.hidden => strings.immichHiddenPeople,
      _View.removed => strings.immichRemovedMatches,
      _View.original => strings.immichOriginalPeople,
      _View.merge => strings.mergeWithExisting,
      _View.separate => strings.immichUnmerge,
    };

    // A refresh can remove or merge a selected profile.
    final selected = profiles
        .where((p) => _selected.contains(p.sourceId))
        .toList();
    final selecting = selected.isNotEmpty;

    final page = Scaffold(
      backgroundColor: context.componentColors.backgroundBase,
      body: AppBarComponent(
        title: selecting
            ? strings.selectedCount(count: selected.length)
            : label(view),
        onBack: selecting ? _clearSelection : null,
        actions: [
          if (selecting) ...[
            if (view == _View.people && selected.length > 1)
              IconButtonComponent(
                icon: const Icon(Icons.merge_rounded),
                tooltip: strings.merge,
                shouldSurfaceExecutionStates: false,
                onTap: () => _merge(directory, selected),
              ),
            IconButtonComponent(
              icon: Icon(
                view == _View.people
                    ? Icons.visibility_off_outlined
                    : Icons.visibility_outlined,
              ),
              tooltip: view == _View.people ? strings.hide : strings.unhide,
              shouldSurfaceExecutionStates: false,
              onTap: () => _setHidden(directory, selected),
            ),
          ] else if (view == _View.people) ...[
            IconButtonComponent(
              icon: const Icon(Icons.refresh_rounded),
              tooltip: strings.immichRefreshPeople,
              onTap: () async {
                final synced = await _service.sync(force: true);
                if (context.mounted && !synced) {
                  showToast(context, strings.immichRefreshFailure);
                }
              },
            ),
            EntePopupMenuButton<_View>(
              menuWidth: 228,
              optionsBuilder: () => [
                for (final option in [
                  if (people.hidden.isNotEmpty) _View.hidden,
                  if (removed.isNotEmpty) _View.removed,
                  _View.original,
                ])
                  EntePopupMenuOption(value: option, label: label(option)),
              ],
              onSelected: (option) async {
                await routeToPage(
                  context,
                  option == _View.original
                      ? const PeopleSectionAllPage()
                      : ImmichPeoplePage._(option, _service),
                );
              },
            ),
          ],
        ],
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: Spacing.lg),
            sliver: SliverToBoxAdapter(
              child: TextInputComponent(
                controller: _search,
                hintText: strings.searchAllPeople,
                prefix: const Icon(Icons.search_rounded),
                autocorrect: false,
                isClearable: true,
                textInputAction: TextInputAction.search,
                onChanged: (_) => setState(() {}),
              ),
            ),
          ),
          if (named.isEmpty && unnamed.isEmpty)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.all(Spacing.xl),
                child: Text(
                  strings.immichNoPeople,
                  textAlign: TextAlign.center,
                ),
              ),
            ),
          if (named.isNotEmpty)
            ..._section(directory, strings.immichNamedPeople, named),
          if (unnamed.isNotEmpty)
            ..._section(directory, strings.immichUnnamedPeople, unnamed),
          const SliverToBoxAdapter(child: SizedBox(height: 56)),
        ],
      ),
    );
    return PopScope(
      canPop: !selecting,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _clearSelection();
      },
      child: page,
    );
  }

  bool get _selectable =>
      widget._view == _View.people || widget._view == _View.hidden;

  void _clearSelection() => setState(_selected.clear);

  void _toggle(ImmichPerson person) => setState(() {
    if (!_selected.remove(person.sourceId)) _selected.add(person.sourceId);
  });

  Future<void> _setHidden(
    ImmichDirectory directory,
    List<ImmichPerson> people,
  ) async {
    final strings = context.strings;
    final hide = widget._view == _View.people;
    final saved = await confirmImmichEdit(
      context,
      directory.ownerID,
      service: _service,
      title: hide
          ? strings.immichHidePeople(count: people.length)
          : strings.immichUnhidePeople(count: people.length),
      message: hide ? strings.immichHidePeopleDescription : null,
      action: hide ? strings.hide : strings.unhide,
      edits: () => people.map((p) => ImmichEdit.hide(p.sourceId, hide)),
    );
    if (saved && mounted) _clearSelection();
  }

  Future<void> _merge(
    ImmichDirectory directory,
    List<ImmichPerson> people,
  ) async {
    // Named profiles come first, then the ones with the most photos.
    var target = people.first;
    final saved = await confirmImmichEdit(
      context,
      directory.ownerID,
      service: _service,
      title: context.strings.immichMergePeople(count: people.length),
      message: context.strings.immichMergePeopleDescription,
      action: context.strings.merge,
      content: StatefulBuilder(
        builder: (context, setState) => SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final person in people)
                Padding(
                  padding: const EdgeInsets.only(right: Spacing.md),
                  child: _PersonTile(
                    directory: directory,
                    person: person,
                    size: 80,
                    selected: person == target,
                    onTap: () => setState(() => target = person),
                  ),
                ),
            ],
          ),
        ),
      ),
      edits: () => [
        for (final person in people)
          if (person != target)
            ImmichEdit.merge(person.sourceId, target.sourceId),
      ],
    );
    if (saved && mounted) _clearSelection();
  }

  List<Widget> _section(
    ImmichDirectory directory,
    String title,
    List<ImmichPerson> profiles,
  ) => [
    SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          Spacing.lg,
          Spacing.xl,
          Spacing.lg,
          Spacing.md,
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                title,
                style: TextStyles.h2.copyWith(
                  color: context.componentColors.textBase,
                ),
              ),
            ),
            if (_selectable) _selectAll(profiles),
          ],
        ),
      ),
    ),
    SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: Spacing.lg),
      sliver: SliverLayoutBuilder(
        builder: (context, constraints) {
          const gap = 10.0;
          final width = constraints.crossAxisExtent;
          final columns = math.max(1, (width / 120).round());
          final size = (width - gap * (columns - 1)) / columns;
          final textHeight = MediaQuery.textScalerOf(context).scale(44);
          return SliverGrid.builder(
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: columns,
              crossAxisSpacing: gap,
              mainAxisSpacing: Spacing.lg,
              mainAxisExtent: size + textHeight + Spacing.sm,
            ),
            itemCount: profiles.length,
            itemBuilder: (context, index) {
              final person = profiles[index];
              return _PersonTile(
                directory: directory,
                person: person,
                size: size,
                showRemoved: widget._view == _View.removed,
                selected: _selected.contains(person.sourceId),
                onTap: () => _selected.isEmpty
                    ? _select(directory, person)
                    : _toggle(person),
                onLongPress: _selectable ? () => _toggle(person) : null,
              );
            },
          );
        },
      ),
    ),
  ];

  Widget _selectAll(List<ImmichPerson> profiles) {
    final ids = profiles.map((p) => p.sourceId).toSet();
    final all = _selected.containsAll(ids);
    return TextButton(
      onPressed: () => setState(
        () => all ? _selected.removeAll(ids) : _selected.addAll(ids),
      ),
      child: Text(
        all ? context.strings.clearSelection : context.strings.selectAll,
      ),
    );
  }

  Future<void> _select(ImmichDirectory directory, ImmichPerson person) async {
    switch (widget._view) {
      case _View.people:
        await routeToPage(context, ImmichPersonPage(person.sourceId));
      case _View.merge:
      case _View.separate:
        Navigator.of(context).pop(person);
      case _View.hidden:
        await confirmImmichEdit(
          context,
          directory.ownerID,
          service: _service,
          title: context.strings.showPerson,
          message: context
              .strings
              .areYouSureYouWantToShowThisPersonInPeopleSectionAgain,
          action: context.strings.unhide,
          edits: () => [ImmichEdit.hide(person.sourceId, false)],
        );
      case _View.removed:
        await routeToPage(context, ImmichRemovedMatchesPage(person.sourceId));
      case _View.original:
        break;
    }
  }
}

class _PersonTile extends StatelessWidget {
  const _PersonTile({
    required this.directory,
    required this.person,
    required this.size,
    required this.onTap,
    this.onLongPress,
    this.showRemoved = false,
    this.selected = false,
  });

  final ImmichDirectory directory;
  final ImmichPerson person;
  final double size;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final bool showRemoved;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final colors = context.componentColors;
    final ids = showRemoved || person.fileIDs.isEmpty
        ? person.excluded
        : person.fileIDs;
    return Semantics(
      button: true,
      selected: selected,
      label: person.name.isEmpty ? context.strings.immichUnnamedPerson : null,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        onLongPress: onLongPress,
        child: SizedBox(
          width: size,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Stack(
                children: [
                  ImmichAvatar(person, directory.files[ids.firstOrNull], size),
                  if (selected)
                    const Positioned(
                      right: 4,
                      top: 4,
                      child: SelectAllStatusIcon(isSelected: true, size: 20),
                    ),
                ],
              ),
              const SizedBox(height: Spacing.sm),
              if (person.name.isNotEmpty)
                Text(
                  person.name,
                  style: TextStyles.body.copyWith(color: colors.textBase),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              Text(
                context.strings.memoryCount(
                  count: ids.length,
                  formattedCount: ids.length.toString(),
                ),
                style: TextStyles.mini.copyWith(color: colors.textLight),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
