use std::{
    io::{self, Cursor, Write},
    path::Path,
};

use anyhow::{Result, ensure};
use ente_core::{Session, b64, crypto::Header, http};
use ente_image::{
    BoundedDecodeOptions, DecodedImage, Dimensions, ImageError, ImageInput,
    decode::decode_image_from_bytes, decode_bounded, image_compression::compress_decoded_to_jpeg,
};
use ente_live_photo::Component;
use ente_photos::files::{self, File, Kind};
use serde::Deserialize;

use super::raw;

// Bound both downloads and archive expansion. Never spill plaintext originals
// into the external library, even when a conversion is interrupted.
const MAX_BYTES: usize = 128 * 1024 * 1024;
const MAX_SIDE: u32 = 1600;
// Some cameras only store a small picture, or an icon, in a RAW file. Ente's
// thumbnail can be larger, so compare the two below this size.
const MIN_RAW_SIDE: u32 = 1080;

#[derive(Default)]
struct Buffer {
    data: Vec<u8>,
    discard: bool,
}

impl Write for Buffer {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        if !self.discard {
            if bytes.len() > MAX_BYTES - self.data.len() {
                return Err(io::Error::new(
                    io::ErrorKind::FileTooLarge,
                    "image too large",
                ));
            }
            self.data.extend_from_slice(bytes);
        }
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

#[cfg(test)]
fn encode(data: Vec<u8>, live: bool) -> Result<Vec<u8>> {
    compress(&decode(data, live)?)
}

fn compress(image: &DecodedImage) -> Result<Vec<u8>> {
    Ok(compress_decoded_to_jpeg(image, MAX_SIDE, 90)?)
}

fn decode(data: Vec<u8>, live: bool) -> Result<DecodedImage> {
    let data = if live {
        let [image, _video] = ente_live_photo::extract(Cursor::new(data), |component, _| {
            Ok(Buffer {
                discard: component == Component::Video,
                ..Default::default()
            })
        })?;
        image.writer.data
    } else {
        data
    };
    Ok(
        match decode_bounded(
            ImageInput::Bytes(&data),
            BoundedDecodeOptions {
                max_side: MAX_SIDE,
                ..Default::default()
            },
        ) {
            Ok(decoded) => decoded.image,
            // The streaming decoder intentionally rejects progressive JPEGs and
            // some PNG layouts. The general decoder enforces its own pixel and
            // allocation limits. Do not retry memory-limit failures.
            Err(ImageError::Decode(_) | ImageError::Unsupported(_)) => {
                decode_image_from_bytes(&data)?
            }
            Err(error) => return Err(error.into()),
        },
    )
}

/// The general decoder would read the icon at the start of most RAW files and
/// report success, so look for the camera's own rendering first.
fn decode_raw(data: Vec<u8>) -> Option<DecodedImage> {
    raw::previews(&data, MAX_SIDE)
        .iter()
        .find_map(|preview| decode(preview.to_jpeg(), false).ok())
        .or_else(|| decode(data, false).ok())
}

/// A permanent decode failure should not keep the next batch from starting.
/// Authentication, transport and disk errors are instead retried next pass.
pub(super) async fn download(
    session: &Session,
    file: &File,
    thumbnail_header: Option<&str>,
) -> Result<Option<Vec<u8>>> {
    let live = file.kind == Kind::LivePhoto;
    let raw = !live && raw::is_raw(&file.name);
    let mut decoded = match original(session, file).await? {
        Some(data) => {
            tokio::task::spawn_blocking(move || {
                if raw {
                    decode_raw(data)
                } else {
                    decode(data, live).ok()
                }
            })
            .await?
        }
        None => None,
    };
    // Formats this worker cannot read, such as Photoshop files, were still
    // opened by the phone or computer that uploaded them.
    if decoded
        .as_ref()
        .is_none_or(|image| raw && longest(image) < MIN_RAW_SIDE)
        && let Some(small) = thumbnail(session, file, thumbnail_header).await?
        && decoded
            .as_ref()
            .is_none_or(|image| longest(image) < longest(&small))
    {
        decoded = Some(small);
    }
    decoded.as_ref().map(compress).transpose()
}

fn longest(image: &DecodedImage) -> u32 {
    image.dimensions.width.max(image.dimensions.height)
}

async fn thumbnail(
    session: &Session,
    file: &File,
    header: Option<&str>,
) -> Result<Option<DecodedImage>> {
    let Some(header) = header
        .and_then(|header| b64::decode(header).ok())
        .and_then(|header| Header::try_from_slice(&header).ok())
    else {
        return Ok(None);
    };
    match files::thumbnail(session, file.id, &file.key, &header).await {
        Ok(data) => Ok(decode(data, false).ok()),
        // A missing or unreadable thumbnail is as permanent as the original.
        Err(
            files::Error::DownloadApiUnavailable(_)
            | files::Error::Crypto(_)
            | files::Error::Http(
                http::Error::Http { status: 400, .. } | http::Error::Api { status: 400, .. },
            ),
        ) => Ok(None),
        Err(error) => Err(error.into()),
    }
}

async fn original(session: &Session, file: &File) -> Result<Option<Vec<u8>>> {
    if file.size.is_some_and(|s| s > MAX_BYTES as u64) {
        return Ok(None);
    }
    Ok(
        match files::download(session, file.id, &file.key, &file.header, || {
            Ok(Buffer::default())
        })
        .await
        {
            Ok(source) => Some(source.data),
            Err(files::Error::Io(e) | files::Error::Crypto(ente_core::crypto::Error::Io(e)))
                if e.kind() == io::ErrorKind::FileTooLarge =>
            {
                None
            }
            Err(error) => return Err(error.into()),
        },
    )
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Face {
    pub person: Option<FacePerson>,
    bounding_box_x1: f64,
    bounding_box_y1: f64,
    bounding_box_x2: f64,
    bounding_box_y2: f64,
    image_width: u32,
    image_height: u32,
}

#[derive(Deserialize)]
pub(super) struct FacePerson {
    pub id: String,
}

impl Face {
    /// Crop from an eligible file instead of using a cached Immich thumbnail,
    /// whose source could already be private, excluded or in the trash.
    pub fn avatar(&self, path: &Path) -> Result<String> {
        let image = decode_bounded(
            ImageInput::Bytes(&std::fs::read(path)?),
            BoundedDecodeOptions {
                max_side: MAX_SIDE,
                ..Default::default()
            },
        )?
        .image;
        let Dimensions { width, height } = image.dimensions;
        ensure!(
            self.image_width > 0 && self.image_height > 0,
            "missing face dimensions"
        );
        let sx = f64::from(width) / f64::from(self.image_width);
        let sy = f64::from(height) / f64::from(self.image_height);
        let w = (self.bounding_box_x2 - self.bounding_box_x1) * sx;
        let h = (self.bounding_box_y2 - self.bounding_box_y1) * sy;
        ensure!(w > 0. && h > 0., "invalid face rectangle");
        let side = ((w.max(h) * 1.5).round() as u32).min(width).min(height);
        ensure!(side > 0, "empty face rectangle");
        let x = ((self.bounding_box_x1 * sx + (w - f64::from(side)) / 2.) as u32).min(width - side);
        let y =
            ((self.bounding_box_y1 * sy + (h - f64::from(side)) / 2.) as u32).min(height - side);
        let mut rgb = Vec::with_capacity((side * side * 3) as usize);
        for row in y..y + side {
            let at = ((row * width + x) * 3) as usize;
            rgb.extend_from_slice(&image.rgb[at..at + side as usize * 3]);
        }
        let crop = DecodedImage {
            dimensions: Dimensions {
                width: side,
                height: side,
            },
            rgb,
        };
        Ok(b64::encode(&compress_decoded_to_jpeg(&crop, 160, 85)?))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use jpeg_encoder::{ColorType, Encoder};

    #[test]
    fn converts_progressive_jpeg_to_a_bounded_preview() {
        let mut bytes = vec![];
        let mut encoder = Encoder::new(&mut bytes, 90);
        encoder.set_progressive(true);
        encoder
            .encode(&vec![111; 1700 * 24 * 3], 1700, 24, ColorType::Rgb)
            .unwrap();
        let preview = encode(bytes, false).unwrap();
        let decoded = decode_image_from_bytes(&preview).unwrap();
        assert_eq!(decoded.dimensions.width, MAX_SIDE);
        assert!(decoded.dimensions.height > 0);
    }

    #[test]
    fn live_photo_only_uses_the_still() {
        use zip::{ZipWriter, write::SimpleFileOptions};
        let mut bytes = vec![];
        Encoder::new(&mut bytes, 90)
            .encode(&[111; 24 * 24 * 3], 24, 24, ColorType::Rgb)
            .unwrap();
        let mut zip = ZipWriter::new(Cursor::new(Vec::new()));
        zip.start_file("image.jpg", SimpleFileOptions::default())
            .unwrap();
        zip.write_all(&bytes).unwrap();
        zip.start_file("video.mov", SimpleFileOptions::default())
            .unwrap();
        zip.write_all(b"private motion data").unwrap();
        let live = zip.finish().unwrap().into_inner();
        assert_eq!(encode(live, true).unwrap(), encode(bytes, false).unwrap());
    }

    const RAW: &[u8] = b"II*\0 no embedded picture";

    /// Serves one encrypted file the way Museum does and indexes it.
    async fn index(name: &str, original: &[u8], thumbnail: Option<&[u8]>) -> Option<(u32, u32)> {
        use ente_core::{
            crypto::{Key, SecretKey, blob},
            http::{ApiConfig, Auth},
        };
        let mut server = mockito::Server::new_async().await;
        let session = Session::new(
            ApiConfig {
                origin: server.url(),
                client_package: None,
                client_version: None,
                user_agent: None,
                auth: Some(Auth::User("test-token".into())),
            },
            1,
            Key::generate(),
            Key::generate(),
            SecretKey::generate(),
            None,
        )
        .unwrap();
        let key = Key::generate();
        let sealed = blob::encrypt(original, &key).unwrap();
        let small = thumbnail.map(|bytes| blob::encrypt(bytes, &key).unwrap());
        // An unused mock header still has to be a valid one.
        let header = b64::encode(
            small
                .as_ref()
                .unwrap_or(&sealed)
                .decryption_header
                .as_bytes(),
        );
        for (object, body) in [
            ("download", Some(&sealed.encrypted_data)),
            ("thumbnail", small.as_ref().map(|s| &s.encrypted_data)),
        ] {
            let route = server.mock("GET", &*format!("/files/{object}/v3/7"));
            let Some(body) = body else {
                route.with_status(404).create_async().await;
                continue;
            };
            let url = format!("{}/{object}", server.url());
            route
                .with_body(format!(r#"{{"url":"{url}"}}"#))
                .create_async()
                .await;
            let stored = server.mock("GET", &*format!("/{object}"));
            stored.with_body(body).create_async().await;
        }
        let file = File {
            id: 7,
            owner_id: 1,
            updated_at_micros: 0,
            name: name.into(),
            kind: Kind::Image,
            created_at_micros: 0,
            modified_at_micros: None,
            location: None,
            caption: None,
            edited_name: None,
            edited_time: None,
            hash: None,
            date_time: None,
            offset_time: None,
            duration_seconds: None,
            width: None,
            height: None,
            size: None,
            visibility: None,
            key,
            header: sealed.decryption_header,
        };
        download(&session, &file, Some(&header))
            .await
            .unwrap()
            .map(|jpeg| {
                let size = decode_image_from_bytes(&jpeg).unwrap().dimensions;
                (size.width, size.height)
            })
    }

    fn jpeg(width: u16, height: u16) -> Vec<u8> {
        let mut bytes = vec![];
        let rgb = vec![111; usize::from(width) * usize::from(height) * 3];
        Encoder::new(&mut bytes, 90)
            .encode(&rgb, width, height, ColorType::Rgb)
            .unwrap();
        bytes
    }

    #[tokio::test]
    async fn unreadable_originals_use_the_ente_thumbnail() {
        let small = jpeg(512, 384);
        for name in ["pixel.dng", "drawing.psd"] {
            assert_eq!(index(name, RAW, Some(&small)).await, Some((512, 384)));
            assert_eq!(index(name, RAW, None).await, None);
        }
    }

    #[tokio::test]
    async fn raw_files_use_the_larger_of_the_camera_preview_and_the_thumbnail() {
        let small = jpeg(512, 384);
        let camera = |width, height| [RAW, &jpeg(width, height)].concat();
        for (embedded, expected) in [
            (camera(160, 120), (512, 384)),
            (camera(800, 600), (800, 600)),
            (camera(1600, 1200), (1600, 1200)),
        ] {
            assert_eq!(
                index("camera.dng", &embedded, Some(&small)).await,
                Some(expected)
            );
        }
        // A missing thumbnail must not discard the only picture there is.
        assert_eq!(
            index("camera.dng", &camera(160, 120), None).await,
            Some((160, 120))
        );
    }

    #[tokio::test]
    async fn ordinary_photos_never_fall_back_while_readable() {
        assert_eq!(
            index("small.jpg", &jpeg(64, 48), Some(&jpeg(512, 384))).await,
            Some((64, 48))
        );
    }
}
