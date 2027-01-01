import "dart:async";
import "dart:convert";

import "package:ente_components/ente_components.dart";
import "package:ente_strings/ente_strings.dart";
import "package:flutter_test/flutter_test.dart";
import "package:logging/logging.dart";
import "package:material_ui/material_ui.dart";
import "package:photos/ente_theme_data.dart";
import "package:photos/models/file/file.dart";
import "package:photos/models/immich_people.dart";
import "package:photos/models/ml/face/person.dart";
import "package:photos/models/search/hierarchical/immich_face_filter.dart";
import "package:photos/models/search/hierarchical/only_them_filter.dart";
import "package:photos/services/immich_people_service.dart";
import "package:photos/settings/local_settings.dart";
import "package:photos/ui/settings/ml/immich_indexing_setting.dart";
import "package:photos/ui/viewer/actions/select_all_status_icon.dart";
import "package:photos/ui/viewer/hierarchical_search/chip_widgets/hierarchical_filter_chip.dart";
import "package:photos/ui/viewer/people/immich/immich_people_page.dart";
import "package:photos/ui/viewer/people/immich/immich_person_page.dart";
import "package:photos/ui/viewer/people/immich/immich_photo_people.dart";
import "package:photos/ui/viewer/people/immich/immich_widgets.dart";
import "package:photos/ui/viewer/people/person_gallery_suggestion.dart";
import "package:photos/ui/viewer/search/result/search_result_widget.dart";
import "package:photos/ui/viewer/search/result/search_thumbnail_widget.dart";
import "package:shared_preferences/shared_preferences.dart";

final _avatar = base64Decode(
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==",
);

ImmichPerson _profile(int id, String name, {bool hidden = false}) =>
    ImmichPerson(
      sourceId: "00000000-0000-4000-8000-00000000000$id",
      name: name,
      fileIDs: {id},
      hidden: hidden,
      avatar: _avatar,
    );

class _CountedDirectory extends ImmichDirectory {
  _CountedDirectory(ImmichDirectory directory)
    : super(directory.ownerID, directory.people, directory.files);
  int galleryLoads = 0;

  @override
  List<EnteFile> filesFor(ImmichPerson person) {
    galleryLoads++;
    return super.filesFor(person);
  }
}

class _Service extends ChangeNotifier implements ImmichPeopleService {
  final saved = <Map<String, dynamic>>[];
  final hidden = _profile(4, "Hidden name", hidden: true);
  int refreshes = 0;
  bool worker = true;

  @override
  Future<bool> hasWorkerIndex() async => worker;

  ImmichDirectory get directory => ImmichDirectory(
    42,
    ImmichPeople(
      visible: [_profile(1, "Alex"), _profile(2, "Taylor"), _profile(3, "")],
      hidden: [hidden],
      removed: const [],
    ),
    {
      for (final id in [1, 2, 3, 4])
        id: EnteFile()
          ..uploadedFileID = id
          ..localDateTime = id * 100,
    },
  );

  @override
  bool get hasLocalIndex => true;

  @override
  bool get canCheckIndex => true;

  @override
  void clearSession() {}

  @override
  ImmichDirectory get cached => directory;

  @override
  Future<ImmichDirectory?> read() async => directory;

  @override
  Future<void> save(int owner, Iterable<ImmichEdit> edits) async {
    expect(owner, 42);
    saved.addAll(edits.map((e) => e.toJson()));
  }

  @override
  Future<bool> sync({bool force = false}) async {
    expect(force, isTrue);
    refreshes++;
    return true;
  }

  @override
  void invalidateFiles({bool refreshViews = true}) => notifyListeners();
}

Widget _host(Widget child, {bool dark = false}) => MaterialApp(
  theme: dark ? darkThemeData : lightThemeData,
  localizationsDelegates: StringsLocalizations.localizationsDelegates,
  supportedLocales: StringsLocalizations.supportedLocales,
  home: child,
);

