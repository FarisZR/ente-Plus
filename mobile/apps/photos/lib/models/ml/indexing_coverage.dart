import "package:photos/models/ml/ml_versions.dart";

/// A null map means that model is disabled, not that every file is pending.
/// Use identical eligibility rules for queue construction and progress.
class IndexingCoverage {
  const IndexingCoverage({required this.clip, this.faces, this.pets});

  final Map<int, int> clip;
  final Map<int, int>? faces;
  final Map<int, int>? pets;

  bool needsFaces(int id) =>
      faces != null && (faces![id] ?? -1) < faceMlVersion;
  bool needsClip(int id) => (clip[id] ?? -1) < clipMlVersion;
  bool needsPets(int id) => pets != null && (pets![id] ?? -1) < petMlVersion;
  bool pending(int id) => needsClip(id) || needsFaces(id) || needsPets(id);

  Set<int> get completeIDs => {
    for (final id in clip.keys)
      if (!pending(id)) id,
  };
}
