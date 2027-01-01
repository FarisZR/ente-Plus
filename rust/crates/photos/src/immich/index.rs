//! What the worker knows about photos rather than people: faces without a
//! profile, photos without faces, and what each photo shows. Entities are
//! downloaded whole, so spread a library over records of a moderate size and
//! only write the ones which change.

use std::collections::{BTreeMap, HashMap, HashSet};

use ente_core::b64;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use super::Face;
use crate::people::{Error, Result};
use crate::scenes::{DIMENSIONS, Scene};

/// Separate from the profiles, because earlier workers stop when they find a
/// kind of record they do not know among those.
pub(super) const NAMESPACE: &str = "ente-plus.index";

const PHOTOS_PER_FACE_SHARD: usize = 1000;
const PHOTOS_PER_SCENE_SHARD: usize = 100;

#[derive(Clone, Debug, Deserialize, PartialEq, Serialize)]
#[serde(tag = "kind", rename_all = "lowercase")]
pub(crate) enum Shard {
    Faces {
        faces: Vec<Face>,
        /// Distinguishes a photo without faces from one that is still waiting.
        #[serde(rename = "noFaces")]
        no_faces: Vec<i64>,
    },
    Scenes {
        model: String,
        #[serde(rename = "fileIDs")]
        file_ids: Vec<i64>,
        /// One code after another, in the order of the file IDs.
        vectors: String,
    },
}

/// Scenes by photo, and the model which recognized them.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Scenes {
    pub model: String,
    pub codes: BTreeMap<i64, Scene>,
}

/// Faces without a profile, by photo. Photos without any face are empty.
pub type LooseFaces = BTreeMap<i64, Vec<Face>>;

/// The whole library. What is missing stays as it was published.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Index {
    pub faces: Option<LooseFaces>,
    pub scenes: Option<Scenes>,
}

impl Shard {
    pub(crate) fn parse(data: &Value) -> Result<Self> {
        let broken = Error::InvalidDiff("unknown or malformed worker index record");
        if data["v"] != 1 {
            return Err(broken);
        }
        let shard: Self = serde_json::from_value(data.clone()).map_err(|_| broken)?;
        shard.scenes()?;
        Ok(shard)
    }

    pub(super) fn record(&self, library_id: &str) -> Result<Value> {
        let mut json = serde_json::to_value(self)?;
        json["namespace"] = json!(NAMESPACE);
        json["libraryId"] = json!(library_id);
        json["v"] = json!(1);
        Ok(json)
    }

    /// What the photos show, as far as the given model recognized them.
    pub(crate) fn scenes_by(&self, name: &str) -> Result<Vec<(i64, Scene)>> {
        match self {
            Self::Scenes { model, .. } if model == name => self.scenes(),
            _ => Ok(Vec::new()),
        }
    }

    fn scenes(&self) -> Result<Vec<(i64, Scene)>> {
        let Self::Scenes {
            file_ids, vectors, ..
        } = self
        else {
            return Ok(Vec::new());
        };
        let bytes = b64::decode(vectors)?;
        let (codes, rest) = bytes.as_chunks::<DIMENSIONS>();
        if codes.len() != file_ids.len() || !rest.is_empty() {
            return Err(Error::InvalidDiff("incomplete scenes in the worker index"));
        }
        Ok(file_ids
            .iter()
            .zip(codes)
            .map(|(&id, code)| (id, code.map(|byte| i8::from_le_bytes([byte]))))
            .collect())
    }

    fn of_faces(photos: &[(i64, Vec<Face>)]) -> Self {
        Self::Faces {
            faces: photos.iter().flat_map(|(_, faces)| faces.clone()).collect(),
            no_faces: photos
                .iter()
                .filter(|(_, faces)| faces.is_empty())
                .map(|&(id, _)| id)
                .collect(),
        }
    }

    fn of_scenes(model: &str, photos: &[(i64, Scene)]) -> Self {
        let bytes: Vec<u8> = photos
            .iter()
            .flat_map(|(_, code)| code.map(|value| value.to_le_bytes()[0]))
            .collect();
        Self::Scenes {
            model: model.to_owned(),
            file_ids: photos.iter().map(|&(id, _)| id).collect(),
            vectors: b64::encode(&bytes),
        }
    }
}

