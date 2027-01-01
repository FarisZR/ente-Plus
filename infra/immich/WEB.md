# People in Ente Plus Photos

Sign in to your existing self-hosted Ente server from Ente Plus Photos. The browser and desktop apps connect only to Ente for People. Use the [trusted worker](README.md) to process photos and publish profiles. It needs outbound access to Ente. You don't need to expose a worker port, set a second URL in Photos, or patch the Ente server.

After the first profiles sync, open **People** and look for **Enhanced face recognition** under the heading. The browser and desktop apps show the same groups. Desktop machine learning can stay off, or you can leave it on for scene search, which still uses Ente's own model here. Without a valid enhanced profile, desktop keeps its standard People experience and the browser hides the People entry. Accounts on Ente's hosted service skip enhanced sync.

## Finding and correcting people

- Open **People** to browse the groups. Named people appear first. People without a name show only a portrait and photo count. You can sort by count or name.
- Open a profile to browse its photos. Pick additional people to see photos they share. **Only them** checks the profiles available in the index. Faces the worker has not grouped can still appear in the photo.
- Click a profile name or use its menu to add, change, or clear a name. Named people appear in global search. A photo's Info panel also links to its matching profiles.
- Set birthdays and choose who you are in the [Android app](ANDROID.md#people). They stay in place when you edit the same profile here.
- To combine two profiles, open one, choose **Merge people**, then choose the other profile to keep. To combine several, Ctrl-click or Cmd-click the profiles in the overview and choose **Merge people**. On a touch screen, long-press a profile to start selecting. The profile you keep supplies the name and portrait.
- To correct a false match, select photos in a person's gallery and choose **Remove from person**. You can also right-click a photo. The originals stay in the library.
- To hide an entire profile from People and search, choose **Ignore**. Use **People changes** in the overview to show an ignored profile, undo a merge, or restore a removed match. The button appears when there is a correction you can undo.

## Automatic grouping

When the worker suggests a duplicate, Photos can group an unnamed profile under another person. To separate them, open **People changes** and choose **Undo merge** beside the duplicate's portrait. The split syncs to your other devices. Photos won't automatically move that profile under another person again, even if the worker suggests a different match.

Photos leaves named or ignored profiles in place. It also keeps a profile in place if you previously merged another profile into it, merged it yourself, or separated it. Automatic grouping skips people who appear in the same photo and never follows a chain of automatic suggestions. If you manually merge a group, its suggested members follow it where their photos still qualify.

## Sync and local storage

Ente Plus uses Ente's existing encrypted `person` records. The payload is UTF-8 JSON with `namespace` set to `ente-plus.people`, version `v` set to `1`, and `kind` set to `person` or `edit`. Only the worker initializes a missing key. Photos appends encrypted edits and leaves historical person records and Ente's native face groups untouched.

If you're upgrading from the earlier Plus server fork, run the worker migration before relying on your previous corrections. The new client keeps the old `immich` cache separate. It does not import it, delete it during the upgrade, or request the old entity type from your server.

The gallery checks for changes when it opens and about every five minutes while open. The desktop app also checks when its main window regains focus. An existing session can use the local index offline. Edits need a connection and take effect after the app retrieves the server's updates. The worker owns each profile. The app saves edits in separate encrypted records keyed by the worker's person ID, so a refresh of the same profile preserves your changes. Rebuilding the worker's library with new IDs can break those associations.

The app intersects matches with the current Ente library and excludes hidden, trashed and removed files. When a portrait could be from an unavailable or rejected photo, a visible photo replaces it. Like other Ente user entities, decrypted People data is cached in the app's local IndexedDB. Sign out to clear local account data on a shared device.

## Running the browser test

Follow the [web test setup](../../web/README.md#end-to-end-tests), then run the People test from `web/`.

```sh
npm run test:e2e -- --project=photos immich-people.spec.ts
```

The test uses an isolated Museum instance, a temporary account, and three generated photos. It publishes encrypted worker records directly to exercise the browser and sync protocol. It does not measure model accuracy or require an Immich server.