void main() {
  testWidgets(
    "native recognition pauses by default, with the tradeoff visible",
    (tester) async {
      final service = _Service()..worker = false;
      addTearDown(service.dispose);
      SharedPreferences.setMockInitialValues({});
      final settings = LocalSettings(await SharedPreferences.getInstance());
      var restarts = 0;
      await tester.pumpWidget(
        _host(
          Scaffold(
            body: SizedBox(
              width: 320,
              child: ImmichIndexingSetting(
                people: service,
                settings: settings,
                onChanged: () => restarts++,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ToggleSwitchComponent), findsNothing);
      service
        ..worker = true
        ..invalidateFiles();
      await tester.pumpAndSettle();
      expect(find.text("Pause on-device face recognition"), findsOneWidget);
      expect(find.textContaining("enhanced face recognition"), findsOneWidget);
      expect(find.textContaining("Immich"), findsNothing);
      expect(
        find.textContaining("New scene results stay on this device"),
        findsOneWidget,
      );
      expect(settings.pauseNativeFaces, isTrue);
      for (final expected in [false, true]) {
        await tester.tap(find.byType(ToggleSwitchComponent));
        await tester.pumpAndSettle();
        expect(settings.pauseNativeFaces, expected);
      }
      expect(restarts, 2);
    },
  );

  testWidgets(
    "gallery filters show only eligible worker faces and count a photo once",
    (tester) async {
      final service = _Service();
      addTearDown(service.dispose);
      final directory = service.directory;
      final file = directory.files[1]!;
      final suggestions = ImmichFaceFilter.suggestions(directory.people, [
        file,
        file,
        directory.files[4]!,
      ]);
      final face = suggestions.single;
      expect(face.relevance(), 1);
      expect(face.name(), "Alex");
      expect(face.matchedUploadedIDs, {1});
      final only = OnlyThemFilter(
        faceFilters: [face],
        occurrence: 1,
        onlyThemString: "Only them",
      );
      final applied = <String>[];
      await tester.pumpWidget(
        _host(
          Scaffold(
            body: Row(
              children: [
                for (final filter in [face, only])
                  HierarchicalFilterChip(
                    filter: filter,
                    apply: () => applied.add(filter.name()),
                    remove: () {},
                  ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(ImmichAvatar));
      await tester.pumpAndSettle();
      await tester.tap(find.text("Only them"));
      await tester.pumpAndSettle();
      expect(applied, ["Alex", "Only them"]);
    },
  );

  testWidgets(
    "photo info shows the matching group and removes only that association",
    (tester) async {
      final service = _Service();
      addTearDown(service.dispose);
      final directory = service.directory;
      await tester.pumpWidget(
        _host(
          Scaffold(
            body: ImmichPhotoPeople(
              directory: directory,
              fileID: 1,
              service: service,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text("Alex"), findsOneWidget);
      expect(find.text("Taylor"), findsNothing);
      expect(find.text("Hidden name"), findsNothing);
      await tester.tap(find.byIcon(Icons.edit_outlined));
      await tester.pumpAndSettle();
      await tester.tap(find.text("Alex"));
      await tester.pumpAndSettle();
      expect(service.saved, isEmpty);
      await tester.tap(find.text("Remove"));
      await tester.pumpAndSettle();
      expect(
        service.saved.single,
        ImmichEdit.exclude(
          directory.people.visible.first.sourceId,
          1,
          true,
        ).toJson(),
      );
    },
  );

  testWidgets("preview respects the limit and never surfaces a hidden group", (
    tester,
  ) async {
    final service = _Service();
    addTearDown(service.dispose);
    await tester.pumpWidget(
      _host(
        Scaffold(
          body: ImmichPeopleSection(
            directory: service.directory,
            resultLimit: 2,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text("People"), findsOneWidget);
    expect(find.byType(ImmichAvatar), findsNWidgets(2));
    expect(find.text("Alex"), findsOneWidget);
    expect(find.text("Taylor"), findsOneWidget);
    expect(find.text("Hidden name"), findsNothing);
  });

  testWidgets(
    "local search filters names and keeps anonymous groups browseable",
    (tester) async {
      final service = _Service();
      addTearDown(service.dispose);
      await tester.pumpWidget(
        _host(ImmichPeoplePage(service: service), dark: true),
      );
      await tester.pumpAndSettle();
      expect(find.text("Named people"), findsOneWidget);
      expect(find.text("Unnamed people"), findsOneWidget);
      // No placeholder name, only a label for screen readers.
      expect(find.byType(ImmichAvatar), findsNWidgets(3));
      expect(find.textContaining("Unnamed"), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp("Unnamed person")), findsOneWidget);
      expect(find.text("Hidden name"), findsNothing);
      await tester.enterText(find.byType(EditableText), "aLe");
      await tester.pumpAndSettle();
      expect(find.text("Alex"), findsOneWidget);
      expect(find.text("Taylor"), findsNothing);
      expect(find.byType(ImmichAvatar), findsOneWidget);
      expect(service.refreshes, 0);
      await tester.tap(find.byIcon(Icons.refresh_rounded));
      await tester.pumpAndSettle();
      expect(service.refreshes, 1);
    },
  );

  testWidgets("name suggestions never inflate or sort a large gallery", (
    tester,
  ) async {
    final service = _Service();
    addTearDown(service.dispose);
    final directory = _CountedDirectory(service.directory);
    final person = ImmichPerson(
      sourceId: directory.people.visible.first.sourceId,
      name: "Alex",
      fileIDs: Set.of(List.generate(50000, (i) => i + 1)),
      avatar: _avatar,
    );
    final result = ImmichSearchResult(directory, person, person.name);
    await tester.pumpWidget(_host(Scaffold(body: SearchResultWidget(result))));
    await tester.pumpAndSettle();
    expect(find.text("Alex"), findsOneWidget);
    expect(result.fileCount(), 50000);
    expect(directory.galleryLoads, 0);
    expect(result.resultFiles(), same(result.resultFiles()));
    expect(directory.galleryLoads, 1);
  });

  testWidgets("global search uses a worker crop and the visible file filter", (
    tester,
  ) async {
    final service = _Service();
    addTearDown(service.dispose);
    final directory = service.directory;
    final person = directory.people.visible.first;
    final search = ImmichSearchResult(directory, person, person.name);
    expect(search.getHierarchicalSearchFilter().matchedUploadedIDs, {1});
    expect(search.resultFiles().single.uploadedFileID, 1);
    await tester.pumpWidget(
      _host(
        Scaffold(
          body: SearchThumbnailWidget(
            search.previewThumbnail(),
            search.heroTag(),
            searchResult: search,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(ImmichAvatar), findsOneWidget);
  });

  testWidgets("hidden profiles can be recovered through a separate edit", (
    tester,
  ) async {
    final service = _Service();
    addTearDown(service.dispose);
    await tester.pumpWidget(_host(ImmichPeoplePage(service: service)));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip("More"));
    await tester.pumpAndSettle();
    expect(find.text("On-device people"), findsOneWidget);
    await tester.tap(find.text("Hidden people"));
    await tester.pumpAndSettle();
    await tester.tap(find.text("Hidden name"));
    await tester.pumpAndSettle();
    expect(service.saved, isEmpty);
    await tester.tap(find.text("Unhide"));
    await tester.pumpAndSettle();
    expect(
      service.saved.single,
      ImmichEdit.hide(service.hidden.sourceId, false).toJson(),
    );
  });

  testWidgets("unnamed people can be selected and hidden together", (
    tester,
  ) async {
    final service = _Service();
    addTearDown(service.dispose);
    await tester.pumpWidget(_host(ImmichPeoplePage(service: service)));
    await tester.pumpAndSettle();
    await tester.tap(find.text("Select all").last);
    await tester.pumpAndSettle();
    expect(find.text("1 selected"), findsWidgets);
    expect(find.byTooltip("Merge"), findsNothing);
    await tester.tap(find.byTooltip("Hide"));
    await tester.pumpAndSettle();
    expect(find.text("Hide 1 person?"), findsOneWidget);
    expect(service.saved, isEmpty);
    await tester.tap(find.text("Hide"));
    await tester.pumpAndSettle();
    final unnamed = service.directory.people.visible.last;
    expect(service.saved, [ImmichEdit.hide(unnamed.sourceId, true).toJson()]);
    expect(find.byType(SelectAllStatusIcon), findsNothing);
  });

  testWidgets("several people merge into the chosen one", (tester) async {
    final service = _Service();
    addTearDown(service.dispose);
    final people = service.directory.people.visible;
    await tester.pumpWidget(_host(ImmichPeoplePage(service: service)));
    await tester.pumpAndSettle();
    await tester.longPress(find.text("Alex"));
    await tester.pumpAndSettle();
    expect(find.text("1 selected"), findsWidgets);
    await tester.tap(find.text("Taylor"));
    await tester.tap(find.byType(ImmichAvatar).last);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip("Merge"));
    await tester.pumpAndSettle();
    expect(find.text("Merge 3 people?"), findsOneWidget);
    await tester.tap(find.text("Taylor").last);
    await tester.pumpAndSettle();
    await tester.tap(find.text("Merge"));
    await tester.pumpAndSettle();
    expect(service.saved, [
      for (final person in [people[0], people[2]])
        ImmichEdit.merge(person.sourceId, people[1].sourceId).toJson(),
    ]);
  });

  testWidgets("back leaves selection before the page", (tester) async {
    final service = _Service();
    addTearDown(service.dispose);
    await tester.pumpWidget(_host(const SizedBox()));
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => ImmichPeoplePage(service: service),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.longPress(find.text("Alex"));
    await tester.pumpAndSettle();
    await navigator.maybePop();
    await tester.pumpAndSettle();
    expect(find.byType(SelectAllStatusIcon), findsNothing);
    expect(find.byType(ImmichPeoplePage), findsOneWidget);
    await navigator.maybePop();
    await tester.pumpAndSettle();
    expect(find.byType(ImmichPeoplePage), findsNothing);
    expect(service.saved, isEmpty);
  });

  testWidgets("native matches are only suggested without a worker index", (
    tester,
  ) async {
    final native = PersonEntity("native", PersonData(name: "Alex"));
    final logs = <String>[];
    final subscription = Logger(
      "PersonGallerySuggestion",
    ).onRecord.listen((record) => logs.add(record.message));
    addTearDown(subscription.cancel);
    for (final worker in [true, false]) {
      for (final person in [native, null]) {
        logs.clear();
        final service = _Service()..worker = worker;
        addTearDown(service.dispose);
        await tester.pumpWidget(
          _host(
            PersonGallerySuggestion(
              key: UniqueKey(),
              person: person,
              people: service,
            ),
          ),
        );
        await tester.pumpAndSettle();
        // The native database is not set up here, so a lookup logs an error.
        expect(logs, [
          worker ? "No suggestions found" : "Error loading suggestion",
        ]);
      }
    }
  });
}
