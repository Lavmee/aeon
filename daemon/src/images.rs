//! Pictures for a phone, one at a time as it shows them. Transcript lines go to phones without
//! their pictures' bytes (`light`): a screenshot outweighs the rest of its session. Here a picture
//! is found again by its place: the line, and its number among the line's pictures. A picture
//! file Claude gave the person (`SendUserFile`) is one of its line's pictures too, read from
//! where the line says it is. A file a phone sent comes from the uploads folder, and from nowhere
//! else.

use std::fs::File;
use std::io::{BufRead, BufReader, Seek, SeekFrom};
use std::path::Path;

use aeon_proto::MAX_UPLOAD_BYTES;
use anyhow::{Context, Result, bail};
use serde_json::Value;

use crate::index::Index;

/// A picture: its type, and its bytes in base64.
#[derive(Debug, PartialEq)]
pub struct Picture {
    pub media_type: String,
    pub data: String,
}

/// The `index`-th picture of line `line` of the transcript. Blocking.
pub fn of_line(index: &Index, transcript: &Path, line: u64, picture: u32) -> Result<Picture> {
    let (offset, count) = index.locate(transcript, line)?;
    if line >= count {
        bail!("the transcript has no line {line}");
    }
    let mut file = File::open(transcript).with_context(|| format!("opening {}", transcript.display()))?;
    file.seek(SeekFrom::Start(offset))?;
    let mut bytes = Vec::new();
    BufReader::new(file).read_until(b'\n', &mut bytes)?;
    let value: Value = serde_json::from_slice(&bytes).context("the line is not JSON")?;
    match nth(&value, picture).with_context(|| format!("line {line} has no picture {picture}"))? {
        Place::Inline { media_type, data } => {
            Ok(Picture { media_type: media_type.to_string(), data: data.to_string() })
        }
        Place::File(path) => picture_file(Path::new(path)),
    }
}

/// Where a line has a picture: its bytes in the line itself, or in a file the line names.
#[derive(Debug, PartialEq)]
enum Place<'a> {
    Inline { media_type: &'a str, data: &'a str },
    File(&'a str),
}

/// The `n`-th picture of a line, counted as the protocol says: the blocks of its message (or of
/// a message sent while Claude worked), a tool result's own blocks where the result is, and after
/// them the picture files the line's call gave the person.
fn nth(line: &Value, n: u32) -> Option<Place<'_>> {
    let blocks = line
        .pointer("/message/content")
        .or_else(|| line.pointer("/attachment/prompt"))
        .and_then(Value::as_array)
        .map(Vec::as_slice)
        .unwrap_or_default();
    let own: Vec<&Value> = blocks
        .iter()
        .flat_map(|block| match block.get("type").and_then(Value::as_str) {
            Some("tool_result") => {
                block.get("content").and_then(Value::as_array).map(|inner| inner.iter().collect()).unwrap_or_default()
            }
            _ => vec![block],
        })
        .filter(|b| b.get("type").and_then(Value::as_str) == Some("image"))
        .collect();
    let Some(image) = own.get(n as usize) else {
        let given = given_files(line.pointer("/toolUseResult/attachments"));
        return given.iter().filter(|file| file.picture).nth(n as usize - own.len()).map(|file| Place::File(file.path));
    };
    let source = image.get("source")?;
    if source.get("type").and_then(Value::as_str) != Some("base64") {
        return None;
    }
    Some(Place::Inline {
        media_type: source.get("media_type").and_then(Value::as_str).unwrap_or("image/png"),
        data: source.get("data").and_then(Value::as_str)?,
    })
}

/// A file a call gave the person, as Claude Code records it with the call's result.
#[derive(Debug, PartialEq)]
pub struct GivenFile<'a> {
    pub path: &'a str,
    /// A picture a phone can ask for: one of its line's pictures, after the blocks' own.
    pub picture: bool,
    /// A picture's size in pixels, when Claude Code measured it.
    pub size: Option<(u32, u32)>,
}

