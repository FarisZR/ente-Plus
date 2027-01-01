//! A second, reversible pass over the groups Immich created. This does not
//! change Immich's assignments. Only group IDs, distances and the number of a
//! part, never a face vector, leave the trusted worker in the encrypted profile.
use std::collections::{HashMap, HashSet};

use super::{Person, index::closest};

const DIMENSIONS: usize = 512;
const MIN_ANCHOR_PHOTOS: usize = 3;
// Averaging many embeddings pulls even distinct relatives' centers closer.
// Require stronger evidence when both sides already form stable groups.
const MAX_FRAGMENT_DISTANCE: f32 = 0.42;
const MAX_GROUP_DISTANCE: f32 = 0.32;
const AMBIGUITY_MARGIN: f32 = 0.065;
// Immich joins faces closer than 0.42. One unclear face is enough to connect
// two people, so what only such faces hold together counts as another part.
const MAX_PART_DISTANCE: f32 = 0.35;
const MIN_PART_FACES: usize = 3;

/// The centroid of the normalized, visible faces of one Immich group.
pub struct Centroid {
    pub photos: usize,
    pub center: Vec<f32>,
}

fn distance(a: &[f32], b: &[f32]) -> f32 {
    // Separate accumulators allow the compiler to vectorize the inner loop.
    let mut products = [0.0; 8];
    for (x, y) in a.as_chunks::<8>().0.iter().zip(b.as_chunks::<8>().0) {
        for i in 0..8 {
            products[i] += x[i] * y[i];
        }
    }
    1.0 - products.iter().sum::<f32>()
}

fn valid(center: &Centroid, person: &Person) -> bool {
    center.photos == person.file_ids.len()
        && !person.file_ids.is_empty()
        && center.center.len() == DIMENSIONS
        && distance(&center.center, &center.center).abs() < 0.001
}

struct Anchor<'a> {
    id: String,
    files: HashSet<i64>,
    center: &'a [f32],
}

/// Everything the clients need to know about how profiles relate.
pub fn relate(people: &mut [Person], centroids: &HashMap<String, Centroid>) {
    suggest_merges(people, centroids);
    let centers: Vec<Option<&[f32]>> = people
        .iter()
        .map(|person| {
            let center = centroids.get(&person.source_id)?;
            valid(center, person).then_some(&*center.center)
        })
        .collect();
    let similar: Vec<_> = people
        .iter()
        .zip(&centers)
        .map(|(person, center)| {
            let Some(center) = center else {
                return Vec::new();
            };
            let distances = people.iter().zip(&centers).filter_map(|(other, theirs)| {
                let distance = (distance(center, (*theirs)?) * 1000.0).round().max(0.0);
                (other.source_id != person.source_id)
                    .then(|| (other.source_id.clone(), distance as u32))
            });
            closest(&person.similar, distances.collect())
        })
        .collect();
    for (person, similar) in people.iter_mut().zip(similar) {
        person.similar = similar;
    }
}

/// Groups the faces of one profile by closer resemblance than Immich asks
/// for, largest part first. Small remainders join the part they are closest to.
pub fn parts(faces: &[Vec<f32>]) -> Vec<u32> {
    let mut root: Vec<usize> = (0..faces.len()).collect();
    fn find(root: &mut [usize], mut i: usize) -> usize {
        while root[i] != i {
            root[i] = root[root[i]];
            i = root[i];
        }
        i
    }
    for a in 0..faces.len() {
        for b in 0..a {
            if find(&mut root, a) != find(&mut root, b)
                && distance(&faces[a], &faces[b]) <= MAX_PART_DISTANCE
            {
                let (a, b) = (find(&mut root, a), find(&mut root, b));
                root[a.max(b)] = a.min(b);
            }
        }
    }
    let roots: Vec<usize> = (0..faces.len()).map(|i| find(&mut root, i)).collect();
    let mut sizes: HashMap<usize, usize> = HashMap::new();
    for &root in &roots {
        *sizes.entry(root).or_default() += 1;
    }
    let mut large: Vec<usize> = sizes
        .iter()
        .filter(|&(_, &size)| size >= MIN_PART_FACES)
        .map(|(&root, _)| root)
        .collect();
    large.sort_unstable_by_key(|root| (std::cmp::Reverse(sizes[root]), *root));
    if large.len() < 2 {
        return vec![0; faces.len()];
    }
    let number: HashMap<usize, u32> = large.into_iter().zip(0..).collect();
    (0..faces.len())
        .map(|face| {
            if let Some(&part) = number.get(&roots[face]) {
                return part;
            }
            let candidates = (0..faces.len()).filter_map(|other| {
                let part = *number.get(&roots[other])?;
                Some((distance(&faces[face], &faces[other]), part))
            });
            candidates
                .min_by(|a, b| a.0.total_cmp(&b.0))
                .map_or(0, |(_, part)| part)
        })
        .collect()
}

