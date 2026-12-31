//! Makes sense of what an agent says about its tools.
//!
//! ACP leaves most of it to the agent. Both the command and the path may only be among the
//! parameters, under names of the agent's own.

use agent_client_protocol_schema::v1::{
    ContentBlock, ToolCallContent, ToolCallStatus, ToolCallUpdateFields, ToolKind as AcpToolKind,
};
use serde_json::Value;

use crate::remote;

use super::changes::{Status, Tool, ToolKind};
use super::diff::Diff;

/// How much of a tool's output is kept, in bytes.
const OUTPUT_LIMIT: usize = 32 * 1024;

/// Text in place of what Tern doesn't show.
#[must_use]
pub fn text(content: &ContentBlock) -> String {
    match content {
        ContentBlock::Text(content) => content.text.clone(),
        ContentBlock::ResourceLink(link) => format!("[{}]({})", link.name, link.uri),
        ContentBlock::Image(_) => "[image]".to_owned(),
        ContentBlock::Audio(_) => "[audio]".to_owned(),
        ContentBlock::Resource(_) | _ => "[file]".to_owned(),
    }
}

/// A path the way people read it: relative, if it's in the folder.
fn shown_path(path: &str, folder: Option<&str>) -> String {
    folder
        .and_then(|folder| path.strip_prefix(folder.trim_end_matches('/')))
        .and_then(|path| path.strip_prefix('/'))
        .filter(|path| !path.is_empty())
        .unwrap_or(path)
        .to_owned()
}

/// The command in a tool's parameters: a line for a shell, or a list of words.
///
/// Words with spaces and the like get quotes, so that it's clear where each of them ends.
fn command(input: &Value) -> Option<String> {
    let command = ["command", "cmd"]
        .iter()
        .find_map(|&name| input.get(name))?;
    match command {
        Value::String(command) => Some(command.clone()),
        Value::Array(words) => {
            let words = words
                .iter()
                .map(|word| word.as_str().map(remote::quote_if_needed));
            let words: Option<Vec<_>> = words.collect();
            Some(words?.join(" "))
        }
        _ => None,
    }
    .filter(|command| !command.is_empty())
}

fn string<'a>(input: &'a Value, names: &[&str]) -> Option<&'a str> {
    let mut values = names.iter().filter_map(|&name| input.get(name)?.as_str());
    values.find(|value| !value.is_empty())
}

/// The part of a long output that says the most: how a command ended, or how a file starts.
fn shortened(output: &str, keeps_end: bool) -> &str {
    if output.len() <= OUTPUT_LIMIT {
        output
    } else if keeps_end {
        &output[output.ceil_char_boundary(output.len() - OUTPUT_LIMIT)..]
    } else {
        &output[..output.floor_char_boundary(OUTPUT_LIMIT)]
    }
}

impl Tool {
    /// Takes over what an agent says is new. `folder` is the one that the session is in.
    pub fn update(&mut self, fields: ToolCallUpdateFields, folder: Option<&str>) {
        if let Some(kind) = fields.kind {
            self.kind = kind.into();
        }
        if let Some(status) = fields.status {
            self.status = status.into();
        }
        if let Some(title) = fields.title {
            self.title = title;
        }
        let input = fields.raw_input.unwrap_or_default();
        if let Some(command) = command(&input) {
            self.command = Some(command);
        }
        if let Some(working_folder) = string(&input, &["cwd", "workdir"]) {
            let is_elsewhere = Some(working_folder) != folder;
            self.folder = is_elsewhere.then(|| working_folder.to_owned());
        }
        // For a command, a location is where it runs.
        if self.kind != ToolKind::Execute {
            let locations = fields.locations.unwrap_or_default();
            let location = locations
                .first()
                .and_then(|location| location.path.to_str());
            let path = location.or_else(|| string(&input, &["path", "filePath", "file_path"]));
            if let Some(path) = path {
                self.path = Some(shown_path(path, folder));
            }
        }
        if let Some(content) = fields.content {
            self.set_content(&content, folder);
        }
        if !self.is_output_for_people
            && let Some(Value::String(output)) = fields.raw_output
        {
            self.set_output(&output);
        }
    }

    fn set_content(&mut self, content: &[ToolCallContent], folder: Option<&str>) {
        let mut texts = Vec::new();
        self.diffs.clear();
        for part in content {
            match part {
                ToolCallContent::Content(content) => texts.push(text(&content.content)),
                ToolCallContent::Diff(diff) => {
                    let path = shown_path(&diff.path.to_string_lossy(), folder);
                    let diff = Diff::new(path, diff.old_text.as_deref(), &diff.new_text);
                    self.diffs.push(diff);
                }
                ToolCallContent::Terminal(_) | ToolCallContent::Session(_) | _ => {}
            }
        }
        let output = texts.join("\n");
        self.is_output_for_people = !output.is_empty();
        self.set_output(&output);
    }

    fn set_output(&mut self, output: &str) {
        self.line_count = output.lines().count();
        let keeps_end = self.kind == ToolKind::Execute;
        self.output = shortened(output, keeps_end).to_owned();
    }
}

impl From<AcpToolKind> for ToolKind {
    fn from(kind: AcpToolKind) -> Self {
        match kind {
            AcpToolKind::Read => Self::Read,
            AcpToolKind::Edit => Self::Edit,
            AcpToolKind::Delete => Self::Delete,
            AcpToolKind::Move => Self::Move,
            AcpToolKind::Search => Self::Search,
            AcpToolKind::Execute => Self::Execute,
            AcpToolKind::Think => Self::Think,
            AcpToolKind::Fetch => Self::Fetch,
            AcpToolKind::SwitchMode => Self::SwitchMode,
            AcpToolKind::Other | _ => Self::Other,
        }
    }
}

