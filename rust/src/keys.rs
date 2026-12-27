//! The user's own SSH keys: creating, importing, loading and signing, all on AWS-LC.
//!
//! Tern's key policy lives here: ML-DSA, ECDSA P-384 or P-521, or RSA with at least 3072 bits, and
//! no 256-bit elliptic curves. It covers the keys people sign in with, not the host keys of
//! servers.
//!
//! What a software key stores in the Keychain is what Tern has always stored: the raw big-endian
//! scalar for ECDSA (48 or 66 bytes, CryptoKit's `rawRepresentation`) and PKCS#1 DER for RSA.

use std::fmt;
use std::pin::Pin;
use std::str::FromStr;

use aws_lc_rs::encoding::{EcPrivateKeyBin, Pkcs8V1Der};
use aws_lc_rs::rand::SystemRandom;
use aws_lc_rs::rsa::{KeyPair as RsaKeyPair, KeyPairComponents, KeySize, PublicKeyComponents};
use aws_lc_rs::signature::{
    ECDSA_P384_SHA384_FIXED_SIGNING, ECDSA_P521_SHA512_FIXED_SIGNING, EcdsaKeyPair,
    EcdsaSigningAlgorithm, KeyPair as _, RSA_PKCS1_2048_8192_SHA512, RSA_PKCS1_SHA256,
    RSA_PKCS1_SHA512, UnparsedPublicKey,
};
use base64ct::Base64;
use crypto_bigint::{BoxedUint, NonZero};
use pkcs1::{RsaPrivateKeyRef, RsaPublicKeyRef};
use pkcs8::{ObjectIdentifier, PrivateKeyInfoRef};
use russh::keys::{HashAlg, PublicKey};
use sec1::EcPrivateKey;
use zeroize::Zeroizing;

use crate::error::{Error, Result, TernErrorCode};

const MIN_RSA_BITS: usize = 3072;
/// aws-lc-rs refuses larger moduli.
const MAX_RSA_BITS: usize = 8192;

const ED25519_REASON: &str = "Ed25519 is a 256-bit elliptic-curve key, which isn't allowed.";
const P256_REASON: &str = "ECDSA P-256 is a 256-bit elliptic-curve key, which isn't allowed.";
const DSA_REASON: &str = "DSA keys aren't allowed.";

const OID_DSA: ObjectIdentifier = ObjectIdentifier::new_unwrap("1.2.840.10040.4.1");
const OID_ED25519: ObjectIdentifier = ObjectIdentifier::new_unwrap("1.3.101.112");
const OID_P256: ObjectIdentifier = ObjectIdentifier::new_unwrap("1.2.840.10045.3.1.7");
const OID_P384: ObjectIdentifier = ObjectIdentifier::new_unwrap("1.3.132.0.34");
const OID_P521: ObjectIdentifier = ObjectIdentifier::new_unwrap("1.3.132.0.35");

fn corrupt() -> Error {
    TernErrorCode::KeyCorrupt.into()
}

/// AWS-LC failed at something that can't fail with a good key.
fn crypto() -> Error {
    Error::new(
        TernErrorCode::Internal,
        "The cryptography library reported a failure",
    )
}

/// `what` reads well before "aren't supported".
fn unsupported<W>(what: W) -> Error
where
    W: Into<String>,
{
    Error::new(TernErrorCode::KeyUnsupported, what)
}

fn disallowed<R>(reason: R) -> Error
where
    R: Into<String>,
{
    Error::new(TernErrorCode::KeyDisallowed, reason)
}

fn this_key_type() -> Error {
    unsupported("This key type")
}

/// The kinds of key that people can sign in with.
#[repr(C)]
#[non_exhaustive]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum TernKeyKind {
    /// ECDSA on the 384-bit NIST curve.
    EcdsaP384 = 1,
    /// ECDSA on the 521-bit NIST curve.
    EcdsaP521 = 2,
    /// RSA with at least 3072 bits.
    Rsa = 3,
    /// Post-quantum ML-DSA-65. Only as an external key: the Secure Enclave makes and holds these.
    MlDsa65 = 4,
    /// Post-quantum ML-DSA-87. Only as an external key, as above.
    MlDsa87 = 5,
}

/// A raw signature that is still being made. `None` means that it failed.
type Signing = Pin<Box<dyn Future<Output = Option<Vec<u8>>> + Send>>;
type Sign = Box<dyn Fn(Vec<u8>) -> Signing + Send + Sync>;

/// A key to sign in with, wherever its private half lives.
pub struct SigningKey {
    public_key: PublicKey,
    source: Source,
}

enum Source {
    Software(SoftwareKey),
    External {
        kind: TernKeyKind,
        public_blob: Vec<u8>,
        sign: Sign,
    },
}

impl SigningKey {
    /// Makes a new software key. RSA can take seconds.
    pub fn generate(kind: TernKeyKind, rsa_bits: u32) -> Result<Self> {
        Self::try_from(SoftwareKey::generate(kind, rsa_bits)?)
    }

    /// Reads what [`SigningKey::secret`] returned.
    pub fn load(kind: TernKeyKind, secret: &[u8]) -> Result<Self> {
        Self::try_from(SoftwareKey::load(kind, secret)?)
    }

    /// A key that someone else signs with. Only ML-DSA keys need this so far.
    ///
    /// `sign` gets the message and gives the raw signature, or `None` if it failed.
    pub fn try_new_external<S, F>(public_blob: &[u8], sign: S) -> Result<Self>
    where
        S: Fn(Vec<u8>) -> F + Send + Sync + 'static,
        F: Future<Output = Option<Vec<u8>>> + Send + 'static,
    {
        if let Some(reason) = violation(public_blob) {
            return Err(disallowed(reason));
        }
        let kind = match Reader(public_blob).text()? {
            "ssh-mldsa-65" => TernKeyKind::MlDsa65,
            "ssh-mldsa-87" => TernKeyKind::MlDsa87,
            other => return Err(unsupported(format!("External {other} keys"))),
        };
        Ok(Self {
            public_key: PublicKey::from_bytes(public_blob).map_err(|_| corrupt())?,
            source: Source::External {
                kind,
                public_blob: public_blob.to_vec(),
                sign: Box::new(move |message| Box::pin(sign(message))),
            },
        })
    }

