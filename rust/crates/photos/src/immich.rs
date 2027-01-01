//! Encrypted projections of a private Immich external library. Stock Museum
//! accepts the legacy "person" type. Modern Ente stores its profiles and face
//! assignments in "cgroup", with a different key. Never claim an unmarked row.

mod consolidation;
mod index;
mod portability;

pub use consolidation::{Centroid, parts, relate};
pub(crate) use index::Shard;
pub use index::{Index, LooseFaces, Scenes, Similar};
pub use portability::{Backup, export, restore};

use std::collections::{BTreeMap, BTreeSet};

use ente_core::{
    Session, b64,
    crypto::{Key, Nonce, SecretVec, blob, secretbox},
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::people::{self, Error, Result};
use index::Write;

const ENTITY_TYPE: &str = "person";
const NAMESPACE: &str = "ente-plus.people";

/// One derived record per source person. Names, merges and exclusions created
/// in Ente clients are independent edit records and survive every rescan.
#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Person {
    pub source_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub suggested_merge_into: Option<String>,
    pub name: String,
    #[serde(rename = "fileIDs")]
    pub file_ids: Vec<i64>,
    pub avatar: String,
    pub avatar_mime: String,
    #[serde(
        rename = "avatarFileID",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    pub avatar_file_id: Option<i64>,
    /// Where this person appears, ordered by photo. Stories need this to crop
    /// faces and to tell portraits from group photos.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub faces: Vec<Face>,
    /// Other profiles which could be the same person, for the questions and
    /// the sorting in Ente's own screens.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub similar: Similar,
}

/// One face, stored as
/// `[fileID, [left, top, right, bottom], sharpness, count, part]` to keep
/// profiles with thousands of photos small.
#[derive(Clone, Debug, Deserialize, Eq, Ord, PartialEq, PartialOrd, Serialize)]
pub struct Face(
    /// The photo's file ID.
    pub i64,
    /// Edges in units of 1/100000 of the image size.
    pub [u32; 4],
    /// The variance of edges in the face. Blurry faces have a low value.
    pub u32,
    /// All faces in the photo, including those without a person.
    pub u32,
    /// Which part of the profile looks most like this face, largest first. A
    /// profile made of different people by mistake can be split along these.
    pub u32,
);

impl Person {
    /// The faces already published for a photo, if any.
    pub fn faces_in(&self, file_id: i64) -> &[Face] {
        let start = self.faces.partition_point(|face| face.0 < file_id);
        let len = self.faces[start..].partition_point(|face| face.0 == file_id);
        &self.faces[start..start + len]
    }
}

#[derive(Serialize, Deserialize, PartialEq)]
struct Stored<T> {
    data: T,
    updated_at: i64,
}

#[derive(Default, Deserialize, Serialize)]
struct Checkpoint {
    library_id: String,
    cursor: i64,
    by_entity: BTreeMap<String, Stored<Person>>,
    // A checkpoint without this field comes from a worker which skipped these
    // records. Reading it fails on purpose, to replay them.
    index: BTreeMap<String, Stored<Shard>>,
    // Keep edits for recovery only. They are never candidates for replacement.
    edits: BTreeMap<String, Stored<Value>>,
}

pub struct Catalog {
    key: Key,
    state: Checkpoint,
    latest: BTreeMap<String, String>,
    changed: bool,
}

#[derive(Default, Debug, Serialize, PartialEq, Eq)]
pub struct Changes {
    pub created: usize,
    pub updated: usize,
    pub removed: usize,
}

fn snapshot(person: &Person, library_id: &str) -> Result<Value> {
    let mut json = serde_json::to_value(person)?;
    json["namespace"] = json!(NAMESPACE);
    json["libraryId"] = json!(library_id);
    json["v"] = json!(1);
    json["kind"] = json!("person");
    Ok(json)
}

fn update<T: PartialEq>(
    map: &mut BTreeMap<String, Stored<T>>,
    row: people::RemotePerson,
    data: T,
) -> bool {
    let record = Stored {
        data,
        updated_at: row.updated_at,
    };
    if map.get(&row.id) == Some(&record) {
        return false;
    }
    map.insert(row.id, record);
    true
}

impl Checkpoint {
    fn apply(&mut self, page: people::Page) -> Result<bool> {
        let mut changed = page.cursor > self.cursor;
        for id in page.deleted {
            changed |= self.forget(&id);
        }
        for row in page.updated {
            let data = if let Some(data) = marked_record(&row.data)? {
                data
            } else if let Some(data) = index_record(&row.data) {
                data
            } else {
                changed |= self.forget(&row.id);
                continue;
            };
            if data["kind"] != "edit" && data["libraryId"] != self.library_id {
                return Err(Error::InvalidDiff(
                    "another worker owns this index; restore the original worker volumes",
                ));
            }
            changed |= if data["namespace"] == index::NAMESPACE {
                update(&mut self.index, row, Shard::parse(&data)?)
            } else if data["kind"] == "edit" {
                update(&mut self.edits, row, data)
            } else {
                update(&mut self.by_entity, row, serde_json::from_value(data)?)
            };
        }
        self.cursor = self.cursor.max(page.cursor);
        Ok(changed)
    }

