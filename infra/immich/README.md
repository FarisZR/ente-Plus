# Private People worker

This is an optional additional Ente Photos client for **one account on one trusted host**. Museum continues to store encrypted photos. A signed-in CLI opens eligible originals in memory and writes oriented JPEG previews (up to 1600 px, quality 90) to a dedicated Immich external library. Immich detects faces, computes embeddings and assigns people. The worker sends encrypted group IDs, names, file IDs, suggested links and small face crops back through Ente. The apps never need a route or API key to Immich.

**The worker can read your photos.** The private volumes include the Ente session and local vault key, previews, derived thumbnails, the face database and its backups. The worker is inside your trust boundary. Keep this stack and its backups on encrypted, access-controlled storage. Do not mount an existing Immich instance, publish its ports or put worker credentials in Git. Mounting the same private data into a second host extends that trust to the second host.

## Server prerequisite

On a disposable copy of your Ente deployment, test Museum and the web app from the same Ente Plus release. Keep your existing service configuration and endpoint URLs. The Plus change admits one additional encrypted user entity called `immich`. It uses the existing key and diff APIs. The feature adds no Ente tables. A newer upstream Museum may still bring **unrelated database migrations**. Back up the database, keys, configuration and photo storage and verify a restore before a real upgrade. For a pinned older server, inspect the [small Museum change](https://github.com/FarisZR/ente-Plus/commit/38b8a15bad) and verify that the pinned version supports key creation via `/user-entity/key/ensure`, ordered diffs and conditional updates.

You can install the Android and desktop clients before this upgrade. They use Ente's standard People view until the new records exist. No native profiles, names or embeddings are imported or overwritten.

### Review the server change offline

The base for `v1.3.74-plus.1` is [upstream d7115b1](https://github.com/ente/ente/commit/d7115b1ee4e7a98908d029923ed864e3328ae2b9). In the full Git checkout, set `CURRENT` to the exact source tag or commit of the Museum image you already run. The following commands only read Git history.

```sh
target=v1.3.74-plus.1
git diff --stat d7115b1ee4e7a98908d029923ed864e3328ae2b9 "$target" -- server/
git diff --stat "${CURRENT:?Set CURRENT to the installed Museum revision}" "$target" -- server/
git diff --name-status "$CURRENT" "$target" -- server/migrations/
```

The first comparison isolates the two Plus files. The others include all upstream differences since your version. Verify that both revisions exist locally and review the migration SQL. An empty diff alone cannot confirm the state of a running database.

Use separate database, object storage, credentials, endpoints and volumes for testing. Disable outgoing notifications and scheduled work on a restored copy. Check ordinary uploads, downloads and deletion on a test account, then check People. Stop the test worker and confirm other clients can still read new photos. Keep an independent restore point for the original system. Reverting the image alone cannot undo a database migration.

## Start a dedicated worker

On a trusted Linux x86-64 machine, download the [small setup archive](https://github.com/FarisZR/ente-Plus/releases/latest/download/Ente-Plus-1.3.74-plus.1-setup.tar.gz) or check out the matching release. [Verify the archive](../plus/README.md#verify-and-load-a-release) before extracting it. Install Docker with Compose v2 or newer, Python 3, Bash, GnuPG, curl and zstd. Keep the Museum API and object download URLs reachable from containers. A loopback address inside a container refers to that container. Use HTTPS for a remote Museum. The worker only needs outbound access. The Compose file publishes no ports.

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

The first run initializes a **fresh** Immich administrator, external library, scoped API key and local Ente vault. A one-shot container prepares a restricted PostgreSQL login that can read group averages from a view in this stack's private Immich database. The worker has no credentials for Museum's database. Re-running setup signs the client in again. Changing the account requires separate volumes and a separate Compose project. Never share a library between accounts.

For a one-time or overnight pass, leave the polling worker stopped and run `docker compose run --rm worker sync`. Run the same command after Immich finishes to publish the index. Use `docker compose run --rm worker sync --retry-skipped` after correcting a bad input or upgrading the decoder. The normal polling worker takes care of both steps and resumes interrupted imports.

## What to expect

- The first pass prioritizes recently taken photos. It downloads owned photos and the still component of Live Photos, skipping hidden photos, hidden albums, incoming shares, trash, videos, corrupt or unsupported formats, and files over 128 MiB. A visible photo that is also in a hidden album is excluded. An archived photo is still eligible. The worker never edits, moves or deletes an Ente original.
- After an upload or removal the worker requests a scan and waits for Immich. The first run downloads the selected models. No model weights ship with Ente Plus. Immich's own scene indexing and OCR are disabled here. Ente scene search is independent.
- Logs report counts. `added` and `removed` describe local previews. `remaining` is the next batch. `waitingForImmich` and `pendingJobs` indicate background work. `people: null` means the previous index is retained. `suggestedMerges` counts reversible links before any user corrections. Repeated idle passes should report zero changes.
- The worker writes a separate encrypted record for each Immich person. Edits are independent encrypted records. Corrections persist across rescans as long as the original Immich IDs survive. The apps remove deleted, hidden and rejected matches from their displays. They can still show offline records decrypted during an earlier session.
- A strong match can combine an unnamed fragment with an established group. The second pass compares only normalized group centers, requires three photos in the destination and rejects ambiguity and overlapping photos. It does not rewrite Immich assignments. Undo the merge in any Plus client to retain a split. See [recognition tests](RECOGNITION.md) for thresholds, model comparisons and limitations.
- **Removal is asynchronous.** The worker removes an ineligible preview on the next successful reconciliation. Immich's derived files, database records and backups can persist after that. Do not rely on hiding an image or revoking consent to purge this machine.

Use [Android Search → People](ANDROID.md) or [desktop and web People](WEB.md). Android can pause duplicate on-device face recognition after it detects a worker profile. That option is off by default. Existing native labels remain separate and native-only features such as some widgets still use them.

## Resources and maintenance

The default configuration uses the Immich v4.0.1 CPU service and `antelopev2`. It limits ML to two CPUs and 3 GiB and the Ente worker to two CPUs and 2 GiB. Immich Server, PostgreSQL, Valkey and the OS need additional resources. Allow space for previews, Immich derivatives, database backups and model caches. Measure with `docker compose stats` and `docker system df -v` on your own test library before importing a large account. Use `WORKER_JOBS=1` for lower peak memory. `WORKER_BATCH_SIZE` defaults to 1000 and idle `SYNC_SECONDS` to 300. The polling container checks available space on the state and preview filesystems before each batch. It budgets 4 MiB per photo and pauses downloads near a 5 GiB free-space reserve, while still reconciling removals. The estimate cannot limit already queued derivatives, backups or other volumes. Monitor those separately. Set `WORKER_MIN_FREE_GIB` to change this threshold or use zero to disable the check.

Only the initial setup reads `FACE_MODEL`. Avoid changing model families or forcing reclustering in an established library because embeddings and group IDs can change.

Use `docker compose --profile worker stop` to pause all processing, including queued jobs. Use `docker compose --profile worker down` to remove containers while retaining volumes. To retire a worker, revoke its session in Ente, stop all services, and securely remove or retain all state and backups under your storage policy. Restoring one volume alone can break the account binding. Preserve the volume set, `.env` and any private bind mount together.

For upgrades, load the release images before changing `WORKER_IMAGE`. Test with a separate account and stack first. The reader view targets the pinned Immich schema. Keep the Compose file, worker and Immich versions together. If `prepare-reader` fails, inspect its logs and verify the image versions. If jobs fail or a model cannot be downloaded, inspect `docker compose logs immich-machine-learning immich-server`. A partial scan leaves the previous profiles intact. Never reset a working face database to fix a login failure.
