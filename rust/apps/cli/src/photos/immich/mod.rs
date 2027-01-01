mod client;
mod preview;
mod raw;
mod reader;

use std::{
    collections::{BTreeMap, HashSet},
    fs::{self, File},
    io::Write,
    path::{Path, PathBuf},
};

use anyhow::{Context, Result, ensure};
use ente_core::Session;
use ente_photos::{
    collections::{Collection, Kind as AlbumKind, Visibility},
    files::{self, Kind},
    immich::{Catalog, Changes, Index},
    ml_consent,
    scenes::MODEL,
};
use futures_util::{StreamExt, stream};
use serde::{Deserialize, Serialize};
use tempfile::NamedTempFile;
use uuid::Uuid;

use crate::{
    args::{EnhancedPeopleCommand, ImmichArgs, Options},
    output,
};

use super::replica::Replica;
use client::Immich;

#[derive(Deserialize, Serialize)]
struct Binding {
    origin: String,
    user_id: i64,
    library: Uuid,
    namespace: Uuid,
}

pub(super) fn require_self_hosted(origin: &str) -> Result<()> {
    let url = url::Url::parse(origin)?;
    let host = url
        .host_str()
        .context("missing Ente host")?
        .trim_end_matches('.');
    ensure!(
        !matches!(host, "api.ente.io" | "api.ente.com"),
        "Enhanced People requires a self-hosted Ente account"
    );
    Ok(())
}

pub(super) async fn transfer(
    command: EnhancedPeopleCommand,
    origin: &str,
    session: &Session,
    options: &Options,
) -> Result<()> {
    ensure!(
        ml_consent::granted(session).await?,
        "enable machine learning in Ente Photos before accessing Enhanced People"
    );
    match command {
        EnhancedPeopleCommand::Export {
            file,
            legacy_library,
        } => {
            let namespace = if let Some(root) = legacy_library {
                let binding: Binding =
                    serde_json::from_slice(&fs::read(root.join(".ente-people.json"))?)?;
                ensure!(
                    binding.origin == origin && binding.user_id == session.user_id,
                    "the legacy library belongs to another account or server"
                );
                Some(binding.namespace.to_string())
            } else {
                None
            };
            let backup = ente_photos::immich::export(session, namespace.as_deref()).await?;
            let parent = file
                .parent()
                .filter(|p| !p.as_os_str().is_empty())
                .unwrap_or(Path::new("."));
            let mut temp = NamedTempFile::new_in(parent)?;
            temp.write_all(&backup.bytes)?;
            temp.as_file_mut().sync_data()?;
            temp.persist_noclobber(&file)
                .context("save People backup to a new file")?;
            output::action(
                options.json,
                &serde_json::json!({"profiles":backup.profiles,"edits":backup.edits}),
                &format!(
                    "Saved {} profiles and {} corrections in an encrypted backup",
                    backup.profiles, backup.edits
                ),
            )
        }
        EnhancedPeopleCommand::Restore { file } => {
            let count = ente_photos::immich::restore(session, &fs::read(file)?).await?;
            output::action(
                options.json,
                &serde_json::json!({"added":count}),
                &format!("Restored {count} Enhanced People records"),
            )
        }
    }
}

struct Library {
    _lock: File,
    directory: PathBuf,
    namespace: Uuid,
    dirty: PathBuf,
    decoded: PathBuf,
}

/// What the current decoder has already handled. Earlier releases skipped RAW
/// files or used their tiny icon, and kept only a list of skipped files under
/// another name. Starting fresh gives both another try, without removing the
/// existing previews or the people found in them.
#[derive(Default, Deserialize, Serialize)]
struct Decoded {
    skipped: HashSet<i64>,
    raw: HashSet<i64>,
}

fn save(path: &Path, contents: &[u8]) -> Result<()> {
    let dir = path.parent().context("missing parent directory")?;
    let mut temp = NamedTempFile::new_in(dir)?;
    temp.write_all(contents)?;
    temp.as_file_mut().sync_data()?;
    temp.persist(path)?;
    Ok(())
}