    fn forget(&mut self, id: &str) -> bool {
        self.by_entity.remove(id).is_some()
            | self.index.remove(id).is_some()
            | self.edits.remove(id).is_some()
    }
}

// This bucket predates Plus. Authentication is mandatory for every live row,
// but an authenticated old payload need not even contain JSON.
fn marked_record(text: &str) -> Result<Option<Value>> {
    let Ok(data) = serde_json::from_str(text) else {
        return Ok(None);
    };
    Ok(is_ours(&data)?.then_some(data))
}

fn index_record(text: &str) -> Option<Value> {
    serde_json::from_str(text)
        .ok()
        .filter(|data: &Value| data["namespace"] == index::NAMESPACE)
}

// Returning false only means "unrelated". Never downgrade an unrecognized
// version of our own data or prune a record we failed to parse.
fn is_ours(data: &Value) -> Result<bool> {
    if data["namespace"] != NAMESPACE {
        return Ok(false);
    }
    if data["v"] != 1
        || !matches!(data["kind"].as_str(), Some("person" | "edit"))
        || data["sourceId"].as_str().is_none_or(str::is_empty)
    {
        return Err(Error::InvalidDiff(
            "unknown or malformed Enhanced People record",
        ));
    }
    Ok(true)
}

fn encrypted_body(data: &Value, key: &Key) -> Result<Value> {
    // Unlike cgroup, Ente's person payload is uncompressed UTF-8 JSON.
    let cipher = blob::encrypt_json(data, key)?;
    Ok(json!({
        "type": ENTITY_TYPE,
        "encryptedData": b64::encode(&cipher.encrypted_data),
        "header": b64::encode(cipher.decryption_header.as_bytes())
    }))
}

async fn ensure_key(session: &Session) -> Result<Key> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Wrapped {
        encrypted_key: String,
        header: String,
    }
    let candidate = secretbox::encrypt(Key::generate().as_bytes(), &session.master_key);
    // Another device may have already created the key. Always use the
    // authoritative value returned by Museum's atomic ensure operation.
    let wrapped: Wrapped = session
        .api
        .post("/user-entity/key/ensure")
        .json(&json!({
            "type": ENTITY_TYPE,
            "encryptedKey": b64::encode(&candidate.encrypted_data),
            "header": b64::encode(candidate.nonce.as_bytes())
        }))
        .send()
        .await?
        .error_for_code()
        .await?
        .json()
        .await?;
    let raw = SecretVec::new(secretbox::decrypt(
        &b64::decode(&wrapped.encrypted_key)?,
        &Nonce::try_from_slice(&b64::decode(&wrapped.header)?)?,
        &session.master_key,
    )?);
    Ok(Key::try_from_slice(&raw)?)
}

impl Catalog {
    /// Complete the authenticated read before attempting to replace any data.
    pub async fn load(
        session: &Session,
        checkpoint: Option<&[u8]>,
        library_id: &str,
    ) -> Result<Self> {
        let key = ensure_key(session).await?;
        // Never trust a disk cursor without the authenticated index it belongs
        // to. A damaged or foreign cache triggers a full replay.
        let mut state = checkpoint
            .and_then(|bytes| blob::decrypt_json_combined::<Checkpoint>(bytes, &key).ok())
            .filter(|saved| saved.library_id == library_id)
            .unwrap_or_else(|| Checkpoint {
                library_id: library_id.to_owned(),
                ..Checkpoint::default()
            });
        // sinceTime is exclusive. A transaction can commit at the last
        // timestamp after the previous run's final page was read.
        let mut since = state.cursor.saturating_sub(1).max(0);
        let mut changed = false;
        loop {
            let page = people::encrypted_page(session, ENTITY_TYPE, &key, since).await?;
            let more = page.has_more;
            since = page.cursor;
            changed |= state.apply(page)?;
            if !more {
                break;
            }
        }
        let mut latest = BTreeMap::new();
        for (id, record) in &state.by_entity {
            let source = &record.data.source_id;
            if latest.get(source).is_none_or(|old_id: &String| {
                state.by_entity[old_id].updated_at <= record.updated_at
            }) {
                latest.insert(source.clone(), id.clone());
            }
        }
        Ok(Self {
            key,
            state,
            latest,
            changed,
        })
    }

