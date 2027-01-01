# People and scenes on Android

Sign in to Ente Plus Photos with your usual self-hosted Ente endpoint. Open **Search**. Android uses your Ente session and talks only to Ente for enhanced face recognition. The trusted worker makes outbound connections to Ente and can stay on a private network. You do not need a public worker address, a second login or a custom Ente server.

Once the worker publishes profiles, they replace the people this device found on every screen of the app. Until then, the app keeps its standard behavior. This integration is disabled for hosted Ente accounts and in local gallery mode.

## Upgrading from v1.3.74-plus.1

The new client leaves the earlier Plus cache untouched during upgrade. It reads profiles and corrections that the worker or migration tool publishes through stock Ente. If you have existing profiles, complete the migration before retiring the old deployment. Open **Search** after migration to fetch the new index. Signing out clears account data on this device, including the old cache.

## Update the worker first

Version 1.3.74-plus.4 of the app needs the worker of the same version. The worker's first pass reads the whole library again to publish where each face is and what each photo shows. Until it is done, people are missing from memories and search keeps using this device's own results.

## People

The app has no separate screens for the worker's people. Use Ente's own ones for names, birthdays, covers, pinning, merging, ignoring, "This is me!", smart albums, widgets and Memory Lane. Each change becomes an encrypted record that the worker never overwrites.

Ente's question whether two groups show the same person works too. The app asks it about groups that look similar, but not similar enough for the worker to combine them.

If you already named someone in Ente, the app keeps their name, birthday and other details. It matches people by a unique name, or by their photos when nearly all of them agree.

## Search, Discover, memories and similar photos

The worker also describes each photo with [a much larger model](RECOGNITION.md#scene-recognition) than the one which runs on a phone. Once it knows at least 90% of the photos that this device knows, the app uses its results for typed search, Discover, memories, Rewind and similar photos. If the worker stops publishing them, the app returns to its own results.

Typed search needs the text half of that model. The app downloads it once over Wi-Fi (450 MB) and uses Ente's own model until then. A search takes longer than before, because this model is larger.

Keep machine learning on for your Ente account. Without it, only simple memories such as "On this day" remain.

## Pause recognition on this device

**Settings → Machine learning → Pause recognition on this device** is on by default while **Local processing** is on. This device then skips the work which the worker does already. New photos show up in search after the worker has seen them. Pets are still recognized on this device.

You don't need to change anything if your worker stops running for good. Once new photos have waited for more than two weeks, the app processes them itself, so search and memories stay complete. People stay as the worker last published them. Turn the switch off to have this device process all photos anyway. It affects only this device.

## Refresh, privacy and offline access

Android checks for encrypted changes when you enter Search. Results are limited to files visible in the current account's Ente library. If a portrait may come from a hidden, removed or rejected photo, the app uses an eligible photo as the thumbnail.

After a successful sync, the local index works offline. Opening full-size photos still requires an available local copy or a network connection. Like other Ente user entities, decrypted People data is cached in the app's local database. Use Android's device lock and Ente's app lock to protect access.

Edits need a network connection. Each correction is an independent encrypted record, so a failed multi-photo edit may save some changes. Retry any remaining photos. Android, desktop and web resolve edits in server order. A worker refresh preserves edits for the same person ID. Rebuilding the worker database or regenerating person IDs can break those associations.

## Compatibility

Enhanced profiles and edits use Ente’s existing `person` user entity. The app recognizes only encrypted UTF-8 JSON with `namespace` set to `ente-plus.people`, version `v` set to `1`, and `kind` set to `person` or `edit`. The app writes a fresh encrypted edit for each correction. Original Ente profiles use a separate `cgroup` index. The app leaves historical unmarked records alone.

Android saves each page and its sync position together. It checks the last timestamp again on later syncs, including when several changes share that timestamp. On older servers a timestamp shared by 5,000 or more changes may exceed the server’s page limit. In that case Android keeps the previous sync position and cached results so it can retry safely.
