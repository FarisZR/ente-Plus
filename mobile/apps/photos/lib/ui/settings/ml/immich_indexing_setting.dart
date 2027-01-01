import "package:ente_components/ente_components.dart";
import "package:ente_components/hugeicons.dart";
import "package:ente_strings/ente_strings.dart";
import "package:material_ui/material_ui.dart";
import "package:photos/core/event_bus.dart";
import "package:photos/events/people_changed_event.dart";
import "package:photos/services/immich_people_service.dart";
import "package:photos/settings/local_settings.dart";

/// Only show the option on an account with a supported worker snapshot.
class ImmichIndexingSetting extends StatelessWidget {
  const ImmichIndexingSetting({
    super.key,
    required this.people,
    required this.settings,
    required this.onChanged,
  });

  final ImmichPeopleService people;
  final LocalSettings settings;
  final VoidCallback onChanged;

  @override
  Widget build(BuildContext context) => StreamBuilder(
    stream: Bus.instance.on<PeopleChangedEvent>(),
    builder: (context, _) => FutureBuilder<bool>(
      future: people.hasWorkerIndex(),
      builder: (context, snapshot) {
        if (snapshot.data != true) return const SizedBox.shrink();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: Spacing.sm),
            MenuComponent(
              title: context.strings.immichPauseNativeFaces,
              wrapText: true,
              leading: const HugeIcon(
                icon: HugeIcons.strokeRoundedFaceId,
                size: IconSizes.small,
              ),
              trailing: ToggleSwitchComponent.async(
                value: () => settings.pauseNativeFaces,
                onChanged: () async {
                  await settings.setPauseNativeFaces(
                    !settings.pauseNativeFaces,
                  );
                  onChanged();
                },
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(
                left: Spacing.md,
                right: Spacing.md,
                top: Spacing.sm,
              ),
              child: Text(
                context.strings.immichPauseNativeFacesDescription,
                style: TextStyles.mini.copyWith(
                  color: context.componentColors.textLight,
                ),
              ),
            ),
          ],
        );
      },
    ),
  );
}
