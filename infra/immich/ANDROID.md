# People on Android

Sign in to Ente Plus Photos with your usual self-hosted Ente endpoint. Open **Search** to check for groups from the trusted worker. The app uses your existing Ente session. It needs no Immich URL, token or model downloads.

Once the worker publishes profiles, **Search → People** shows those groups even if on-device machine learning is off. Until then, the app keeps its standard People behavior. You can keep on-device machine learning enabled for scene search.

## Find and correct people

- Tap **People** for the full list. Named people appear first, followed by unnamed groups. The search field filters names, and the main Search tab also finds named profiles.
- Tap a portrait to open the photo gallery. Use the pencil to add or change a name. The **⋮** menu includes **Clear name**.
- Tap a face in the gallery filter bar to find photos that include both people. **Only them** checks the selected profiles against other visible worker groups. Faces the worker has not grouped can still be in the photo.
- The worker may group duplicate unnamed profiles automatically. Open a combined profile and use **⋮ → Separate groups** to review and undo a match. Ente Plus remembers separations across worker refreshes while the source IDs remain the same. Naming or hiding the combined profile also applies to its linked photos.
- To combine two profiles, open the one you want to move and choose **⋮ → Merge with existing**. Choose the person whose name and portrait should remain. To undo, open the combined profile and choose **⋮ → Separate groups**.
- For a false match, open a photo's info panel, tap the pencil beside **People**, and select the incorrect portrait. You can also use **⋮ → Not this person?** in a person's gallery, or long-press photos in the gallery and use the remove-person icon. This only changes group membership. The photos stay in your library.
- To restore a match, choose **⋮ → Removed matches** in the profile or the People overview. The overview keeps this option available even after you remove the last photo from a profile.
- Use **⋮ → Ignore person** to hide a whole group. In the People overview choose **⋮ → Hidden people**, tap a portrait and confirm **Unhide**.
- The overview's **⋮ → On-device people** opens Ente's original profiles. Existing labels, clusters and scene-search data remain separate.

## Keep scene search and pause duplicate face processing

After **Search** has received a worker profile, open **Settings → Machine learning**. With **Local processing** on, enable **Pause on-device face recognition**. It is off by default and affects only this device. The switch is unavailable in local gallery mode.

This skips new Ente face detection and automatic clustering. Existing Ente profiles and face results stay in place. Features tied to the original profiles, including People widgets and smart albums, still use those profiles. Ente may download its usual model bundle, including face models.

Android can still read synced scene results and compute new ones for local search. New scene results stay on this device until another full indexer processes the photo. Ente stores faces and scenes together when uploading an index. Android never creates placeholder faces to make an upload possible.

Turn the switch off to resume native face processing. If the last worker profile is deleted and that change syncs, Ente also resumes native processing. When a photo has no remote index, the next full run can compute both parts for upload. Incomplete results that cannot be merged safely are kept locally.

## Refresh, privacy and offline access

Android checks for encrypted changes when you enter Search. Tap the refresh icon in the People overview to check immediately. Results are limited to files visible in the current account's Ente library. If a portrait may come from a hidden, removed or rejected photo, the app uses an eligible photo as the thumbnail.

After a successful sync, the local index works offline. Opening full-size photos still requires an available local copy or a network connection. Like other Ente user entities, decrypted People data is cached in the app's local database. Use Android's device lock and Ente's app lock to protect access.

Edits need a network connection. Each correction is an independent encrypted record, so a failed multi-photo edit may save some changes. Retry any remaining photos. Android, desktop and web resolve edits in server order. A worker refresh preserves edits for the same Immich person ID. Rebuilding the Immich database or regenerating person IDs can break those associations.
