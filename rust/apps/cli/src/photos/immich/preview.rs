use std::{
    io::{self, Cursor, Write},
    path::Path,
};

use anyhow::{Result, ensure};
use ente_core::{Session, b64};
use ente_image::{
    BoundedDecodeOptions, DecodedImage, Dimensions, ImageError, ImageInput,
    decode::decode_image_from_bytes, decode_bounded, image_compression::compress_decoded_to_jpeg,
};
use ente_live_photo::Component;
use ente_photos::files::{self, File, Kind};
use serde::Deserialize;

// Bound both downloads and archive expansion. Never spill plaintext originals
// into the external library, even when a conversion is interrupted.
const MAX_BYTES: usize = 128 * 1024 * 1024;
const MAX_SIDE: u32 = 1600;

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

fn encode(data: Vec<u8>, live: bool) -> Result<Vec<u8>> {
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
    let decoded = match decode_bounded(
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
        Err(ImageError::Decode(_) | ImageError::Unsupported(_)) => decode_image_from_bytes(&data)?,
        Err(error) => return Err(error.into()),
    };
    Ok(compress_decoded_to_jpeg(&decoded, MAX_SIDE, 90)?)
}

/// A permanent decode failure should not keep the next batch from starting.
/// Authentication, transport and disk errors are instead retried next pass.
pub(super) async fn download(session: &Session, file: &File) -> Result<Option<Vec<u8>>> {
    if file.size.is_some_and(|s| s > MAX_BYTES as u64) {
        return Ok(None);
    }
    let source = match files::download(session, file.id, &file.key, &file.header, || {
        Ok(Buffer::default())
    })
    .await
    {
        Ok(source) => source,
        Err(files::Error::Io(e) | files::Error::Crypto(ente_core::crypto::Error::Io(e)))
            if e.kind() == io::ErrorKind::FileTooLarge =>
        {
            return Ok(None);
        }
        Err(error) => return Err(error.into()),
    };
    let live = file.kind == Kind::LivePhoto;
    let jpeg = tokio::task::spawn_blocking(move || encode(source.data, live)).await?;
    Ok(jpeg.ok())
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
}
