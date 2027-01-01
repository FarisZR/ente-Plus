//! Encrypted projections of a private Immich external library. Stock Museum
//! accepts the legacy "person" type. Modern Ente stores its profiles and face
//! assignments in "cgroup", with a different key. Never claim an unmarked row.

mod consolidation;
mod portability;

pub use consolidation::{Centroid, suggest_merges};
pub use portability::{Backup, export, restore};

use std::collections::BTreeMap;

use ente_core::{
    Session, b64,
    crypto::{Key, Nonce, SecretVec, blob, secretbox},
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::people::{self, Error, Result};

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
            changed |= self.by_entity.remove(&id).is_some();
            changed |= self.edits.remove(&id).is_some();
        }
        for row in page.updated {
            let Some(data) = marked_record(&row.data)? else {
                changed |= self.by_entity.remove(&row.id).is_some();
                changed |= self.edits.remove(&row.id).is_some();
                continue;
            };
            if data["kind"] == "edit" {
                changed |= self.by_entity.remove(&row.id).is_some();
                changed |= update(&mut self.edits, row, data);
            } else {
                if data["libraryId"] != self.library_id {
                    return Err(Error::InvalidDiff(
                        "another worker owns this index; restore the original worker volumes",
                    ));
                }
                changed |= self.edits.remove(&row.id).is_some();
                changed |= update(&mut self.by_entity, row, serde_json::from_value(data)?);
            }
        }
        self.cursor = self.cursor.max(page.cursor);
        Ok(changed)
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
            let mut body = encrypted_body(&json, &self.key)?;
            let request = if let Some((id, old)) = old {
                changes.updated += 1;
                body["id"] = json!(id);
                body["expectedUpdatedAt"] = json!(old.updated_at);
                session.api.put("/user-entity/entity")
            } else {
                changes.created += 1;
                session.api.post("/user-entity/entity")
            };
            request.json(&body).send().await?.error_for_code().await?;
        }
        // Anything left is a stale or duplicate worker snapshot. Client edits
        // were explicitly excluded from the index.
        for id in self.state.by_entity.into_keys() {
            session
                .api
                .delete("/user-entity/entity")
                .query(&[("id", id)])
                .send()
                .await?
                .error_for_code()
                .await?;
            changes.removed += 1;
        }
        Ok(changes)
    }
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