/// The files the call of a line gave the person, in order, from the `attachments` of the line's
/// `toolUseResult`. A picture is one Claude Code found on this computer (`pathValidated`, and by
/// its whole path; a file it only passed on is there by its name alone) and of a type a phone
/// draws.
pub fn given_files(attachments: Option<&Value>) -> Vec<GivenFile<'_>> {
    let files = attachments.and_then(Value::as_array).map(Vec::as_slice).unwrap_or_default();
    files
        .iter()
        .filter_map(|file| {
            let path = file.get("path")?.as_str()?;
            let flag = |key: &str| file.get(key).and_then(Value::as_bool) == Some(true);
            let pixels = |key: &str| file.get(key).and_then(Value::as_u64).filter(|n| *n > 0).map(|n| n as u32);
            let found = flag("pathValidated") && Path::new(path).is_absolute();
            Some(GivenFile {
                path,
                picture: flag("isImage") && found && media_type(Path::new(path)).is_some(),
                size: pixels("image_width").zip(pixels("image_height")),
            })
        })
        .collect()
}

/// A picture file, whole. Blocking.
fn picture_file(path: &Path) -> Result<Picture> {
    let media_type = media_type(path).context("not a picture")?;
    let len = std::fs::metadata(path).context("the file is no longer on the Mac")?.len();
    if len > MAX_UPLOAD_BYTES as u64 {
        bail!("the picture is too large");
    }
    let bytes = std::fs::read(path).with_context(|| format!("reading {}", path.display()))?;
    Ok(Picture { media_type: media_type.to_string(), data: data_encoding::BASE64.encode(&bytes) })
}

/// A picture a phone sent, from the uploads folder `dir` only. Blocking.
pub fn uploaded(dir: &Path, path: &str) -> Result<Picture> {
    let dir = dir.canonicalize().context("no uploads folder")?;
    // Resolved first: `..` or a link can't lead out of the folder.
    let path = Path::new(path).canonicalize().context("the file is no longer on the Mac")?;
    if !path.starts_with(&dir) {
        bail!("only files sent from a phone can be fetched");
    }
    picture_file(&path)
}

/// How much of a picture's base64 is read for its size: its header, and a JPEG's frame header
/// past its metadata.
const HEADER_BASE64: usize = 96 * 1024;

/// A picture's width and height in pixels, from its header (PNG, JPEG, GIF, WebP), so that a phone
/// can give it room at its proportions before the bytes come.
pub fn dimensions(base64: &str) -> Option<(u32, u32)> {
    let head = &base64.as_bytes()[..base64.len().min(HEADER_BASE64) / 4 * 4];
    let bytes = data_encoding::BASE64.decode(head).ok()?;
    let b = bytes.as_slice();
    let be16 = |at: usize| Some(u16::from_be_bytes(b.get(at..at + 2)?.try_into().ok()?) as u32);
    let be32 = |at: usize| Some(u32::from_be_bytes(b.get(at..at + 4)?.try_into().ok()?));
    let le16 = |at: usize| Some(u16::from_le_bytes(b.get(at..at + 2)?.try_into().ok()?) as u32);
    let le24 = |at: usize| Some(u32::from_le_bytes([*b.get(at)?, *b.get(at + 1)?, *b.get(at + 2)?, 0]));
    let size = if b.starts_with(b"\x89PNG\r\n\x1a\n") {
        (be32(16)?, be32(20)?)
    } else if b.starts_with(b"GIF8") {
        (le16(6)?, le16(8)?)
    } else if b.starts_with(b"RIFF") && b.get(8..12) == Some(b"WEBP") {
        match b.get(12..16)? {
            b"VP8X" => (le24(24)? + 1, le24(27)? + 1),
            b"VP8L" => {
                let bits = u32::from_le_bytes(b.get(21..25)?.try_into().ok()?);
                ((bits & 0x3fff) + 1, ((bits >> 14) & 0x3fff) + 1)
            }
            b"VP8 " => (le16(26)? & 0x3fff, le16(28)? & 0x3fff),
            _ => return None,
        }
    } else if b.starts_with(&[0xff, 0xd8]) {
        // Segment by segment to the frame header, which says the size.
        let mut at = 2;
        loop {
            if *b.get(at)? != 0xff {
                return None;
            }
            let marker = *b.get(at + 1)?;
            if matches!(marker, 0xc0..=0xcf) && !matches!(marker, 0xc4 | 0xc8 | 0xcc) {
                break (be16(at + 7)?, be16(at + 5)?);
            }
            at += 2 + be16(at + 2)? as usize;
        }
    } else {
        return None;
    };
    (size.0 > 0 && size.1 > 0).then_some(size)
}

