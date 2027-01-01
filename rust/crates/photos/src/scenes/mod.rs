//! What photos show, recognized by a worker with a model that is too large
//! for a phone. Ente's own engine compares photos and texts as embeddings of
//! its small model, with fixed cutoffs. Here the worker's results get the same
//! shape, so every feature built on them works without knowing the difference.

mod store;

use crate::ml_db::CLIP_EMBEDDING_DIMENSIONS;

/// Names the model and the way its values are published. Codes of another one
/// cannot be compared with these.
pub const MODEL: &str = "siglip2-so400m-384.1";

/// What a photo shows, as a direction. One dimension of Ente's embeddings
/// stays free for [`CONSTANT`].
pub const DIMENSIONS: usize = CLIP_EMBEDDING_DIMENSIONS - 1;
pub type Scene = [i8; DIMENSIONS];

/// The size of the model's own embeddings.
const MODEL_DIMENSIONS: usize = 1152;
/// The main directions in which photos differ, one row for each dimension.
static PROJECTION: &[u8; MODEL_DIMENSIONS * DIMENSIONS] = include_bytes!("projection.bin");

/// Every photo has this value in the last dimension. Texts use it to move
/// their cutoff to where Ente expects it. It also raises the similarity of two
/// photos a little, so that duplicates are as similar as with Ente's model.
const CONSTANT: f32 = 0.25;

type Text = [i8; CLIP_EMBEDDING_DIMENSIONS];
/// Made by infra/plus/scenes/themes.py: the hash of a text embedding that is
/// built into Ente, and the same text as understood by the worker's model.
static THEMES: &[u8] = include_bytes!("themes.bin");
const THEME_BYTES: usize = 8 + CLIP_EMBEDDING_DIMENSIONS;

/// The feature a built-in text belongs to. Two features can look for the same
/// thing with a different cutoff.
#[derive(Clone, Copy, Debug)]
pub(crate) enum Feature {
    Memories,
    Rewind,
    Discover,
}

/// Shortens an embedding of the worker's model for publishing.
pub fn encode(embedding: &[f32]) -> Option<Scene> {
    if embedding.len() != MODEL_DIMENSIONS {
        return None;
    }
    let (rows, _) = PROJECTION.as_chunks::<MODEL_DIMENSIONS>();
    let mut values = [0.0; DIMENSIONS];
    for (value, row) in values.iter_mut().zip(rows) {
        let row = row.map(|byte| f32::from(i8::from_le_bytes([byte])));
        let (dot, norm) = row
            .iter()
            .zip(embedding)
            .fold((0.0, 0.0), |(dot, norm), (a, b)| {
                (dot + a * b, norm + a * a)
            });
        *value = dot / norm.sqrt();
    }
    let largest = values
        .iter()
        .fold(0.0_f32, |max, value| max.max(value.abs()));
    (largest.is_finite() && largest > 0.0)
        .then(|| values.map(|value| (value / largest * 127.0).round() as i8))
}

/// The published code as an embedding for Ente's engine.
pub fn photo(scene: &Scene) -> Option<Vec<f32>> {
    with_constant(scene.iter().map(|&value| f32::from(value)), CONSTANT)
}

/// A typed search, for photos which passed through [`photo`]. The text model
/// already includes the projection.
pub fn search(text: &[f32]) -> Option<Vec<f32>> {
    // With this model 0.065 selects as well as 0.175 does with Ente's own.
    const SINE: f32 = 0.479;
    (text.len() == DIMENSIONS)
        .then(|| with_constant(text.iter().copied(), SINE))
        .flatten()
}

fn with_constant(values: impl Iterator<Item = f32> + Clone, constant: f32) -> Option<Vec<f32>> {
    let norm = values
        .clone()
        .map(|value| value * value)
        .sum::<f32>()
        .sqrt();
    if norm == 0.0 || !norm.is_finite() {
        return None;
    }
    let scale = (1.0 - constant * constant).sqrt() / norm;
    Some(
        values
            .map(|value| value * scale)
            .chain([constant])
            .collect(),
    )
}