    /// What kind of key this is.
    #[must_use]
    pub fn kind(&self) -> TernKeyKind {
        match &self.source {
            Source::Software(key) => key.kind(),
            Source::External { kind, .. } => *kind,
        }
    }

    /// The size of the curve or the RSA modulus. 0 for ML-DSA.
    #[must_use]
    pub fn bits(&self) -> u32 {
        match &self.source {
            Source::Software(key) => key.bits() as u32,
            Source::External { .. } => 0,
        }
    }

    /// The public half, as russh wants it.
    #[must_use]
    pub fn public_key(&self) -> &PublicKey {
        &self.public_key
    }

    /// The SSH public key blob, as in an `authorized_keys` line.
    #[must_use]
    pub fn public_blob(&self) -> &[u8] {
        match &self.source {
            Source::Software(key) => key.public_blob(),
            Source::External { public_blob, .. } => public_blob,
        }
    }

    /// The bytes to put in the Keychain. `None` if they aren't here.
    #[must_use]
    pub fn secret(&self) -> Option<Zeroizing<Vec<u8>>> {
        match &self.source {
            Source::Software(key) => key.secret().ok(),
            Source::External { .. } => None,
        }
    }

    /// Signs `message` and returns the SSH signature blob: `string algorithm, string signature`.
    /// `hash` picks the RSA signature; the other keys have only one.
    pub async fn sign(&self, message: &[u8], hash: Option<HashAlg>) -> Result<Vec<u8>> {
        match &self.source {
            Source::Software(key) => {
                let hash = match hash {
                    Some(HashAlg::Sha256) => RsaHash::Sha256,
                    Some(HashAlg::Sha512 | _) | None => RsaHash::Sha512,
                };
                key.sign(message, hash)
            }
            Source::External { sign, .. } => {
                let signature = sign(message.to_vec())
                    .await
                    .ok_or(TernErrorCode::SigningFailed)?;
                let mut blob = Vec::new();
                put_string(&mut blob, self.public_key.algorithm().as_str().as_bytes());
                put_string(&mut blob, &signature);
                Ok(blob)
            }
        }
    }
}

/// Wraps a software key, say one from a [`ParsedKey`].
impl TryFrom<SoftwareKey> for SigningKey {
    type Error = Error;

    fn try_from(key: SoftwareKey) -> Result<Self> {
        Ok(Self {
            public_key: PublicKey::from_bytes(key.public_blob()).map_err(|_| corrupt())?,
            source: Source::Software(key),
        })
    }
}

impl fmt::Debug for SigningKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SigningKey")
            .field("kind", &self.kind())
            .field("bits", &self.bits())
            .finish_non_exhaustive()
    }
}

/// Why a public key breaks the policy for sign-in keys, if it does.
#[must_use]
pub fn violation(public_blob: &[u8]) -> Option<String> {
    const UNREADABLE: &str = "The key can't be read.";
    let mut blob = Reader(public_blob);
    let Ok(algorithm) = blob.text() else {
        return Some(UNREADABLE.to_owned());
    };
    // FIPS 204 public key sizes.
    let mldsa = |blob: &mut Reader<'_>, size: usize| match blob.bytes() {
        Ok(key) if key.len() == size => None,
        _ => Some(UNREADABLE.to_owned()),
    };
    match algorithm {
        "ecdsa-sha2-nistp384" | "ecdsa-sha2-nistp521" => None,
        "ssh-mldsa-44" => mldsa(&mut blob, 1312),
        "ssh-mldsa-65" => mldsa(&mut blob, 1952),
        "ssh-mldsa-87" => mldsa(&mut blob, 2592),
        "ssh-rsa" => match blob.many::<2>() {
            Ok([_e, n]) if bit_length(n) >= MIN_RSA_BITS => None,
            Ok([_e, n]) => Some(format!(
                "RSA {}-bit keys are below the {MIN_RSA_BITS}-bit minimum.",
                bit_length(n)
            )),
            Err(_) => Some(UNREADABLE.to_owned()),
        },
        "ssh-ed25519" => Some(ED25519_REASON.to_owned()),
        "ecdsa-sha2-nistp256" => Some(P256_REASON.to_owned()),
        other => Some(format!("{other} keys aren't allowed.")),
    }
}

/// Which RSA signature to make. ECDSA keys have one algorithm each and ignore it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RsaHash {
    Sha256,
    Sha512,
}

/// The two curves Tern accepts.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Curve {
    P384,
    P521,
}

impl Curve {
    fn from_oid(oid: ObjectIdentifier) -> Result<Self> {
        match oid {
            OID_P384 => Ok(Self::P384),
            OID_P521 => Ok(Self::P521),
            OID_P256 => Err(disallowed(P256_REASON)),
            _ => Err(this_key_type()),
        }
    }

    fn kind(self) -> TernKeyKind {
        match self {
            Self::P384 => TernKeyKind::EcdsaP384,
            Self::P521 => TernKeyKind::EcdsaP521,
        }
    }

    fn bits(self) -> usize {
        match self {
            Self::P384 => 384,
            Self::P521 => 521,
        }
    }

    fn scalar_len(self) -> usize {
        self.bits().div_ceil(8)
    }

    fn name(self) -> &'static str {
        match self {
            Self::P384 => "nistp384",
            Self::P521 => "nistp521",
        }
    }

    fn algorithm(self) -> &'static str {
        match self {
            Self::P384 => "ecdsa-sha2-nistp384",
            Self::P521 => "ecdsa-sha2-nistp521",
        }
    }

    fn signing(self) -> &'static EcdsaSigningAlgorithm {
        match self {
            Self::P384 => &ECDSA_P384_SHA384_FIXED_SIGNING,
            Self::P521 => &ECDSA_P521_SHA512_FIXED_SIGNING,
        }
    }
}

