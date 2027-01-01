//! Typed searches for the photos which a worker recognized. Its model is much
//! larger than Ente's own, but its text half, SigLIP 2, still runs on a phone.

use std::{
    cmp::Reverse,
    collections::{BinaryHeap, HashMap},
    fs,
    sync::{Mutex, PoisonError},
};

use crate::{
    error::{MlError, MlResult},
    inference::BackendSession,
    models::Model,
    runtime::MlRuntimeView,
    types::ClipResult,
};

use super::finish_embedding;

const TOKEN_COUNT: usize = 64;
const PADDING: i32 = 0;
const END: i32 = 1;

static WORDS: Mutex<Option<(String, Words)>> = Mutex::new(None);

pub(crate) fn run_scene_text_query(
    runtime: &MlRuntimeView<'_>,
    query: &str,
    words_path: &str,
) -> MlResult<ClipResult> {
    let token_ids = {
        let mut words = WORDS.lock().unwrap_or_else(PoisonError::into_inner);
        if words.as_ref().is_none_or(|(path, _)| path != words_path) {
            let text = fs::read_to_string(words_path)
                .map_err(|e| MlError::Runtime(format!("failed to read the scene words: {e}")))?;
            *words = Some((words_path.to_owned(), Words::parse(&text)?));
        }
        words.as_ref().map(|(_, words)| words.tokenize(query))
    }
    .ok_or_else(|| MlError::Runtime("scene words unavailable".to_owned()))?;
    let (shape, output) = runtime.run(Model::SceneText, |session| {
        session.run_i32_f32(&token_ids, &[1, TOKEN_COUNT as i64])
    })?;
    finish_embedding("scene text", shape, output)
}

pub(crate) fn release_words() {
    *WORDS.lock().unwrap_or_else(PoisonError::into_inner) = None;
}

/// The model's pieces of text, each with its number. Two neighbors can merge
/// when their union is a piece as well, and the lowest number goes first.
struct Words {
    numbers: HashMap<String, i32>,
    /// For characters which are not a piece of their own.
    bytes: [i32; 256],
}

impl Words {
    fn parse(text: &str) -> MlResult<Self> {
        let invalid = || MlError::Runtime("invalid scene words".to_owned());
        let text = text.strip_suffix('\n').ok_or_else(invalid)?;
        let mut numbers = HashMap::new();
        for (number, line) in (0..).zip(text.split('\n')) {
            numbers.insert(unescape(line), number);
        }
        let mut bytes = [0; 256];
        for (byte, entry) in (0..=u8::MAX).zip(&mut bytes) {
            // A tab is only there as a piece of its own.
            *entry = numbers
                .remove(&format!("<0x{byte:02X}>"))
                .or_else(|| {
                    let piece = char::from(byte).to_string();
                    byte.is_ascii().then(|| numbers.get(&piece).copied())?
                })
                .ok_or_else(invalid)?;
        }
        Ok(Self { numbers, bytes })
    }

    fn tokenize(&self, query: &str) -> Vec<i32> {
        let mut ids = self.merge(&normalize(query));
        ids.truncate(TOKEN_COUNT - 1);
        ids.push(END);
        ids.resize(TOKEN_COUNT, PADDING);
        ids
    }