    /// Opaque encrypted snapshot of the last complete read. Save before making
    /// writes, so a failed run replays all accepted updates and tombstones.
    pub fn checkpoint(&self) -> Result<Option<Vec<u8>>> {
        if self.changed {
            return Ok(Some(blob::encrypt_json_combined(&self.state, &self.key)?));
        }
        Ok(None)
    }

    /// Archive only fully read, authenticated data. This copy can still be
    /// read with the account master key if Museum retires the person API.
    pub fn backup(&self, session: &Session) -> Result<Option<Backup>> {
        let mut rows = Vec::with_capacity(self.state.by_entity.len() + self.state.edits.len());
        for (id, stored) in &self.state.by_entity {
            rows.push((
                stored.updated_at,
                id.clone(),
                snapshot(&stored.data, &self.state.library_id)?,
            ));
        }
        for (id, stored) in &self.state.edits {
            rows.push((stored.updated_at, id.clone(), stored.data.clone()));
        }
        if rows.is_empty() {
            return Ok(None);
        }
        Ok(Some(portability::archive(
            session,
            portability::ordered(rows),
        )?))
    }

    pub fn len(&self) -> usize {
        self.latest.len()
    }

    pub fn is_empty(&self) -> bool {
        self.latest.is_empty()
    }

    pub fn get(&self, source_id: &str) -> Option<&Person> {
        let id = self.latest.get(source_id)?;
        Some(&self.state.by_entity[id].data)
    }

    pub fn loose_faces(&self) -> LooseFaces {
        index::loose_faces(self.state.index.values().map(|row| &row.data))
    }

    /// Every photo whose faces are published, and the profiles they are in.
    pub fn looked_at(&self) -> BTreeMap<i64, BTreeSet<&str>> {
        let mut result: BTreeMap<i64, BTreeSet<&str>> = BTreeMap::new();
        for file_id in self.loose_faces().into_keys() {
            result.entry(file_id).or_default();
        }
        for id in self.latest.values() {
            let person = &self.state.by_entity[id].data;
            for face in &person.faces {
                result.entry(face.0).or_default().insert(&person.source_id);
            }
        }
        result
    }

    /// The photos which this model already described.
    pub fn scenes(&self, model: &str) -> Result<Scenes> {
        let mut codes = BTreeMap::new();
        for row in self.state.index.values() {
            codes.extend(row.data.scenes_by(model)?);
        }
        Ok(Scenes {
            model: model.to_owned(),
            codes,
        })
    }

    /// Writes only the records which changed, and returns their number.
    pub async fn publish(&self, session: &Session, index: Index) -> Result<usize> {
        let shards = self.state.index.iter();
        let shards = shards.map(|(id, row)| (id.clone(), &row.data)).collect();
        let writes = index::changes(&shards, index);
        let count = writes.len();
        for write in writes {
            match write {
                Write::Create(shard) => {
                    let json = shard.record(&self.state.library_id)?;
                    self.create(session, &json).await?;
                }
                Write::Update(id, shard) => {
                    let json = shard.record(&self.state.library_id)?;
                    let updated_at = self.state.index[&id].updated_at;
                    self.update(session, &id, updated_at, &json).await?;
                }
                Write::Delete(id) => delete(session, &id).await?,
            }
        }
        Ok(count)
    }

    /// The caller must pass a complete scan of the single dedicated library.
    /// Upsert before pruning, so a failed scan or write cannot erase the index.
    pub async fn replace(mut self, session: &Session, next: Vec<Person>) -> Result<Changes> {
        let mut changes = Changes::default();
        for person in next {
            let old = self
                .latest
                .remove(&person.source_id)
                .and_then(|id| self.state.by_entity.remove(&id).map(|row| (id, row)));
            if old.as_ref().is_some_and(|(_, row)| row.data == person) {
                continue;
            }
            let json = snapshot(&person, &self.state.library_id)?;
            if let Some((id, old)) = old {
                changes.updated += 1;
                self.update(session, &id, old.updated_at, &json).await?;
            } else {
                changes.created += 1;
                self.create(session, &json).await?;
            }
        }
        // Anything left is a stale or duplicate worker snapshot. Client edits
        // were explicitly excluded from the index.
        for id in self.state.by_entity.into_keys() {
            delete(session, &id).await?;
            changes.removed += 1;
        }
        Ok(changes)
    }

    async fn create(&self, session: &Session, json: &Value) -> Result<()> {
        let body = encrypted_body(json, &self.key)?;
        let request = session.api.post("/user-entity/entity").json(&body);
        request.send().await?.error_for_code().await?;
        Ok(())
    }

    async fn update(
        &self,
        session: &Session,
        id: &str,
        updated_at: i64,
        json: &Value,
    ) -> Result<()> {
        let mut body = encrypted_body(json, &self.key)?;
        body["id"] = json!(id);
        body["expectedUpdatedAt"] = json!(updated_at);
        let request = session.api.put("/user-entity/entity").json(&body);
        request.send().await?.error_for_code().await?;
        Ok(())
    }
}