impl Library {
    fn open(root: &Path, origin: &str, user_id: i64, library: Uuid) -> Result<Self> {
        fs::create_dir_all(root)?;
        ensure!(
            root.symlink_metadata()?.is_dir(),
            "expected a private directory"
        );
        let marker = root.join(".ente-people.json");
        if !marker.try_exists()? {
            ensure!(
                fs::read_dir(root)?.next().is_none(),
                "use an empty directory for a new Immich library"
            );
            let binding = Binding {
                origin: origin.to_owned(),
                user_id,
                library,
                namespace: Uuid::new_v4(),
            };
            let mut temp = NamedTempFile::new_in(root)?;
            serde_json::to_writer(&mut temp, &binding)?;
            temp.as_file_mut().sync_data()?;
            temp.persist_noclobber(&marker)?;
        }
        ensure!(
            marker.symlink_metadata()?.is_file(),
            "invalid library marker"
        );
        let lock = File::options().read(true).write(true).open(&marker)?;
        lock.try_lock()
            .context("another worker is using this library")?;
        let binding: Binding = serde_json::from_reader(&lock)?;
        ensure!(
            binding.origin == origin && binding.user_id == user_id && binding.library == library,
            "this library belongs to a different Ente account, server or Immich library"
        );
        let directory = root.join(binding.namespace.to_string());
        fs::create_dir_all(&directory)?;
        ensure!(
            directory.symlink_metadata()?.is_dir(),
            "invalid preview directory"
        );
        Ok(Self {
            _lock: lock,
            directory,
            namespace: binding.namespace,
            dirty: root.join(".scan-pending"),
            decoded: root.join(".decoded.json"),
        })
    }

    fn local_ids(&self) -> Result<HashSet<i64>> {
        let mut ids = HashSet::new();
        for entry in fs::read_dir(&self.directory)? {
            let entry = entry?;
            ensure!(
                entry.file_type()?.is_file(),
                "unexpected directory or link in preview directory"
            );
            let name = entry.file_name();
            let name = name.to_str().context("invalid preview name")?;
            if name.starts_with(".tmp") {
                continue;
            }
            let id = name
                .strip_suffix(".jpg")
                .and_then(|v| v.parse::<i64>().ok())
                .context("unrecognized file in preview directory")?;
            ensure!(
                id > 0 && name == format!("{id}.jpg"),
                "noncanonical preview name"
            );
            ids.insert(id);
        }
        Ok(ids)
    }
}

/// Keep only the selected batch of decrypted file records. A large existing
/// library should not require keeping every file's metadata and key in RAM.
struct PreviewPlan {
    stale: HashSet<i64>,
    skipped: HashSet<i64>,
    newest: BTreeMap<(i64, i64), (files::File, Option<String>)>,
    remaining: usize,
}