/// The counterpart of a text embedding that is built into Ente.
pub(crate) fn theme(feature: Feature, text: &Text) -> Option<Text> {
    let name = match feature {
        Feature::Memories => "memories",
        Feature::Rewind => "rewind",
        Feature::Discover => "discover",
    };
    let bytes = text.iter().flat_map(|value| value.to_le_bytes());
    let hash = name
        .bytes()
        .chain(bytes)
        .fold(0xcbf2_9ce4_8422_2325_u64, |hash, byte| {
            (hash ^ u64::from(byte)).wrapping_mul(0x0100_0000_01b3)
        });
    let (themes, _) = THEMES.as_chunks::<THEME_BYTES>();
    themes.iter().find_map(|theme| {
        let (key, text) = theme.split_first_chunk::<8>()?;
        let text: &[u8; CLIP_EMBEDDING_DIMENSIONS] = text.try_into().ok()?;
        (u64::from_le_bytes(*key) == hash).then(|| text.map(|byte| i8::from_le_bytes([byte])))
    })
}

/// A photo that shows exactly what the worker's counterpart of a theme says.
#[cfg(test)]
pub(crate) fn example(feature: Feature, text: &Text) -> Vec<f32> {
    let text = theme(feature, text)
        .expect("a new built-in text, run infra/plus/scenes/themes.py for its counterpart");
    photo(text.first_chunk().unwrap()).unwrap()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn similarity(a: &[f32], b: &[f32]) -> f32 {
        let length = |v: &[f32]| v.iter().map(|x| x * x).sum::<f32>().sqrt();
        a.iter().zip(b).map(|(x, y)| x * y).sum::<f32>() / length(a) / length(b)
    }

    #[test]
    fn a_projected_direction_comes_back_as_its_own_dimension() {
        let (rows, _) = PROJECTION.as_chunks::<MODEL_DIMENSIONS>();
        for dimension in [0, 7, DIMENSIONS - 1] {
            let row = rows[dimension].map(|byte| f32::from(i8::from_le_bytes([byte])));
            let scene = encode(&row).unwrap();
            assert_eq!(scene[dimension], 127);
            let others = scene.iter().enumerate().filter(|&(i, _)| i != dimension);
            assert!(others.map(|(_, value)| value.abs()).max() < Some(3));
        }
        assert_eq!(encode(&[0.0; MODEL_DIMENSIONS]), None);
        assert_eq!(encode(&[f32::NAN; MODEL_DIMENSIONS]), None);
        assert_eq!(encode(&[1.0; 512]), None);
    }

    #[test]
    fn a_typed_search_keeps_its_order_and_meets_ente_s_cutoff() {
        let mut scene = [0; DIMENSIONS];
        scene[3] = 100;
        let photo = photo(&scene).unwrap();
        assert_eq!(photo.len(), CLIP_EMBEDDING_DIMENSIONS);
        let found = |cosine: f32| {
            let mut text = [0.0; DIMENSIONS];
            text[3] = cosine * 5.0;
            text[4] = (1.0 - cosine * cosine).sqrt() * 5.0;
            similarity(&photo, &search(&text).unwrap())
        };
        assert!((found(0.065) - 0.175).abs() < 0.005, "{}", found(0.065));
        assert!(found(0.3) > found(0.1) && found(0.1) > found(0.0));
        assert_eq!(search(&[1.0; 512]), None);
        assert_eq!(super::photo(&[0; DIMENSIONS]), None);
    }

    #[test]
    fn themes_are_looked_up_by_feature_and_text() {
        let (themes, rest) = THEMES.as_chunks::<THEME_BYTES>();
        assert_eq!((themes.len(), rest.len()), (99, 0));
        assert_eq!(
            theme(Feature::Memories, &[1; CLIP_EMBEDDING_DIMENSIONS]),
            None
        );
    }
}
