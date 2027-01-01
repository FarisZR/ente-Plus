//! Camera RAW files embed the JPEG the camera rendered. Use that picture for
//! recognition instead of developing sensor data, which needs per-model color
//! and lens support. Ente's own thumbnail covers files without a usable one.

use std::collections::HashMap;

// Keep in step with `_rawImageExtensions` in the mobile app.
const EXTENSIONS: [&str; 25] = [
    "arw", "sr2", "srf", "cr2", "cr3", "crw", "nef", "nrw", "dng", "orf", "raf", "rw2", "pef",
    "srw", "3fr", "fff", "rwl", "x3f", "iiq", "kdc", "dcr", "mrw", "erf", "mef", "raw",
];

pub(super) fn is_raw(name: &str) -> bool {
    name.rsplit_once('.').is_some_and(|(stem, extension)| {
        !stem.is_empty() && EXTENSIONS.iter().any(|e| extension.eq_ignore_ascii_case(e))
    })
}

pub(super) struct Preview<'a> {
    pub width: u32,
    pub height: u32,
    jpeg: &'a [u8],
    orientation: Option<u8>,
}

impl Preview<'_> {
    /// Many cameras only record the rotation next to the sensor data. Add it
    /// to the extracted JPEG, since faces on their side are rarely detected.
    pub fn to_jpeg(&self) -> Vec<u8> {
        let mut bytes = Vec::with_capacity(self.jpeg.len() + 36);
        bytes.extend_from_slice(&self.jpeg[..2]);
        if let Some(orientation) = self.orientation {
            bytes.extend_from_slice(b"\xff\xe1\x00\x22Exif\0\0MM\0\x2a\0\0\0\x08\0\x01");
            bytes.extend_from_slice(b"\x01\x12\0\x03\0\0\0\x01\0");
            bytes.push(orientation);
            bytes.extend_from_slice(&[0; 6]);
        }
        bytes.extend_from_slice(&self.jpeg[2..]);
        bytes
    }
}

/// Embedded JPEGs in the order to try them: the smallest that fills `side`,
/// then larger ones, then whatever else there is by size. Sensor data is often a JPEG as well, either
/// lossless or cut into many equal tiles, and is never a complete picture.
pub(super) fn previews(data: &[u8], side: u32) -> Vec<Preview<'_>> {
    let container = container_orientation(data);
    let mut found = Vec::new();
    let mut sizes = HashMap::<(u32, u32), usize>::new();
    let mut at = 0;
    while let Some(offset) = data[at..].windows(3).position(|w| w == b"\xff\xd8\xff") {
        let start = at + offset;
        at = start + 2;
        let jpeg = &data[start..];
        if let Some(header) = frame(jpeg) {
            *sizes.entry((header.width, header.height)).or_default() += 1;
            found.push(Preview {
                width: header.width,
                height: header.height,
                jpeg,
                orientation: match header.orientation {
                    Some(_) => None,
                    None => container,
                },
            });
        }
    }
    found.retain(|p| sizes[&(p.width, p.height)] <= 3);
    found.sort_by_key(|p| {
        let area = i64::from(p.width) * i64::from(p.height);
        let fills = p.width.max(p.height) >= side;
        (!fills, if fills { area } else { -area })
    });
    found
}

struct Frame {
    width: u32,
    height: u32,
    orientation: Option<u8>,
}

/// Read up to the frame header. Only 8-bit baseline, extended and progressive
/// JPEGs with one or three components can be displayed.
fn frame(jpeg: &[u8]) -> Option<Frame> {
    let mut at = 2;
    let mut orientation = None;
    // A random match in compressed data fails within a few markers.
    for _ in 0..256 {
        while *jpeg.get(at)? == 0xff && *jpeg.get(at + 1)? == 0xff {
            at += 1;
        }
        if jpeg[at] != 0xff {
            return None;
        }
        let marker = jpeg[at + 1];
        let length = usize::from(u16::from_be_bytes(*jpeg.get(at + 2..)?.first_chunk()?));
        let segment = jpeg.get(at + 4..at + 2 + length.max(2))?;
        match marker {
            0xc0..=0xc2 => {
                let &[8, h1, h2, w1, w2, components, ..] = segment else {
                    return None;
                };
                let (width, height) = (
                    u32::from(u16::from_be_bytes([w1, w2])),
                    u32::from(u16::from_be_bytes([h1, h2])),
                );
                return (matches!(components, 1 | 3) && width > 0 && height > 0).then_some(Frame {
                    width,
                    height,
                    orientation,
                });
            }
            0xe1 => {
                if let Some(exif) = segment.strip_prefix(b"Exif\0\0") {
                    orientation = orientation.or_else(|| tiff_orientation(exif));
                }
            }
            0xc4 | 0xcc | 0xdb | 0xdd | 0xe0..=0xef | 0xfe => {}
            _ => return None,
        }
        at += 2 + length;
    }
    None
}

