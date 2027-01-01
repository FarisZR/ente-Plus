# Building and updating Ente Plus

Each release uses one Git tag, one Android APK, a signed Flatpak remote and two versioned Docker archives for the web app and private worker. The Linux app and container archives target x86-64. The APK includes 32-bit ARM, 64-bit ARM and x86-64 native libraries. Android selects the correct ABI at install time. The phone package is `io.ente.photos.plus` and the Linux app ID is `io.github.FarisZR.EntePlus`. App updates do not deploy services.

## Verify and load a release

Use the [public key](release-key.asc) from a trusted checkout. Verify the fingerprints independently on the first install.

| Release identity | Fingerprint |
| --- | --- |
| Flatpak and manifest GPG key | `C8EB DB60 9008 F563 7286 ADFF 232E 2CC8 5F7E 80B3` |
| Android certificate SHA-256 | `7682c58ca67b92e9c4d6d5dafd7e8ed172a894da759703ed88d057ecc16e40a3` |

In a directory containing the release files, run

```sh
gpg --import /path/to/ente-Plus/infra/plus/release-key.asc
gpg --verify SHA256SUMS.asc SHA256SUMS
sha256sum --check --ignore-missing SHA256SUMS
```

With Docker, GnuPG, curl and zstd installed, the helper fetches the signed manifest and verifies each archive before loading it. Run from a checkout at the version you want.

```sh
# On a trusted worker machine
infra/plus/load-images worker

# On a host serving the optional Plus web apps
infra/plus/load-images web
```

This creates local tags such as `ente-plus/web:1.3.74-plus.4` and `ente-plus/worker:1.3.74-plus.4`. The loader starts no services. Use your normal Ente configuration. The web image expects `ENTE_API_ORIGIN` to point to Museum. The [worker guide](../immich/README.md) explains the separate trusted stack. Never send private credentials to a release builder.

## Build from a clean checkout

Use the [Android build prerequisites](../../mobile/apps/photos/README.md), Flutter 3.50.3, a compatible Android SDK and NDK, JDK 21, Rust with the project's code generators and WebAssembly targets, Node 24, npm, the [desktop prerequisites](../../desktop/README.md), Docker BuildKit and Linux x86-64. For Flatpak, install Flatpak, GnuPG, AppStream with its compose subcommand, and the Flathub runtime, SDK and Electron BaseApp for 26.08.

```sh
flatpak install --user flathub org.freedesktop.Platform//26.08 \
    org.freedesktop.Sdk//26.08 org.electronjs.Electron2.BaseApp//26.08
infra/plus/create-signing-keys
infra/plus/build-android
infra/plus/build-desktop
infra/plus/build-flatpak
docker build -f web/Dockerfile -t ente-plus/web:base .
docker build -t ente-plus/web:local infra/plus/web
docker build -f infra/immich/Dockerfile -t ente-plus/worker:local .
infra/plus/package-images
infra/plus/package-setup
infra/plus/sign-release
```

The signing setup creates a local Android keystore and a GPG identity under `${XDG_DATA_HOME:-$HOME/.local/share}/ente-plus/signing`. Set `PLUS_KEYS` to use a different private directory. Protect and back up the entire directory offline. Future releases must have the same keys to update installed apps. Signing deliberately fails with an unrelated public key. If you maintain a different fork, set your own IDs and repository in [release.env](release.env) and export your own public key to `infra/plus/release-key.asc`. Set `PLUS_ANDROID_CERT_SHA256` to the certificate fingerprint of your signed APK. Keep credentials outside Git. Set `PLUS_OUT` to an absolute path to relocate `dist/plus`.

The signing script runs `infra/plus/check-android` and `infra/plus/test-setup`. It compares files inside the setup archive with the checkout before signing. Set `ANDROID_HOME` to an SDK with apksigner and aapt, and install unzip and Docker Compose.

Run Flutter tests and APK builds sequentially. Flutter regenerates the Android plugin registry differently for test and release modes. A stale incremental Kotlin cache from another version may need a clean plugin build. `PLUS_SKIP_SETUP=1` reuses installed dependencies and generated bindings only when they already match the checkout.

