use std::{
    collections::{BTreeMap, BTreeSet, HashMap, HashSet},
    fs,
    path::Path,
    time::Duration,
};

use anyhow::{Context, Result, ensure};
use ente_photos::immich::{Catalog, LooseFaces, Person, Scenes, relate};
use futures_util::{StreamExt, TryStreamExt, stream};
use reqwest::{Client, header::HeaderValue, redirect::Policy};
use serde::Deserialize;
use serde_json::json;
use uuid::Uuid;
use zeroize::Zeroizing;

use crate::{api, args::ImmichArgs};

use super::{
    preview::{self, Face, Measured},
    reader,
};

pub(super) struct Immich {
    client: Client,
    api: String,
    pub library_id: Uuid,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Library {
    id: Uuid,
    import_paths: Vec<String>,
}

#[derive(Deserialize)]
struct Search {
    assets: Page,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Page {
    items: Vec<Asset>,
    next_cursor: Option<String>,
    next_page: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Asset {
    id: Uuid,
    library_id: Uuid,
    original_path: String,
    is_offline: bool,
    is_trashed: bool,
    people: Vec<Match>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Match {
    id: Uuid,
    name: String,
    is_hidden: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Queue {
    name: String,
    is_paused: bool,
    statistics: Statistics,
}

#[derive(Deserialize)]
struct Statistics {
    active: usize,
    waiting: usize,
    delayed: usize,
    failed: usize,
    paused: usize,
}

#[derive(Default)]
pub(super) struct Workload {
    pub pending: usize,
    pub failed: usize,
}

impl Immich {
    /// Search results can look complete while every face is still pending.
    /// Older failures stay in the queue, so report them separately and retain
    /// existing profiles if a failed scan would remove them.
    pub async fn workload(&self) -> Result<Workload> {
        let queues: Vec<Queue> = self
            .client
            .get(format!("{}/queues", self.api))
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?;
        let mut required = HashSet::from([
            "library",
            "thumbnailGeneration",
            "metadataExtraction",
            "faceDetection",
            "facialRecognition",
        ]);
        let mut result = Workload::default();
        for queue in queues {
            if required.remove(queue.name.as_str()) {
                ensure!(!queue.is_paused, "Immich queue {} is paused", queue.name);
                let stats = queue.statistics;
                result.pending += stats.active + stats.waiting + stats.delayed + stats.paused;
                result.failed += stats.failed;
            }
        }
        ensure!(required.is_empty(), "incomplete Immich queue status");
        Ok(result)
    }

    pub async fn connect(args: &ImmichArgs) -> Result<Self> {
        let origin = api::normalize_host(&args.url)?;
        let url = url::Url::parse(&origin)?;
        ensure!(
            url.scheme() == "https"
                || url.host_str().is_some_and(|host| {
                    matches!(host, "localhost" | "immich-server" | "127.0.0.1" | "[::1]")
                }),
            "use HTTPS for a remote Immich server"
        );
        let key =
            Zeroizing::new(fs::read_to_string(&args.api_key_file).context("read Immich key file")?);
        ensure!(!key.trim().is_empty(), "empty Immich API key");
        let mut value = HeaderValue::from_str(key.trim())?;
        value.set_sensitive(true);
        let mut headers = reqwest::header::HeaderMap::new();
        headers.insert("x-api-key", value);
        let client = Client::builder()
            .default_headers(headers)
            .timeout(Duration::from_secs(90))
            .redirect(Policy::none())
            .no_proxy()
            .build()?;
        let api = format!("{origin}/api");
        let libraries: Vec<Library> = client
            .get(format!("{api}/libraries"))
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?;
        ensure!(
            libraries.len() == 1 && libraries[0].import_paths == ["/library"],
            "expected one dedicated Immich external library at /library"
        );
        Ok(Self {
            client,
            api,
            library_id: libraries[0].id,
        })
    }

    pub async fn scan(&self) -> Result<()> {
        self.client
            .post(format!("{}/libraries/{}/scan", self.api, self.library_id))
            .json(&json!({}))
            .send()
            .await?
            .error_for_status()?;
        Ok(())
    }

    async fn faces(&self, id: Uuid) -> Result<Vec<Face>> {
        Ok(self
            .client
            .get(format!("{}/faces", self.api))
            .query(&[("id", id)])
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?)
    }

    pub async fn snapshot(&self, namespace: Uuid, local: &HashSet<i64>) -> Result<Snapshot> {
        let mut snapshot = Snapshot::default();
        let mut cursors = HashSet::new();
        let mut query = json!({
            "filter": {"libraryId": {"eq": self.library_id}},
            "orderBy": {"field":"fileCreatedAt","direction":"asc"},
            "withPeople": true, "size": 1000,
        });
        let prefix = format!("/library/{namespace}/");
        loop {
            let response: Search = self
                .client
                .post(format!("{}/search/metadata", self.api))
                .json(&query)
                .send()
                .await?
                .error_for_status()?
                .json()
                .await?;
            let page = response.assets;
            for asset in page.items {
                ensure!(
                    asset.library_id == self.library_id,
                    "unexpected library in Immich response"
                );
                snapshot.add(asset, &prefix, local)?;
            }
            ensure!(
                page.next_page.is_none(),
                "Immich must support cursor pagination"
            );
            let Some(cursor) = page.next_cursor else {
                break;
            };
            ensure!(cursors.insert(cursor.clone()), "repeated Immich page");
            query["cursor"] = json!(cursor);
        }
        Ok(snapshot)
    }
}

#[derive(Default)]
pub(super) struct Snapshot {
    groups: BTreeMap<Uuid, Group>,
    assets: HashMap<i64, Uuid>,
}

#[derive(Default)]
struct Group {
    name: String,
    files: Vec<i64>,
}

impl Snapshot {
    fn add(&mut self, asset: Asset, prefix: &str, local: &HashSet<i64>) -> Result<()> {
        if asset.is_offline || asset.is_trashed {
            return Ok(());
        }
        let Some(id) = asset
            .original_path
            .strip_prefix(prefix)
            .and_then(|path| path.strip_suffix(".jpg"))
            .and_then(|id| id.parse::<i64>().ok())
        else {
            return Ok(());
        };
        if !local.contains(&id) || asset.original_path != format!("{prefix}{id}.jpg") {
            return Ok(());
        }
        ensure!(
            self.assets.insert(id, asset.id).is_none(),
            "duplicate external asset"
        );
        for person in asset.people {
            if person.is_hidden {
                continue;
            }
            let group = self.groups.entry(person.id).or_default();
            group.name = person.name;
            group.files.push(id);
        }
        Ok(())
    }

    pub fn len(&self) -> usize {
        self.assets.len()
    }

    /// Adds the photos which Immich described since they were last published.
    pub fn scenes(
        &self,
        client: &Immich,
        mut published: Scenes,
        local: &HashSet<i64>,
    ) -> Result<Scenes> {
        published.codes.retain(|id, _| local.contains(id));
        let missing: HashMap<Uuid, i64> = self
            .assets
            .iter()
            .filter(|(file, _)| !published.codes.contains_key(file))
            .map(|(&file, &id)| (id, file))
            .collect();
        published
            .codes
            .extend(reader::scenes(client.library_id, &missing)?);
        Ok(published)
    }

    /// Ask only about photos which are new, or whose faces moved to another
    /// profile. The first run reads the whole library, later ones its changes.
    async fn new_faces(
        &self,
        client: &Immich,
        catalog: &Catalog,
        directory: &Path,
        jobs: usize,
    ) -> Result<HashMap<i64, Vec<Measured>>> {
        let mut current: HashMap<i64, BTreeSet<String>> = self
            .assets
            .keys()
            .map(|&file| (file, BTreeSet::new()))
            .collect();
        for (id, group) in &self.groups {
            for file in &group.files {
                current.entry(*file).or_default().insert(id.to_string());
            }
        }
        let published = catalog.looked_at();
        let wanted = current.into_iter().filter(|(file, people)| {
            published
                .get(file)
                .is_none_or(|known| !known.iter().copied().eq(people.iter().map(String::as_str)))
        });
        stream::iter(wanted)
            .map(|(file, _)| async move {
                let faces = client.faces(self.assets[&file]).await?;
                let path = directory.join(format!("{file}.jpg"));
                tokio::task::spawn_blocking(move || {
                    let measured = preview::measure(file, &faces, &path).unwrap_or_default();
                    anyhow::Ok((file, measured))
                })
                .await?
            })
            .buffer_unordered(jobs)
            .try_collect()
            .await
    }

    pub async fn people(
        self,
        client: &Immich,
        catalog: &Catalog,
        directory: &Path,
        jobs: usize,
        face_reader: bool,
    ) -> Result<(Vec<Person>, LooseFaces)> {
        let fetched = self.new_faces(client, catalog, directory, jobs).await?;
        let mut loose = catalog.loose_faces();
        loose.retain(|file, _| self.assets.contains_key(file) && !fetched.contains_key(file));
        for (&file, measured) in &fetched {
            let faces = measured.iter().filter(|face| face.person.is_none());
            let mut faces: Vec<_> = faces.map(|found| found.face.clone()).collect();
            if measured.is_empty() || !faces.is_empty() {
                faces.sort_unstable();
                loose.insert(file, faces);
            }
        }

        let mut found: HashMap<&str, Vec<_>> = HashMap::new();
        for measured in fetched.values().flatten() {
            if let Some(person) = &measured.person {
                found.entry(person).or_default().push(&measured.face);
            }
        }
        let mut people = Vec::with_capacity(self.groups.len());
        for (id, mut group) in self.groups {
            group.files.sort_unstable();
            group.files.dedup();
            let source_id = id.to_string();
            let old = catalog.get(&source_id);
            let files: HashSet<i64> = group.files.iter().copied().collect();
            let known = old.map_or(&[][..], |person| &person.faces).iter();
            let known = known.filter(|f| files.contains(&f.0) && !fetched.contains_key(&f.0));
            let new = found.remove(source_id.as_str()).unwrap_or_default();
            let new = new.into_iter().filter(|face| files.contains(&face.0));
            let mut faces: Vec<_> = known.chain(new).cloned().collect();
            faces.sort_unstable();
            people.push(Person {
                suggested_merge_into: old.and_then(|p| p.suggested_merge_into.clone()),
                similar: old.map(|p| p.similar.clone()).unwrap_or_default(),
                source_id,
                name: group.name,
                file_ids: group.files,
                avatar: String::new(),
                avatar_mime: "image/jpeg".to_owned(),
                avatar_file_id: None,
                faces,
            });
        }

        // A profile whose photos and faces stayed the same keeps the rest.
        let mut changed: Vec<&mut Person> = Vec::new();
        for person in &mut people {
            match catalog.get(&person.source_id) {
                Some(old) if same_faces(old, person) && old.file_ids == person.file_ids => {
                    person.faces.clone_from(&old.faces);
                    keep_portrait(person, old);
                }
                _ => changed.push(person),
            }
        }
        for person in &mut changed {
            add_portrait(person, catalog.get(&person.source_id), directory).await?;
        }
        if face_reader {
            let assets = self.assets.iter().map(|(&file, &id)| (id, file)).collect();
            reader::separate(client.library_id, &mut changed, &assets)?;
        }
        if face_reader && (!changed.is_empty() || people.len() != catalog.len()) {
            let centroids = reader::centroids(client.library_id)?;
            ensure!(
                people
                    .iter()
                    .all(|person| centroids.contains_key(&person.source_id)),
                "recognition results are still changing, retry the sync"
            );
            relate(&mut people, &centroids);
        }
        Ok((people, loose))
    }
}

fn same_faces(old: &Person, new: &Person) -> bool {
    let boxes = |person: &Person| -> Vec<_> {
        let faces = person.faces.iter();
        faces.map(|face| (face.0, face.1, face.2, face.3)).collect()
    };
    boxes(old) == boxes(new)
}

fn keep_portrait(person: &mut Person, old: &Person) {
    person.avatar.clone_from(&old.avatar);
    person.avatar_mime.clone_from(&old.avatar_mime);
    person.avatar_file_id = old.avatar_file_id;
}

/// A portrait only changes when its photo is gone, or when a stranger turned
/// out to be someone with many photos and deserves a larger one.
async fn add_portrait(person: &mut Person, old: Option<&Person>, directory: &Path) -> Result<()> {
    let wanted = preview::portrait_side(person.file_ids.len());
    let current = old.filter(|old| {
        old.avatar_file_id
            .is_some_and(|id| person.file_ids.binary_search(&id).is_ok())
    });
    let mut side = 0;
    if let Some(old) = current {
        keep_portrait(person, old);
        side = preview::side(&old.avatar).unwrap_or_default();
    }
    if side >= wanted {
        return Ok(());
    }
    let mut best: Vec<_> = person.faces.iter().collect();
    best.sort_by(|a, b| preview::clarity(b).total_cmp(&preview::clarity(a)));
    let best: Vec<_> = best
        .into_iter()
        .take(3)
        .map(|face| (face.0, face.1))
        .collect();
    for (file, edges) in best {
        let path = directory.join(format!("{file}.jpg"));
        let made = tokio::task::spawn_blocking(move || {
            let portrait = preview::portrait(&path, edges, wanted).ok()?;
            Some((preview::side(&portrait)?, portrait))
        });
        if let Some((found, portrait)) = made.await? {
            if found > side {
                person.avatar = portrait;
                person.avatar_mime = "image/jpeg".to_owned();
                person.avatar_file_id = Some(file);
            }
            break;
        }
    }
    Ok(())
}