async fn plan_previews(
    session: &Session,
    replica: &mut Replica<'_>,
    local: &HashSet<i64>,
    decoded: &Decoded,
    batch_size: usize,
) -> Result<PreviewPlan> {
    let albums = replica.collections(None, None, |rows| {
        rows.map(|row| row?.value)
            .collect::<Result<Vec<Collection>>>()
    })?;
    replica.sync_files(session, &albums).await?;
    let hidden: HashSet<_> = albums
        .iter()
        .filter(|album| {
            album.kind == AlbumKind::DefaultHidden || matches!(album.visibility, Visibility::Hidden)
        })
        .map(|album| album.id)
        .collect();
    replica.files(None, None, None, |rows| {
        let mut plan = PreviewPlan {
            stale: local.clone(),
            skipped: HashSet::new(),
            newest: BTreeMap::new(),
            remaining: 0,
        };
        for row in rows {
            let row = row?;
            if row.album_ids.iter().any(|id| hidden.contains(id)) {
                continue;
            }
            let file = row.file?;
            if !matches!(file.kind, Kind::Image | Kind::LivePhoto | Kind::Video)
                || matches!(file.visibility, Some(Visibility::Hidden))
            {
                continue;
            }
            let outdated = raw::is_raw(&file.name) && !decoded.raw.contains(&file.id);
            if plan.stale.remove(&file.id) && !outdated {
                continue;
            }
            if decoded.skipped.contains(&file.id) {
                plan.skipped.insert(file.id);
                continue;
            }
            let key = (file.created_at_micros, file.id);
            if plan.newest.len() == batch_size {
                plan.remaining += 1;
                // A zero-size batch reconciles removals and publishes the
                // previous one without starting another round of downloads.
                if batch_size == 0
                    || plan
                        .newest
                        .first_key_value()
                        .is_some_and(|(oldest, _)| key <= *oldest)
                {
                    continue;
                }
                plan.newest.pop_first();
            }
            plan.newest.insert(key, (file, row.thumbnail_header));
        }
        Ok(plan)
    })
}

#[derive(Default, Serialize)]
#[serde(rename_all = "camelCase")]
struct Report {
    previews: usize,
    added: usize,
    removed: usize,
    skipped: usize,
    failed: usize,
    remaining: usize,
    waiting_for_immich: usize,
    pending_jobs: usize,
    failed_jobs: usize,
    suggested_merges: usize,
    people: Option<usize>,
    scenes: Option<usize>,
    /// Updated records about photos instead of profiles.
    photo_records: usize,
    changes: Changes,
}

async fn load_catalog(session: &Session, root: &Path, library_id: Uuid) -> Result<Catalog> {
    let checkpoint = root.join(".people-cache");
    let recovery = root.join(".people-backup");
    let cached = fs::read(&checkpoint).ok();
    let catalog = Catalog::load(session, cached.as_deref(), &library_id.to_string())
        .await
        .context("read encrypted Enhanced People records from self-hosted Ente")?;
    drop(cached);
    // Save recovery before advancing the cursor. A full disk or interruption
    // must retry the changed page next time. Keep the last nonempty archive.
    let next = catalog.checkpoint()?;
    if (next.is_some() || !recovery.try_exists()?)
        && let Some(backup) = catalog.backup(session)?
    {
        save(&recovery, &backup.bytes)?;
    }
    if let Some(bytes) = next {
        save(&checkpoint, &bytes)?;
    }
    Ok(catalog)
}

