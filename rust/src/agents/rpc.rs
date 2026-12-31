//! JSON-RPC, as far as ACP needs it: a message per line, in both directions.
//!
//! The parameters stay JSON here. What to make of them is up to the conversation, which has to get
//! along with agents that are newer than Tern.

use serde::Serialize;
use serde_json::{Value, json};

/// The agent needs the user to sign in.
pub const AUTHENTICATION_REQUIRED: i64 = -32000;
/// Nobody knows this method here.
pub const METHOD_NOT_FOUND: i64 = -32601;

/// Why a request failed.
#[derive(Debug, Clone, PartialEq)]
#[must_use]
pub struct Failure {
    pub code: i64,
    pub message: String,
    pub data: Value,
}

/// A message, whoever sent it.
#[derive(Debug, Clone, PartialEq)]
pub enum Message {
    Request {
        id: Value,
        method: String,
        params: Value,
    },
    Notification {
        method: String,
        params: Value,
    },
    Response {
        id: Value,
        result: Result<Value, Failure>,
    },
}

impl Message {
    /// Reads a line. `None` if it isn't a message, such as a warning that ended up in between.
    #[must_use]
    pub fn parse(line: &str) -> Option<Self> {
        let Value::Object(mut message) = serde_json::from_str(line).ok()? else {
            return None;
        };
        let id = message.remove("id");
        if let Some(Value::String(method)) = message.remove("method") {
            let params = message.remove("params").unwrap_or_default();
            return Some(match id {
                Some(id) => Self::Request { id, method, params },
                None => Self::Notification { method, params },
            });
        }
        let result = match message.remove("error") {
            Some(error) => Err(Failure {
                code: error["code"].as_i64().unwrap_or_default(),
                message: error["message"].as_str().unwrap_or_default().to_owned(),
                data: error["data"].clone(),
            }),
            None => Ok(message.remove("result")?),
        };
        Some(Self::Response { id: id?, result })
    }
}

/// The line that asks for something.
#[must_use]
pub fn request<P>(id: &str, method: &str, params: P) -> String
where
    P: Serialize,
{
    json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}).to_string()
}

/// The line that says something without waiting for an answer.
#[must_use]
pub fn notification<P>(method: &str, params: P) -> String
where
    P: Serialize,
{
    json!({"jsonrpc": "2.0", "method": method, "params": params}).to_string()
}

/// The line that answers a request.
#[must_use]
pub fn response<R>(id: &Value, result: R) -> String
where
    R: Serialize,
{
    json!({"jsonrpc": "2.0", "id": id, "result": result}).to_string()
}

/// The line that turns a request down, because Tern doesn't know what it is.
#[must_use]
pub fn unknown_method(id: &Value, method: &str) -> String {
    let error = json!({"code": METHOD_NOT_FOUND, "message": format!("Method not found: {method}")});
    json!({"jsonrpc": "2.0", "id": id, "error": error}).to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_every_kind_of_message() {
        let request = request("a-1", "session/new", json!({"cwd": "/a"}));
        assert_eq!(
            Message::parse(&request),
            Some(Message::Request {
                id: json!("a-1"),
                method: "session/new".to_owned(),
                params: json!({"cwd": "/a"}),
            })
        );
        assert_eq!(
            Message::parse(&notification("session/cancel", json!({}))),
            Some(Message::Notification {
                method: "session/cancel".to_owned(),
                params: json!({}),
            })
        );
        assert_eq!(
            Message::parse(&response(&json!(0), Value::Null)),
            Some(Message::Response {
                id: json!(0),
                result: Ok(Value::Null),
            }),
            "some answer with nothing"
        );
        let failure = Failure {
            code: METHOD_NOT_FOUND,
            message: "Method not found: fs/write".to_owned(),
            data: Value::Null,
        };
        assert_eq!(
            Message::parse(&unknown_method(&json!(7), "fs/write")),
            Some(Message::Response {
                id: json!(7),
                result: Err(failure),
            })
        );
    }

    #[test]
    fn ignores_everything_else() {
        for line in [
            "",
            "warning: old config",
            "[1]",
            "{}",
            "{\"id\": 1}",
            "{\"a\":",
        ] {
            assert_eq!(Message::parse(line), None, "{line:?}");
        }
    }

    #[test]
    fn a_message_is_one_line() {
        let line = request("a", "session/prompt", json!({"text": "two\nlines\u{2028}"}));
        assert!(!line.contains('\n'));
    }
}
