//! What an edit changed, a line at a time.

use std::time::Duration;

use serde::Serialize;
use similar::{ChangeTag, TextDiff};

/// How many unchanged lines are shown around a change.
const CONTEXT: usize = 3;
/// How many lines are shown. More than this, and nobody reads it on a phone.
const LINE_LIMIT: usize = 1000;
/// Only so many characters of a line are shown.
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
                .take(LINE_LIMIT + 1 - line_count)
                .map(|change| {
                    let (kind, index) = match change.tag() {
                        ChangeTag::Equal => (LineKind::Same, change.new_index()),
                        ChangeTag::Insert => (LineKind::Added, change.new_index()),
                        ChangeTag::Delete => (LineKind::Removed, change.old_index()),
                    };
                    let text = change.value().trim_end_matches(['\r', '\n']);
                    Line {
                        kind,
                        number: index.unwrap_or_default() + 1,
                        text: text.chars().take(WIDTH_LIMIT).collect(),
                    }
                })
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
}
