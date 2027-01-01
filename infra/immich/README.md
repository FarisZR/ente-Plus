# Private People worker

This is an optional additional Ente Photos client for **one account on one trusted host**. Museum continues to store encrypted photos. A signed-in CLI opens eligible originals in memory and writes oriented JPEG previews (up to 1600 px, quality 90) to a dedicated Immich external library. Immich detects faces, computes embeddings and assigns people. The worker sends encrypted group IDs, names, file IDs, face positions, suggested links, small face crops and a numeric description of each photo back through Ente. The apps never need a route or API key to Immich.

**The worker can read your photos.** The private volumes include the Ente session and local vault key, previews, derived thumbnails, the face database and its backups. The worker is inside your trust boundary. Keep this stack and its backups on encrypted, access-controlled storage. Do not mount an existing Immich instance, publish its ports or put worker credentials in Git. Mounting the same private data into a second host extends that trust to the second host.

## Server and client compatibility

Use your existing self-hosted Ente server. No Museum image, database migration, public worker address or inbound port is required. The worker uses Museum's encrypted `person` user entities, including `/user-entity/key/ensure`, the ordered entity diff and conditional updates. Use Ente Plus `1.3.74-plus.3` or later on devices that should show these groups. The optional Plus web image is a browser client. Running it does not change the API server.

Modern Ente stores its People data in `cgroup`. Plus leaves those profiles and all unmarked historical `person` records untouched. Plus only processes its own authenticated records with `namespace` set to `ente-plus.people` and version `v` set to `1`. The worker writes profiles and the apps append independent corrections. Standard clients can still browse photos and albums, but they do not display the enhanced index. Native names and edits do not automatically transfer between indexes.

