use std::{
    collections::{BTreeMap, HashMap, HashSet},
    fs,
    path::Path,
    time::Duration,
};

use anyhow::{Context, Result, ensure};
use ente_photos::immich::{Catalog, Centroid, Person};
use reqwest::{Client, header::HeaderValue, redirect::Policy};
use serde::Deserialize;
use serde_json::json;
use uuid::Uuid;
use zeroize::Zeroizing;

use crate::{api, args::ImmichArgs};

use super::preview::Face;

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

    /// The optional, pinned Compose adapter has a dedicated read-only role.
    /// psql reads its service file from a private mount. No database or Ente
    /// secrets are passed in command arguments, or sent to the other service.
    pub fn centroids(&self) -> Result<HashMap<String, Centroid>> {
        let output = std::process::Command::new("psql")
            .args(["-X", "-w", "-Atq", "service=ente_face_reader", "-c"])
            .arg(format!(
                "SELECT person, photos, center FROM ente_plus.centroids WHERE library = '{}'",
                self.library_id
            ))
            .env_remove("ENTE_CLI_VAULT_KEY")
            .env_remove("PGPASSWORD")
            .stdin(std::process::Stdio::null())
            .output()
            .context("run the private Immich centroid reader")?;
        ensure!(
            output.status.success(),
            "private Immich centroid reader failed, check the prepare-reader container and service file"
        );
        let mut result = HashMap::new();
        for line in std::str::from_utf8(&output.stdout)?.lines() {
            let mut row = line.splitn(3, '|');
            let id = Uuid::parse_str(row.next().context("missing group ID")?)?;
            let photos = row.next().context("missing group size")?.parse()?;
            let center = serde_json::from_str(row.next().context("missing group center")?)?;
            result.insert(id.to_string(), Centroid { photos, center });
        }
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

    pub async fn people(
        self,
        client: &Immich,
        catalog: &Catalog,
        directory: &Path,
    ) -> Result<Vec<Person>> {
        let mut result = Vec::with_capacity(self.groups.len());
        for (id, mut group) in self.groups {
            group.files.sort_unstable();
            group.files.dedup();
            let source_id = id.to_string();
            let old = catalog.get(&source_id);
            let mut person = Person {
                suggested_merge_into: old.and_then(|p| p.suggested_merge_into.clone()),
                source_id,
                name: group.name,
                file_ids: group.files,
                avatar: String::new(),
                avatar_mime: "image/jpeg".to_owned(),
                avatar_file_id: None,
            };
            if let Some(record) = old.filter(|record| {
                !record.avatar.is_empty()
                    && record
                        .avatar_file_id
                        .is_some_and(|id| person.file_ids.binary_search(&id).is_ok())
            }) {
                person.avatar.clone_from(&record.avatar);
                person.avatar_mime.clone_from(&record.avatar_mime);
                person.avatar_file_id = record.avatar_file_id;
            } else {
                for &file_id in person.file_ids.iter().take(3) {
                    let faces = client.faces(self.assets[&file_id]).await?;
                    if let Some(face) = faces
                        .into_iter()
                        .find(|f| f.person.as_ref().is_some_and(|p| p.id == person.source_id))
                    {
                        let path = directory.join(format!("{file_id}.jpg"));
                        if let Ok(avatar) =
                            tokio::task::spawn_blocking(move || face.avatar(&path)).await?
                        {
                            person.avatar = avatar;
                            person.avatar_file_id = Some(file_id);
                            break;
                        }
                    }
                }
            }
            result.push(person);
        }
        Ok(result)
    }
}
