use std::collections::{HashMap, HashSet};

use serde::{Deserialize, Serialize};

use super::{MODEL, photo};
use crate::immich::Shard;
use crate::ml_db::{CLIP_ML_VERSION, ClipEmbedding};
use crate::ml_store::{MlStore, Result};

const RECORD: &str = "scenes.record.";

/// A record of the worker's index which this store already contains.
#[derive(Default, Deserialize, Serialize)]
struct Record {
    updated_at: i64,
    file_ids: Vec<i64>,
}

/// For a store that holds the worker's scenes instead of Ente's embeddings.
impl MlStore {
    /// Compares with the published records, given with the time of their last
    /// change, and returns the ones to read next. Repeat until there are none:
    /// photos can move between records, so only then it is clear which photos
    /// are gone.
    pub fn missing_scene_records(&self, published: &HashMap<String, i64>) -> Result<Vec<String>> {
        let mut known = HashMap::new();
        for (id, value) in self.db().get_meta_with_prefix(RECORD)? {
            if published.contains_key(&id) {
                let record: Record = serde_json::from_str(&value).unwrap_or_default();
                known.insert(id, record);
            } else {
                self.db().delete_meta(&format!("{RECORD}{id}"))?;
            }
        }
        let mut missing: Vec<String> = published
            .iter()
            .filter(|(id, updated_at)| {
                known
                    .get(*id)
                    .is_none_or(|record| record.updated_at != **updated_at)
            })
            .map(|(id, _)| id.clone())
            .collect();
        missing.sort_unstable();
        if missing.is_empty() {
            let current: HashSet<i64> = known
                .into_values()
                .flat_map(|record| record.file_ids)
                .collect();
            let mut gone: Vec<i64> = self
                .db()
                .clip_indexed_file_with_version()?
                .into_keys()
                .filter(|id| !current.contains(id))
                .collect();
            gone.sort_unstable();
            self.delete_clip(&gone)?;
        }
        Ok(missing)
    }

    /// Takes over one decrypted record. One which this version cannot use is
    /// remembered without photos.
    pub fn put_scene_record(&self, id: &str, updated_at: i64, record: &str) -> Result<usize> {
        let scenes = serde_json::from_str(record)
            .ok()
            .and_then(|data| Shard::parse(&data).ok()?.scenes_by(MODEL).ok())
            .unwrap_or_default();
        let embeddings: Vec<ClipEmbedding> = scenes
            .iter()
            .filter_map(|(file_id, scene)| {
                Some(ClipEmbedding {
                    file_id: *file_id,
                    embedding: photo(scene)?.into_iter().map(f64::from).collect(),
                    version: CLIP_ML_VERSION,
                })
            })
            .collect();
        self.put_clip(&embeddings)?;
        let record = Record {
            updated_at,
            file_ids: embeddings.iter().map(|photo| photo.file_id).collect(),
        };
        // Only after the photos, so that an interruption repeats them.
        self.db().set_meta(
            &format!("{RECORD}{id}"),
            &serde_json::to_string(&record).unwrap_or_default(),
        )?;
        Ok(embeddings.len())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scenes::DIMENSIONS;
    use ente_core::b64;

    fn record(model: &str, ids: &[i64]) -> String {
        let codes: Vec<u8> = ids
            .iter()
            .flat_map(|&id| (0..DIMENSIONS).map(move |i| u8::from(i == id as usize) * 100))
            .collect();
        serde_json::json!({
            "namespace": "ente-plus.index", "v": 1, "kind": "scenes", "libraryId": "a",
            "model": model, "fileIDs": ids, "vectors": b64::encode(&codes),
        })
        .to_string()
    }

    fn photos(store: &MlStore) -> Vec<i64> {
        let mut ids: Vec<i64> = store
            .db()
            .clip_indexed_file_with_version()
            .unwrap()
            .into_keys()
            .collect();
        ids.sort_unstable();
        ids
    }

    #[test]
    fn photos_follow_the_published_records() {
        let directory = tempfile::tempdir().unwrap();
        let store = MlStore::open(directory.path().join("ente.ml.scenes.db")).unwrap();
        store.fill_clip_index(false).unwrap();
        let published = |records: &[(&str, i64)]| {
            let records = records.iter().map(|&(id, at)| (id.to_owned(), at));
            store.missing_scene_records(&records.collect()).unwrap()
        };
        assert_eq!(published(&[("a", 1), ("b", 2), ("c", 3)]), ["a", "b", "c"]);
        assert_eq!(
            store
                .put_scene_record("a", 1, &record(MODEL, &[1, 2]))
                .unwrap(),
            2
        );
        assert_eq!(
            store
                .put_scene_record("b", 2, &record(MODEL, &[3]))
                .unwrap(),
            1
        );
        // Results of another model, or a later format, are not comparable.
        assert_eq!(
            store
                .put_scene_record("c", 3, &record("other", &[9]))
                .unwrap(),
            0
        );
        assert!(published(&[("a", 1), ("b", 2), ("c", 3)]).is_empty());
        assert_eq!(photos(&store), [1, 2, 3]);

        // Record "a" was dissolved into "b", and photo 1 was removed. Nothing
        // disappears before the new version of "b" arrived.
        assert_eq!(published(&[("b", 4)]), ["b"]);
        assert_eq!(photos(&store), [1, 2, 3]);
        store
            .put_scene_record("b", 4, &record(MODEL, &[3, 2]))
            .unwrap();
        assert!(published(&[("b", 4)]).is_empty());
        assert_eq!(photos(&store), [2, 3]);

        let damaged = record(MODEL, &[5]).replace("vectors", "vector");
        assert_eq!(store.put_scene_record("d", 5, &damaged).unwrap(), 0);
        assert!(published(&[]).is_empty());
        assert!(photos(&store).is_empty());
    }
}
