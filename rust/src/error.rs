//! What can go wrong, in the terms the app shows to people.

use std::fmt;

/// Why an operation failed. Swift maps each code to its own error type and wording.
///
/// The numbers are part of the C interface: add new ones, never renumber.
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TernErrorCode {
    /// Something in this library went wrong that no one planned for (a caught panic, say).
    Internal = 1,

    /// No key exchange in common. The detail lists the server's, separated by commas.
    NoCommonKeyExchange = 10,
    /// The server only offers 256-bit key exchanges. The detail names the one it would have used.
    WeakKeyExchange = 11,
    /// No packet cipher in common. The detail lists the server's.
    NoCommonCipher = 12,
    /// No host key algorithm in common. The detail lists the server's.
    NoCommonHostKey = 13,
    /// The server speaks a different SSH version. The detail is its greeting.
    UnsupportedProtocol = 14,
    /// The server answered with something that isn't SSH.
    MalformedServerHello = 15,
    /// The server didn't finish its greeting in time.
    ServerSilent = 16,
    /// The server couldn't prove it owns its host key.
    BadHostKeySignature = 17,
    /// The app turned the server's host key down.
    HostKeyRejected = 18,

    /// The account doesn't allow public key sign-in.
    PublicKeyNotAccepted = 30,
    /// The server turned the key down.
    AuthenticationFailed = 31,
    /// The key was right, but the server wants another sign-in step as well.
    MoreAuthenticationNeeded = 32,
    /// The key couldn't sign: the user cancelled Face ID, or the Secure Enclave refused.
    SigningFailed = 33,
    /// The server only takes RSA signatures made with SHA-1.
    RsaSha1Only = 34,

    /// The connection is gone.
    ConnectionClosed = 50,
    /// The network failed. Swift holds the reason, since it owns the socket.
    TransportFailed = 51,
    /// The server hung up and said why. The detail is its message.
    ServerDisconnected = 52,
    /// The server broke the SSH protocol. The detail says how.
    Protocol = 53,

    /// The server refused to open a session channel. The detail says why.
    ChannelRefused = 60,
    PtyRefused = 61,
    ShellRefused = 62,
    ExecRefused = 63,

    /// The text isn't a private key.
    KeyNotPrivateKey = 80,
    /// The text is a public key.
    KeyIsPublic = 81,
    /// The key is protected by a passphrase.
    KeyEncrypted = 82,
    /// The key is damaged.
    KeyCorrupt = 83,
    /// The key type isn't supported. The detail names it.
    KeyUnsupported = 84,
    /// The key breaks Tern's key policy. The detail says how.
    KeyDisallowed = 85,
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

/// Text from the server, safe to show: one line, no control characters, and not too long.
pub(crate) fn printable(text: &str) -> String {
    const LIMIT: usize = 200;
    let mut shown: String = text
        .chars()
        .map(|c| if c.is_control() { ' ' } else { c })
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
        let long = printable(&"x".repeat(500));
        assert_eq!(long.chars().count(), 201);
        assert!(long.ends_with('…'));
    }
}