async fn delete(session: &Session, id: &str) -> Result<()> {
    let request = session.api.delete("/user-entity/entity");
    request
        .query(&[("id", id)])
        .send()
        .await?
        .error_for_code()
        .await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::people::{Page, RemotePerson};

    fn edit(id: &str, name: &str) -> RemotePerson {
        RemotePerson {
            id: id.into(),
            updated_at: 20,
            data: json!({"namespace": NAMESPACE, "v": 1, "kind": "edit", "sourceId": "source", "name": name}).to_string(),
        }
    }

    fn tied(updated: Vec<RemotePerson>, deleted: Vec<String>) -> Page {
        Page {
            cursor: 20,
            has_more: false,
            updated,
            deleted,
        }
    }

    #[test]
    fn replay_catches_new_and_changed_edits_without_rewriting_idle_checkpoints() {
        let mut state = Checkpoint::default();
        assert!(state.apply(tied(vec![edit("a", "first")], vec![])).unwrap());
        assert!(!state.apply(tied(vec![edit("a", "first")], vec![])).unwrap());
        assert!(
            state
                .apply(tied(vec![edit("a", "first"), edit("b", "second")], vec![]))
                .unwrap()
        );
        assert!(
            state
                .apply(tied(vec![edit("a", "renamed")], vec!["b".into()]))
                .unwrap()
        );
        assert!(state.by_entity.is_empty());
        assert_eq!(state.edits.len(), 1);
        assert_eq!(state.edits["a"].data["name"], "renamed");
        assert!(!state.apply(tied(vec![], vec!["b".into()])).unwrap());
    }

    #[test]
    fn faces_are_compact_and_optional() {
        let old = json!({"sourceId": "a", "name": "", "fileIDs": [3, 5],
            "avatar": "", "avatarMime": "image/jpeg"});
        let mut person: Person = serde_json::from_value(old.clone()).unwrap();
        assert!(person.faces_in(3).is_empty());
        assert_eq!(serde_json::to_value(&person).unwrap(), old);

        let face = |file_id, left| Face(file_id, [left, 0, left + 9, 9], 80, 2, 1);
        person.faces = vec![face(3, 0), face(5, 0), face(5, 40)];
        assert_eq!(person.faces_in(5), [face(5, 0), face(5, 40)]);
        assert!(person.faces_in(4).is_empty());
        let json = serde_json::to_value(&person).unwrap();
        assert_eq!(json["faces"][0], json!([3, [0, 0, 9, 9], 80, 2, 1]));
        assert_eq!(serde_json::from_value::<Person>(json).unwrap(), person);
    }

    #[test]
    fn the_index_follows_the_diff_and_older_checkpoints_replay_it() {
        let mut state = Checkpoint {
            library_id: "library".into(),
            ..Checkpoint::default()
        };
        let row = |id: &str, file: i64| RemotePerson {
            id: id.into(),
            updated_at: 20,
            data: Shard::Faces {
                faces: vec![],
                no_faces: vec![file],
            }
            .record("library")
            .unwrap()
            .to_string(),
        };
        let page = tied(vec![row("a", 1), row("b", 2), edit("c", "name")], vec![]);
        assert!(state.apply(page).unwrap());
        let page = tied(vec![row("a", 3)], vec!["b".into()]);
        assert!(state.apply(page).unwrap());
        assert!(!state.apply(tied(vec![row("a", 3)], vec![])).unwrap());
        let faces = index::loose_faces(state.index.values().map(|row| &row.data));
        assert_eq!(faces, BTreeMap::from([(3, vec![])]));
        assert_eq!(state.edits.len(), 1);

        let mut saved = serde_json::to_value(&state).unwrap();
        assert!(serde_json::from_value::<Checkpoint>(saved.clone()).is_ok());
        saved.as_object_mut().unwrap().remove("index");
        assert!(serde_json::from_value::<Checkpoint>(saved).is_err());

        state.library_id = "another".into();
        assert!(state.apply(tied(vec![row("d", 1)], vec![])).is_err());
    }

    #[test]
    fn skips_old_formats_but_aborts_on_newer_or_broken_plus_data() {
        for text in [
            "not JSON",
            "null",
            r#"{"v":1,"kind":"person","name":"Earlier"}"#,
        ] {
            assert!(marked_record(text).unwrap().is_none());
        }
        assert!(
            marked_record(
                r#"{"namespace":"ente-plus.people","v":2,"kind":"edit","sourceId":"future"}"#
            )
            .is_err()
        );
        assert!(
            marked_record(r#"{"namespace":"ente-plus.people","v":1,"kind":"person"}"#).is_err()
        );
    }
}