/// A picture's type by its name.
fn media_type(path: &Path) -> Option<&'static str> {
    let ext = path.extension()?.to_str()?.to_ascii_lowercase();
    Some(match ext.as_str() {
        "jpg" | "jpeg" => "image/jpeg",
        "png" => "image/png",
        "gif" => "image/gif",
        "webp" => "image/webp",
        "heic" => "image/heic",
        "heif" => "image/heif",
        "tif" | "tiff" => "image/tiff",
        "bmp" => "image/bmp",
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// A folder of the test's own, emptied first.
    fn scratch(name: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("ccr-images-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn image(data: &str) -> Value {
        json!({"type": "image", "source": {"type": "base64", "media_type": "image/jpeg", "data": data}})
    }

    #[test]
    fn counts_a_lines_pictures_as_the_protocol_does() {
        let line = json!({"type": "user", "message": {"content": [
            image("A"),
            {"type": "text", "text": "и вот"},
            {"type": "tool_result", "tool_use_id": "t", "content": [{"type": "text", "text": "shot"}, image("B")]},
            image("C"),
        ]}});
        let inline = |data| Some(Place::Inline { media_type: "image/jpeg", data });
        assert_eq!(nth(&line, 0), inline("A"));
        assert_eq!(nth(&line, 1), inline("B"));
        assert_eq!(nth(&line, 2), inline("C"));
        assert_eq!(nth(&line, 3), None);

        // A message sent while Claude worked.
        let queued = json!({"type": "attachment", "attachment": {"type": "queued_command", "prompt": [image("Q")]}});
        assert_eq!(nth(&queued, 0), inline("Q"));
        // Bytes the line no longer has.
        let url = json!({"type": "user", "message": {"content": [{"type": "image", "source": {"type": "url", "url": "https://x"}}]}});
        assert_eq!(nth(&url, 0), None);
    }

    #[test]
    fn picture_files_given_to_the_person_come_after_the_blocks_pictures() {
        let given = |path: &str, picture: bool, validated: bool| {
            json!({"path": path, "size": 3, "isImage": picture, "pathValidated": validated,
                "image_width": 780, "image_height": 1688})
        };
        let line = json!({
            "type": "user",
            "message": {"content": [
                {"type": "tool_result", "tool_use_id": "t", "content": [{"type": "text", "text": "3 files"}, image("A")]},
            ]},
            "toolUseResult": {"caption": "Screens", "attachments": [
                given("/s/one.png", true, true),
                given("/s/notes.md", false, true),
                // Passed on from elsewhere: its name, with no file here to read.
                given("two.png", true, false),
                // A picture by Claude Code's reckoning, of a type no phone draws.
                given("/s/logo.svg", true, true),
                // Not a whole path: it would be read from wherever the daemon runs.
                given("s/four.png", true, true),
                given("/s/three.JPG", true, true),
            ]},
        });
        assert_eq!(nth(&line, 0), Some(Place::Inline { media_type: "image/jpeg", data: "A" }));
        assert_eq!(nth(&line, 1), Some(Place::File("/s/one.png")));
        assert_eq!(nth(&line, 2), Some(Place::File("/s/three.JPG")));
        assert_eq!(nth(&line, 3), None);
        let files = given_files(line.pointer("/toolUseResult/attachments"));
        assert_eq!(files.iter().map(|f| f.picture).collect::<Vec<_>>(), vec![true, false, false, false, false, true]);
        assert_eq!(files[0], GivenFile { path: "/s/one.png", picture: true, size: Some((780, 1688)) });
        // A result that gave nothing, or whose `attachments` are something else.
        assert!(given_files(None).is_empty());
        assert!(given_files(Some(&json!("none"))).is_empty());
        assert!(given_files(Some(&json!([{"name": "x"}, 7]))).is_empty());
    }

    #[test]
    fn a_picture_file_given_is_read_where_the_line_says() {
        let dir = scratch("given");
        let shot = dir.join("shot.png");
        std::fs::write(&shot, [1u8, 2, 3]).unwrap();
        let result = |path: &std::path::Path| {
            json!({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "t", "content": "ok"}]},
                "toolUseResult": {"attachments": [{"path": path, "size": 3, "isImage": true, "pathValidated": true}]}})
        };
        let path = dir.join("s.jsonl");
        let lines = [result(&shot), result(&dir.join("gone.png"))];
        std::fs::write(&path, lines.iter().map(|l| format!("{l}\n")).collect::<String>()).unwrap();
        let index = Index::default();
        assert_eq!(
            of_line(&index, &path, 0, 0).unwrap(),
            Picture { media_type: "image/png".into(), data: "AQID".into() }
        );
        // Cleared away since: an error, as for a line without the picture.
        assert!(of_line(&index, &path, 1, 0).is_err());
        assert!(of_line(&index, &path, 0, 1).is_err());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn reads_a_pictures_size_from_its_header() {
        let b64 = |bytes: &[u8]| data_encoding::BASE64.encode(bytes);
        let mut png = b"\x89PNG\r\n\x1a\n\0\0\0\x0dIHDR".to_vec();
        png.extend(1206u32.to_be_bytes());
        png.extend(2622u32.to_be_bytes());
        png.extend([8, 6, 0, 0, 0]);
        assert_eq!(dimensions(&b64(&png)), Some((1206, 2622)));

        let mut gif = b"GIF89a".to_vec();
        gif.extend(320u16.to_le_bytes());
        gif.extend(200u16.to_le_bytes());
        assert_eq!(dimensions(&b64(&gif)), Some((320, 200)));

        let mut webp = b"RIFF\0\0\0\0WEBPVP8X\x0a\0\0\0\0\0\0\0".to_vec();
        webp.extend(&(1599u32.to_le_bytes()[..3]));
        webp.extend(&(899u32.to_le_bytes()[..3]));
        assert_eq!(dimensions(&b64(&webp)), Some((1600, 900)));

        // A JPEG: start, an APP0 segment, then the frame header.
        let mut jpeg = vec![0xff, 0xd8, 0xff, 0xe0, 0x00, 0x06, b'J', b'F', b'I', b'F'];
        jpeg.extend([0xff, 0xc0, 0x00, 0x11, 0x08]);
        jpeg.extend(768u16.to_be_bytes());
        jpeg.extend(1024u16.to_be_bytes());
        jpeg.extend([0u8; 12]);
        assert_eq!(dimensions(&b64(&jpeg)), Some((1024, 768)));

        assert_eq!(dimensions("not base64!"), None);
        assert_eq!(dimensions(&b64(b"plain text, not a picture")), None);
    }

    #[test]
    fn finds_the_picture_of_a_transcript_line() {
        let dir = scratch("line");
        let path = dir.join("s.jsonl");
        let lines = [
            json!({"type": "user", "message": {"content": "привет"}}),
            json!({"type": "user", "message": {"content": [image("XYZ")]}}),
        ];
        std::fs::write(&path, lines.iter().map(|l| format!("{l}\n")).collect::<String>()).unwrap();
        let index = Index::default();
        assert_eq!(of_line(&index, &path, 1, 0).unwrap().data, "XYZ");
        assert!(of_line(&index, &path, 0, 0).is_err());
        assert!(of_line(&index, &path, 2, 0).is_err());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn gives_only_pictures_phones_sent() {
        let home = scratch("uploads");
        let uploads = home.join("uploads");
        std::fs::create_dir_all(&uploads).unwrap();
        std::fs::write(uploads.join("a.jpg"), [1u8, 2, 3]).unwrap();
        std::fs::write(uploads.join("notes.txt"), "x").unwrap();
        std::fs::write(home.join("secret.png"), [9u8]).unwrap();

        let photo = uploaded(&uploads, &uploads.join("a.jpg").to_string_lossy()).unwrap();
        assert_eq!(photo, Picture { media_type: "image/jpeg".into(), data: "AQID".into() });
        assert!(uploaded(&uploads, &uploads.join("notes.txt").to_string_lossy()).is_err());
        assert!(uploaded(&uploads, &home.join("secret.png").to_string_lossy()).is_err());
        assert!(uploaded(&uploads, &uploads.join("../secret.png").to_string_lossy()).is_err());
        assert!(uploaded(&uploads, &uploads.join("gone.jpg").to_string_lossy()).is_err());
        let _ = std::fs::remove_dir_all(&home);
    }
}
