//! Encrypted projections of a private Immich external library. Native Ente face
//! IDs, vectors and cgroups have a separate key and never enter this protocol.

mod consolidation;

pub use consolidation::{Centroid, suggest_merges};

use std::{collections::BTreeMap, io::Write};

use ente_core::{
    Session, b64,
    crypto::{Key, Nonce, SecretVec, blob, secretbox},
};
use flate2::{Compression, write::GzEncoder};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::people::{self, Error, Result};

const ENTITY_TYPE: &str = "immich";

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

#[derive(Serialize, Deserialize)]
struct Stored {
    person: Person,
    updated_at: i64,
}

#[derive(Default, Deserialize, Serialize)]
struct Checkpoint {
    cursor: i64,
    by_entity: BTreeMap<String, Stored>,
}

pub struct Catalog {
    key: Key,
    state: Checkpoint,
    latest: BTreeMap<String, String>,
    changed: bool,
}

#[derive(Default, Debug, Serialize)]
pub struct Changes {
    pub created: usize,
    pub updated: usize,
    pub removed: usize,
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
    pub async fn load(session: &Session, checkpoint: Option<&[u8]>) -> Result<Self> {
        let key = ensure_key(session).await?;
        // Never trust a disk cursor without the authenticated index it belongs
        // to. A damaged or foreign cache triggers a full replay.
        let mut state: Checkpoint = checkpoint
            .and_then(|bytes| blob::decrypt_json_combined(bytes, &key).ok())
            .unwrap_or_default();
        let initial_cursor = state.cursor;
        loop {
            let page = people::encrypted_page(session, ENTITY_TYPE, &key, state.cursor).await?;
            for id in page.deleted {
                state.by_entity.remove(&id);
            }
            for row in page.updated {
                let data: Value = serde_json::from_str(&row.data)?;
                if data["kind"] == "edit" {
                    state.by_entity.remove(&row.id);
                    continue;
                }
                // Refuse to overwrite snapshots produced by a newer protocol.
                if data["kind"] != "person" || data["v"] != 1 {
                    return Err(Error::InvalidDiff("unknown Immich record version or kind"));
                }
                let person: Person = serde_json::from_value(data)?;
                state.by_entity.insert(
                    row.id,
                    Stored {
                        person,
                        updated_at: row.updated_at,
                    },
                );
            }
            state.cursor = page.cursor;
            if !page.has_more {
                break;
            }
        }
        let mut latest = BTreeMap::new();
        for (id, record) in &state.by_entity {
            let source = &record.person.source_id;
            if latest.get(source).is_none_or(|old_id: &String| {
                state.by_entity[old_id].updated_at < record.updated_at
            }) {
                latest.insert(source.clone(), id.clone());
            }
        }
        let changed = initial_cursor != state.cursor;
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

    pub fn len(&self) -> usize {
        self.latest.len()
    }

    pub fn is_empty(&self) -> bool {
        self.latest.is_empty()
    }

    pub fn get(&self, source_id: &str) -> Option<&Person> {
        let id = self.latest.get(source_id)?;
        Some(&self.state.by_entity[id].person)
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
            if old.as_ref().is_some_and(|(_, row)| row.person == person) {
                continue;
            }
            let mut json = serde_json::to_value(&person)?;
            json["v"] = json!(1);
            json["kind"] = json!("person");
            let mut compressed = GzEncoder::new(Vec::new(), Compression::fast());
            compressed
                .write_all(&serde_json::to_vec(&json)?)
                .map_err(Error::Compress)?;
            let blob = blob::encrypt(&compressed.finish().map_err(Error::Compress)?, &self.key)?;
            let mut body = json!({
                "type": ENTITY_TYPE,
                "encryptedData": b64::encode(&blob.encrypted_data),
                "header": b64::encode(blob.decryption_header.as_bytes())
            });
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