enum Pair {
    Ecdsa { curve: Curve, pair: EcdsaKeyPair },
    Rsa(RsaKeyPair),
}

/// A private key that this process holds. AWS-LC keeps the secret and clears it when this is
/// dropped.
pub struct SoftwareKey {
    pair: Pair,
    bits: usize,
    public_blob: Vec<u8>,
}

impl fmt::Debug for SoftwareKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SoftwareKey")
            .field("kind", &self.kind())
            .field("bits", &self.bits)
            .finish_non_exhaustive()
    }
}

impl SoftwareKey {
    /// RSA takes seconds in the worst case.
    fn generate(kind: TernKeyKind, rsa_bits: u32) -> Result<Self> {
        let curve = match (kind, rsa_bits) {
            (TernKeyKind::EcdsaP384, _) => Curve::P384,
            (TernKeyKind::EcdsaP521, _) => Curve::P521,
            (TernKeyKind::Rsa, 3072) => return Self::generate_rsa(KeySize::Rsa3072),
            (TernKeyKind::Rsa, 4096) => return Self::generate_rsa(KeySize::Rsa4096),
            _ => return Err(unsupported("New keys of this kind and size")),
        };
        let pair = EcdsaKeyPair::generate(curve.signing()).map_err(|_| crypto())?;
        Ok(Self::from_ecdsa(curve, pair))
    }

    fn generate_rsa(size: KeySize) -> Result<Self> {
        Self::from_rsa(RsaKeyPair::generate(size).map_err(|_| crypto())?)
    }

    /// Reads what [`SoftwareKey::secret`] returned, or what Tern stored before it had this crate.
    fn load(kind: TernKeyKind, secret: &[u8]) -> Result<Self> {
        let curve = match kind {
            TernKeyKind::EcdsaP384 => Curve::P384,
            TernKeyKind::EcdsaP521 => Curve::P521,
            TernKeyKind::Rsa => return Self::from_pkcs1(secret),
            TernKeyKind::MlDsa65 | TernKeyKind::MlDsa87 => {
                return Err(unsupported("ML-DSA keys outside the Secure Enclave"));
            }
        };
        // aws-lc takes a scalar of any length, so check it here.
        if secret.len() != curve.scalar_len() {
            return Err(corrupt());
        }
        Self::from_scalar(curve, secret)
    }

    fn kind(&self) -> TernKeyKind {
        match &self.pair {
            Pair::Ecdsa { curve, .. } => curve.kind(),
            Pair::Rsa(_) => TernKeyKind::Rsa,
        }
    }

    fn bits(&self) -> usize {
        self.bits
    }

    /// The SSH public key blob, as in an `authorized_keys` line.
    fn public_blob(&self) -> &[u8] {
        &self.public_blob
    }

    /// The bytes to put in the Keychain.
    fn secret(&self) -> Result<Zeroizing<Vec<u8>>> {
        use aws_lc_rs::encoding::{AsBigEndian, AsDer};

        match &self.pair {
            Pair::Ecdsa { pair, .. } => {
                let scalar: EcPrivateKeyBin<'_> =
                    pair.private_key().as_be_bytes().map_err(|_| crypto())?;
                Ok(Zeroizing::new(scalar.as_ref().to_vec()))
            }
            Pair::Rsa(pair) => {
                // aws-lc-rs only writes PKCS#8, whose inner OCTET STRING is the PKCS#1 key.
                let outer: Pkcs8V1Der<'_> = pair.as_der().map_err(|_| crypto())?;
                let info = PrivateKeyInfoRef::try_from(outer.as_ref()).map_err(|_| crypto())?;
                Ok(Zeroizing::new(info.private_key.as_bytes().to_vec()))
            }
        }
    }

    /// Signs `data` and returns the SSH signature blob: `string algorithm, string signature`.
    fn sign(&self, data: &[u8], rsa_hash: RsaHash) -> Result<Vec<u8>> {
        let rng = SystemRandom::new();
        let mut blob = Vec::new();
        match &self.pair {
            Pair::Ecdsa { curve, pair } => {
                let signature = pair.sign(&rng, data).map_err(|_| crypto())?;
                let (r, s) = signature.as_ref().split_at(curve.scalar_len());
                let mut numbers = Vec::new();
                put_mpint(&mut numbers, r);
                put_mpint(&mut numbers, s);
                put_string(&mut blob, curve.algorithm().as_bytes());
                put_string(&mut blob, &numbers);
            }
            Pair::Rsa(pair) => {
                let (name, padding) = match rsa_hash {
                    RsaHash::Sha256 => ("rsa-sha2-256", &RSA_PKCS1_SHA256),
                    RsaHash::Sha512 => ("rsa-sha2-512", &RSA_PKCS1_SHA512),
                };
                let mut signature = vec![0; pair.public_modulus_len()];
                pair.sign(padding, &rng, data, &mut signature)
                    .map_err(|_| crypto())?;
                put_string(&mut blob, name.as_bytes());
                put_string(&mut blob, &signature);
            }
        }
        Ok(blob)
    }

    fn from_ecdsa(curve: Curve, pair: EcdsaKeyPair) -> Self {
        let mut public_blob = Vec::new();
        put_string(&mut public_blob, curve.algorithm().as_bytes());
        put_string(&mut public_blob, curve.name().as_bytes());
        put_string(&mut public_blob, pair.public_key().as_ref());
        Self {
            bits: curve.bits(),
            pair: Pair::Ecdsa { curve, pair },
            public_blob,
        }
    }