## Focused regression tests

From the repository root, run these checks with the corresponding development environments available. The CLI integration test uses a disposable Museum and a simulated Immich API. The [browser test](../immich/WEB.md#running-the-browser-test) covers cross-session edits. The [recognition tests](../immich/RECOGNITION.md) use the real Immich ML service.

```sh
(cd infra/immich && python3 -m unittest -q test_worker)
(cd rust && cargo test --locked -p ente-photos --lib)
(cd rust && cargo test --locked -p ente-cli --features museum,immich immich)
(cd mobile/apps/photos && flutter test --no-pub \
  test/services/people_entity_store_test.dart \
  test/models/immich_people_test.dart test/services/immich_people_service_test.dart \
  test/services/worker_people_test.dart test/rust/worker_scenes_test.dart \
  test/services/immich_indexing_test.dart \
  test/module/download/thumbnail_queue_test.dart test/services/album_photo_sort_test.dart \
  test/ui/viewer/gallery/gallery_thumbnail_demand_test.dart)
(cd web/apps/photos && npx vitest run immich scene-words people-entry gallery-sections)
```

## Updating the Ente base

Almost everything specific to Plus is in files of its own, which an update never touches. Ente's files only contain short calls into them.

| Part | Plus files | Where Ente calls them |
| --- | --- | --- |
| Web and desktop | `web/packages/new/photos/services/immich/` | `services/ml/index.ts`, `services/pull.ts`, `use-gallery-library.ts` |
| Android | `immich_people*.dart`, `worker_*.dart`, `people_entity_store.dart` | `db/ml/db.dart`, `person_service.dart`, `ml_util.dart`, `semantic_search_service.dart` |
| Engine | `rust/crates/photos/src/{immich,scenes}/` | `people.rs`, `memories/store.rs`, `rewind/`, `discover/` |
| Worker and releases | `infra/immich/`, `infra/plus/` | `rust/apps/cli` |

Ente changes quickly, so update often. We estimated the effort by moving the same changes to earlier revisions of Ente. A week apart, 3 files needed a decision, two weeks apart about 20 and a month apart more than 40. Most were in the Android app.

```sh
git remote add upstream https://github.com/ente/ente  # once
git config rerere.enabled true                        # remembers how you resolved a conflict
git fetch upstream main
git merge-tree --write-tree --name-only HEAD upstream/main  # lists conflicts, changes nothing
git merge upstream/main
```

When you resolve a conflict, take Ente's version and add the call again. The tests above check most of them. Read new code in Ente that uses people, faces or scenes, because it may need a call as well.

## Maintaining the update channels

1. [Update the Ente base](#updating-the-ente-base) in a local branch. Review migrations, update [release.env](release.env) and bump the Android build code above the previous release. Refresh the versioned download and image names in the guides. Run the tests, including the [gallery benchmark](GALLERY.md), and check sign-in on an isolated Museum.
2. Build the new Flatpak with `PLUS_FLATPAK_REPO` pointing to the existing signed OSTree `repo/` directory on a separate checkout of the `flatpak` branch. For the first release, the default is `dist/plus/repo`. Publish the repository metadata, refs, objects and summaries together on that branch. Keep existing objects available and exclude scratch directories, locks and signing material.
3. Attach only the signed APK, Flatpak bundle, `Ente-Plus.flatpakref`, Docker archives, setup archive, `SHA256SUMS`, `SHA256SUMS.asc` and the public `release-key.asc` to the corresponding GitHub release. The APK is the only Android package, so [Obtainium](https://wiki.obtainium.imranr.dev/deep_links/) can track the GitHub repository. The Flatpak reference includes the public key for the stable branch. The system package manager handles updates.
4. Test a new installation and an update from the last version. Confirm the application ID, package signature, trusted endpoint selector and version before publishing. Repository workflows inherited from upstream are unnecessary for this process.
