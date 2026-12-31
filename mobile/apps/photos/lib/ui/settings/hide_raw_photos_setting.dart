import "package:ente_components/ente_components.dart";
import "package:ente_strings/ente_strings.dart";
import "package:material_ui/material_ui.dart";
import "package:photos/core/event_bus.dart";
import "package:photos/events/gallery_layout_changed_event.dart";
import "package:photos/service_locator.dart";

class HideRawPhotosSetting extends StatelessWidget {
  const HideRawPhotosSetting({super.key});

  @override
  Widget build(BuildContext context) {
    return SettingsItem(
      title: context.strings.hideRawPhotos,
      showChevron: false,
      trailing: ToggleSwitchComponent.async(
        value: () => localSettings.hideRawPhotos,
        onChanged: () async {
          final nextValue = !localSettings.hideRawPhotos;
          await localSettings.setHideRawPhotos(nextValue);
          Bus.instance.fire(RawVisibilityChangedEvent());
        },
      ),
    );
  }
}