    /// Derives the public key from the scalar. Fails for 0 and for anything at or above the curve
    /// order.
    fn from_scalar(curve: Curve, scalar: &[u8]) -> Result<Self> {
        let len = curve.scalar_len();
        let scalar = strip_zeros(scalar);
        if scalar.len() > len {
            return Err(corrupt());
        }
        // aws-lc-rs has no "scalar only" constructor, but it reads an RFC 5915 ECPrivateKey
        // without a public key and works the point out itself.
        let mut der = Zeroizing::new(vec![0; 7 + len]);
        der[..7].copy_from_slice(&[0x30, len as u8 + 5, 0x02, 0x01, 0x01, 0x04, len as u8]);
        der[7 + len - scalar.len()..].copy_from_slice(scalar);
        let pair =
            EcdsaKeyPair::from_private_key_der(curve.signing(), &der).map_err(|_| corrupt())?;
        Ok(Self::from_ecdsa(curve, pair))
    }

    /// The uncompressed public point (`04 || x || y`) of an ECDSA key.
    fn point(&self) -> &[u8] {
        match &self.pair {
            Pair::Ecdsa { pair, .. } => pair.public_key().as_ref(),
            Pair::Rsa(_) => &[],
        }
    }

    fn from_rsa(pair: RsaKeyPair) -> Result<Self> {
        let der = pair.public_key().as_ref();
        let public = RsaPublicKeyRef::try_from(der).map_err(|_| corrupt())?;
        let modulus = public.modulus.as_bytes();
        let bits = check_rsa_bits(modulus)?;
        let mut public_blob = Vec::new();
        put_string(&mut public_blob, b"ssh-rsa");
        put_mpint(&mut public_blob, public.public_exponent.as_bytes());
        put_mpint(&mut public_blob, modulus);
        Ok(Self {
            pair: Pair::Rsa(pair),
            bits,
            public_blob,
        })
    }

    fn from_pkcs1(der: &[u8]) -> Result<Self> {
        // Look at the size first: aws-lc-rs refuses keys under 2048 bits without saying why.
        let key = RsaPrivateKeyRef::try_from(der).map_err(|_| corrupt())?;
        check_rsa_bits(key.modulus.as_bytes())?;
        Self::from_rsa(RsaKeyPair::from_der(der).map_err(|_| corrupt())?)
    }

    /// Builds an RSA key from what an OpenSSH file holds. It leaves out `d mod p-1` and
    /// `d mod q-1`, and aws-lc-rs needs all the CRT values, so they are worked out here.
    /// aws-lc then checks that every number, `q_inv` included, fits the others.
    fn from_rsa_numbers([n, e, d, q_inv, p, q]: [&[u8]; 6]) -> Result<Self> {
        let [n, e] = [n, e].map(strip_zeros);
        check_rsa_bits(n)?;
        let number = |bytes: &[u8]| {
            BoxedUint::from_be_slice(strip_zeros(bytes), n.len() as u32 * 8)
                .map(Zeroizing::new)
                .map_err(|_| corrupt())
        };
        let private_exponent = number(d)?;
        let crt_exponent = |prime: &[u8]| -> Result<Zeroizing<Box<[u8]>>> {
            let less_one = number(prime)?.wrapping_sub(BoxedUint::one());
            let modulus: Option<NonZero<BoxedUint>> = NonZero::new(less_one).into();
            let modulus = Zeroizing::new(modulus.ok_or(corrupt())?);
            // `rem` would free the quotient uncleared, and it says a lot about `d`.
            let (quotient, rest) = private_exponent.div_rem(&*modulus);
            let (_cleared, rest) = (Zeroizing::new(quotient), Zeroizing::new(rest));
            Ok(Zeroizing::new(rest.to_be_bytes()))
        };
        let (d_p, d_q) = (crt_exponent(p)?, crt_exponent(q)?);
        let pair = RsaKeyPair::from_components(&KeyPairComponents {
            public_key: PublicKeyComponents { n, e },
            d,
            p,
            q,
            dP: &d_p,
            dQ: &d_q,
            qInv: q_inv,
        })
        .map_err(|_| corrupt())?;
        Self::from_rsa(pair)
    }

    /// aws-lc checks that the numbers agree but not that `p` and `q` are prime, so make one
    /// signature.
    fn checked_rsa(self) -> Result<Self> {
        let Pair::Rsa(pair) = &self.pair else {
            return Ok(self);
        };
        let probe = b"tern-import-check";
        let mut signature = vec![0; pair.public_modulus_len()];
        pair.sign(
            &RSA_PKCS1_SHA512,
            &SystemRandom::new(),
            probe,
            &mut signature,
        )
        .map_err(|_| corrupt())?;
        UnparsedPublicKey::new(&RSA_PKCS1_2048_8192_SHA512, pair.public_key().as_ref())
            .verify(probe, &signature)
            .map_err(|_| corrupt())?;
        Ok(self)
    }
}

/// A key read from a file the user picked.
#[derive(Debug)]
pub struct ParsedKey {
    /// The key itself, already checked against the policy.
    pub key: SoftwareKey,
    /// Only OpenSSH files carry one.
    pub comment: String,
}

/// Reads an unencrypted OpenSSH, PKCS#8, SEC1 or PKCS#1 private key file and applies Tern's key
/// policy.
impl FromStr for ParsedKey {
    type Err = Error;

    fn from_str(text: &str) -> Result<Self> {
        let text = text.trim();
        let has = |marker: &str| text.contains(marker);
        let body = |label: &str| pem_body(text, label).ok_or(corrupt());
        let bare = |key: SoftwareKey| Self {
            key,
            comment: String::new(),
        };

        if has("BEGIN OPENSSH PRIVATE KEY") {
            return parse_openssh(&body("OPENSSH PRIVATE KEY")?);
        }
        if has("BEGIN ENCRYPTED PRIVATE KEY") || has("Proc-Type: 4,ENCRYPTED") {
            return Err(TernErrorCode::KeyEncrypted.into());
        }
        if has("BEGIN DSA PRIVATE KEY") {
            return Err(disallowed(DSA_REASON));
        }
        if has("BEGIN RSA PRIVATE KEY") {
            return SoftwareKey::from_pkcs1(&body("RSA PRIVATE KEY")?)?
                .checked_rsa()
                .map(bare);
        }
        if has("BEGIN PRIVATE KEY") {
            return parse_pkcs8(&body("PRIVATE KEY")?).map(bare);
        }
        if has("BEGIN EC PRIVATE KEY") {
            return parse_sec1(&body("EC PRIVATE KEY")?, None).map(bare);
        }
        if text.starts_with("ssh-") || text.starts_with("ecdsa-") {
            return Err(TernErrorCode::KeyIsPublic.into());
        }
        Err(TernErrorCode::KeyNotPrivateKey.into())
    }
}