/// Propose direct, high-confidence links to established profiles, keeping
/// every source profile addressable for undo. When previously linked groups
/// grow, retain their direction instead of flipping identities on a size tie.
/// A newly observed joint photo or ambiguous match revokes the suggestion.
fn suggest_merges(people: &mut [Person], centroids: &HashMap<String, Centroid>) {
    let mut order: Vec<_> = (0..people.len()).collect();
    order.sort_unstable_by_key(|&index| {
        let person = &people[index];
        (
            person.name.trim().is_empty(),
            person.suggested_merge_into.is_some(),
            std::cmp::Reverse(person.file_ids.len()),
            &person.source_id,
        )
    });
    let mut anchors: Vec<Anchor<'_>> = Vec::new();
    for index in order {
        let person = &mut people[index];
        person.suggested_merge_into = None;
        let Some(center) = centroids
            .get(&person.source_id)
            .filter(|c| valid(c, person))
        else {
            continue;
        };
        if person.name.trim().is_empty() {
            let mut first = (f32::INFINITY, 0);
            let mut runner_up = f32::INFINITY;
            for (i, anchor) in anchors.iter().enumerate() {
                let score = distance(&center.center, anchor.center);
                if score < first.0 {
                    runner_up = first.0;
                    first = (score, i);
                } else if score < runner_up {
                    runner_up = score;
                }
            }
            let limit = if center.photos >= MIN_ANCHOR_PHOTOS {
                MAX_GROUP_DISTANCE
            } else {
                MAX_FRAGMENT_DISTANCE
            };
            if first.0 <= limit && runner_up - first.0 >= AMBIGUITY_MARGIN {
                let anchor = &mut anchors[first.1];
                // Include previously attached siblings in the collision check.
                if !person.file_ids.iter().any(|id| anchor.files.contains(id)) {
                    person.suggested_merge_into = Some(anchor.id.clone());
                    anchor.files.extend(&person.file_ids);
                    continue;
                }
            }
        }
        if person.file_ids.len() >= MIN_ANCHOR_PHOTOS {
            anchors.push(Anchor {
                id: person.source_id.clone(),
                center: &center.center,
                files: person.file_ids.iter().copied().collect(),
            });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn person(id: &str, files: &[i64]) -> Person {
        Person {
            source_id: id.into(),
            name: String::new(),
            file_ids: files.into(),
            avatar: String::new(),
            avatar_mime: String::new(),
            avatar_file_id: None,
            faces: Vec::new(),
            similar: Vec::new(),
            suggested_merge_into: None,
        }
    }

    fn prototype(n: usize, angle: f32) -> Centroid {
        let mut center = vec![0.0; DIMENSIONS];
        center[0] = angle.cos();
        center[1] = angle.sin();
        Centroid { photos: n, center }
    }

    #[test]
    fn neighbors_are_listed_closest_first_without_joining_anyone() {
        let mut people = [
            person("a", &[1, 2, 3]),
            person("b", &[1, 5, 6]),
            person("c", &[1, 7]),
            person("d", &[8]),
            person("incomplete", &[9]),
        ];
        let vectors = HashMap::from([
            ("a".into(), prototype(3, 0.0)),
            ("b".into(), prototype(3, 0.8)),
            ("c".into(), prototype(2, 0.5)),
            ("d".into(), prototype(1, 3.0)),
            ("incomplete".into(), prototype(2, 0.0)),
        ]);
        relate(&mut people, &vectors);
        assert_eq!(people[0].similar, [("c".into(), 122), ("b".into(), 303)]);
        assert_eq!(people[1].similar, [("c".into(), 45), ("a".into(), 303)]);
        assert!(people[3].similar.is_empty());
        assert!(people[4].similar.is_empty());
        assert!(people.iter().all(|p| p.suggested_merge_into.is_none()));
    }

    #[test]
    fn a_profile_falls_apart_where_only_one_unclear_face_connects_it() {
        let faces = |angles: &[f32]| -> Vec<Vec<f32>> {
            angles.iter().map(|&a| prototype(1, a).center).collect()
        };
        // Immich would join all of these through the face in the middle: it
        // is 0.36 away from both sides, which are themselves unrelated.
        let mixed = [1.76, 0.0, 0.1, 0.88, 1.77, 0.2, 1.78, 0.3];
        assert_eq!(parts(&faces(&mixed)), [1, 0, 0, 0, 1, 0, 1, 0]);
        // Gradual changes, such as a child growing up, stay together.
        let years: Vec<f32> = (0..30).map(|i| i as f32 * 0.1).collect();
        assert_eq!(parts(&faces(&years)), [0; 30]);
        assert_eq!(parts(&faces(&[0.0, 2.0])), [0, 0]);
        assert!(parts(&[]).is_empty());
    }

    #[test]
    fn reversible_links_are_direct_and_disallow_joint_photos() {
        let mut people = [
            person("a", &[1, 2, 3]),
            person("b", &[4]),
            person("c", &[4, 5]),
            person("d", &[2]),
        ];
        let vectors = HashMap::from([
            ("a".into(), prototype(3, 0.0)),
            ("b".into(), prototype(1, 0.3)),
            ("c".into(), prototype(2, 0.4)),
            ("d".into(), prototype(1, 0.1)),
        ]);
        suggest_merges(&mut people, &vectors);
        assert_eq!(people[2].suggested_merge_into.as_deref(), Some("a"));
        assert_eq!(people[1].suggested_merge_into, None);
        assert_eq!(people[3].suggested_merge_into, None);
        people[2].file_ids[1] = 3;
        suggest_merges(&mut people, &vectors);
        assert_eq!(people[2].suggested_merge_into, None);
        assert_eq!(people[1].suggested_merge_into.as_deref(), Some("a"));
    }

    #[test]
    fn stable_profiles_require_stronger_evidence_than_fragments() {
        let mut people = [person("a", &[1, 2, 3, 4]), person("b", &[5, 6, 7])];
        let mut vectors = HashMap::from([
            ("a".into(), prototype(4, 0.0)),
            ("b".into(), prototype(3, 0.63_f32.acos())),
        ]);
        // Two clearly established identities with center distance 0.37.
        suggest_merges(&mut people, &vectors);
        assert!(people.iter().all(|p| p.suggested_merge_into.is_none()));
        // A 0.2 distance between two stable groups still qualifies.
        vectors.insert("b".into(), prototype(3, 0.80_f32.acos()));
        suggest_merges(&mut people, &vectors);
        assert_eq!(people[1].suggested_merge_into.as_deref(), Some("a"));
        // A smaller fragment is allowed a wider threshold, but the link
        // must be rechecked once the fragment becomes a stable group.
        people[1].file_ids = vec![5];
        vectors.insert("b".into(), prototype(1, 0.63_f32.acos()));
        suggest_merges(&mut people, &vectors);
        assert_eq!(people[1].suggested_merge_into.as_deref(), Some("a"));
        people[1].file_ids = vec![5, 6, 7];
        vectors.insert("b".into(), prototype(3, 0.63_f32.acos()));
        suggest_merges(&mut people, &vectors);
        assert_eq!(people[1].suggested_merge_into, None);
    }

    #[test]
    fn abstains_on_ambiguous_named_unrelated_or_incomplete_groups() {
        let mut people = [
            person("a", &[1, 2, 3]),
            person("b", &[4, 5, 6]),
            person("c", &[7]),
        ];
        let mut vectors = HashMap::from([
            ("a".into(), prototype(3, 0.0)),
            ("b".into(), prototype(3, 1.2)),
            ("c".into(), prototype(1, 0.6)),
        ]);
        suggest_merges(&mut people, &vectors);
        assert!(people.iter().all(|p| p.suggested_merge_into.is_none()));
        for invalid in [
            prototype(1, 3.0),
            prototype(2, 0.0),
            prototype(1, f32::NAN),
            Centroid {
                photos: 1,
                center: vec![0.0; 8],
            },
        ] {
            vectors.insert("c".into(), invalid);
            suggest_merges(&mut people, &vectors);
            assert_eq!(people[2].suggested_merge_into, None);
        }
        vectors.insert("c".into(), prototype(1, 0.1));
        people[2].name = "Explicit identity".into();
        suggest_merges(&mut people, &vectors);
        assert_eq!(people[2].suggested_merge_into, None);
    }
}