pub(super) fn loose_faces<'a>(shards: impl Iterator<Item = &'a Shard>) -> LooseFaces {
    let mut result = LooseFaces::new();
    for shard in shards {
        if let Shard::Faces { faces, no_faces } = shard {
            result.extend(no_faces.iter().map(|&id| (id, Vec::new())));
            for face in faces {
                result.entry(face.0).or_default().push(face.clone());
            }
        }
    }
    result
}

pub(super) enum Write {
    Create(Shard),
    Update(String, Shard),
    Delete(String),
}

/// The smallest set of writes that turns the published shards into `next`.
pub(super) fn changes(published: &BTreeMap<String, &Shard>, mut next: Index) -> Vec<Write> {
    let mut faces = Vec::new();
    let mut scenes = Vec::new();
    let mut writes = Vec::new();
    for (id, &shard) in published {
        match shard {
            Shard::Faces {
                faces: known,
                no_faces,
            } => {
                let mut ids: Vec<i64> = known.iter().map(|face| face.0).collect();
                ids.extend(no_faces);
                faces.push((id, shard, ids));
            }
            Shard::Scenes {
                model, file_ids, ..
            } => match &next.scenes {
                Some(next) if next.model == *model => scenes.push((id, shard, file_ids.clone())),
                // Another model's codes cannot be compared with these.
                Some(_) => writes.push(Write::Delete(id.clone())),
                None => {}
            },
        }
    }
    if let Some(next) = &mut next.faces {
        writes.extend(arrange(faces, next, PHOTOS_PER_FACE_SHARD, Shard::of_faces));
    }
    if let Some(Scenes { model, codes }) = &mut next.scenes {
        writes.extend(arrange(scenes, codes, PHOTOS_PER_SCENE_SHARD, |photos| {
            Shard::of_scenes(model, photos)
        }));
    }
    writes
}

/// Photos stay in their shard. New ones fill the shards which have to be
/// written anyway, and then the ones with the most space.
fn arrange<T: Clone>(
    published: Vec<(&String, &Shard, Vec<i64>)>,
    next: &mut BTreeMap<i64, T>,
    capacity: usize,
    build: impl Fn(&[(i64, T)]) -> Shard,
) -> Vec<Write> {
    let mut seen = HashSet::new();
    let mut kept: Vec<_> = published
        .into_iter()
        .map(|(id, old, ids)| {
            let photos: Vec<(i64, T)> = ids
                .into_iter()
                .filter(|&file| seen.insert(file))
                .filter_map(|file| Some((file, next.remove(&file)?)))
                .collect();
            (id, old, photos)
        })
        .collect();
    // Dissolve shards which lost most of their photos, for instance after a
    // large cleanup. Only the emptiest one may stay to be filled up again.
    kept.sort_by_key(|(_, _, photos)| photos.len());
    let sparse = kept
        .iter()
        .filter(|(_, _, photos)| photos.len() * 4 < capacity)
        .count();
    let mut writes = Vec::new();
    for (id, _, photos) in kept.drain(..sparse.saturating_sub(1)) {
        next.extend(photos);
        writes.push(Write::Delete(id.clone()));
    }
    let mut waiting = std::mem::take(next).into_iter().peekable();
    kept.sort_by_cached_key(|(_, old, photos)| (build(photos) == **old, photos.len()));
    for (id, old, mut photos) in kept {
        while photos.len() < capacity
            && let Some(photo) = waiting.next()
        {
            photos.push(photo);
        }
        if photos.is_empty() {
            writes.push(Write::Delete(id.clone()));
            continue;
        }
        let shard = build(&photos);
        if shard != *old {
            writes.push(Write::Update(id.clone(), shard));
        }
    }
    while waiting.peek().is_some() {
        let photos: Vec<_> = waiting.by_ref().take(capacity).collect();
        writes.push(Write::Create(build(&photos)));
    }
    writes
}

/// The closest profiles, as `(sourceId, distance * 1000)`.
pub type Similar = Vec<(String, u32)>;

