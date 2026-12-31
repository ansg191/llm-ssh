//! What an edit changed, a line at a time.

use std::iter;
use std::time::Duration;

use serde::Serialize;
use similar::{ChangeTag, TextDiff};

/// How many unchanged lines are shown around a change.
const CONTEXT: usize = 3;
/// How many lines are shown. More than this, and nobody reads it on a phone.
const LINE_LIMIT: usize = 1000;
/// How many characters are in a line. What's longer goes on in the next one: the app can't lay out
/// lines of any length, and nobody should allow a change that they don't see.
const WIDTH_LIMIT: usize = 1000;
/// How long the comparison may take. After that the rest counts as changed.
const TIME_LIMIT: Duration = Duration::from_millis(200);

/// A change to a file.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Diff {
    /// The file, relative to the session's folder if it's in there.
    pub path: String,
    /// There was no such file before.
    pub is_new: bool,
    /// How many lines are new.
    pub added: usize,
    /// How many lines are gone.
    pub removed: usize,
    /// The changes with a few lines around them. Those that are close together are one hunk.
    pub hunks: Vec<Vec<Line>>,
    /// Whether there are more lines than these.
    pub is_cut: bool,
}

/// Which of the two files a line is in.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum LineKind {
    Same,
    Added,
    Removed,
}

/// A line in the old file, the new one, or both.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Line {
    pub kind: LineKind,
    /// Its number in the new file, or in the old one if it's gone, counted from 1.
    pub number: usize,
    pub text: String,
    /// Whether this is the rest of a long line that starts above.
    pub is_continued: bool,
}

/// Splits a line into parts that aren't too long. An empty line is one part.
fn parts(line: &str) -> impl Iterator<Item = &str> {
    let mut rest = Some(line);
    iter::from_fn(move || {
        let line = rest?;
        let end = line.char_indices().nth(WIDTH_LIMIT);
        let (part, more) = match end {
            Some((end, _)) => (&line[..end], Some(&line[end..])),
            None => (line, None),
        };
        rest = more;
        Some(part)
    })
}

impl Diff {
    /// Compares two versions of a file. Without an old one, the file is new.
    #[must_use]
    pub fn new(path: String, old: Option<&str>, new: &str) -> Self {
        let diff = TextDiff::configure()
            .timeout(TIME_LIMIT)
            .diff_lines(old.unwrap_or_default(), new);
        let count = |tag| {
            let changes = diff.iter_all_changes();
            changes.filter(|change| change.tag() == tag).count()
        };
        let (added, removed) = (count(ChangeTag::Insert), count(ChangeTag::Delete));

        let mut line_count = 0;
        let mut hunks = Vec::new();
        for operations in diff.grouped_ops(CONTEXT) {
            let changes = operations
                .iter()
                .flat_map(|operation| diff.iter_changes(operation));
            let lines: Vec<_> = changes
                .flat_map(|change| {
                    let (kind, index) = match change.tag() {
                        ChangeTag::Equal => (LineKind::Same, change.new_index()),
                        ChangeTag::Insert => (LineKind::Added, change.new_index()),
                        ChangeTag::Delete => (LineKind::Removed, change.old_index()),
                    };
                    let line = change.value().trim_end_matches(['\r', '\n']);
                    parts(line).enumerate().map(move |(part, text)| Line {
                        kind,
                        number: index.unwrap_or_default() + 1,
                        text: text.to_owned(),
                        is_continued: part > 0,
                    })
                })
                .take(LINE_LIMIT + 1 - line_count)
                .collect();
            line_count += lines.len();
            hunks.push(lines);
            if line_count > LINE_LIMIT {
                break;
            }
        }
        let is_cut = line_count > LINE_LIMIT;
        if is_cut && let Some(hunk) = hunks.last_mut() {
            hunk.pop();
        }
        Self {
            path,
            is_new: old.is_none(),
            added,
            removed,
            hunks,
            is_cut,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn numbers_the_lines_of_both_files() {
        let old: String = (1..=20).map(|n| format!("{n}\n")).collect();
        let new = old.replace("\n5\n", "\nfive\nand a half\n");
        let diff = Diff::new("a".to_owned(), Some(&old), &new);
        assert_eq!((diff.added, diff.removed, diff.is_new), (2, 1, false));
        let shown: Vec<_> = diff.hunks[0]
            .iter()
            .map(|line| format!("{:?} {} {}", line.kind, line.number, line.text))
            .collect();
        assert_eq!(
            shown,
            [
                "Same 2 2",
                "Same 3 3",
                "Same 4 4",
                "Removed 5 5",
                "Added 5 five",
                "Added 6 and a half",
                "Same 7 6",
                "Same 8 7",
                "Same 9 8",
            ]
        );
        assert_eq!(diff.hunks.len(), 1);
        assert!(!diff.is_cut);
    }

    #[test]
    fn a_new_file_only_has_new_lines() {
        let diff = Diff::new("a".to_owned(), None, "one\ntwo");
        assert_eq!((diff.added, diff.removed, diff.is_new), (2, 0, true));
        assert_eq!(Diff::new("a".to_owned(), Some(""), "").hunks.len(), 0);
    }

    #[test]
    fn a_long_diff_is_cut_but_counted_in_full() {
        let new = "x\n".repeat(3 * LINE_LIMIT);
        let diff = Diff::new("a".to_owned(), None, &new);
        assert_eq!(diff.added, 3 * LINE_LIMIT);
        assert_eq!(diff.hunks[0].len(), LINE_LIMIT);
        assert!(diff.is_cut);
        let diff = Diff::new("a".to_owned(), None, &"x\n".repeat(LINE_LIMIT));
        assert!(!diff.is_cut);
    }

    #[test]
    fn a_long_line_goes_on_in_the_next() {
        let start = "é".repeat(2 * WIDTH_LIMIT);
        let (old, new) = (format!("{start}safe\n"), format!("{start}not safe\n"));
        let diff = Diff::new("a".to_owned(), Some(&old), &new);
        assert_eq!((diff.added, diff.removed), (1, 1));
        let lines = diff.hunks[0].iter();
        let lines: Vec<_> = lines
            .map(|line| (line.kind, line.number, line.is_continued, line.text.len()))
            .collect();
        let full = 2 * WIDTH_LIMIT;
        assert_eq!(
            lines,
            [
                (LineKind::Removed, 1, false, full),
                (LineKind::Removed, 1, true, full),
                (LineKind::Removed, 1, true, 4),
                (LineKind::Added, 1, false, full),
                (LineKind::Added, 1, true, full),
                (LineKind::Added, 1, true, 8),
            ]
        );
        assert_eq!(diff.hunks[0][5].text, "not safe");

        // The parts count as lines when there are too many.
        let new = "x\n".repeat(LINE_LIMIT - 1) + &"y".repeat(WIDTH_LIMIT + 1);
        let diff = Diff::new("a".to_owned(), None, &new);
        assert_eq!(diff.added, LINE_LIMIT);
        assert_eq!(diff.hunks[0].len(), LINE_LIMIT);
        assert!(diff.is_cut);
    }
}
