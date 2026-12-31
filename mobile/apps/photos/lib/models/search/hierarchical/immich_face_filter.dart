import "package:photos/models/file/file.dart";
import "package:photos/models/immich_people.dart";
import "package:photos/models/search/hierarchical/face_filter.dart";

/// A gallery chip backed by the encrypted index, with no native cluster ID.
class ImmichFaceFilter extends FaceFilter {
  final ImmichPerson person;

  ImmichFaceFilter(
    this.person, {
    required super.faceFile,
    required super.occurrence,
  }) : super(
         personId: "immich/${person.sourceId}",
         clusterId: null,
         faceName: person.name,
         matchedUploadedIDs: person.fileIDs,
       );

  static List<ImmichFaceFilter> suggestions(
    ImmichPeople people,
    Iterable<EnteFile> files,
  ) {
    final counts = <ImmichPerson, int>{};
    final previews = <ImmichPerson, EnteFile>{};
    final seen = <int>{};
    for (final file in files) {
      final id = file.uploadedFileID;
      if (id == null || !seen.add(id)) continue;
      for (final person in people.forFile(id)) {
        counts[person] = (counts[person] ?? 0) + 1;
        previews[person] ??= file;
      }
    }
    return [
      for (final entry in counts.entries)
        ImmichFaceFilter(
          entry.key,
          faceFile: previews[entry.key],
          occurrence: entry.value,
        ),
    ];
  }
}