fn parse_openssh(data: &[u8]) -> Result<ParsedKey> {
    let mut file = Reader(data.strip_prefix(b"openssh-key-v1\0").ok_or(corrupt())?);
    let cipher = file.text()?;
    file.text()?; // The name of the KDF.
    file.bytes()?; // The options of the KDF.
    if cipher != "none" {
        return Err(TernErrorCode::KeyEncrypted.into());
    }
    if file.u32()? != 1 {
        return Err(unsupported("Files with more than one key"));
    }
    file.bytes()?; // The public key, which the private section repeats.

    let mut section = Reader(file.bytes()?);
    if section.u32()? != section.u32()? {
        return Err(corrupt());
    }
    let kind = section.text()?;
    let curve = match kind {
        "ecdsa-sha2-nistp384" => Curve::P384,
        "ecdsa-sha2-nistp521" => Curve::P521,
        "ssh-rsa" => {
            let numbers = section.many()?;
            let comment = section.text()?.to_owned();
            let key = SoftwareKey::from_rsa_numbers(numbers)?.checked_rsa()?;
            return Ok(ParsedKey { key, comment });
        }
        "ssh-ed25519" => return Err(disallowed(ED25519_REASON)),
        "ecdsa-sha2-nistp256" => return Err(disallowed(P256_REASON)),
        "ssh-dss" => return Err(disallowed(DSA_REASON)),
        other => return Err(unsupported(format!("{other} keys"))),
    };
    if section.text()? != curve.name() {
        return Err(corrupt());
    }
    let [point, scalar] = section.many()?;
    let comment = section.text()?.to_owned();
    let key = SoftwareKey::from_scalar(curve, scalar)?;
    if key.point() != point {
        return Err(corrupt());
    }
    Ok(ParsedKey { key, comment })
}

fn parse_pkcs8(der: &[u8]) -> Result<SoftwareKey> {
    let info = PrivateKeyInfoRef::try_from(der).map_err(|_| corrupt())?;
    let inner = info.private_key.as_bytes();
    match info.algorithm.oid {
        pkcs1::ALGORITHM_OID => SoftwareKey::from_pkcs1(inner)?.checked_rsa(),
        sec1::ALGORITHM_OID => {
            // Curves written out as numbers instead of a name aren't supported.
            let oid = info
                .algorithm
                .parameters_oid()
                .map_err(|_| this_key_type())?;
            parse_sec1(inner, Some(oid))
        }
        OID_ED25519 => Err(disallowed(ED25519_REASON)),
        OID_DSA => Err(disallowed(DSA_REASON)),
        _ => Err(this_key_type()),
    }
}

/// `outer` is the curve a PKCS#8 wrapper names.
fn parse_sec1(der: &[u8], outer: Option<ObjectIdentifier>) -> Result<SoftwareKey> {
    let key = EcPrivateKey::try_from(der).map_err(|_| corrupt())?;
    let inner = key.parameters.and_then(|p| p.named_curve());
    let curve = match (outer, inner) {
        (Some(a), Some(b)) if a != b => return Err(corrupt()),
        (Some(oid), _) | (None, Some(oid)) => Curve::from_oid(oid)?,
        // The curve is optional; without it the scalar's length tells which one it is.
        (None, None) => match key.private_key.len() {
            48 => Curve::P384,
            66 => Curve::P521,
            32 => return Err(disallowed(P256_REASON)),
            _ => return Err(this_key_type()),
        },
    };
    let signing = SoftwareKey::from_scalar(curve, key.private_key)?;
    match key.public_key {
        Some(point) if !same_point(signing.point(), point) => Err(corrupt()),
        _ => Ok(signing),
    }
}

/// Whether `other` (compressed or not) is the uncompressed point `full`.
fn same_point(full: &[u8], other: &[u8]) -> bool {
    match other {
        [sign @ (2 | 3), x @ ..] => {
            full.last().map(|y| 2 + (y & 1)) == Some(*sign)
                && full.get(1..1 + full.len() / 2) == Some(x)
        }
        _ => full == other,
    }
}

/// Decodes the first PEM block with this label. Line lengths and stray whitespace don't matter.
fn pem_body(text: &str, label: &str) -> Option<Zeroizing<Vec<u8>>> {
    use base64ct::Encoding;

    let begin = format!("-----BEGIN {label}-----");
    let (_, rest) = text.split_once(&begin)?;
    let (inside, _) = rest.split_once(&format!("-----END {label}-----"))?;
    // Reserved up front so growing never leaves a copy behind.
    let mut base64 = Zeroizing::new(String::with_capacity(inside.len()));
    let without_headers = inside.lines().filter(|line| !line.contains(':'));
    for part in without_headers.flat_map(str::split_whitespace) {
        base64.push_str(part);
    }
    let mut data = Zeroizing::new(vec![0; base64.len() / 4 * 3]);
    let len = Base64::decode(base64.as_bytes(), &mut data).ok()?.len();
    data.truncate(len);
    Some(data)
}

fn strip_zeros(bytes: &[u8]) -> &[u8] {
    let zeros = bytes.iter().take_while(|b| **b == 0).count();
    &bytes[zeros..]
}

/// The size of a big-endian number.
fn bit_length(number: &[u8]) -> usize {
    let bytes = strip_zeros(number);
    bytes
        .first()
        .map_or(0, |first| bytes.len() * 8 - first.leading_zeros() as usize)
}

