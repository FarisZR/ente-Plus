use serde::{Deserialize, Serialize};

use crate::ml_db::try_file_id_from_face_id;

/// A face grouped outside the local ML index, such as by the Enhanced People
/// worker. Supplying these replaces the people stored in the index. Scenes
/// still come from the index.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct RecognizedFace {
    /// `{file}_{left}_{top}_{right}_{bottom}`, as in the index. Edges are in
    /// units of 1/100000 of the image size.
    pub face_id: String,
    pub person_id: String,
    /// Includes the faces which do not belong to any person.
    pub faces_in_photo: u32,
    pub blur: f64,
}

impl RecognizedFace {
    pub(crate) fn file_id(&self) -> Option<i64> {
        try_file_id_from_face_id(&self.face_id)
    }

    pub(crate) fn area(&self) -> f64 {
        let edges: Vec<f64> = self
            .face_id
            .split('_')
            .skip(1)
            .filter_map(|edge| edge.parse::<f64>().ok())
            .map(|edge| edge / 100_000.0)
            .collect();
        match edges[..] {
            [left, top, right, bottom] => (right - left).max(0.0) * (bottom - top).max(0.0),
            _ => 0.0,
        }
    }
}
