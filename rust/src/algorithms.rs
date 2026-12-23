//! Which SSH algorithms Tern offers, and what it says when a server has none of them.

use std::borrow::Cow;
use std::sync::Arc;
use std::time::Duration;

use russh::client::Config;
use russh::keys::{Algorithm, EcdsaCurve, HashAlg};
use russh::{AlgorithmKind, Limits, Preferred, SshId, cipher, compression, kex, mac};

use crate::error::{Error, TernErrorCode, printable};

/// Key exchanges, best first. Under RFC 4253 §7.1 the first one that the server also has wins.
///
/// The hybrids protect today's sessions from a quantum computer later. An attacker has to break both
/// halves, so ML-KEM-768 with X25519 is not a 256-bit elliptic curve exchange in disguise.
/// Without a hybrid, Tern asks for P-384 or P-521 and nothing smaller.
const KEX: &[kex::Name] = &[
    kex::MLKEM1024NISTP384_SHA384,
    kex::MLKEM768X25519_SHA256,
    kex::ECDH_SHA2_NISTP384,
    kex::ECDH_SHA2_NISTP521,
    kex::EXTENSION_SUPPORT_AS_CLIENT,
    kex::EXTENSION_OPENSSH_STRICT_KEX_AS_CLIENT,
];

/// The 256-bit exchanges that Tern turns down, to name the one a server would have used.
const WEAK_KEX: &[&str] = &[
    "ecdh-sha2-nistp256",
    "curve25519-sha256",
    "curve25519-sha256@libssh.org",
];

/// Server host key algorithms, in the order that Tern has always asked for them.
///
/// A server with several keys shows the first match, and the app remembers that one. Changing the
/// order of the first four would warn people of a changed key on servers they already trust, so add
/// new algorithms at the end.
const HOST_KEYS: &[Algorithm] = &[
    Algorithm::Ed25519,
    ecdsa(EcdsaCurve::NistP384),
    ecdsa(EcdsaCurve::NistP256),
    ecdsa(EcdsaCurve::NistP521),
    rsa(HashAlg::Sha512),
    rsa(HashAlg::Sha256),
];

/// Packet ciphers. All three are AEADs, so no separate MAC is ever negotiated, and all three run on
/// AWS-LC.
const CIPHERS: &[cipher::Name] = &[
    cipher::AES_256_GCM,
    cipher::AES_128_GCM,
    cipher::CHACHA20_POLY1305,
];

/// Some servers insist on a MAC in common, even though an AEAD cipher never uses it.
const MACS: &[mac::Name] = &[mac::HMAC_SHA512_ETM, mac::HMAC_SHA256_ETM];

const fn ecdsa(curve: EcdsaCurve) -> Algorithm {
    Algorithm::Ecdsa { curve }
}

const fn rsa(hash: HashAlg) -> Algorithm {
    Algorithm::Rsa { hash: Some(hash) }
}

/// How much output a server may send before this side has read any of it.
///
/// On a slow link all of it has to arrive before the answer to Ctrl-C can. This much passes in under
/// half a second at 5 Mbit/s, and still fills most of a 10 Mbit/s link with a round trip of 200 ms.
pub(crate) const WINDOW_SIZE: u32 = 256 * 1024;

pub(crate) fn client_config() -> Arc<Config> {
    let mut config = Config::default();
    config.client_id = SshId::Standard(Cow::Borrowed(concat!(
        "SSH-2.0-Tern_",
        env!("CARGO_PKG_VERSION")
    )));
    // RFC 4253 §9: new session keys after a gigabyte or an hour.
    config.limits = Limits::new(1 << 30, 1 << 30, Duration::from_secs(3600));
    config.preferred = Preferred {
        kex: Cow::Borrowed(KEX),
        key: Cow::Borrowed(HOST_KEYS),
        host_key_certificates: Cow::Borrowed(&[]),
        cipher: Cow::Borrowed(CIPHERS),
        mac: Cow::Borrowed(MACS),
        compression: Cow::Borrowed(&[compression::NONE]),
    };
    config.window_size = WINDOW_SIZE;
    // The app's TCP keepalive and its own pings notice a dead link.
    config.keepalive_interval = None;
    config.inactivity_timeout = None;
    Arc::new(config)
}

/// Explains a handshake that found nothing in common.
pub(crate) fn no_common_algorithm(kind: &AlgorithmKind, theirs: &[String]) -> Error {
    // Markers for protocol extensions, which travel in the key exchange list.
    let markers = ["ext-info-s", "kex-strict-s-v00@openssh.com"];
    let theirs: Vec<&str> = theirs
        .iter()
        .map(String::as_str)
        .filter(|name| !markers.contains(name))
        .collect();
    let offered = printable(&theirs.join(", "));
    match kind {
        AlgorithmKind::Kex => match WEAK_KEX.iter().find(|weak| theirs.contains(*weak)) {
            Some(weak) => Error::new(TernErrorCode::WeakKeyExchange, *weak),
            None => Error::new(TernErrorCode::NoCommonKeyExchange, offered),
        },
        AlgorithmKind::Key => Error::new(TernErrorCode::NoCommonHostKey, offered),
        AlgorithmKind::Cipher | AlgorithmKind::Mac | AlgorithmKind::Compression => {
            Error::new(TernErrorCode::NoCommonCipher, offered)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn names(list: &[&str]) -> Vec<String> {
        list.iter().map(ToString::to_string).collect()
    }

    #[test]
    fn no_plain_256_bit_key_exchange_is_offered() {
        for name in KEX {
            assert!(!WEAK_KEX.contains(&name.as_ref()), "{name:?}");
        }
    }

    /// Reordering these re-prompts everyone who already trusts a server with several host keys.
    #[test]
    fn host_key_order_is_stable() {
        let order: Vec<String> = HOST_KEYS.iter().map(ToString::to_string).collect();
        assert_eq!(
            order,
            [
                "ssh-ed25519",
                "ecdsa-sha2-nistp384",
                "ecdsa-sha2-nistp256",
                "ecdsa-sha2-nistp521",
                "rsa-sha2-512",
                "rsa-sha2-256",
            ]
        );
    }

    #[test]
    fn a_server_with_only_256_bit_exchanges_is_called_weak() {
        let error = no_common_algorithm(
            &AlgorithmKind::Kex,
            &names(&["sntrup761x25519-sha512", "curve25519-sha256"]),
        );
        assert_eq!(
            error,
            Error::new(TernErrorCode::WeakKeyExchange, "curve25519-sha256")
        );
    }

    #[test]
    fn other_mismatches_list_what_the_server_has() {
        let error = no_common_algorithm(
            &AlgorithmKind::Kex,
            &names(&[
                "diffie-hellman-group14-sha256",
                "diffie-hellman-group16-sha512",
                "ext-info-s",
                "kex-strict-s-v00@openssh.com",
            ]),
        );
        assert_eq!(error.code, TernErrorCode::NoCommonKeyExchange);
        assert_eq!(
            error.detail,
            "diffie-hellman-group14-sha256, diffie-hellman-group16-sha512"
        );
        let error = no_common_algorithm(&AlgorithmKind::Cipher, &names(&["aes256-ctr"]));
        assert_eq!(
            error,
            Error::new(TernErrorCode::NoCommonCipher, "aes256-ctr")
        );
    }
}