/// Checks the size of an RSA modulus against the key policy and returns it in bits.
fn check_rsa_bits(modulus: &[u8]) -> Result<usize> {
    let bits = bit_length(modulus);
    if bits < MIN_RSA_BITS {
        return Err(disallowed(format!(
            "This RSA key is {bits} bits; the minimum is {MIN_RSA_BITS}."
        )));
    }
    if bits > MAX_RSA_BITS {
        return Err(unsupported(format!("RSA keys over {MAX_RSA_BITS} bits")));
    }
    Ok(bits)
}

fn put_string(out: &mut Vec<u8>, bytes: &[u8]) {
    out.extend_from_slice(&(bytes.len() as u32).to_be_bytes());
    out.extend_from_slice(bytes);
}

/// A positive number: no leading zeros, plus one 0x00 if the top bit is set.
fn put_mpint(out: &mut Vec<u8>, magnitude: &[u8]) {
    let value = strip_zeros(magnitude);
    let pad = value.first().is_some_and(|b| b & 0x80 != 0);
    out.extend_from_slice(&((value.len() + usize::from(pad)) as u32).to_be_bytes());
    if pad {
        out.push(0);
    }
    out.extend_from_slice(value);
}

/// Reads the SSH wire format without copying.
struct Reader<'data>(&'data [u8]);

impl<'data> Reader<'data> {
    fn u32(&mut self) -> Result<u32> {
        let (head, rest) = self.0.split_first_chunk().ok_or(corrupt())?;
        self.0 = rest;
        Ok(u32::from_be_bytes(*head))
    }

