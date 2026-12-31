import "package:ente_components/ente_components.dart";
import "package:material_ui/material_ui.dart";
import "package:photos/ui/viewer/people/person_face_widget.dart";

class FaceFilterChip extends StatelessWidget {
  final String? personId;
  final String? clusterId;
  final VoidCallback apply;
  final VoidCallback remove;
  final bool isApplied;
  final double? avatarSize;
  final Object? retryKey;
  final Widget? avatar;

  const FaceFilterChip({
    required this.personId,
    required this.clusterId,
    required this.apply,
    required this.remove,
    required this.isApplied,
    this.avatarSize,
    this.retryKey,
    this.avatar,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    return FilterChipComponent(
      avatar:
          avatar ??
          PersonFaceWidget(
            personId: personId,
            clusterID: clusterId,
            useFullFile: false,
            retryKey: retryKey,
          ),
      state: isApplied
          ? FilterChipComponentState.selected
          : FilterChipComponentState.unselected,
      onChanged: (_) => isApplied ? remove() : apply(),
      avatarSize: avatarSize,
      scaleAvatarWithText: true,
    );
  }
}
