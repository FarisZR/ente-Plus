//! A second, reversible pass over the groups Immich created. This does not
//! change Immich's assignments. Only a group ID, never a vector, leaves the
//! trusted worker in the encrypted profile.
use std::collections::{HashMap, HashSet};

use super::Person;

const DIMENSIONS: usize = 512;
const MIN_ANCHOR_PHOTOS: usize = 3;
// Averaging many embeddings pulls even distinct relatives' centers closer.
// Require stronger evidence when both sides already form stable groups.
const MAX_FRAGMENT_DISTANCE: f32 = 0.42;
const MAX_GROUP_DISTANCE: f32 = 0.32;
const AMBIGUITY_MARGIN: f32 = 0.065;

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

/// Propose direct, high-confidence links to established profiles, keeping
/// every source profile addressable for undo. When previously linked groups
/// grow, retain their direction instead of flipping identities on a size tie.
/// A newly observed joint photo or ambiguous match revokes the suggestion.
pub fn suggest_merges(people: &mut [Person], centroids: &HashMap<String, Centroid>) {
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
