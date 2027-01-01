use serde::{Deserialize, Serialize};

use crate::recognized::RecognizedFace;

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct RewindRequest {
    pub year: i32,
    pub now: i64,
    pub utc_offset_seconds: i32,
    pub local_gallery_mode: bool,
    pub files: Vec<RewindFile>,
    pub people: Vec<RewindPerson>,
    pub me_person_id: Option<String>,
    /// Replaces the people in the ML index when present.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recognized_faces: Option<Vec<RecognizedFace>>,
    #[serde(default)]
    pub just_clustered: bool,
}

impl RewindRequest {
    pub(super) fn needs_indexed_faces(&self) -> bool {
        self.recognized_faces.is_none()
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct RewindFile {
    pub id: i64,
    pub creation_time: i64,
    pub local_time: i64,
    pub file_type: RewindFileType,
    pub location: Option<RewindLocation>,
    pub visibility: RewindVisibility,
    pub is_favourite: bool,
    pub is_junk: bool,
    pub is_screenshot: bool,
    pub shared_album_ids: Vec<i64>,
    pub like_count: u32,
}

pub struct RewindCoverageFile {
    pub id: i64,
    pub local_time: i64,
    pub file_type: RewindFileType,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum RewindFileType {
    Image,
    Video,
    LivePhoto,
    Other,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct RewindLocation {
    pub latitude: f64,
    pub longitude: f64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum RewindVisibility {
    Visible,
    Archived,
    Hidden,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct RewindPerson {
    pub id: String,
    pub is_ignored: bool,
    pub is_hidden_from_memories: bool,
}