Ente marks `person` as deprecated. Test future server upgrades with a separate account and keep [the encrypted backup](#backup-and-recovery) before upgrading. An incompatible server may prevent fresh sync. The archive keeps your data available to a future importer. A converter for ordinary Ente clients is outside this release.

## Start a dedicated worker

On a trusted Linux x86-64 machine, download the [small setup archive](https://github.com/FarisZR/ente-Plus/releases/latest/download/Ente-Plus-1.3.74-plus.3-setup.tar.gz) or check out the matching release. [Verify the archive](../plus/README.md#verify-and-load-a-release) before extracting it. Install Docker with Compose v2 or newer, Python 3, Bash, GnuPG, curl and zstd. Keep the Museum API and object download URLs reachable from containers. A loopback address inside a container refers to that container. Use HTTPS for a remote Museum. The worker only needs outbound access. The Compose file publishes no ports.

1. With the Photos account you want to index, enable machine learning in Ente. The worker checks account consent before reading previews and again before publication. Disabling consent stops new passes. It does not erase existing data.
2. From the extracted directory or repository root, load the worker image from the signed release. Replace the example URL with your Museum API origin.

   ```sh
   infra/plus/load-images worker
   cd infra/immich
   ./configure https://api.example.org
   docker compose config --quiet
   ```

3. Check `.env`. The helper creates it with private permissions, a random database password and the matching image tag. It refuses to overwrite an existing file. For a build from a full source checkout, skip `load-images`, add `--source-build` to `./configure` and run `docker compose build worker`. You can also create `.env` manually from [the template](.env.example). The default preview location is a private Docker volume. A custom `LIBRARY_PATH` must be a new empty directory owned by the worker.
4. Sign in interactively. Confirm the endpoint before entering the account password or second factor.

   ```sh
   docker compose run --rm worker setup
   docker compose --profile worker up -d
   docker compose logs -f worker
   ```

The first run initializes a **fresh** Immich administrator, external library, scoped API key and local Ente vault. A one-shot container prepares a restricted PostgreSQL login that can only read faces and photo descriptions from this stack's private Immich database. The worker has no credentials for Museum's database. Re-running setup signs the client in again. Changing the account requires separate volumes and a separate Compose project. Never share a library between accounts.

For a one-time or overnight pass, leave the polling worker stopped and run `docker compose run --rm worker sync`. Run the same command after Immich finishes to publish the index. Use `docker compose run --rm worker sync --retry-skipped` after correcting a bad file. After an upgrade that can read more formats, the worker retries earlier skips by itself. The normal polling worker takes care of both steps and resumes interrupted imports.

## What to expect

- The first pass prioritizes recently taken photos. It downloads photos, the still component of Live Photos and the thumbnails of videos, including those in albums others shared with you. It skips hidden photos, hidden albums and trash. For files over 128 MiB it uses only the thumbnail, and it skips images with no readable picture at all. A visible photo that is also in a hidden album is excluded. An archived photo is still eligible. The worker never edits, moves or deletes an Ente original.
- For RAW photos, the worker uses the picture the camera stored inside the file. If there is none, or it is small, it uses Ente's own thumbnail when that is larger. Photoshop files and other unreadable images also use the thumbnail. Thumbnails have less detail, so small or distant faces in those photos can be missed.
- After an upload or removal the worker requests a scan and waits for Immich. The first run downloads the selected models. No model weights ship with Ente Plus. Immich's OCR is disabled here.
- Immich describes what each photo shows after it found the faces. This takes about 7 CPU seconds per photo, so 20,000 photos take about 20 hours with the default of two CPUs. The worker publishes finished photos along the way. Set `SCENES=off` in `.env` to leave this to your phone.
- Logs report counts. `added` and `removed` describe local previews. `remaining` is the next batch. `waitingForImmich` and `pendingJobs` indicate background work. `people: null` means the previous index is retained. `suggestedMerges` counts reversible links before any user corrections. Repeated idle passes should report zero changes.
- The worker writes a separate encrypted record for each Immich person. Edits are independent encrypted records. Corrections persist across rescans as long as the original Immich IDs survive. The apps remove deleted, hidden and rejected matches from their displays. They can still show offline records decrypted during an earlier session.
- A strong match can combine an unnamed fragment with an established group. The second pass compares only normalized group centers, requires three photos in the destination and rejects ambiguity and overlapping photos. It does not rewrite Immich assignments. Undo the merge in any Plus client to retain a split. See [recognition tests](RECOGNITION.md) for thresholds, model comparisons and limitations.
- **Removal is asynchronous.** The worker removes an ineligible preview on the next successful reconciliation. Immich's derived files, database records and backups can persist after that. Do not rely on hiding an image or revoking consent to purge this machine.

Use [Android Search → People](ANDROID.md) or [desktop and web People](WEB.md). Every screen of the Android app uses the worker's results, and the app pauses the same work on the phone.

## Resources and maintenance

The default configuration uses the Immich v4.0.1 CPU service and `antelopev2`. It limits ML to two CPUs and 4 GiB and the Ente worker to two CPUs and 2 GiB. The scene model needs 5 GB of disk space. Immich Server, PostgreSQL, Valkey and the OS need additional resources. Allow space for previews, Immich derivatives, database backups and model caches. Measure with `docker compose stats` and `docker system df -v` on your own test library before importing a large account. Use `WORKER_JOBS=1` for lower peak memory. `WORKER_BATCH_SIZE` defaults to 1000 and idle `SYNC_SECONDS` to 300. The polling container checks available space on the state and preview filesystems before each batch. It budgets 4 MiB per photo and pauses downloads near a 5 GiB free-space reserve, while still reconciling removals. The estimate cannot limit already queued derivatives, backups or other volumes. Monitor those separately. Set `WORKER_MIN_FREE_GIB` to change this threshold or use zero to disable the check.

Only the initial setup reads `FACE_MODEL`. Avoid changing model families or forcing reclustering in an established library because embeddings and group IDs can change.

Use `docker compose --profile worker stop` to pause all processing, including queued jobs. Use `docker compose --profile worker down` to remove containers while retaining volumes. To retire a worker, revoke its session in Ente, stop all services, and securely remove or retain all state and backups under your storage policy. Restoring one volume alone can break the account binding. Preserve the volume set, `.env` and any private bind mount together.

For upgrades, load the worker image before changing `WORKER_IMAGE`. Test with a separate account and stack first. The reader view targets the pinned Immich schema. Keep the Compose file, worker and Immich versions together. If `prepare-reader` fails, inspect its logs and verify the image versions. If jobs fail or a model cannot be downloaded, inspect `docker compose logs immich-machine-learning immich-server`. A partial scan leaves the previous profiles intact. Never reset a working face database to fix a login failure.

## Backup and recovery

Back up the complete private volume set and configuration, including the original face database and library marker. A new face database can assign different person IDs. The portable copy contains the Plus profiles, small portraits, file associations and ordered edits. It excludes original photos, native Ente profiles and the recognition engine's embeddings. It requires the same Ente account and master key to decrypt.

On successful sync the worker keeps an account-encrypted copy of the last nonempty index in `/library/.people-backup`. A failed read leaves the previous copy intact. Copy it to protected storage independently of the worker volumes, including before upgrading the server. Use a new destination name each time. Run these commands from `infra/immich`.

```sh
docker compose cp worker:/library/.people-backup ./people-before-upgrade.backup
```

For a fresh export from Museum while the API is still available, use the signed-in worker. The destination must be a new file. Export and restore require machine learning consent.

```sh
docker compose exec worker python3 /usr/local/bin/worker.py export /state/people-manual.backup
docker compose cp worker:/state/people-manual.backup ./people-manual.backup
```

Restore only when you need to recover the Plus index. Stop the polling worker and avoid editing People on other devices during a restore. The same account must already be signed in. The example uses a backup you previously copied out. Mount the backup read-only from the current directory.

```sh
docker compose stop worker
docker compose run --rm -v "$PWD/people-manual.backup:/tmp/people.backup:ro" worker restore /tmp/people.backup
docker compose --profile worker up -d
```

Restore appends to an empty Plus index or resumes an exact matching prefix after interruption. It refuses to overwrite a different history. If the server can no longer store `person` records, keep the archive and volumes for migration to a supported format. Do not initialize a new library to replace a lost worker.

### Upgrading from the optional Plus .1 server patch

Skip this section if you have always used stock Museum. If you have published Plus .1 profiles, stop the old polling worker and pause edits while the old patched server is still available. Keep all volumes and your original database password. Load the new worker image and point `WORKER_IMAGE` at `ente-plus/worker:1.3.74-plus.3`. Use the same signed-in worker state and library to export the earlier encrypted stream, then restore it to the new format before starting the new worker.

```sh
docker compose run --rm worker export /state/people-legacy.backup --legacy-library /library
docker compose run --rm worker restore /state/people-legacy.backup
docker compose --profile worker up -d
docker compose cp worker:/state/people-legacy.backup ./people-legacy.backup
```

Verify the groups and your corrections in the updated apps. The legacy stream remains intact. Only the explicit legacy export reads it. Switching a server image does not reverse database migrations.
