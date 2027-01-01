import "package:flutter_test/flutter_test.dart";
import "package:material_ui/material_ui.dart";
import "package:photos/models/file/extensions/file_props.dart";
import "package:photos/models/file/file.dart";
import "package:photos/models/file/file_type.dart";
import "package:photos/ui/viewer/file/file_icons_widget.dart";

void main() {
  testWidgets("RAW label sits in the top left of a small tile", (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(textScaler: TextScaler.linear(3)),
          child: Align(
            alignment: Alignment.topLeft,
            child: SizedBox.square(dimension: 60, child: RawOverlayLabel()),
          ),
        ),
      ),
    );
    final label = tester.getRect(find.text("RAW"));
    expect(label.left, lessThan(12));
    expect(label.top, lessThan(12));
    expect(label.right, lessThan(40));
    expect(label.bottom, lessThan(30));
  });

  test("only RAW photos are labelled", () {
    EnteFile file(String title, FileType type) => EnteFile()
      ..title = title
      ..fileType = type;
    expect(
      file("PXL_1.RAW-02.ORIGINAL.dng", FileType.image).isRawImage,
      isTrue,
    );
    expect(file("DSC1.ARW", FileType.image).isRawImage, isTrue);
    expect(file("PXL_1.RAW-01.COVER.jpg", FileType.image).isRawImage, isFalse);
    expect(file("clip.raw", FileType.video).isRawImage, isFalse);
  });
}