fn container_orientation(data: &[u8]) -> Option<u8> {
    if data.get(4..8) == Some(b"ftyp") {
        // Canon CR3 keeps the first TIFF directory in its own small box.
        let head = &data[..data.len().min(64 * 1024)];
        let at = head.windows(4).position(|w| w == b"CMT1")?;
        return tiff_orientation(&data[at + 4..]);
    }
    tiff_orientation(data)
}

/// The version number varies between TIFF based RAW formats and is ignored.
fn tiff_orientation(tiff: &[u8]) -> Option<u8> {
    let little = match tiff.get(..2)? {
        b"II" => true,
        b"MM" => false,
        _ => return None,
    };
    let short = |at: usize| {
        let bytes = *tiff.get(at..)?.first_chunk()?;
        Some(if little {
            u16::from_le_bytes(bytes)
        } else {
            u16::from_be_bytes(bytes)
        })
    };
    let long = *tiff.get(4..)?.first_chunk()?;
    let directory = usize::try_from(if little {
        u32::from_le_bytes(long)
    } else {
        u32::from_be_bytes(long)
    })
    .ok()?;
    let entries = directory.checked_add(2)?;
    (0..usize::from(short(directory)?))
        .map(|index| entries.saturating_add(index * 12))
        .find(|&at| short(at) == Some(0x0112))
        .and_then(|at| short(at.checked_add(8)?))
        .and_then(|value| u8::try_from(value).ok())
        .filter(|value| (1..=8).contains(value))
}

#[cfg(test)]
mod tests {
    use super::*;
    use jpeg_encoder::{ColorType, Encoder};

    fn jpeg(width: u16, height: u16) -> Vec<u8> {
        let mut bytes = vec![];
        Encoder::new(&mut bytes, 90)
            .encode(
                &vec![111; usize::from(width) * usize::from(height) * 3],
                width,
                height,
                ColorType::Rgb,
            )
            .unwrap();
        bytes
    }

    fn sizes(data: &[u8], side: u32) -> Vec<(u32, u32)> {
        previews(data, side)
            .iter()
            .map(|p| (p.width, p.height))
            .collect()
    }

    /// A little-endian header and directory with only an orientation.
    fn container(orientation: u8) -> Vec<u8> {
        let mut tiff = b"II\x2a\0\x08\0\0\0\x01\0\x12\x01\x03\0\x01\0\0\0".to_vec();
        tiff.extend_from_slice(&[orientation, 0, 0, 0, 0, 0, 0, 0]);
        tiff
    }

    #[test]
    fn recognizes_raw_names() {
        for name in ["PXL_1.RAW-02.ORIGINAL.dng", "a.ARW", "b.Cr3"] {
            assert!(is_raw(name), "{name}");
        }
        for name in ["a.jpg", "dng", ".dng", "a.dng.jpg", "a.psd"] {
            assert!(!is_raw(name), "{name}");
        }
    }

    #[test]
    fn orders_pictures_and_ignores_sensor_data() {
        let mut data = container(1);
        data.extend(jpeg(16, 12));
        let mut lossless = jpeg(320, 240);
        let sof = lossless.windows(2).position(|w| w == b"\xff\xc0").unwrap();
        lossless[sof + 1] = 0xc3;
        data.extend(lossless);
        data.extend(b"\xff\xd8\xff\xff\xff");
        data.extend(jpeg(64, 48));
        data.extend(jpeg(32, 24));
        for _ in 0..4 {
            data.extend(jpeg(256, 256));
        }
        data.extend(b"\xff\xd8\xff\xe1\xff");
        assert_eq!(sizes(&data, 100), [(64, 48), (32, 24), (16, 12)]);
        assert_eq!(sizes(&data, 30), [(32, 24), (64, 48), (16, 12)]);
        for end in (0..data.len()).step_by(61) {
            previews(&data[..end], 30);
        }
    }

    #[test]
    fn rotates_by_the_container_unless_the_picture_has_its_own_orientation() {
        let mut data = container(6);
        data.extend(jpeg(64, 48));
        let rotated = previews(&data, 64)[0].to_jpeg();
        let image = ente_image::decode::decode_image_from_bytes(&rotated).unwrap();
        assert_eq!((image.dimensions.width, image.dimensions.height), (48, 64));

        let mut data = container(1);
        data.extend(&rotated);
        let nested = previews(&data, 64)[0].to_jpeg();
        let image = ente_image::decode::decode_image_from_bytes(&nested).unwrap();
        assert_eq!((image.dimensions.width, image.dimensions.height), (48, 64));
    }
}