    fn merge(&self, text: &str) -> Vec<i32> {
        // Pieces are ranges of the text, as a list linked by their starts.
        // A merged piece keeps the left start and the right one's end is empty.
        let starts: Vec<usize> = text.char_indices().map(|(at, _)| at).collect();
        let count = starts.len();
        let start = |piece: usize| starts.get(piece).copied().unwrap_or(text.len());
        let mut next: Vec<usize> = (1..=count).collect();
        let mut previous: Vec<Option<usize>> = (0..count).map(|i| i.checked_sub(1)).collect();
        let number = |from: usize, to: usize| {
            let piece = text.get(start(from)..start(to))?;
            self.numbers.get(piece).copied()
        };
        let known: Vec<bool> = (0..count).map(|i| number(i, i + 1).is_some()).collect();
        let mut waiting = BinaryHeap::new();
        let consider = |waiting: &mut BinaryHeap<_>, next: &[usize], left: usize| {
            let middle = next[left];
            // A character made of bytes never merges.
            if middle < count && known[left] && known[middle] {
                let end = next[middle];
                if let Some(rank) = number(left, end) {
                    waiting.push(Reverse((rank, left, middle, end)));
                }
            }
        };
        for left in 0..count {
            consider(&mut waiting, &next, left);
        }
        let mut alive = vec![true; count];
        while let Some(Reverse((_, left, middle, end))) = waiting.pop() {
            // One of the two was merged with something else in the meantime.
            if !alive[left] || next[left] != middle || !alive[middle] || next[middle] != end {
                continue;
            }
            alive[middle] = false;
            next[left] = end;
            if end < count {
                previous[end] = Some(left);
            }
            consider(&mut waiting, &next, left);
            if let Some(before) = previous[left] {
                consider(&mut waiting, &next, before);
            }
        }
        let mut ids = Vec::new();
        let mut piece = 0;
        while piece < count {
            match number(piece, next[piece]) {
                Some(id) => ids.push(id),
                None => ids.extend(
                    text[start(piece)..start(next[piece])]
                        .bytes()
                        .map(|byte| self.bytes[usize::from(byte)]),
                ),
            }
            piece = next[piece];
        }
        ids
    }
}

/// Like the texts which the model was trained with.
fn normalize(query: &str) -> String {
    let text: String = query
        .chars()
        .map(|c| if c == '_' { ' ' } else { c })
        .filter(|c| !c.is_ascii_punctuation())
        .collect();
    let words: Vec<String> = text.split_whitespace().map(str::to_lowercase).collect();
    words.join("▁")
}

fn unescape(line: &str) -> String {
    let mut result = String::with_capacity(line.len());
    let mut chars = line.chars();
    while let Some(c) = chars.next() {
        match c {
            '\\' => result.extend(chars.next().map(|c| if c == 'n' { '\n' } else { c })),
            c => result.push(c),
        }
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    fn words(pieces: &[&str]) -> Words {
        let bytes = (0..256).map(|byte| match byte {
            0x09 => "\t".to_owned(),
            _ => format!("<0x{byte:02X}>"),
        });
        let special = ["<pad>", "<eos>"].map(str::to_owned);
        let lines: Vec<String> = special
            .into_iter()
            .chain(bytes)
            .chain(pieces.iter().map(|&piece| piece.to_owned()))
            .collect();
        Words::parse(&(lines.join("\n") + "\n")).unwrap()
    }

    fn pieces(words: &Words, query: &str) -> Vec<i32> {
        let ids = words.tokenize(query);
        assert_eq!(ids.len(), TOKEN_COUNT);
        let end = ids.iter().position(|&id| id == END).unwrap();
        assert!(ids[end + 1..].iter().all(|&id| id == PADDING));
        ids[..end].iter().map(|id| id - 258).collect()
    }

    #[test]
    fn merges_the_lowest_number_first() {
        let words = words(&["bc", "ab", "abc", "a", "b", "c", "▁", "▁a"]);
        assert_eq!(pieces(&words, "abc"), [2]);
        assert_eq!(pieces(&words, "ab"), [1]);
        // "bc" goes first, and then nothing matches the first "a".
        assert_eq!(pieces(&words, "abab c"), [1, 1, 6, 5]);
        assert_eq!(pieces(&words, "aab"), [3, 1]);
        assert_eq!(pieces(&words, "b a"), [4, 7]);
        assert!(pieces(&words, "").is_empty());
    }

    #[test]
    fn cleans_the_query_and_spells_unknown_characters() {
        let words = words(&["c", "a", "t", "ca", "▁"]);
        assert_eq!(pieces(&words, "  Ca_T?! "), [3, 4, 2]);
        assert_eq!(words.merge("é"), [2 + 0xC3, 2 + 0xA9]);
        assert_eq!(unescape(r"a\\n\n"), "a\\n\n");
        let long = "cat ".repeat(100);
        let ids = words.tokenize(&long);
        assert_eq!((ids.len(), ids[TOKEN_COUNT - 1]), (TOKEN_COUNT, END));
        assert!(Words::parse("<pad>\n").is_err());
    }
}
