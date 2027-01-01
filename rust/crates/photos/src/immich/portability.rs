//! A transport-independent copy of the account's live Enhanced People records.
//! Keep the complete ordered edit history, including corrections for profiles
//! that disappeared from a later scan. An archive never contains native rows.

use ente_core::{
    Session,
    crypto::{Key, blob},
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use super::{ENTITY_TYPE, NAMESPACE, Person, encrypted_body, ensure_key, is_ours, marked_record};
use crate::people::{self, Error, Result};

const FORMAT: &str = "ente-plus.people.backup";

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Archive {
    format: String,
    version: u32,
    user_id: i64,
    records: Vec<Value>,
}

pub struct Backup {
    pub bytes: Vec<u8>,
    pub profiles: usize,
    pub edits: usize,
}

fn validate_record(data: &Value) -> Result<()> {
    if !is_ours(data)? {
        return Err(Error::InvalidDiff("unrecognized record in People backup"));
    }
    if data["kind"] == "person" {
        serde_json::from_value::<Person>(data.clone())?;
        if data["libraryId"].as_str().is_none_or(str::is_empty) {
            return Err(Error::InvalidDiff(
                "missing worker library in People backup",
            ));
        }
    }
    Ok(())
}

async fn records(session: &Session, key: &Key, legacy_library: Option<&str>) -> Result<Vec<Value>> {
    let entity_type = if legacy_library.is_some() {
        "immich"
    } else {
        ENTITY_TYPE
    };
    let mut cursor = 0;
    let mut records = Vec::new();
    loop {
        let page = people::encrypted_page(session, entity_type, key, cursor).await?;
        for row in page.updated {
            let data = if let Some(library) = legacy_library {
                let mut data: Value = serde_json::from_str(&row.data)?;
                // Explicit migration only. Never write to the original .1 stream.
                if !data.is_object() || data.get("namespace").is_some() {
                    return Err(Error::InvalidDiff("unexpected legacy People record"));
                }
                data["namespace"] = json!(NAMESPACE);
                if data["kind"] == "person" {
                    data["libraryId"] = json!(library);
                }
                data
            } else if let Some(data) = marked_record(&row.data)? {
                data
            } else {
                continue;
            };
            validate_record(&data)?;
            records.push((row.updated_at, row.id, data));
        }
        cursor = page.cursor;
        if !page.has_more {
            break;
        }
    }
    Ok(ordered(records))
}

pub(super) fn ordered(mut records: Vec<(i64, String, Value)>) -> Vec<Value> {
    // Both clients use server time, then the entity ID to break ties.
    records.sort_by(|a, b| (a.0, &a.1).cmp(&(b.0, &b.1)));
    records.into_iter().map(|(_, _, record)| record).collect()
}

/// Read-only, including on an account without a worker. Archives are protected
/// by the account master key so they do not depend on the person key endpoint.
pub async fn export(session: &Session, legacy_library: Option<&str>) -> Result<Backup> {
    let entity_type = if legacy_library.is_some() {
        "immich"
    } else {
        ENTITY_TYPE
    };
    let key = people::fetch_key(session, entity_type)
        .await?
        .ok_or(Error::MissingKey)?;
    let records = records(session, &key, legacy_library).await?;
    archive(session, records)
}

pub(super) fn archive(session: &Session, records: Vec<Value>) -> Result<Backup> {
    if records.is_empty() {
        return Err(Error::InvalidDiff("no Enhanced People records to export"));
    }
    let profiles = records.iter().filter(|row| row["kind"] == "person").count();
    let edits = records.len() - profiles;
    let archive = Archive {
        format: FORMAT.into(),
        version: 1,
        user_id: session.user_id,
        records,
    };
    Ok(Backup {
        bytes: blob::encrypt_json_combined(&archive, &session.master_key)?,
        profiles,
        edits,
    })
}

fn resume_at(existing: &[Value], incoming: &[Value]) -> Result<usize> {
    if !incoming.starts_with(existing) {
        return Err(Error::InvalidDiff(
            "existing Enhanced People data differs; refusing to overwrite profiles or edits",
        ));
    }
    Ok(existing.len())
}

/// Add records only to an empty destination or resume an interrupted restore.
/// Never replay an old correction over newer edits, update or delete any row.
pub async fn restore(session: &Session, bytes: &[u8]) -> Result<usize> {
    let archive: Archive = blob::decrypt_json_combined(bytes, &session.master_key)?;
    if archive.format != FORMAT
        || archive.version != 1
        || archive.user_id != session.user_id
        || archive.records.is_empty()
    {
        return Err(Error::InvalidDiff("wrong People backup version or account"));
    }
    for data in &archive.records {
        validate_record(data)?;
    }
    let key = ensure_key(session).await?;
    let existing = records(session, &key, None).await?;
    let first = resume_at(&existing, &archive.records)?;
    for record in &archive.records[first..] {
        let body = encrypted_body(record, &key)?;
        session
            .api
            .post("/user-entity/entity")
            .json(&body)
            .send()
            .await?
            .error_for_code()
            .await?;
    }
    Ok(archive.records.len() - first)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn refuses_divergence_and_resumes_only_in_order() {
        let history = [json!("original"), json!("rename"), json!("undo")];
        assert_eq!(resume_at(&[], &history).unwrap(), 0);
        assert_eq!(resume_at(&history[..2], &history).unwrap(), 2);
        assert_eq!(resume_at(&history, &history).unwrap(), 3);
        assert!(resume_at(&history, &history[..2]).is_err());
        assert!(resume_at(&history[1..], &history).is_err());
    }
}
