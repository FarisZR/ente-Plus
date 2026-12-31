# Android gallery scrolling

The [scroll benchmark](../../mobile/apps/photos/integration_test/gallery_scroll_benchmark.dart) exercises the Photos gallery with 50,000 entries grouped by day. It needs no account, media permissions, or network connection. It uses in-memory preferences and a private temporary directory.

## What changed on Android

The Plus build recorded **30.5 frames per second** across nine gallery scrolls on the test emulator, up from **28.0** with the original thumbnail code. That was a 9.0% increase in this comparison. The largest gain was on the return trip through previously viewed photos. On the first pass from disk the raster p95 increased from 44.1 to 49.1 ms, and the warm pass had a higher UI p95.

The emulator still missed the 60 Hz frame budget on 974 of 1,112 Plus raster frames. Even a grid of solid colors averaged only 36 frames per second on this device. The shared-image control varied by about 6% between builds. With three pairs, some of the measured difference could come from host load. A physical phone test is needed to assess how the gallery feels in daily use.

## Running the benchmark

Start from an initialized mobile workspace with Flutter dependencies and Photos Rust bindings generated. On a physical Android test device, run the following command from `mobile/apps/photos`.

```sh
flutter run --no-pub --profile --flavor independent -t integration_test/gallery_scroll_benchmark.dart
```

For a disposable x86-64 Android emulator, build the test APK with the Plus flavor. This build shares the app ID of Ente Plus, so use a separate emulator from your regular installation.

```sh
flutter build apk --no-pub --profile --flavor plus --target-platform android-x64 \
  -t integration_test/gallery_scroll_benchmark.dart
```

Open the benchmark APK and collect the `GALLERY_BENCH` lines from the Flutter logs through `GALLERY_BENCH complete`. Each launch starts fresh. A completed run includes five measurements.

| Pass | What the app scrolls |
| --- | --- |
| `disk` | Down the production gallery, reading separate JPEG files from the thumbnail cache |
| `return` | Back to the top of the same gallery |
| `warm` | Down through those entries again |
| `color` | A plain Flutter grid of solid tiles |
| `shared-image` | A plain Flutter grid reusing one in-memory JPEG across every tile |

Each pass scrolls 12,000 logical pixels in four seconds, using a constant speed and four columns. The gallery has 2,000 separate cached copies of one test JPEG, enough to cover the measured distance. Different cache paths exercise thumbnail I/O, decoding and texture upload. The two plain grids help estimate how much rendering time the device needs even without gallery features.

## Reading the results

Flutter reports frame timings in batches. The harness waits another 1.25 seconds after each animation for late timing callbacks and thumbnail loading. Frame counts can include settling frames. The counts of loaded and mounted thumbnails are end-of-pass checks and include offscreen cache rows. They do not measure how many placeholders appeared during the scroll.

The per-frame budget depends on the display refresh rate. At 60 Hz each of the UI and raster threads has about 16.7 ms. The two stages can overlap. Their durations should be examined separately. A slow raster frame can cause visible stutter even when the UI thread finishes on time.

The workload measures cached gallery scrolling. A real collection will vary in dimensions, formats and thumbnail availability. Network latency, decrypting remote thumbnails, device photo indexing, opening full-resolution photos and phone thermals require separate tests.

## Comparing thumbnail implementations

The comparison uses Flutter 3.50.3 in profile mode on one Android 16 x86-64 emulator with a 1080 × 2400 display at 60 Hz. Both packages use the same test data, scroll distances, Flutter engine and Android libraries. Their only differing APK entries are the compiled Dart application (`libapp.so`) and signing metadata.

Build A uses the original thumbnail path from [Ente d7115b1](https://github.com/ente-io/ente/commit/d7115b1ee4e7a98908d029923ed864e3328ae2b9). To prepare A, take a separate copy of the fork’s Photos Dart package and replace the following files with their versions from that revision. Keep the same benchmark entry point and dependency resolution. Build B uses the Plus thumbnail path.

```text
lib/core/constants.dart
lib/core/cache/thumbnail_in_memory_cache.dart
lib/module/download/thumbnail.dart
lib/ui/viewer/file/thumbnail_widget.dart
lib/ui/viewer/gallery/component/gallery_file_widget.dart
lib/ui/home/memories/full_screen_memory.dart
lib/ui/rewind/widgets/rewind_photo.dart
lib/ui/viewer/file/zoomable_image.dart
```

This comparison isolates the thumbnail changes. It does not measure an entire stock release against an entire fork release. The emulator uses Impeller with OpenGL ES, and its rendering times vary substantially under host load. For a useful comparison, alternate A and B on one device, pause builds and screen capture, and record all five passes for each fresh process.

## Measurements

We paused heavy builds and ran A1, B1, A2, B2, A3 and B3 on the same emulator. Each launch used a fresh app process. The gallery rendered more frames with Plus in all three pairs (321 to 342, 354 to 378, and 346 to 392). The two builds completed all 459 mounted thumbnail checks apiece after settling. The timings exclude setup and gallery initialization.

The gallery rows combine disk, return and warm passes. The rate divides the count of frame timings by the sum of the measured animation durations (36.423 s for A, 36.408 s for B). The p95 columns give the median of the individual pass p95 values, nine per build for the gallery and three per build for each separate pass. Over-budget columns count frames exceeding 16.7 ms on the indicated thread. See the [per-launch measurements](gallery-scroll.csv) for the individual counts and times.

| Build and pass | Frames | Approx. frames/s | UI p95 | Raster p95 | UI over budget | Raster over budget |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| A gallery | 1021 | 28.0 | 6.1 ms | 50.6 ms | 8 | 1021 |
| B gallery | 1112 | 30.5 | 5.4 ms | 48.3 ms | 7 | 974 |
| A disk | 351 | 28.9 | 6.1 ms | 44.1 ms | 6 | 351 |
| B disk | 363 | 29.9 | 5.7 ms | 49.1 ms | 6 | 320 |
| A return | 331 | 27.2 | 7.2 ms | 51.3 ms | 2 | 331 |
| B return | 380 | 31.3 | 4.5 ms | 46.2 ms | 0 | 328 |
| A warm | 339 | 27.9 | 5.5 ms | 50.6 ms | 0 | 339 |
| B warm | 369 | 30.4 | 7.8 ms | 48.3 ms | 1 | 326 |
| A plain color | 435 | 35.9 | 1.1 ms | 45.7 ms | 0 | 278 |
| B plain color | 435 | 36.0 | 1.1 ms | 44.2 ms | 0 | 271 |
| A shared image | 368 | 30.3 | 3.3 ms | 50.1 ms | 0 | 332 |
| B shared image | 390 | 32.1 | 3.4 ms | 44.9 ms | 0 | 342 |