const MAX_SIMILAR: usize = 10;
// Beyond this, two groups of faces have nothing in common. Ente's own
// suggestions stop a little earlier.
const MAX_SIMILAR_DISTANCE: u32 = 650;
// Every new photo moves the average of a profile a little. Do not publish all
// of its neighbors again because of that.
const SIMILAR_TOLERANCE: u32 = 20;

/// Keeps the published list while it still describes the situation.
pub(super) fn closest(old: &Similar, mut distances: Vec<(String, u32)>) -> Similar {
    distances.retain(|&(_, distance)| distance <= MAX_SIMILAR_DISTANCE);
    distances.sort_unstable_by(|a, b| (a.1, &a.0).cmp(&(b.1, &b.0)));
    distances.truncate(MAX_SIMILAR);
    let known: HashMap<&str, u32> = old.iter().map(|(id, d)| (id.as_str(), *d)).collect();
    let current: HashMap<&str, u32> = distances.iter().map(|(id, d)| (id.as_str(), *d)).collect();
    // Neighbors around the cutoff come and go.
    let cutoff = match old.last() {
        Some((_, farthest)) if old.len() == MAX_SIMILAR => *farthest,
        _ => MAX_SIMILAR_DISTANCE,
    };
    let negligible = |distance: u32| distance + SIMILAR_TOLERANCE > cutoff;
    let still_there = old.iter().all(|(id, distance)| {
        current
            .get(id.as_str())
            .map_or(negligible(*distance), |now| {
                now.abs_diff(*distance) <= SIMILAR_TOLERANCE
            })
    });
    let nothing_new = distances
        .iter()
        .all(|(id, distance)| known.contains_key(id.as_str()) || negligible(*distance));
    if still_there && nothing_new {
        old.clone()
    } else {
        distances
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const MODEL: &str = "large";

    fn face(file: i64, left: u32) -> Face {
        Face(file, [left, 0, left + 9, 9], 80, 1, 0)
    }

    fn library(ids: impl IntoIterator<Item = i64> + Clone) -> Index {
        let faces = |id| {
            if id % 3 == 0 {
                vec![]
            } else {
                vec![face(id, 1)]
            }
        };
        let code = |id| [(id % 100) as i8 - 50; DIMENSIONS];
        Index {
            faces: Some(ids.clone().into_iter().map(|id| (id, faces(id))).collect()),
            scenes: Some(Scenes {
                model: MODEL.into(),
                codes: ids.into_iter().map(|id| (id, code(id))).collect(),
            }),
        }
    }

    #[derive(Default)]
    struct Server(BTreeMap<String, Shard>, usize);

    impl Server {
        fn index(&self) -> Index {
            let mut codes = BTreeMap::new();
            for shard in self.0.values() {
                if matches!(shard, Shard::Scenes { model, .. } if model == MODEL) {
                    codes.extend(shard.scenes().unwrap());
                }
            }
            Index {
                faces: Some(loose_faces(self.0.values())),
                scenes: Some(Scenes {
                    model: MODEL.into(),
                    codes,
                }),
            }
        }

        /// Returns how many records were created, updated and deleted.
        fn publish(&mut self, next: Index) -> [usize; 3] {
            let mut counts = [0; 3];
            let published = self.0.iter().map(|(id, shard)| (id.clone(), shard));
            for write in changes(&published.collect(), next.clone()) {
                match write {
                    Write::Create(shard) => {
                        self.1 += 1;
                        self.0.insert(format!("{:03}", self.1), shard);
                        counts[0] += 1;
                    }
                    Write::Update(id, shard) => {
                        self.0.insert(id, shard).unwrap();
                        counts[1] += 1;
                    }
                    Write::Delete(id) => {
                        self.0.remove(&id).unwrap();
                        counts[2] += 1;
                    }
                }
            }
            let now = self.index();
            assert!(next.faces.is_none() || now.faces == next.faces);
            assert!(next.scenes.is_none() || now.scenes == next.scenes);
            counts
        }
    }

    #[test]
    fn publishes_only_the_shards_which_change() {
        let mut server = Server::default();
        assert_eq!(server.publish(library(1..=250)), [1 + 3, 0, 0]);
        assert_eq!(server.publish(library(1..=250)), [0, 0, 0]);
        // New photos fill the last shard of each kind.
        assert_eq!(server.publish(library(1..=300)), [0, 2, 0]);
        assert_eq!(server.publish(library(1..=301)), [1, 1, 0]);
        // A removed photo only touches its own shards, and leaves a gap.
        let removed = || (1..=301).filter(|&id| id != 7);
        assert_eq!(server.publish(library(removed())), [0, 2, 0]);
        assert_eq!(server.publish(library(removed().chain([400]))), [0, 2, 0]);
        // A face which got a profile is no longer listed.
        let mut next = library(removed().chain([400]));
        next.faces.as_mut().unwrap().remove(&1);
        assert_eq!(server.publish(next), [0, 1, 0]);
        // What was not looked at stays.
        let before = server.0.clone();
        assert_eq!(server.publish(Index::default()), [0, 0, 0]);
        assert_eq!(server.0, before);
    }

    #[test]
    fn a_large_cleanup_leaves_no_trail_of_tiny_shards() {
        let mut server = Server::default();
        server.publish(library(1..=1000));
        let left = || (1..=1000).filter(|id| id % 20 == 0);
        server.publish(library(left()));
        assert_eq!(server.0.len(), 2);
        assert_eq!(server.publish(library([])), [0, 0, 2]);
        assert!(server.0.is_empty());
    }

    #[test]
    fn another_model_replaces_every_scene() {
        let mut server = Server::default();
        let mut old = library(1..=150);
        old.scenes.as_mut().unwrap().model = "small".into();
        for write in changes(&BTreeMap::new(), old) {
            let Write::Create(shard) = write else {
                panic!("nothing to update");
            };
            server.1 += 1;
            server.0.insert(server.1.to_string(), shard);
        }
        assert!(server.index().scenes.unwrap().codes.is_empty());
        assert_eq!(server.index().faces.unwrap().len(), 150);
        assert_eq!(server.publish(library(1..=150)), [2, 0, 2]);
    }

    #[test]
    fn records_keep_their_format_and_reject_damage() {
        let scene = Shard::of_scenes(MODEL, &[(7, [-1; DIMENSIONS])]);
        let faces = Shard::of_faces(&[(3, vec![face(3, 5)]), (4, vec![])]);
        let json = faces.record("library").unwrap();
        assert_eq!(
            json,
            json!({"namespace": "ente-plus.index", "v": 1, "kind": "faces",
                "libraryId": "library", "noFaces": [4],
                "faces": [[3, [5, 0, 14, 9], 80, 1, 0]]})
        );
        assert_eq!(Shard::parse(&json).unwrap(), faces);
        let mut json = scene.record("library").unwrap();
        assert_eq!(json["kind"], "scenes");
        assert_eq!(json["fileIDs"], json!([7]));
        assert_eq!(Shard::parse(&json).unwrap(), scene);
        json["fileIDs"] = json!([7, 8]);
        assert!(Shard::parse(&json).is_err());
        json["v"] = json!(2);
        assert!(Shard::parse(&json).is_err());
        assert!(Shard::parse(&json!({"v": 1, "kind": "later"})).is_err());
    }

    #[test]
    fn similar_profiles_only_change_when_it_matters() {
        let list = |items: &[(&str, u32)]| -> Similar {
            items.iter().map(|&(id, d)| (id.into(), d)).collect()
        };
        let old = list(&[("a", 300), ("b", 500)]);
        for (now, expected) in [
            // Small movements, and a new neighbor at the very edge.
            (&[("a", 310), ("b", 490), ("c", 640)][..], None),
            (
                &[("b", 290), ("a", 300)],
                Some(&[("b", 290), ("a", 300)][..]),
            ),
            (&[("a", 300)], Some(&[("a", 300)])),
            (&[("b", 500)], Some(&[("b", 500)])),
            (
                &[("a", 300), ("b", 500), ("c", 400)],
                Some(&[("a", 300), ("c", 400), ("b", 500)]),
            ),
            (&[("a", 300), ("b", 500), ("c", 700)], None),
        ] {
            let expected = expected.map_or(old.clone(), list);
            assert_eq!(closest(&old, list(now)), expected, "{now:?}");
        }
        let many: Vec<_> = (0..50).map(|i| (format!("{i:02}"), 200 + i)).collect();
        assert_eq!(closest(&Vec::new(), many.clone()), many[..10]);
    }
}
