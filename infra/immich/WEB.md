# People and scenes on the web and desktop

Sign in to your existing self-hosted Ente server from Ente Plus Photos. The browser and desktop apps connect only to Ente. Use the [trusted worker](README.md) to process photos and publish what it recognized. It needs outbound access to Ente. You don't need to expose a worker port, set a second URL in Photos, patch the Ente server or change a setting in the apps.

Once the worker publishes people, they replace the ones the desktop app found itself on every screen, and the browser gets the **People** section that Ente otherwise only has on desktop. Without a worker, both apps work like regular Ente. Accounts on Ente's hosted service never use the worker's records.

Update the worker to the same version first. Until its first pass is done, groups have no exact face positions, similar faces are not suggested and desktop searches its own index.

## People

The apps have no separate screens for the worker's people. Use Ente's own ones for names, pinning, ignoring, suggestions, adding people to photos and search. These work the same way as on [Android](ANDROID.md#people), and a change on one device appears on the others. People who were named in Ente before keep their name and details.

- **More options → Review suggestions** asks about groups that look similar to someone, but not similar enough for the worker to combine them. Answer with yes or no. **Saved choices** in the same dialog takes an answer, a merge or an automatic link back.
- Groups with fewer than ten faces are under **Show more faces**.
- To combine several people at once, Ctrl-click or Cmd-click them in the overview and choose **Merge people**. On a touch screen, long-press a person to start selecting. The one you keep supplies the name and portrait.
- To correct a false match, select photos in a person's gallery and choose **Remove from person**, or right-click a photo. The photos stay in the library.

## Automatic grouping

When the worker finds a duplicate, Photos groups an unnamed profile under another person. After you separate them in **Saved choices**, Photos won't link that profile automatically again, even if the worker suggests a different match.

Photos leaves named or ignored profiles in place. It also keeps a profile in place if you previously merged another profile into it, merged it yourself, or separated it. Automatic grouping skips people who appear in the same photo and never follows a chain of automatic suggestions. If you manually merge a group, its suggested members follow it where their photos still qualify.

## Search

Typed search uses the worker's [much larger model](RECOGNITION.md#scene-recognition). Understanding what you typed needs the text half of that model (450 MB).

- The desktop app downloads it once in the background. It uses Ente's own model until then, and while the worker knows fewer than 90% of the photos the app has indexed itself.
- A browser downloads it with the first search and keeps it. This starts once the worker has published at least one person, like everything else a browser shows from it. Later searches take one to five seconds, and other results appear right away. Phones and connections in data saver mode skip this. The [web image](../plus/README.md#verify-and-load-a-release) contains the files.

## Recognition on the desktop

The desktop app leaves the recognition of photos to the worker. If new photos have waited for more than two weeks, it assumes that the worker is gone and processes them itself. The people from the worker stay as they are until it returns, or until you remove its records.

## Sync and local storage

Ente Plus uses Ente's existing encrypted `person` records. The payload is UTF-8 JSON with `namespace` set to `ente-plus.people`, version `v` set to `1`, and `kind` set to `person` or `edit`. Only the worker initializes a missing key. Records with what the photos show and faces without a profile have the namespace `ente-plus.index`. Photos appends encrypted edits and leaves historical person records and Ente's native face groups untouched.

If you're upgrading from the earlier Plus server fork, run the worker migration before relying on your previous corrections. The new client keeps the old `immich` cache separate. It does not import it, delete it during the upgrade, or request the old entity type from your server.

The gallery checks for changes when it opens and about every five minutes while open. The desktop app also checks when its main window regains focus. An existing session can use the local index offline. Edits need a connection and take effect after the app retrieves the server's updates. The worker owns each profile. The app saves edits in separate encrypted records keyed by the worker's person ID, so a refresh of the same profile preserves your changes. Rebuilding the worker's library with new IDs can break those associations.

The app intersects matches with the current Ente library and excludes hidden, trashed and removed files. When a portrait could be from an unavailable or rejected photo, a visible photo replaces it. Like other Ente user entities, decrypted People data is cached in the app's local IndexedDB. Sign out to clear local account data on a shared device.

## Running the browser test

Follow the [web test setup](../../web/README.md#end-to-end-tests), then run the People test from `web/`.

```sh
npm run test:e2e -- --project=photos immich-people.spec.ts
```

The test uses an isolated Museum instance, a temporary account, and a few generated photos. It publishes encrypted worker records directly to exercise the browser and sync protocol. It does not measure model accuracy or require an Immich server.
