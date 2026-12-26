//! What can go wrong, in the terms the app shows to people.

use std::fmt;

/// Why an operation failed. Swift maps each code to its own error type and wording.
///
/// The numbers are part of the C interface: add new ones, never renumber. `code >> 4` is the
/// group: 1 for the handshake, 2 for signing in, 3 for the connection, 4 for channels and 5 for keys.
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TernErrorCode {
    /// Something in this library went wrong that no one planned for (a caught panic, say).
    Internal = 0x01,

    /// No key exchange in common. The detail lists the server's, separated by commas.
    NoCommonKeyExchange = 0x10,
    /// The server only offers 256-bit key exchanges. The detail names the one it would have used.
    WeakKeyExchange = 0x11,
    /// No packet cipher in common. The detail lists the server's.
    NoCommonCipher = 0x12,
    /// No host key algorithm in common. The detail lists the server's.
    NoCommonHostKey = 0x13,
    /// The server speaks a different SSH version. The detail is its greeting.
    UnsupportedProtocol = 0x14,
    /// The server answered with something that isn't SSH.
    MalformedServerHello = 0x15,
    /// The server didn't finish its greeting in time.
    ServerSilent = 0x16,
    /// The server couldn't prove it owns its host key.
    BadHostKeySignature = 0x17,
    /// The app turned the server's host key down.
    HostKeyRejected = 0x18,

    /// The account doesn't allow public key sign-in.
    PublicKeyNotAccepted = 0x20,
    /// The server turned the key down.
    AuthenticationFailed = 0x21,
    /// The key was right, but the server wants another sign-in step as well.
    MoreAuthenticationNeeded = 0x22,
    /// The key couldn't sign: the user cancelled Face ID, or the Secure Enclave refused.
    SigningFailed = 0x23,
    /// The server only takes RSA signatures made with SHA-1.
    RsaSha1Only = 0x24,

    /// The connection is gone.
    ConnectionClosed = 0x30,
    /// The network failed. Swift holds the reason, since it owns the socket.
    TransportFailed = 0x31,
    /// The server hung up and said why. The detail is its message.
    ServerDisconnected = 0x32,
    /// The server broke the SSH protocol. The detail says how.
    Protocol = 0x33,

    /// The server refused to open a session channel. The detail says why.
    ChannelRefused = 0x40,
    /// The server refused to give the shell a terminal.
    PtyRefused = 0x41,
    /// The server refused to start a shell.
    ShellRefused = 0x42,
    /// The server refused to run the command.
    ExecRefused = 0x43,

    /// The text isn't a private key.
    KeyNotPrivateKey = 0x50,
    /// The text is a public key.
    KeyIsPublic = 0x51,
    /// The key is protected by a passphrase.
    KeyEncrypted = 0x52,
    /// The key is damaged.
    KeyCorrupt = 0x53,
    /// The key type isn't supported. The detail names it.
    KeyUnsupported = 0x54,
    /// The key breaks Tern's key policy. The detail says how.
    KeyDisallowed = 0x55,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Error {
    pub code: TernErrorCode,
    pub detail: String,
}

pub type Result<T, E = Error> = std::result::Result<T, E>;

impl Error {
    pub fn new(code: TernErrorCode, detail: impl Into<String>) -> Self {
        Self {
            code,
            detail: detail.into(),
        }
    }
}

impl From<TernErrorCode> for Error {
    fn from(code: TernErrorCode) -> Self {
        Self::new(code, "")
    }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.detail.is_empty() {
            write!(f, "{:?}", self.code)
        } else {
            write!(f, "{:?}: {}", self.code, self.detail)
        }
    }
}

impl std::error::Error for Error {}

/// Text from the server, safe to show: one line, in the order it was sent, and not too long.
pub fn printable(text: &str) -> String {
    const LIMIT: usize = 200;
    // Unicode's own line breaks, and the marks that change which way text runs.
    let misleads = |c| matches!(c, '\u{61c}' | '\u{200e}' | '\u{200f}' | '\u{2028}'..='\u{202e}' | '\u{2066}'..='\u{2069}');
    let mut shown: String = text
        .chars()
        .map(|c| {
            if c.is_control() || misleads(c) {
                ' '
            } else {
                c
            }
        })
        .take(LIMIT)
        .collect();
    if text.chars().nth(LIMIT).is_some() {
        shown.push('…');
    }
    shown.trim().to_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn server_text_is_cleaned() {
        assert_eq!(printable("bye\r\n\u{1b}[31mnow\n"), "bye   [31mnow");
        // Line breaks that aren't control characters, and marks that turn the text around.
        assert_eq!(
            printable("a\u{2028}b\u{2029}c\u{202e}d\u{2066}e\u{2069}f\u{200f}g\u{61c}h"),
            "a b c d e f g h"
        );
        // Persian and emoji need the joiners.
        assert_eq!(
            printable("می\u{200c}خواهم 👩\u{200d}💻"),
            "می\u{200c}خواهم 👩\u{200d}💻"
        );
        let long = printable(&"x".repeat(500));
        assert_eq!(long.chars().count(), 201);
        assert!(long.ends_with('…'));
    }
}