pub async fn run(
    args: ImmichArgs,
    origin: &str,
    session: &Session,
    replica: &mut Replica<'_>,
    options: &Options,
) -> Result<()> {
    ensure!(
        ml_consent::granted(session).await?,
        "enable machine learning in Ente Photos before running Immich sync"
    );
    let client = Immich::connect(&args).await?;
    let library = Library::open(&args.library, origin, session.user_id, client.library_id)?;
    let catalog = load_catalog(session, &args.library, library.namespace).await?;
    let mut local = library.local_ids()?;
    let mut decoded: Decoded = if library.decoded.try_exists()? {
        serde_json::from_reader(File::open(&library.decoded)?)?
    } else {
        Decoded::default()
    };
    if args.retry_skipped {
        decoded.skipped.clear();
    }
    let PreviewPlan {
        stale,
        skipped,
        newest,
        remaining,
    } = plan_previews(session, replica, &local, &decoded, args.batch_size as usize).await?;
    decoded.skipped = skipped;
    let mut report = Report {
        remaining,
        ..Default::default()
    };
    if !stale.is_empty() || !newest.is_empty() {
        save(&library.dirty, b"")?;
    }
    for id in stale {
        fs::remove_file(library.directory.join(format!("{id}.jpg")))?;
        local.remove(&id);
        report.removed += 1;
    }
    let previous = local.len();
    let mut tasks = stream::iter(newest.into_values().rev())
        .map(|(file, thumbnail)| async move {
            let result = preview::download(session, &file, thumbnail.as_deref()).await;
            (file.id, raw::is_raw(&file.name), result)
        })
        .buffer_unordered(usize::from(args.jobs));
    while let Some((id, raw, result)) = tasks.next().await {
        if raw && result.is_ok() {
            decoded.raw.insert(id);
        }
        match result {
            Ok(Some(bytes)) => {
                save(&library.directory.join(format!("{id}.jpg")), &bytes)?;
                local.insert(id);
                report.added += 1;
            }
            // Keep an earlier, smaller preview if there is one.
            Ok(None) if local.contains(&id) => {}
            Ok(None) => {
                decoded.skipped.insert(id);
                eprintln!("skipped unsupported or oversized photo {id}");
            }
            Err(_) => {
                report.failed += 1;
                eprintln!("could not download photo {id}, retrying on the next pass");
            }
        }
    }
    report.previews = local.len();
    report.skipped = decoded.skipped.len();
    save(&library.decoded, &serde_json::to_vec(&decoded)?)?;
    ensure!(
        ml_consent::granted(session).await?,
        "machine learning was disabled during sync"
    );
    if library.dirty.try_exists()? {
        client.scan().await?;
        fs::remove_file(&library.dirty)?;
    }
    let mut index = Index::default();
    let workload = client.workload().await?;
    report.pending_jobs = workload.pending;
    report.failed_jobs = workload.failed;
    let mut people = None;
    if workload.pending == 0 {
        let snapshot = client.snapshot(library.namespace, &local).await?;
        report.waiting_for_immich = local.len() - snapshot.len();
        if args.scenes {
            // Immich describes photos more slowly than it finds faces, so
            // publish what there is.
            let scenes = snapshot.scenes(&client, catalog.scenes(MODEL)?, &local)?;
            report.scenes = Some(scenes.codes.len());
            index.scenes = Some(scenes);
        }
        // An incomplete search or a missing bind mount must never erase the
        // previously published index. Immich processes external scans asynchronously.
        if snapshot.len() == local.len() {
            let (found, loose) = snapshot
                .people(
                    &client,
                    &catalog,
                    &library.directory,
                    usize::from(args.jobs),
                    args.face_reader,
                )
                .await?;
            ensure!(
                workload.failed == 0 || found.len() >= catalog.len() || local.is_empty(),
                "Immich reports failed jobs and missing profiles, keeping the previous index"
            );
            report.suggested_merges = found
                .iter()
                .filter(|p| p.suggested_merge_into.is_some())
                .count();
            report.people = Some(found.len());
            people = Some(found);
            index.faces = Some(loose);
        } else if snapshot.len() < previous {
            save(&library.dirty, b"")?;
        }
    }
    ensure!(
        ml_consent::granted(session).await?,
        "machine learning was disabled during recognition"
    );
    report.photo_records = catalog.publish(session, index).await?;
    if let Some(people) = people {
        report.changes = catalog.replace(session, people).await?;
    }
    if report.photo_records > 0 || report.changes != Changes::default() {
        // Include published profiles immediately, in the same order the
        // clients read them, without another full download.
        load_catalog(session, &args.library, library.namespace).await?;
    }
    output::action(
        options.json,
        &report,
        &format!(
            "{} previews (+{}, -{}), {} skipped, {} failed, {} remaining, {} awaiting scan, {} pending jobs, {} failed jobs, {} suggested links, {} scenes, {} people",
            report.previews,
            report.added,
            report.removed,
            report.skipped,
            report.failed,
            report.remaining,
            report.waiting_for_immich,
            report.pending_jobs,
            report.failed_jobs,
            report.suggested_merges,
            report.scenes.unwrap_or_default(),
            report
                .people
                .map(|p| p.to_string())
                .unwrap_or_else(|| "pending".to_owned())
        ),
    )?;
    ensure!(report.failed == 0, "some downloads failed");
    Ok(())
}
