use super::input::ClipVectors;
use super::text_embeddings::TextEmbedding;
use crate::ml_store::{Index, MlStore, Result, SearchParams};
use crate::scenes::Feature;

impl ClipVectors for MlStore {
    fn theme(&self, text: &TextEmbedding) -> TextEmbedding {
        MlStore::theme(self, Feature::Memories, text)
    }

    fn matches(&self, query: &[f32], min_similarity: f32) -> Result<Vec<(i64, f32)>> {
        let params = SearchParams {
            limit: None,
            max_distance: Some(1.0 - min_similarity),
            exact: true,
            allowed_keys: None,
        };
        Ok(self
            .search(Index::Clip, query, &params)?
            .into_iter()
            .filter_map(|found| Some((found.key.parse().ok()?, 1.0 - found.distance)))
            .collect())
    }

    fn vector(&self, file_id: i64) -> Result<Option<Vec<f32>>> {
        self.get_vector(Index::Clip, &file_id.to_string())
    }
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;

    use crate::memories::input::{ClipVectors, MlInputs, PeopleInputs};
    use crate::memories::output::{ClipMemoryType, PeopleActivity};
    use crate::memories::signals::Signals;
    use crate::memories::text_embeddings::{NOSTALGIA, SCREENSHOT};
    use crate::ml_db::{CLIP_EMBEDDING_DIMENSIONS, ClipEmbedding};
    use crate::ml_store::MlStore;
    use crate::scenes::{Feature, example};

    fn clip(file_id: i64, values: [f64; 2]) -> ClipEmbedding {
        let mut embedding = vec![0.0; CLIP_EMBEDDING_DIMENSIONS];
        embedding[..2].copy_from_slice(&values);
        ClipEmbedding {
            file_id,
            embedding,
            version: 1,
        }
    }

    #[test]
    fn every_theme_finds_its_photo_in_a_store_of_the_worker() {
        let directory = tempfile::tempdir().unwrap();
        let store = MlStore::open(directory.path().join("ente.ml.scenes.db"))
            .unwrap()
            .with_worker_scenes();
        let themes: Vec<_> = [&NOSTALGIA, &SCREENSHOT]
            .into_iter()
            .chain(ClipMemoryType::ALL.map(ClipMemoryType::embedding))
            .chain(PeopleActivity::ALL.map(PeopleActivity::embedding))
            .collect();
        let photos: Vec<_> = themes
            .iter()
            .zip(1..)
            .map(|(theme, file_id)| ClipEmbedding {
                file_id,
                embedding: example(Feature::Memories, theme)
                    .into_iter()
                    .map(f64::from)
                    .collect(),
                version: 1,
            })
            .collect();
        store.put_clip(&photos).unwrap();
        store.fill_clip_index(false).unwrap();
        let ml = MlInputs {
            clip: &store,
            face_weights: HashMap::new(),
            people: PeopleInputs::default(),
        };
        let signals = Signals::load(&ml).unwrap();
        for (theme, photo) in themes.iter().zip(&photos) {
            let found = signals.matches(theme, 0.225).unwrap();
            assert_eq!(found.first().map(|&(id, _)| id), Some(photo.file_id));
        }
        assert!(signals.screenshots().unwrap().contains(&2));
    }

    #[test]
    fn matches_report_cosine_similarity_down_to_the_minimum_and_vectors_come_back_by_file_id() {
        let directory = tempfile::tempdir().unwrap();
        let store = MlStore::open(directory.path().join("ente.ml.db")).unwrap();
        store
            .put_clip(&[
                clip(1, [1.0, 0.0]),
                clip(2, [0.6, 0.8]),
                clip(3, [0.0, 1.0]),
            ])
            .unwrap();
        store.fill_clip_index(false).unwrap();
        let mut query = vec![0.0; CLIP_EMBEDDING_DIMENSIONS];
        query[0] = 1.0;

        let mut matches = store.matches(&query, 0.5).unwrap();
        matches.sort_by_key(|&(file_id, _)| file_id);

        assert_eq!(
            matches
                .iter()
                .map(|&(file_id, _)| file_id)
                .collect::<Vec<_>>(),
            [1, 2]
        );
        assert!((matches[0].1 - 1.0).abs() < 1e-3);
        assert!((matches[1].1 - 0.6).abs() < 1e-2);
        let vector = store.vector(3).unwrap().unwrap();
        assert!(vector[1] > 0.99 && vector[0].abs() < 1e-6);
        assert_eq!(store.vector(4).unwrap(), None);
    }
}