impl From<ToolCallStatus> for Status {
    fn from(status: ToolCallStatus) -> Self {
        match status {
            ToolCallStatus::InProgress => Self::Running,
            ToolCallStatus::Completed => Self::Done,
            ToolCallStatus::Failed => Self::Failed,
            ToolCallStatus::Pending | _ => Self::Pending,
        }
    }
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    fn tool(updates: &[Value]) -> Tool {
        let mut tool = Tool::default();
        for update in updates {
            let fields: ToolCallUpdateFields = serde_json::from_value(update.clone()).unwrap();
            tool.update(fields, Some("/home/a/project"));
        }
        tool
    }

    #[test]
    fn finds_the_command_among_the_parameters() {
        let folder = "/home/a/project";
        let tool = tool(&[
            json!({"title": "shell", "kind": "execute", "locations": [{"path": folder}]}),
            json!({"title": "Counts", "rawInput": {"command": "wc -l a", "cwd": folder}}),
            json!({"status": "completed", "content": [
                {"type": "content", "content": {"type": "text", "text": "3 a\n"}},
                {"type": "hologram", "content": 1},
            ]}),
        ]);
        let expected = Tool {
            kind: ToolKind::Execute,
            status: Status::Done,
            title: "Counts".to_owned(),
            command: Some("wc -l a".to_owned()),
            output: "3 a\n".to_owned(),
            line_count: 1,
            is_output_for_people: true,
            ..Tool::default()
        };
        assert_eq!(tool, expected);
    }

    #[test]
    fn says_where_a_command_runs_if_that_is_elsewhere() {
        let tool = tool(&[
            json!({"kind": "execute", "rawInput": {"command": ["rm", "-r", "b"], "cwd": "/etc"}}),
        ]);
        assert_eq!(tool.command.as_deref(), Some("rm -r b"));
        assert_eq!(tool.folder.as_deref(), Some("/etc"));
    }

    #[test]
    fn a_command_can_move_back_to_the_folder_of_the_session() {
        let elsewhere = json!({"kind": "execute", "rawInput": {"command": "ls", "cwd": "/etc"}});
        let same = tool(&[elsewhere.clone(), json!({"rawInput": {"command": "ls -l"}})]);
        assert_eq!(same.folder.as_deref(), Some("/etc"), "nothing new about it");
        let back = json!({"rawInput": {"command": "ls", "cwd": "/home/a/project"}});
        assert_eq!(tool(&[elsewhere, back]).folder, None);
    }

    #[test]
    fn shows_where_the_words_of_a_command_end() {
        for (words, expected) in [
            (
                json!(["sh", "-c", "rm -rf project"]),
                "sh -c 'rm -rf project'",
            ),
            (
                json!(["ls", "--color=auto", "src/a.rs"]),
                "ls --color=auto src/a.rs",
            ),
            (
                json!(["echo", "", "it's", "$HOME"]),
                r"echo '' 'it'\''s' '$HOME'",
            ),
            (json!(["echo", "a\nb"]), "echo 'a\nb'"),
        ] {
            let tool = tool(&[json!({"kind": "execute", "rawInput": {"command": words}})]);
            assert_eq!(tool.command.as_deref(), Some(expected));
        }
    }

    #[test]
    fn the_latest_output_counts() {
        let content = json!([{"type": "content", "content": {"type": "text", "text": "2 files"}}]);
        let mut updates = vec![
            json!({"kind": "execute", "rawOutput": "a\n"}),
            json!({"status": "completed", "rawOutput": "a\nb\n"}),
        ];
        let returned = tool(&updates);
        assert_eq!((&*returned.output, returned.line_count), ("a\nb\n", 2));
        // What the agent wrote for people comes first, whatever the tool returns after that.
        updates.push(json!({"content": content}));
        updates.push(json!({"rawOutput": "{}"}));
        assert_eq!(tool(&updates).output, "2 files");
    }

    #[test]
    fn a_path_is_relative_to_the_folder() {
        for (path, expected) in [
            ("/home/a/project/src/b.rs", "src/b.rs"),
            ("/home/a/project2/b.rs", "/home/a/project2/b.rs"),
            ("/home/a/project", "/home/a/project"),
            ("b.rs", "b.rs"),
        ] {
            let tool = tool(&[json!({"kind": "read", "locations": [{"path": path}]})]);
            assert_eq!(tool.path.as_deref(), Some(expected), "{path}");
        }
        let tool = tool(&[json!({"kind": "edit", "rawInput": {"filePath": "b.rs"}})]);
        assert_eq!(tool.path.as_deref(), Some("b.rs"));
    }

    #[test]
    fn keeps_the_part_of_a_long_output_that_matters() {
        // Long lines, since there is one step per line, and Miri takes its time for each.
        let line = "é".repeat(499) + "\n";
        let count = OUTPUT_LIMIT / 500;
        let output = format!("start{}end", line.repeat(count));
        let update = |kind: &str| {
            json!({"kind": kind, "content": [
                {"type": "content", "content": {"type": "text", "text": output}},
            ]})
        };
        let command = tool(&[update("execute")]);
        assert!(command.output.ends_with("end") && command.output.len() <= OUTPUT_LIMIT);
        assert_eq!(command.line_count, count + 1);
        assert!(tool(&[update("read")]).output.starts_with("start"));
    }
}