    fn bytes(&mut self) -> Result<&'data [u8]> {
        let len = self.u32()? as usize;
        let (head, rest) = self.0.split_at_checked(len).ok_or(corrupt())?;
        self.0 = rest;
        Ok(head)
    }

    fn text(&mut self) -> Result<&'data str> {
        str::from_utf8(self.bytes()?).map_err(|_| corrupt())
    }

    fn many<const N: usize>(&mut self) -> Result<[&'data [u8]; N]> {
        let mut out = [&[][..]; N];
        for slot in &mut out {
            *slot = self.bytes()?;
        }
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use aws_lc_rs::signature::{
        ECDSA_P384_SHA384_FIXED, ECDSA_P521_SHA512_FIXED, RSA_PKCS1_2048_8192_SHA256,
        VerificationAlgorithm,
    };

    fn armor(label: &str, data: &[u8]) -> String {
        use base64ct::Encoding;

        let body = Base64::encode_string(data);
        let lines: Vec<&str> = body
            .as_bytes()
            .chunks(64)
            .map(|line| str::from_utf8(line).unwrap())
            .collect();
        format!(
            "-----BEGIN {label}-----\n{}\n-----END {label}-----\n",
            lines.join("\n")
        )
    }

    /// An OpenSSH file as ssh-keygen writes it, around these private-section strings.
    fn openssh(cipher: &str, keys: u32, fields: &[&[u8]]) -> String {
        let mut section = [[0x5e; 4], [0x5e; 4]].concat();
        for field in fields {
            put_string(&mut section, field);
        }
        for pad in 1.. {
            if section.len() % 8 == 0 {
                break;
            }
            section.push(pad);
        }
        let mut file = b"openssh-key-v1\0".to_vec();
        put_string(&mut file, cipher.as_bytes());
        put_string(&mut file, b"none");
        put_string(&mut file, b"");
        file.extend(keys.to_be_bytes());
        put_string(&mut file, b"public key, not looked at");
        put_string(&mut file, &section);
        armor("OPENSSH PRIVATE KEY", &file)
    }

    fn ecdsa_file(curve: Curve, point: &[u8], scalar: &[u8]) -> String {
        let (algorithm, name) = (curve.algorithm().as_bytes(), curve.name().as_bytes());
        openssh("none", 1, &[algorithm, name, point, scalar, b"me@laptop"])
    }

    fn error(text: &str) -> Error {
        text.parse::<ParsedKey>().unwrap_err()
    }

    fn verifies(key: &SoftwareKey, data: &[u8], blob: &[u8]) -> bool {
        let mut blob = Reader(blob);
        let name = blob.text().unwrap();
        let body = blob.bytes().unwrap();
        assert!(blob.0.is_empty());
        let (algorithm, public, signature): (&'static dyn VerificationAlgorithm, _, _) =
            match &key.pair {
                Pair::Ecdsa { curve, pair } => {
                    assert_eq!(name, curve.algorithm());
                    let mut fixed = Vec::new();
                    let mut numbers = Reader(body);
                    for number in numbers.many::<2>().unwrap() {
                        assert!(number[0] < 0x80, "mpint must be positive");
                        let number = strip_zeros(number);
                        fixed.resize(fixed.len() + curve.scalar_len() - number.len(), 0);
                        fixed.extend(number);
                    }
                    assert!(numbers.0.is_empty());
                    let algorithm: &dyn VerificationAlgorithm = match curve {
                        Curve::P384 => &ECDSA_P384_SHA384_FIXED,
                        Curve::P521 => &ECDSA_P521_SHA512_FIXED,
                    };
                    (algorithm, pair.public_key().as_ref(), fixed)
                }
                Pair::Rsa(pair) => {
                    let algorithm: &dyn VerificationAlgorithm = match name {
                        "rsa-sha2-256" => &RSA_PKCS1_2048_8192_SHA256,
                        "rsa-sha2-512" => &RSA_PKCS1_2048_8192_SHA512,
                        other => panic!("{other}"),
                    };
                    (algorithm, pair.public_key().as_ref(), body.to_vec())
                }
            };
        UnparsedPublicKey::new(algorithm, public)
            .verify(data, &signature)
            .is_ok()
    }

    #[test]
    #[cfg_attr(miri, ignore = "needs AWS-LC")]
    fn generated_keys_store_load_and_sign() {
        for (kind, bits) in [
            (TernKeyKind::EcdsaP384, 384),
            (TernKeyKind::EcdsaP521, 521),
            (TernKeyKind::Rsa, 3072),
            (TernKeyKind::Rsa, 4096),
        ] {
            let key = SoftwareKey::generate(kind, bits).unwrap();
            assert_eq!((key.kind(), key.bits()), (kind, bits as usize));
            let secret = key.secret().unwrap();
            match kind {
                TernKeyKind::EcdsaP384 => assert_eq!(secret.len(), 48),
                TernKeyKind::EcdsaP521 => assert_eq!(secret.len(), 66),
                _ => {
                    RsaPrivateKeyRef::try_from(secret.as_slice()).unwrap();
                }
            }
            let loaded = SoftwareKey::load(kind, &secret).unwrap();
            assert_eq!(loaded.public_blob(), key.public_blob());
            assert_eq!(loaded.bits(), bits as usize);
            assert_eq!(*loaded.secret().unwrap(), *secret);
            for hash in [RsaHash::Sha256, RsaHash::Sha512] {
                let signature = loaded.sign(b"hello", hash).unwrap();
                assert!(verifies(&key, b"hello", &signature));
                assert!(!verifies(&key, b"hellO", &signature));
            }
        }
    }

    /// r and s are short or need a zero pad only now and then, so make many signatures.
    #[test]
    #[cfg_attr(miri, ignore = "needs AWS-LC")]
    fn many_ecdsa_signatures_verify() {
        for kind in [TernKeyKind::EcdsaP384, TernKeyKind::EcdsaP521] {
            let key = SoftwareKey::generate(kind, 0).unwrap();
            for i in 0..1000u32 {
                let data = i.to_be_bytes();
                assert!(verifies(
                    &key,
                    &data,
                    &key.sign(&data, RsaHash::Sha512).unwrap()
                ));
            }
        }
    }

    #[test]
    #[cfg_attr(miri, ignore = "needs AWS-LC")]
    fn load_refuses_bad_secrets() {
        let order: Vec<u8> = [
            [0xff; 24].as_slice(),
            &[
                0xc7, 0x63, 0x4d, 0x81, 0xf4, 0x37, 0x2d, 0xdf, 0x58, 0x1a, 0x0d, 0xb2, 0x48, 0xb0,
                0xa7, 0x7a, 0xec, 0xec, 0x19, 0x6a, 0xcc, 0xc5, 0x29, 0x73,
            ],
        ]
        .concat();
        let mut below = order.clone();
        below[47] -= 1;
        SoftwareKey::load(TernKeyKind::EcdsaP384, &below).unwrap();
        let p521 = SoftwareKey::generate(TernKeyKind::EcdsaP521, 0).unwrap();
        for (kind, secret) in [
            (TernKeyKind::EcdsaP384, order),
            (TernKeyKind::EcdsaP384, vec![0; 48]),
            (TernKeyKind::EcdsaP384, vec![1; 47]),
            (TernKeyKind::EcdsaP384, vec![1; 32]),
            (TernKeyKind::EcdsaP384, p521.secret().unwrap().to_vec()),
            (TernKeyKind::EcdsaP521, vec![0xff; 66]),
            (TernKeyKind::EcdsaP521, vec![]),
            (TernKeyKind::Rsa, vec![]),
            (TernKeyKind::Rsa, vec![1; 48]),
        ] {
            let result = SoftwareKey::load(kind, &secret);
            assert_eq!(result.unwrap_err(), corrupt(), "{kind:?}");
        }
    }

    #[test]
    #[cfg_attr(miri, ignore = "needs AWS-LC")]
    fn openssh_ecdsa_round_trip() {
        for (kind, curve) in [
            (TernKeyKind::EcdsaP384, Curve::P384),
            (TernKeyKind::EcdsaP521, Curve::P521),
        ] {
            let key = SoftwareKey::generate(kind, 0).unwrap();
            let secret = key.secret().unwrap();
            let zeros = [&[0, 0, 0], secret.as_slice()].concat();
            for scalar in [strip_zeros(&secret), &zeros] {
                let file = ecdsa_file(curve, key.point(), scalar);
                let imported: ParsedKey = file.parse().unwrap();
                assert_eq!(imported.key.public_blob(), key.public_blob());
                assert_eq!(*imported.key.secret().unwrap(), *secret);
                assert_eq!(imported.comment, "me@laptop");
            }
        }
    }

    #[test]
    #[cfg_attr(miri, ignore = "needs AWS-LC")]
    fn openssh_point_must_match_scalar() {
        let key = SoftwareKey::generate(TernKeyKind::EcdsaP384, 0).unwrap();
        let other = SoftwareKey::generate(TernKeyKind::EcdsaP384, 0).unwrap();
        let text = ecdsa_file(Curve::P384, other.point(), &key.secret().unwrap());
        assert_eq!(error(&text), corrupt());
    }

    #[test]
    #[cfg_attr(miri, ignore = "needs AWS-LC")]
    fn openssh_rsa_gets_its_crt_values_back() {
        let key = SoftwareKey::generate(TernKeyKind::Rsa, 3072).unwrap();
        let secret = key.secret().unwrap();
        let k = RsaPrivateKeyRef::try_from(secret.as_slice()).unwrap();
        let [n, e, d, i, p, q] = [
            k.modulus,
            k.public_exponent,
            k.private_exponent,
            k.coefficient,
            k.prime1,
            k.prime2,
        ]
        .map(|v| v.as_bytes());
        let file = |d, i, p, q| openssh("none", 1, &[b"ssh-rsa", n, e, d, i, p, q, b"r"]);
        let imported: ParsedKey = file(d, i, p, q).parse().unwrap();
        assert_eq!(*imported.key.secret().unwrap(), *secret);
        assert_eq!(imported.key.public_blob(), key.public_blob());

        let mut wrong_d = d.to_vec();
        wrong_d[100] ^= 1;
        let huge = vec![1; 100_000];
        for (d, i, p, q) in [
            (wrong_d.as_slice(), i, p, q),
            (&[], i, p, q),
            (d, &[5][..], p, q),
            (d, &[], p, q),
            (d, i, q, p),
            (d, i, &[], q),
            (d, i, &[1], q),
            (d, i, &[2], q),
            (d, i, p, &[]),
            (d, i, p, p),
            (d, i, n, &[1]),
            (&huge, i, p, q),
            (d, &huge, p, q),
            (d, i, &huge, q),
        ] {
            assert_eq!(error(&file(d, i, p, q)), corrupt());
        }
    }

    #[test]
    #[cfg_attr(miri, ignore = "needs AWS-LC")]
    fn small_rsa_is_refused_with_its_size() {
        use aws_lc_rs::encoding::AsDer;

        let small = RsaKeyPair::generate(KeySize::Rsa2048).unwrap();
        let outer: Pkcs8V1Der<'_> = small.as_der().unwrap();
        let info = PrivateKeyInfoRef::try_from(outer.as_ref()).unwrap();
        let pkcs1 = info.private_key.as_bytes();
        let expected = disallowed("This RSA key is 2048 bits; the minimum is 3072.");
        assert_eq!(error(&armor("RSA PRIVATE KEY", pkcs1)), expected);
        assert_eq!(error(&armor("PRIVATE KEY", outer.as_ref())), expected);
        assert_eq!(
            SoftwareKey::load(TernKeyKind::Rsa, pkcs1).unwrap_err(),
            expected
        );
    }

    #[test]
    fn refusals() {
        let ed25519 = [
            &[
                0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x04, 0x22,
                0x04, 0x20,
            ][..],
            &[7; 32],
        ]
        .concat();
        let bare_p256 = [&[0x30, 0x25, 2, 1, 1, 4, 32][..], &[7; 32]].concat();
        let stub = |label: &str, body: &str| {
            format!("-----BEGIN {label}-----\n{body}\n-----END {label}-----")
        };
        for (text, expected) in [
            (
                openssh("none", 1, &[b"ssh-ed25519"]),
                disallowed(ED25519_REASON),
            ),
            (
                openssh("none", 1, &[b"ecdsa-sha2-nistp256"]),
                disallowed(P256_REASON),
            ),
            (openssh("none", 1, &[b"ssh-dss"]), disallowed(DSA_REASON)),
            (
                openssh("none", 1, &[b"ssh-xmss"]),
                unsupported("ssh-xmss keys"),
            ),
            (
                openssh("aes256-ctr", 1, &[]),
                TernErrorCode::KeyEncrypted.into(),
            ),
            (
                openssh("none", 2, &[]),
                unsupported("Files with more than one key"),
            ),
            (openssh("none", 1, &[]), corrupt()),
            (armor("PRIVATE KEY", &ed25519), disallowed(ED25519_REASON)),
            (armor("EC PRIVATE KEY", &bare_p256), disallowed(P256_REASON)),
            (armor("PRIVATE KEY", b"junk"), corrupt()),
            (armor("EC PRIVATE KEY", b"junk"), corrupt()),
            (armor("RSA PRIVATE KEY", b"junk"), corrupt()),
            (
                stub("ENCRYPTED PRIVATE KEY", "AAAA"),
                TernErrorCode::KeyEncrypted.into(),
            ),
            (
                stub("EC PRIVATE KEY", "Proc-Type: 4,ENCRYPTED\n\nAAAA"),
                TernErrorCode::KeyEncrypted.into(),
            ),
            (stub("DSA PRIVATE KEY", "AAAA"), disallowed(DSA_REASON)),
            (stub("OPENSSH PRIVATE KEY", "!!!"), corrupt()),
            ("-----BEGIN OPENSSH PRIVATE KEY-----".into(), corrupt()),
            (
                " ssh-ed25519 AAAAC3Nz me@laptop".into(),
                TernErrorCode::KeyIsPublic.into(),
            ),
            (
                "ecdsa-sha2-nistp384 AAAA me@laptop".into(),
                TernErrorCode::KeyIsPublic.into(),
            ),
            ("hello".into(), TernErrorCode::KeyNotPrivateKey.into()),
            (String::new(), TernErrorCode::KeyNotPrivateKey.into()),
        ] {
            assert_eq!(error(&text), expected, "{text}");
        }
    }

    #[test]
    #[cfg_attr(miri, ignore = "needs AWS-LC")]
    fn layout_of_the_text_does_not_matter() {
        let key = SoftwareKey::generate(TernKeyKind::EcdsaP384, 0).unwrap();
        let text = ecdsa_file(Curve::P384, key.point(), &key.secret().unwrap());
        let indented: String = text.lines().map(|l| format!("  {l} \n")).collect();
        for variant in [
            text.trim_end().to_owned(),
            text.replace('\n', "\r\n"),
            format!("\u{feff}\n\t {text}\n\n "),
            text.replace('\n', "\n\n"),
            indented,
            format!("my key:\n{text}bye"),
        ] {
            let imported: ParsedKey = variant.parse().unwrap();
            assert_eq!(imported.key.public_blob(), key.public_blob());
        }
    }

    #[test]
    fn mpints_are_minimal_and_positive() {
        for (magnitude, encoded) in [
            (&[0, 0, 0x80, 1][..], &[0, 0, 0, 3, 0, 0x80, 1][..]),
            (&[0, 0x7f], &[0, 0, 0, 1, 0x7f]),
            (&[0], &[0, 0, 0, 0]),
        ] {
            let mut out = Vec::new();
            put_mpint(&mut out, magnitude);
            assert_eq!(out, encoded);
        }
    }

    #[test]
    #[cfg_attr(miri, ignore = "needs AWS-LC")]
    fn debug_shows_no_secret() {
        let key = SoftwareKey::generate(TernKeyKind::EcdsaP384, 0).unwrap();
        assert_eq!(
            format!("{key:?}"),
            "SoftwareKey { kind: EcdsaP384, bits: 384, .. }"
        );
    }
}
