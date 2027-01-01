//! The C interface. `include/tern_ssh.h` is generated from this file.
//!
//! Rules that hold everywhere:
//! - A `TernSlice` is borrowed: it only has to stay valid during the call it is passed to.
//! - A `TernBuffer`, and every pointer that a function returns, belongs to the caller, who frees it
//!   with the matching `..._free`. The free functions accept NULL.
//! - A function that starts something slow returns a `TernTask`. Its result goes to the `out` and
//!   `error` pointers while the task is polled, so they have to stay valid until it is freed.
//!   Exactly one of the two is set when it finishes. Pointers in there start as NULL.
//! - A panic is a bug in this library. It ends the process and never unwinds into the caller.
//! - What an output pointer pointed to before is overwritten, not freed.
//! - A function borrows the keys, connections and channels it gets. A task keeps what it needs, so
//!   they may be freed before it.
//! - A `TernObject` belongs to Rust from the call that passes it, until Rust calls the `release` in
//!   the table next to it. The table itself has to stay valid and unchanged for good.
//! - A reply is answered exactly once, from any thread, and is gone afterwards.
//!
//! The unsafe code of this crate is here and in the `object` module, apart from the tests. It has
//! no safe equivalent: C has no lifetimes or ownership, so Rust has to take the caller's word for
//! every pointer. Everything behind it (`ssh`, `keys`, `remote`, `tmux`, `agents`, `transport`,
//! `task`) is safe Rust.
//!
//! # Examples
//! Making a key and reading its size. From C it is the same without `unsafe`.
//! ```
//! use std::ptr;
//!
//! use tern_ssh::{TernKeyKind, ffi};
//!
//! // SAFETY: NULL says that nobody wants the error, and the key is freed once, after its last use.
//! unsafe {
//!     let key = ffi::tern_key_generate(TernKeyKind::EcdsaP384, 0, ptr::null_mut())
//!         .expect("Tern makes P-384 keys");
//!     assert_eq!(ffi::tern_key_bits(key.as_ptr()), 384);
//!     ffi::tern_key_free(Some(key));
//! }
//! ```

use std::ffi::c_void;
use std::ptr::NonNull;
use std::sync::Arc;
use std::time::Duration;
use std::{error, fmt, ptr, slice};

use bytes::Bytes;
use serde::Serialize;
use tokio::sync::oneshot;

use crate::agents::{Action, Agent, Agents, Start, Tmux as KeepingTmux};
use crate::error::{Error, Result, TernErrorCode};
use crate::keys::{self, ParsedKey, SigningKey, TernKeyKind};
use crate::object::TernObject;
use crate::ssh::{Channel, Connection, HostKey, Login, Output};
use crate::task::{self, TernSpawn, TernTask, TernWaker};
use crate::tmux::{Event, Occupant, Program, Search, Server, Shell, Size, Tmux};
use crate::transport::{SwiftStream, TernIoStatus, TernReceiveReply, TernSendReply, TernTransport};

// MARK: Bytes

/// Bytes that belong to someone else. `data` may be NULL when `len` is 0.
#[repr(C)]
#[derive(Debug, Default, Clone, Copy)]
pub struct TernSlice {
    /// The first byte.
    // Not `Option<NonNull<u8>>`, which would lose the `const` in the header.
    pub data: *const u8,
    /// How many bytes there are.
    pub len: usize,
}

impl TernSlice {
    fn new(bytes: &[u8]) -> Self {
        Self {
            data: bytes.as_ptr(),
            len: bytes.len(),
        }
    }

    /// Reads the bytes in place.
    ///
    /// # Safety
    /// `data` must point to `len` readable bytes that don't change while the result is used.
    unsafe fn bytes<'caller>(self) -> &'caller [u8] {
        if self.data.is_null() {
            return &[];
        }
        // SAFETY: the caller's promise.
        unsafe { slice::from_raw_parts(self.data, self.len) }
    }

    /// Copies UTF-8 text. What isn't UTF-8 in it becomes a replacement character.
    ///
    /// # Safety
    /// `data` must point to `len` readable bytes that don't change during the call.
    unsafe fn to_text(self) -> String {
        // SAFETY: the caller's promise.
        String::from_utf8_lossy(unsafe { self.bytes() }).into_owned()
    }
}

/// Bytes that the caller owns. Free them with `tern_buffer_free`, which also wipes them.
#[repr(C)]
#[derive(Debug, Default)]
pub struct TernBuffer {
    /// The first byte. NULL when `len` is 0.
    data: Option<NonNull<u8>>,
    /// How many bytes there are.
    len: usize,
}

// SAFETY: it owns its bytes, as a `Box<[u8]>` does.
unsafe impl Send for TernBuffer {}

impl TernBuffer {
    /// Takes over the allocation of a `Vec` without spare room, and copies a slice.
    fn new<B>(bytes: B) -> Self
    where
        B: Into<Box<[u8]>>,
    {
        let bytes = bytes.into();
        if bytes.is_empty() {
            return Self::default();
        }
        Self {
            len: bytes.len(),
            data: Some(Box::into_non_null(bytes).cast()),
        }
    }
}

impl Drop for TernBuffer {
    fn drop(&mut self) {
        use zeroize::Zeroize;

        if let Some(data) = self.data {
            let bytes = NonNull::slice_from_raw_parts(data, self.len);
            // SAFETY: `TernBuffer::new` made it from a boxed slice of this length.
            let mut bytes = unsafe { Box::from_non_null(bytes) };
            bytes.zeroize();
        }
    }
}

/// Wipes a buffer and frees it.
///
/// # Arguments
/// - `buffer`: the buffer to free. One without any bytes is fine, and nothing happens.
///
/// # Safety
/// `buffer` must have a NULL `data`, or come from this library with both fields unchanged and not
/// be freed yet. Its bytes must not be used again.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_buffer_free(buffer: TernBuffer) {
    drop(buffer);
}

/// What all the `..._free` functions do.
///
/// # Safety
/// `pointer` must come from a `Box`, and not be used again.
unsafe fn free<T>(pointer: Option<NonNull<T>>) {
    if let Some(pointer) = pointer {
        // SAFETY: the caller's promise.
        drop(unsafe { Box::from_non_null(pointer) });
    }
}

// MARK: Errors

/// Why something failed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TernError(Error);

impl fmt::Display for TernError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.0.fmt(f)
    }
}

impl error::Error for TernError {}

/// What went wrong.
///
/// # Arguments
/// - `error`: the error to look at.
///
/// # Returns
/// The code to pick a message by.
///
/// # Safety
/// `error` must point to a live error.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_error_code(error: *const TernError) -> TernErrorCode {
    // SAFETY: the caller passes a live error.
    unsafe { &*error }.0.code
}

/// Text that goes with the code.
///
/// # Arguments
/// - `error`: the error to look at.
///
/// # Returns
/// UTF-8 text, or nothing if the code says it all. What it means depends on the code. It belongs to
/// the error, and is valid as long as the error is.
///
/// # Safety
/// `error` must point to a live error. The slice must not be used after the error is freed.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_error_detail(error: *const TernError) -> TernSlice {
    // SAFETY: the caller passes a live error.
    TernSlice::new(unsafe { &*error }.0.detail.as_bytes())
}

/// Frees an error.
///
/// # Arguments
/// - `error`: the error to free. NULL is fine, and nothing happens.
///
/// # Safety
/// `error` must be NULL or an error from this library that nobody freed yet. Nobody may be using
/// it, and nobody may use it again, nor the detail it lent.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_error_free(error: Option<NonNull<TernError>>) {
    // SAFETY: the caller owns it.
    unsafe { free(error) };
}

/// Where a result goes.
struct Out<T>(*mut T);

// SAFETY: `Out::new` asks for a pointer that any thread may write to, and a `T` may change threads.
unsafe impl<T: Send> Send for Out<T> {}

impl<T> Out<T> {
    /// Takes the pointer that a caller wants its result in.
    ///
    /// # Safety
    /// `pointer` must be NULL, or valid for writes from any thread for as long as the `Out` exists.
    /// Nobody else may use what it points to while [`Out::set`] runs.
    unsafe fn new(pointer: *mut T) -> Self {
        Self(pointer)
    }

    /// Writes the result, unless nobody wants it. What was there before isn't dropped.
    fn set(self, value: T) {
        if !self.0.is_null() {
            // SAFETY: `Out::new` asks for a pointer that is valid for this.
            unsafe { self.0.write(value) };
        }
    }
}

/// Hands a result over on the spot. `None` if it failed.
fn give<T>(result: Result<T>, error: Out<Option<Box<TernError>>>) -> Option<NonNull<T>> {
    match result {
        Ok(value) => Some(Box::into_non_null(Box::new(value))),
        Err(e) => {
            error.set(Some(Box::new(TernError(e))));
            None
        }
    }
}

/// Makes a task that hands its result over when it finishes.
fn task<F, T>(future: F, out: Out<T>, error: Out<Option<Box<TernError>>>) -> NonNull<TernTask>
where
    F: Future<Output = Result<T>> + Send + 'static,
    T: Send + 'static,
{
    TernTask::new(async move {
        match future.await {
            Ok(value) => out.set(value),
            Err(e) => error.set(Some(Box::new(TernError(e)))),
        }
    })
    .into_raw()
}

/// Makes a task that hands over an object, which `new` wraps, when it finishes.
fn object_task<F, T, N, O>(
    future: F,
    new: N,
    out: Out<Option<Box<O>>>,
    error: Out<Option<Box<TernError>>>,
) -> NonNull<TernTask>
where
    F: Future<Output = Result<T>> + Send + 'static,
    N: FnOnce(T) -> O + Send + 'static,
    O: Send + 'static,
{
    let object = async move { future.await.map(|value| Some(Box::new(new(value)))) };
    task(object, out, error)
}

// MARK: Tasks

/// Tells Rust how to start background tasks. Call this once, before anything else. Later calls do
/// nothing.
///
/// # Arguments
/// - `spawn`: runs a task in the background.
#[unsafe(no_mangle)]
pub extern "C" fn tern_runtime_install(spawn: TernSpawn) {
    task::install(spawn);
}

/// Sets who hears that the task can go on. Call this once, before the first poll.
///
/// # Arguments
/// - `task`: the task that is about to be polled.
/// - `waker`: who to tell. Its object belongs to Rust from here on, and can be released later than
///   `tern_task_free`.
///
/// # Safety
/// `task` must point to a live task. Nobody else may use it during the call. `waker` must keep the
/// promises of [`TernWaker`], its table and [`TernObject`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_task_set_waker(mut task: NonNull<TernTask>, waker: TernWaker) {
    // SAFETY: the caller passes a live task that nobody else is using.
    unsafe { task.as_mut() }.set_waker(waker);
}

/// Runs the task until it has to wait.
///
/// # Arguments
/// - `task`: the task to run.
///
/// # Returns
/// True once the task has finished and its results are in place. Polling it again does nothing.
/// False if it has to wait: poll again after the next wake.
///
/// # Safety
/// `task` must point to a live task. Nobody else may use it during the call. The pointers that its
/// result goes to must still be valid for writes, and nobody else may use what they point to during
/// the call.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_task_poll(mut task: NonNull<TernTask>) -> bool {
    // SAFETY: the caller passes a live task that nobody else is using.
    unsafe { task.as_mut() }.poll()
}

/// Frees a task. If it hasn't finished, this cancels it, and its results are never set.
///
/// # Arguments
/// - `task`: the task to free. NULL is fine, and nothing happens.
///
/// # Safety
/// `task` must be NULL or a task from this library that nobody freed yet. Nobody may be using it,
/// and nobody may use it again.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_task_free(task: Option<NonNull<TernTask>>) {
    // SAFETY: the caller owns it.
    unsafe { free(task) };
}

// MARK: Transport

/// Answers a receive. This may wake a task, or release the transport, before it returns.
///
/// # Arguments
/// - `reply`: the reply that came with the receive. It's gone afterwards.
/// - `data`: what arrived. It is copied. No bytes with `Ok` just asks for more.
/// - `status`: how the receive went. The bytes in `data` count whatever it says.
///
/// # Safety
/// `reply` must come from a receive that nobody answered yet, and not be used again. `data` must be
/// readable, and not change, during the call. `status` must be one of the listed values.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_receive_finish(
    reply: NonNull<TernReceiveReply>,
    data: TernSlice,
    status: TernIoStatus,
) {
    // SAFETY: the caller answers each reply once, with bytes that are valid during this call.
    unsafe { Box::from_non_null(reply).finish(data.bytes(), status) };
}

/// Answers a send. This may wake a task, or release the transport, before it returns.
///
/// # Arguments
/// - `reply`: the reply that came with the send. It's gone afterwards.
/// - `status`: `Ok` once all the bytes are on their way. Anything else fails the connection.
///
/// # Safety
/// `reply` must come from a send that nobody answered yet, and not be used again. `status` must be
/// one of the listed values.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_send_finish(reply: NonNull<TernSendReply>, status: TernIoStatus) {
    // SAFETY: the caller answers each reply once.
    unsafe { Box::from_non_null(reply).finish(status) };
}

// MARK: Keys

/// A private key to sign in with.
#[derive(Debug, Clone)]
pub struct TernKey(Arc<SigningKey>);

impl TernKey {
    fn new(key: SigningKey) -> Self {
        Self(Arc::new(key))
    }
}

/// Signs with a key that Rust never sees, such as one in the Secure Enclave.
#[repr(C)]
#[derive(Debug)]
pub struct TernSigner {
    /// What the functions work on.
    pub object: TernObject,
    /// The functions. The table must stay valid and unchanged for good.
    pub vtable: &'static TernSignerVTable,
}

/// The functions of a [`TernSigner`].
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct TernSignerVTable {
    /// Signs a message, then answers with `tern_sign_finish`. Called from any thread. It must not
    /// block, but the answer may take as long as a Face ID prompt.
    ///
    /// # Arguments
    /// - `ctx`: from `object`.
    /// - `message`: what to sign. Only valid during the call.
    /// - `reply`: where the answer goes. It has to be answered exactly once.
    pub sign:
        extern "C" fn(ctx: NonNull<c_void>, message: TernSlice, reply: NonNull<TernSignReply>),
    /// Gives the object back. Called exactly once, from any thread, after every `sign` has
    /// returned. A reply can still be waiting for its answer.
    ///
    /// # Arguments
    /// - `ctx`: from `object`.
    pub release: extern "C" fn(ctx: NonNull<c_void>),
}

impl Drop for TernSigner {
    fn drop(&mut self) {
        (self.vtable.release)(self.object.ctx());
    }
}

/// One outstanding signature.
#[derive(Debug)]
pub struct TernSignReply(oneshot::Sender<Option<Vec<u8>>>);

/// Makes a new software key. RSA can take seconds, so don't call this on the main thread.
///
/// # Arguments
/// - `kind`: `EcdsaP384`, `EcdsaP521` or `Rsa`.
/// - `rsa_bits`: the size of an RSA key, 3072 or 4096. The other kinds ignore it.
/// - `error`: gets why it failed, to free with `tern_error_free`. Set only on failure. NULL if
///   nobody wants it.
///
/// # Returns
/// The key, to free with `tern_key_free`. NULL if it failed.
///
/// # Errors
/// - `KeyUnsupported`: Tern doesn't make keys of this kind or size.
/// - `Internal`: AWS-LC failed.
///
/// # Safety
/// `error` must be NULL or valid for writes. `kind` must be one of the listed values.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_generate(
    kind: TernKeyKind,
    rsa_bits: u32,
    error: *mut Option<Box<TernError>>,
) -> Option<NonNull<TernKey>> {
    // SAFETY: `error` is valid for writes.
    unsafe {
        give(
            SigningKey::generate(kind, rsa_bits).map(TernKey::new),
            Out::new(error),
        )
    }
}

/// Loads a software key that was stored.
///
/// # Arguments
/// - `kind`: the kind of the key, as `tern_key_kind` gave it.
/// - `secret`: what `tern_key_secret` returned: the big-endian scalar for ECDSA, PKCS#1 DER for
///   RSA.
/// - `error`: gets why it failed, to free with `tern_error_free`. Set only on failure. NULL if
///   nobody wants it.
///
/// # Returns
/// The key, to free with `tern_key_free`. NULL if it failed.
///
/// # Errors
/// - `KeyCorrupt`: `secret` isn't a key of this kind.
/// - `KeyDisallowed`: the RSA key is too small for Tern's key policy.
/// - `KeyUnsupported`: the RSA key is too large, or `kind` is ML-DSA, which has no software keys.
///
/// # Safety
/// `secret` must be readable, and not change, during the call. `error` must be NULL or valid for
/// writes. `kind` must be one of the listed values.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_load(
    kind: TernKeyKind,
    secret: TernSlice,
    error: *mut Option<Box<TernError>>,
) -> Option<NonNull<TernKey>> {
    // SAFETY: `secret` is valid during this call and `error` for writes.
    unsafe {
        give(
            SigningKey::load(kind, secret.bytes()).map(TernKey::new),
            Out::new(error),
        )
    }
}

/// Reads a private key file and applies Tern's key policy.
///
/// # Arguments
/// - `text`: the file: OpenSSH, or PKCS#8, SEC1 or PKCS#1 in PEM.
/// - `comment`: gets the key's comment as UTF-8, to free with `tern_buffer_free`. It may be empty.
///   Set only on success. NULL if nobody wants it.
/// - `error`: gets why it failed, to free with `tern_error_free`. Set only on failure. NULL if
///   nobody wants it.
///
/// # Returns
/// The key, to free with `tern_key_free`. NULL if it failed.
///
/// # Errors
/// - `KeyNotPrivateKey`: the text is something else.
/// - `KeyIsPublic`: the text is a public key.
/// - `KeyEncrypted`: the key needs a passphrase.
/// - `KeyCorrupt`: the key is damaged.
/// - `KeyUnsupported`: Tern can't read keys of this type or size. The detail names it.
/// - `KeyDisallowed`: the key breaks the policy. The detail says how.
///
/// # Safety
/// `text` must be readable, and not change, during the call. `comment` and `error` must each be
/// NULL or valid for writes.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_parse(
    text: TernSlice,
    comment: *mut TernBuffer,
    error: *mut Option<Box<TernError>>,
) -> Option<NonNull<TernKey>> {
    // SAFETY: `text` is valid during this call, `comment` and `error` for writes.
    unsafe {
        let parsed = str::from_utf8(text.bytes())
            .map_err(|_| Error::from(TernErrorCode::KeyNotPrivateKey))
            .and_then(str::parse::<ParsedKey>);
        let key = parsed.and_then(|parsed| {
            let key = SigningKey::try_from(parsed.key)?;
            Out::new(comment).set(TernBuffer::new(parsed.comment.into_bytes()));
            Ok(TernKey::new(key))
        });
        give(key, Out::new(error))
    }
}

/// Makes a key whose private half stays elsewhere, such as in the Secure Enclave.
///
/// # Arguments
/// - `public_blob`: its SSH public key, as `tern_key_public_blob` gives it. ML-DSA-65 or ML-DSA-87.
/// - `signer`: who signs with it. Its object belongs to Rust from here on. If this fails, the
///   object is released before it returns.
/// - `error`: gets why it failed, to free with `tern_error_free`. Set only on failure. NULL if
///   nobody wants it.
///
/// # Returns
/// The key, to free with `tern_key_free`. NULL if it failed.
///
/// # Errors
/// - `KeyDisallowed`: the key breaks Tern's key policy, or can't be read. The detail says which.
/// - `KeyUnsupported`: only software keys can be of this type.
/// - `KeyCorrupt`: the key is damaged.
///
/// # Safety
/// `public_blob` must be readable, and not change, during the call. `signer` must keep the promises
/// of [`TernSigner`], its table and [`TernObject`]. `error` must be NULL or valid for writes.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_external(
    public_blob: TernSlice,
    signer: TernSigner,
    error: *mut Option<Box<TernError>>,
) -> Option<NonNull<TernKey>> {
    let sign = move |message: Vec<u8>| {
        let (sender, answer) = oneshot::channel();
        let reply = Box::into_non_null(Box::new(TernSignReply(sender)));
        (signer.vtable.sign)(signer.object.ctx(), TernSlice::new(&message), reply);
        async move { answer.await.ok().flatten() }
    };
    // SAFETY: `public_blob` is valid during this call and `error` for writes.
    unsafe {
        give(
            SigningKey::try_new_external(public_blob.bytes(), sign).map(TernKey::new),
            Out::new(error),
        )
    }
}

/// Answers a signature request.
///
/// # Arguments
/// - `reply`: the reply that came with the request. It's gone afterwards.
/// - `signature`: the raw signature, without SSH's wrapping. It is copied. An empty one means that
///   signing failed, and the sign-in then fails with `SigningFailed`.
///
/// # Safety
/// `reply` must come from a signature request that nobody answered yet, and not be used again.
/// `signature` must be readable, and not change, during the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_sign_finish(reply: NonNull<TernSignReply>, signature: TernSlice) {
    // SAFETY: the caller answers each reply once, with bytes that are valid during this call.
    unsafe {
        let signature = signature.bytes();
        let _ = Box::from_non_null(reply)
            .0
            .send((!signature.is_empty()).then(|| signature.to_vec()));
    }
}

/// What kind of key this is.
///
/// # Arguments
/// - `key`: the key to look at.
///
/// # Returns
/// The kind, which `tern_key_load` needs to load the key again.
///
/// # Safety
/// `key` must point to a live key.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_kind(key: *const TernKey) -> TernKeyKind {
    // SAFETY: the caller passes a live key.
    unsafe { &*key }.0.kind()
}

/// How large a key is.
///
/// # Arguments
/// - `key`: the key to look at.
///
/// # Returns
/// The size in bits of the curve or of the RSA modulus. 0 for ML-DSA.
///
/// # Safety
/// `key` must point to a live key.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_bits(key: *const TernKey) -> u32 {
    // SAFETY: the caller passes a live key.
    unsafe { &*key }.0.bits()
}

/// The public half of a key.
///
/// # Arguments
/// - `key`: the key to look at.
///
/// # Returns
/// The SSH public key, as in an `authorized_keys` line but not base64. It belongs to the key, and
/// is valid as long as the key is.
///
/// # Safety
/// `key` must point to a live key. The slice must not be used after the key is freed.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_public_blob(key: *const TernKey) -> TernSlice {
    // SAFETY: the caller passes a live key.
    TernSlice::new(unsafe { &*key }.0.public_blob())
}

/// What to store so that `tern_key_load` can bring a software key back.
///
/// # Arguments
/// - `key`: the key to store.
///
/// # Returns
/// The private key, to free with `tern_buffer_free`. Empty for an external key, which can't be
/// stored, and if AWS-LC failed.
///
/// # Safety
/// `key` must point to a live key.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_secret(key: *const TernKey) -> TernBuffer {
    // SAFETY: the caller passes a live key.
    let secret = unsafe { &*key }.0.secret();
    // A copy, while the original is wiped. Taking it over could move it, and leave the old bytes
    // behind.
    secret.map_or_else(TernBuffer::default, |secret| {
        TernBuffer::new(secret.as_slice())
    })
}

/// Frees a key. Connections that sign in with it keep what they need.
///
/// # Arguments
/// - `key`: the key to free. NULL is fine, and nothing happens.
///
/// # Safety
/// `key` must be NULL or a key from this library that nobody freed yet. Nobody may be using it, and
/// nobody may use it again, nor the public key it lent.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_free(key: Option<NonNull<TernKey>>) {
    // SAFETY: the caller owns it.
    unsafe { free(key) };
}

/// Checks the type and size of a public key against Tern's policy for sign-in keys.
///
/// # Arguments
/// - `public_blob`: the SSH public key, as `tern_key_public_blob` gives it.
///
/// # Returns
/// What is wrong with the key, as a UTF-8 sentence to show, to free with `tern_buffer_free`. Empty
/// if the key is fine.
///
/// # Safety
/// `public_blob` must be readable, and not change, during the call.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_policy_violation(public_blob: TernSlice) -> TernBuffer {
    // SAFETY: `public_blob` is valid during this call.
    let reason = keys::violation(unsafe { public_blob.bytes() });
    reason.map_or_else(TernBuffer::default, |reason| {
        TernBuffer::new(reason.into_bytes())
    })
}

// MARK: Connections

/// Decides whether to trust a server.
#[repr(C)]
#[derive(Debug)]
pub struct TernHostKeyCheck {
    /// What the functions work on.
    pub object: TernObject,
    /// The functions. The table must stay valid and unchanged for good.
    pub vtable: &'static TernHostKeyCheckVTable,
}

/// The functions of a [`TernHostKeyCheck`].
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct TernHostKeyCheckVTable {
    /// Looks at the server's host key, then answers with `tern_host_key_finish`. Called from any
    /// thread. It must not block, but the answer may take as long as a person needs. The signature
    /// that proves the server owns the key has been checked.
    ///
    /// # Arguments
    /// - `ctx`: from `object`.
    /// - `algorithm`: the SSH name of the key's type, such as `ssh-ed25519`. Only valid during the
    ///   call.
    /// - `blob`: the SSH public key, as in a `known_hosts` line but not base64. Only valid during
    ///   the call.
    /// - `reply`: where the answer goes. It has to be answered exactly once.
    pub check: extern "C" fn(
        ctx: NonNull<c_void>,
        algorithm: TernSlice,
        blob: TernSlice,
        reply: NonNull<TernHostKeyReply>,
    ),
    /// Gives the object back. Called exactly once, from any thread, after `check` has returned. The
    /// reply can still be waiting for its answer.
    ///
    /// # Arguments
    /// - `ctx`: from `object`.
    pub release: extern "C" fn(ctx: NonNull<c_void>),
}

impl Drop for TernHostKeyCheck {
    fn drop(&mut self) {
        (self.vtable.release)(self.object.ctx());
    }
}

/// One outstanding decision about a host key.
#[derive(Debug)]
pub struct TernHostKeyReply(oneshot::Sender<bool>);

/// Answers a host key check.
///
/// # Arguments
/// - `reply`: the reply that came with the check. It's gone afterwards.
/// - `trusted`: whether to go on. If not, connecting fails with `HostKeyRejected`.
///
/// # Safety
/// `reply` must come from a check that nobody answered yet, and not be used again.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_host_key_finish(reply: NonNull<TernHostKeyReply>, trusted: bool) {
    // SAFETY: the caller answers each reply once.
    let _ = unsafe { Box::from_non_null(reply) }.0.send(trusted);
}

/// Where to sign in, and how.
#[repr(C)]
#[derive(Debug)]
pub struct TernConnectOptions {
    /// The account to sign in to, as UTF-8. Borrowed during the call.
    pub username: TernSlice,
    /// The key to sign in with. Borrowed during the call.
    pub key: *const TernKey,
    /// An open socket to the server.
    pub transport: TernTransport,
    /// Decides whether to trust the server.
    pub host_key_check: TernHostKeyCheck,
    /// How long the server may take to show its host key, in milliseconds. Starts over if the app
    /// was suspended meanwhile.
    pub greeting_timeout_ms: u32,
}

/// An authenticated SSH connection.
#[derive(Debug)]
pub struct TernConnection {
    ssh: Arc<Connection>,
    tmux: Tmux,
    agents: Agents,
}

impl TernConnection {
    fn new(connection: Connection) -> Self {
        let ssh = Arc::new(connection);
        Self {
            tmux: Tmux::new(ssh.clone()),
            agents: Agents::new(ssh.clone()),
            ssh,
        }
    }
}

/// Runs the SSH handshake over an open socket and signs in. Freeing the task early closes the
/// socket.
///
/// # Arguments
/// - `options`: where to sign in, and how. The objects of both callbacks belong to Rust from here
///   on.
/// - `out`: gets the connection, to free with `tern_connection_free`. Set only on success. NULL if
///   nobody wants it, which closes the connection.
/// - `error`: gets why it failed, to free with `tern_error_free`. Set only on failure. NULL if
///   nobody wants it.
///
/// # Returns
/// A task to poll with `tern_task_poll` and to free with `tern_task_free`. Never NULL.
///
/// # Errors
/// - Any code of the handshake or sign-in group.
/// - `ConnectionClosed`, `TransportFailed`, `ServerDisconnected` or `Protocol`: the connection
///   broke off before the sign-in was done.
/// - `Internal`: something in this library went wrong.
///
/// # Safety
/// In `options`, `username` must be readable, and not change, during the call, and `key` must point
/// to a live key. `transport` and `host_key_check` must keep the promises of [`TernTransport`],
/// [`TernHostKeyCheck`], their tables and [`TernObject`]. `out` and `error` must each be NULL or
/// valid for writes from any thread until the task has finished or is freed.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connect(
    options: TernConnectOptions,
    out: *mut Option<Box<TernConnection>>,
    error: *mut Option<Box<TernError>>,
) -> NonNull<TernTask> {
    // SAFETY: what the options borrow is valid during this call.
    let (username, key) = unsafe { (options.username.to_text(), (*options.key).0.clone()) };
    let stream = SwiftStream::new(options.transport);
    let closer = stream.closer();
    let check = options.host_key_check;
    let login = Login {
        username,
        key,
        greeting_time: Duration::from_millis(u64::from(options.greeting_timeout_ms)),
    };
    let ask = move |host_key: HostKey| {
        let (sender, answer) = oneshot::channel();
        let reply = Box::into_non_null(Box::new(TernHostKeyReply(sender)));
        (check.vtable.check)(
            check.object.ctx(),
            TernSlice::new(host_key.algorithm.as_bytes()),
            TernSlice::new(&host_key.blob),
            reply,
        );
        async move { answer.await.unwrap_or(false) }
    };
    let connecting = Connection::open(stream, move || closer.close(), login, ask);
    // SAFETY: both stay valid for as long as the task exists.
    let (out, error) = unsafe { (Out::new(out), Out::new(error)) };
    object_task(connecting, TernConnection::new, out, error)
}

/// The key exchange that the two sides agreed on.
///
/// # Arguments
/// - `connection`: the connection to look at.
///
/// # Returns
/// Its SSH name, such as `mlkem768x25519-sha256`. It belongs to the connection, and is valid as
/// long as the connection is.
///
/// # Safety
/// `connection` must point to a live connection. The slice must not be used after the connection is
/// freed.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connection_key_exchange(
    connection: *const TernConnection,
) -> TernSlice {
    // SAFETY: the caller passes a live connection.
    TernSlice::new(unsafe { &*connection }.ssh.key_exchange().as_bytes())
}

/// The line that the server introduced itself with, such as `SSH-2.0-OpenSSH_10.0`.
///
/// # Arguments
/// - `connection`: the connection to look at.
///
/// # Returns
/// The line as UTF-8, shortened and cleaned so that it's safe to show. It belongs to the
/// connection, and is valid as long as the connection is.
///
/// # Safety
/// `connection` must point to a live connection. The slice must not be used after the connection is
/// freed.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connection_server_banner(
    connection: *const TernConnection,
) -> TernSlice {
    // SAFETY: the caller passes a live connection.
    TernSlice::new(unsafe { &*connection }.ssh.banner().as_bytes())
}

/// Whether the connection can still be used.
///
/// # Arguments
/// - `connection`: the connection to look at.
///
/// # Returns
/// False as soon as either side has started to close.
///
/// # Safety
/// `connection` must point to a live connection.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connection_is_active(connection: *const TernConnection) -> bool {
    // SAFETY: the caller passes a live connection.
    unsafe { &*connection }.ssh.is_active()
}

/// Waits for the connection to end.
///
/// # Arguments
/// - `connection`: the connection to wait for. Freeing it closes it, which also ends the wait.
/// - `error`: gets the reason, to free with `tern_error_free`. Stays unset if the connection was
///   simply closed, by either side. NULL if nobody wants it.
///
/// # Returns
/// A task to poll with `tern_task_poll` and to free with `tern_task_free`. Never NULL.
///
/// # Errors
/// - `TransportFailed`: the network failed.
/// - `ServerDisconnected`: the server hung up and said why.
/// - `Protocol`: the server broke the SSH protocol.
/// - Any code of the handshake group, if a later key exchange failed.
/// - `Internal`: something in this library went wrong.
///
/// # Safety
/// `connection` must point to a live connection. `error` must be NULL or valid for writes from any
/// thread until the task has finished or is freed.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connection_wait_closed(
    connection: *const TernConnection,
    error: *mut Option<Box<TernError>>,
) -> NonNull<TernTask> {
    // SAFETY: the caller passes a live connection.
    let ended = unsafe { &*connection }.ssh.ended();
    // SAFETY: `error` stays valid for as long as the task exists.
    let error = unsafe { Out::new(error) };
    TernTask::new(async move {
        if let Some(reason) = ended.await {
            error.set(Some(Box::new(TernError(reason))));
        }
    })
    .into_raw()
}

/// Asks the server for a sign of life.
///
/// # Arguments
/// - `connection`: the connection to test.
/// - `timeout_ms`: how long nothing at all may arrive before this gives up, in milliseconds. While
///   output still arrives, the answer may be queued behind it, so the wait goes on.
/// - `alive`: gets true if the server answered, and false if this gave up or the connection ended.
///   NULL if nobody wants it.
///
/// # Returns
/// A task to poll with `tern_task_poll` and to free with `tern_task_free`. Never NULL.
///
/// # Safety
/// `connection` must point to a live connection. `alive` must be NULL or valid for writes from any
/// thread until the task has finished or is freed.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connection_ping(
    connection: *const TernConnection,
    timeout_ms: u32,
    alive: *mut bool,
) -> NonNull<TernTask> {
    // SAFETY: the caller passes a live connection.
    let ping = unsafe { &*connection }
        .ssh
        .ping(Duration::from_millis(u64::from(timeout_ms)));
    // SAFETY: `alive` stays valid for as long as the task exists.
    let alive = unsafe { Out::new(alive) };
    TernTask::new(async move { alive.set(ping.await) }).into_raw()
}

/// Says goodbye and closes. Returns at once; if the network is stuck, the socket closes soon
/// anyway.
///
/// # Arguments
/// - `connection`: the connection to close. It still has to be freed. If it's closed already,
///   nothing happens.
///
/// # Safety
/// `connection` must point to a live connection.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connection_close(connection: *const TernConnection) {
    // SAFETY: the caller passes a live connection.
    unsafe { &*connection }.ssh.close();
}

/// Closes the connection, if it's still open, and frees it. Its channels close too, but still have
/// to be freed.
///
/// # Arguments
/// - `connection`: the connection to free. NULL is fine, and nothing happens.
///
/// # Safety
/// `connection` must be NULL or a connection from this library that nobody freed yet. Nobody may be
/// using it, and nobody may use it again, nor the text it lent.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connection_free(connection: Option<NonNull<TernConnection>>) {
    // SAFETY: the caller owns it.
    unsafe {
        if let Some(connection) = connection {
            // What is still going on, such as a look for tmux, holds on to the inside of it.
            connection.as_ref().ssh.close();
        }
        free(connection);
    }
}

// MARK: Channels

/// One shell or command.
#[derive(Debug)]
pub struct TernChannel(AnyChannel);

#[derive(Debug, Clone)]
enum AnyChannel {
    Plain(Arc<Channel>),
    /// A shell in a tmux session.
    Tmux(Arc<Shell>),
}

impl AnyChannel {
    async fn read(&self) -> TernChannelEvent {
        match self {
            Self::Plain(channel) => channel.read().await.into(),
            Self::Tmux(shell) => shell.read().await.into(),
        }
    }

    fn write(&self, bytes: &[u8]) {
        match self {
            Self::Plain(channel) => channel.write(Bytes::copy_from_slice(bytes)),
            Self::Tmux(shell) => shell.write(bytes),
        }
    }

    fn resize(&self, columns: u32, rows: u32) {
        match self {
            Self::Plain(channel) => channel.resize(columns, rows),
            Self::Tmux(shell) => shell.resize(size(columns, rows)),
        }
    }

    fn is_active(&self) -> bool {
        match self {
            Self::Plain(channel) => channel.is_active(),
            Self::Tmux(shell) => shell.is_active(),
        }
    }

    fn close(&self) {
        match self {
            Self::Plain(channel) => channel.close(),
            Self::Tmux(shell) => shell.close(),
        }
    }
}

impl TernChannel {
    fn from_channel(channel: Channel) -> Self {
        Self(AnyChannel::Plain(Arc::new(channel)))
    }

    fn from_shell(shell: Arc<Shell>) -> Self {
        Self(AnyChannel::Tmux(shell))
    }
}

/// The size of a terminal, as C passes it.
fn size(columns: u32, rows: u32) -> Size {
    Size {
        columns: columns as usize,
        rows: rows as usize,
    }
}

/// Opens a login shell in a terminal. Freeing the task early closes the shell.
///
/// The server is asked for the channel during this call, so channels open in the order of the
/// calls. That counts if the server allows only so many. If ten messages are waiting to leave
/// already, the order isn't certain.
///
/// # Arguments
/// - `connection`: the connection to open it on.
/// - `columns`: the width of the terminal in characters.
/// - `rows`: the height of the terminal in characters.
/// - `out`: gets the channel, to free with `tern_channel_free`. Set only on success. NULL if nobody
///   wants it, which closes the channel.
/// - `error`: gets why it failed, to free with `tern_error_free`. Set only on failure. NULL if
///   nobody wants it.
///
/// # Returns
/// A task to poll with `tern_task_poll` and to free with `tern_task_free`. Never NULL.
///
/// # Errors
/// - `ChannelRefused`: the server refused to open a channel. The detail says why.
/// - `PtyRefused`: the server refused the terminal.
/// - `ShellRefused`: the server refused the shell.
/// - `ConnectionClosed`, or what `tern_connection_wait_closed` reports: the connection ended.
/// - `Internal`: something in this library went wrong.
///
/// # Safety
/// `connection` must point to a live connection. `out` and `error` must each be NULL or valid for
/// writes from any thread until the task has finished or is freed.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connection_open_shell(
    connection: *const TernConnection,
    columns: u32,
    rows: u32,
    out: *mut Option<Box<TernChannel>>,
    error: *mut Option<Box<TernError>>,
) -> NonNull<TernTask> {
    // SAFETY: the caller passes a live connection.
    let opening = unsafe { &*connection }.ssh.open_shell(columns, rows);
    // SAFETY: both stay valid for as long as the task exists.
    let (out, error) = unsafe { (Out::new(out), Out::new(error)) };
    object_task(opening, TernChannel::from_channel, out, error)
}

/// Runs a command with an empty stdin and no terminal. Freeing the task early closes its channel.
///
/// The server is asked for the channel during this call, as in `tern_connection_open_shell`.
///
/// # Arguments
/// - `connection`: the connection to run it on.
/// - `command`: the command line, which the server hands to the user's shell. It is copied.
/// - `out`: gets the channel, to free with `tern_channel_free`. Set only on success, which means
///   that the command was started. NULL if nobody wants it, which closes the channel.
/// - `error`: gets why it failed, to free with `tern_error_free`. Set only on failure. NULL if
///   nobody wants it.
///
/// # Returns
/// A task to poll with `tern_task_poll` and to free with `tern_task_free`. Never NULL.
///
/// # Errors
/// - `ChannelRefused`: the server refused to open a channel. The detail says why.
/// - `ExecRefused`: the server refused the command.
/// - `ConnectionClosed`, or what `tern_connection_wait_closed` reports: the connection ended.
/// - `Internal`: something in this library went wrong.
///
/// # Safety
/// `connection` must point to a live connection. `command` must be readable, and not change, during
/// the call. `out` and `error` must each be NULL or valid for writes from any thread until the task
/// has finished or is freed.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connection_exec(
    connection: *const TernConnection,
    command: TernSlice,
    out: *mut Option<Box<TernChannel>>,
    error: *mut Option<Box<TernError>>,
) -> NonNull<TernTask> {
    // SAFETY: the caller passes a live connection, and `command` is valid during this call.
    let opening = unsafe { (*connection).ssh.exec(command.bytes().to_vec()) };
    // SAFETY: both stay valid for as long as the task exists.
    let (out, error) = unsafe { (Out::new(out), Out::new(error)) };
    object_task(opening, TernChannel::from_channel, out, error)
}

/// What reading a channel gives. A shell in tmux has more to tell than any other channel.
///
/// In C, this is the `tag` of a `TernChannelEvent`. It says which member of the union is there, and
/// only that one may be read. Buffers in it are to be freed with `tern_buffer_free`.
#[repr(C)]
#[non_exhaustive]
#[derive(Debug)]
pub enum TernChannelEvent {
    /// The channel is closed. There is nothing more to read.
    // It comes first, so that memory full of zeros means this one.
    Closed {
        /// Whether `exit_status` counts. False if a signal ended the program, or the channel closed
        /// first. Always false in tmux.
        has_exit_status: bool,
        /// What the program exited with.
        exit_status: u32,
        /// Whether the whole connection went away.
        connection_lost: bool,
    },
    /// The program wrote this, for the terminal to print. stdout and stderr come interleaved.
    Output(TernBuffer),
    /// A new start for everything on screen and in the scrollback. Only from tmux.
    Screen {
        /// What the terminal has to print for it.
        output: TernBuffer,
        /// The start of an escape sequence that the program hasn't finished yet. Print it last,
        /// after anything that the screen doesn't know about the terminal.
        unfinished: TernBuffer,
        /// Whether the terminal has shown all of the output so far, and only needs it laid out
        /// again. Then it should keep the modes that tmux doesn't know.
        is_redraw: bool,
    },
    /// The terminal has become taller, and by now the cursor is on this row, counted from 0 at the
    /// top of the screen. If the terminal has it elsewhere, it shows something else than tmux: see
    /// `tern_channel_redraw`. Only from tmux.
    CursorRow(u32),
    /// Another program has the terminal. This is its name as UTF-8, or empty if that's the shell
    /// itself. Only from tmux.
    Program(TernBuffer),
}

impl TernChannelEvent {
    fn closed(exit_status: Option<u32>, connection_lost: bool) -> Self {
        Self::Closed {
            has_exit_status: exit_status.is_some(),
            exit_status: exit_status.unwrap_or(0),
            connection_lost,
        }
    }
}

impl From<Output> for TernChannelEvent {
    fn from(output: Output) -> Self {
        match output {
            Output::Bytes(bytes) => Self::Output(TernBuffer::new(Vec::from(bytes))),
            Output::Closed {
                exit_status,
                connection_lost,
            } => Self::closed(exit_status, connection_lost),
        }
    }
}

impl From<Event> for TernChannelEvent {
    fn from(event: Event) -> Self {
        match event {
            Event::Output(bytes) => Self::Output(TernBuffer::new(bytes)),
            Event::Screen {
                output,
                unfinished,
                is_redraw,
            } => Self::Screen {
                output: TernBuffer::new(output),
                unfinished: TernBuffer::new(unfinished),
                is_redraw,
            },
            Event::CursorRow(row) => Self::CursorRow(row),
            Event::Program(name) => {
                Self::Program(TernBuffer::new(name.unwrap_or_default().into_bytes()))
            }
            Event::Closed {
                exit_status,
                connection_lost,
            } => Self::closed(exit_status, connection_lost),
        }
    }
}

/// Waits for the next event. The server is only allowed to send as much as gets read, so a slow
/// reader slows down this channel and no other.
///
/// # Arguments
/// - `channel`: the channel to read. One read at a time. Closing or freeing it ends the read.
/// - `event`: gets the event, whose buffers are to be freed with `tern_buffer_free`. After `Closed`
///   there is nothing more to read. NULL if nobody wants it, which loses the output.
///
/// # Returns
/// A task to poll with `tern_task_poll` and to free with `tern_task_free`. Never NULL.
///
/// # Safety
/// `channel` must point to a live channel. `event` must be NULL or valid for writes from any thread
/// until the task has finished or is freed.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_channel_read(
    channel: *const TernChannel,
    event: *mut TernChannelEvent,
) -> NonNull<TernTask> {
    // SAFETY: the caller passes a live channel.
    let channel = unsafe { &*channel }.0.clone();
    // SAFETY: `event` stays valid for as long as the task exists.
    let event = unsafe { Out::new(event) };
    TernTask::new(async move { event.set(channel.read().await) }).into_raw()
}

/// Queues bytes for the program's stdin. They leave in the order they were written. Once the
/// channel is closed, they are dropped.
///
/// If the program doesn't read them, they wait. When more than 64 MB would be waiting, the channel
/// closes instead. In tmux, one byte counts as about three.
///
/// # Arguments
/// - `channel`: the channel of a shell. The stdin of a command has already ended.
/// - `data`: the bytes to send. They are copied.
///
/// # Safety
/// `channel` must point to a live channel. `data` must be readable, and not change, during the
/// call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_channel_write(channel: *const TernChannel, data: TernSlice) {
    // SAFETY: the caller passes a live channel, and `data` is valid during this call.
    unsafe { (*channel).0.write(data.bytes()) };
}

/// Tells the program that its terminal has a new size. Once the channel is closed, this does
/// nothing.
///
/// # Arguments
/// - `channel`: the channel of a shell.
/// - `columns`: the new width in characters.
/// - `rows`: the new height in characters.
///
/// # Safety
/// `channel` must point to a live channel.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_channel_resize(channel: *const TernChannel, columns: u32, rows: u32) {
    // SAFETY: the caller passes a live channel.
    unsafe { &*channel }.0.resize(columns, rows);
}

/// Asks for the whole screen, which comes as a `Screen`, for a terminal that shows something else
/// than tmux. Does nothing unless the channel is from `tern_tmux_open`.
///
/// # Arguments
/// - `channel`: the channel of a shell in tmux.
///
/// # Safety
/// `channel` must point to a live channel.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_channel_redraw(channel: *const TernChannel) {
    // SAFETY: the caller passes a live channel.
    if let AnyChannel::Tmux(shell) = unsafe { &(*channel).0 } {
        shell.redraw();
    }
}

/// Whether the shell is one that was there before the channel.
///
/// # Arguments
/// - `channel`: the channel to look at.
///
/// # Returns
/// True if `tern_tmux_open` found the session. False for a new shell, and for any other channel.
///
/// # Safety
/// `channel` must point to a live channel.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_channel_is_returning(channel: *const TernChannel) -> bool {
    // SAFETY: the caller passes a live channel.
    match unsafe { &(*channel).0 } {
        AnyChannel::Plain(_) => false,
        AnyChannel::Tmux(shell) => shell.is_returning(),
    }
}

/// Whether the channel can still be used.
///
/// # Arguments
/// - `channel`: the channel to look at.
///
/// # Returns
/// False once the channel is closed, or its connection.
///
/// # Safety
/// `channel` must point to a live channel.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_channel_is_active(channel: *const TernChannel) -> bool {
    // SAFETY: the caller passes a live channel.
    unsafe { &*channel }.0.is_active()
}

/// Closes the channel. A read that is waiting finishes at once; the server may take longer to stop
/// the program. A shell in tmux goes on without the channel.
///
/// # Arguments
/// - `channel`: the channel to close. It still has to be freed. If it's closed already, nothing
///   happens.
///
/// # Safety
/// `channel` must point to a live channel.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_channel_close(channel: *const TernChannel) {
    // SAFETY: the caller passes a live channel.
    unsafe { &*channel }.0.close();
}

/// Closes the channel, if it's still open, and frees it.
///
/// # Arguments
/// - `channel`: the channel to free. NULL is fine, and nothing happens.
///
/// # Safety
/// `channel` must be NULL or a channel from this library that nobody freed yet. Nobody may be using
/// it, and nobody may use it again.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_channel_free(channel: Option<NonNull<TernChannel>>) {
    // SAFETY: the caller owns it.
    unsafe {
        if let Some(channel) = channel {
            channel.as_ref().0.close();
        }
        free(channel);
    }
}

// MARK: tmux

/// Tern's own tmux server on a host. All text in it is UTF-8, and borrowed during the call.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct TernTmuxServer {
    /// Where tmux is on the host.
    pub path: TernSlice,
    /// The name of the server's socket, which keeps it apart from the user's own.
    pub socket: TernSlice,
    /// The color of text in the terminal as 0xRRGGBB, for programs that ask.
    pub foreground: u32,
    /// The color behind it.
    pub background: u32,
    /// How many seconds pass between two looks at whether Tern is still there. When it isn't, the
    /// server lets go of the connection. The session goes on.
    pub check_interval_s: u32,
    /// How many lines of scrollback the terminal keeps. That many come back with the screen, if
    /// tmux has them. A session keeps at least as many if it starts with this.
    pub history_lines: u32,
}

impl TernTmuxServer {
    /// Copies what it borrows.
    ///
    /// # Safety
    /// The slices must point to readable bytes that don't change during the call.
    unsafe fn to_server(self) -> Server {
        // SAFETY: the caller's promise.
        let (path, socket) = unsafe { (self.path.to_text(), self.socket.to_text()) };
        Server {
            path,
            socket,
            foreground: self.foreground,
            background: self.background,
            check_interval: Duration::from_secs(u64::from(self.check_interval_s)),
            history_lines: self.history_lines,
        }
    }
}

/// A tmux on a host. Both buffers are to be freed with `tern_buffer_free`.
#[repr(C)]
#[non_exhaustive]
#[derive(Debug, Default)]
pub struct TernTmuxProgram {
    /// Where it is, as UTF-8. Empty if there is none.
    pub path: TernBuffer,
    /// What `tmux -V` prints after the name, such as `3.2a`, cleaned so that it's safe to show.
    pub version: TernBuffer,
}

/// What a look for tmux found.
#[repr(C)]
#[non_exhaustive]
#[derive(Debug, Default)]
pub struct TernTmuxFindings {
    /// Whether the server got to the end of the search. If not, nobody knows what is there: some
    /// servers only offer a menu, say.
    pub is_conclusive: bool,
    /// The one on the PATH, or else in a usual place.
    pub found: TernTmuxProgram,
    /// What is at the custom path, if that's a tmux.
    pub custom: TernTmuxProgram,
}

impl From<Program> for TernTmuxProgram {
    fn from(program: Program) -> Self {
        Self {
            path: TernBuffer::new(program.path.into_bytes()),
            version: TernBuffer::new(program.version.into_bytes()),
        }
    }
}

impl From<Search> for TernTmuxFindings {
    fn from(search: Search) -> Self {
        let program = |found: Option<Program>| found.map(TernTmuxProgram::from).unwrap_or_default();
        Self {
            is_conclusive: search.is_conclusive,
            found: program(search.found),
            custom: program(search.custom),
        }
    }
}

/// Looks for tmux on the server, without starting it.
///
/// # Arguments
/// - `connection`: the connection to look on.
/// - `custom_path`: another path to look at, as UTF-8. It may start with `~/`. Empty if there is
///   none. It is copied.
/// - `timeout_ms`: how long the search may take, in milliseconds. After that it's inconclusive.
/// - `out`: gets what it found, whose buffers are to be freed with `tern_buffer_free`. Set only on
///   success. NULL if nobody wants it.
/// - `error`: gets why it failed, to free with `tern_error_free`. Set only on failure. NULL if
///   nobody wants it.
///
/// # Returns
/// A task to poll with `tern_task_poll` and to free with `tern_task_free`. Never NULL.
///
/// # Errors
/// - `ChannelRefused`: the server refused to open a channel. The detail says why.
/// - `ExecRefused`: the server refused the command.
/// - `ConnectionClosed`, or what `tern_connection_wait_closed` reports: the connection ended.
/// - `Internal`: something in this library went wrong.
///
/// # Safety
/// `connection` must point to a live connection. `custom_path` must be readable, and not change,
/// during the call. `out` and `error` must each be NULL or valid for writes from any thread until
/// the task has finished or is freed.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_tmux_find(
    connection: *const TernConnection,
    custom_path: TernSlice,
    timeout_ms: u32,
    out: *mut TernTmuxFindings,
    error: *mut Option<Box<TernError>>,
) -> NonNull<TernTask> {
    let limit = Duration::from_millis(u64::from(timeout_ms));
    // SAFETY: the caller passes a live connection, and `custom_path` is valid during this call.
    let finding = unsafe { (*connection).tmux.find(&custom_path.to_text(), limit) };
    // SAFETY: both stay valid for as long as the task exists.
    let (out, error) = unsafe { (Out::new(out), Out::new(error)) };
    task(
        async move { finding.await.map(TernTmuxFindings::from) },
        out,
        error,
    )
}

/// Opens the shell in a tmux session, or makes the session if it isn't there. Freeing the task
/// early lets go of it, but once the server is starting it, that gets to its end first.
///
/// tmux may crash if two things start or end at the same time. So this waits for the ones before
/// it on this connection, and for `tern_tmux_end`, in the order of the calls. If tmux didn't answer
/// one of them, those that were waiting fail at once.
///
/// # Arguments
/// - `connection`: the connection to open it on.
/// - `server`: the tmux server that has the session.
/// - `session`: the session's name, as UTF-8 without `:` or `.`, which tmux wouldn't keep. It is
///   copied.
/// - `columns`: the width of the terminal in characters.
/// - `rows`: the height of the terminal in characters.
/// - `out`: gets the channel, to free with `tern_channel_free`. Set only on success, which means
///   that the session exists. NULL if nobody wants it, which closes the channel.
/// - `error`: gets why it failed, to free with `tern_error_free`. Set only on failure. NULL if
///   nobody wants it.
///
/// # Returns
/// A task to poll with `tern_task_poll` and to free with `tern_task_free`. Never NULL.
///
/// # Errors
/// - `TmuxFailed`: tmux couldn't start or gave up. The detail is its reason, if it gave one.
/// - `TmuxSilent`: tmux didn't answer in time, this call or one that it was waiting for.
/// - `ChannelRefused`: the server refused to open a channel. The detail says why.
/// - `ExecRefused`: the server refused the command.
/// - `ConnectionClosed`, or what `tern_connection_wait_closed` reports: the connection ended, or
///   `tern_tmux_finish` was called before this began to open the shell.
/// - `Internal`: something in this library went wrong.
///
/// # Safety
/// `connection` must point to a live connection. `session` and the text in `server` must be
/// readable, and not change, during the call. `out` and `error` must each be NULL or valid for
/// writes from any thread until the task has finished or is freed.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_tmux_open(
    connection: *const TernConnection,
    server: TernTmuxServer,
    session: TernSlice,
    columns: u32,
    rows: u32,
    out: *mut Option<Box<TernChannel>>,
    error: *mut Option<Box<TernError>>,
) -> NonNull<TernTask> {
    // SAFETY: the caller passes a live connection, and the text is valid during this call.
    let opening = unsafe {
        let (server, session) = (server.to_server(), session.to_text());
        (*connection)
            .tmux
            .open(&server, &session, size(columns, rows))
    };
    // SAFETY: both stay valid for as long as the task exists.
    let (out, error) = unsafe { (Out::new(out), Out::new(error)) };
    object_task(opening, TernChannel::from_shell, out, error)
}

/// Lists the sessions on a tmux server, whoever made them.
///
/// # Arguments
/// - `connection`: the connection to ask on.
/// - `server`: the tmux server to ask. If it isn't running, it has no sessions.
/// - `out`: gets the names as UTF-8, one per line, to free with `tern_buffer_free`. Set only on
///   success. NULL if nobody wants it.
/// - `error`: gets why it failed, to free with `tern_error_free`. Set only on failure. NULL if
///   nobody wants it.
///
/// # Returns
/// A task to poll with `tern_task_poll` and to free with `tern_task_free`. Never NULL.
///
/// # Errors
/// - `TmuxFailed`: tmux didn't say.
/// - `TmuxSilent`: tmux didn't answer in time.
/// - `ChannelRefused`: the server refused to open a channel. The detail says why.
/// - `ExecRefused`: the server refused the command.
/// - `ConnectionClosed`, or what `tern_connection_wait_closed` reports: the connection ended.
/// - `Internal`: something in this library went wrong.
///
/// # Safety
/// `connection` must point to a live connection. The text in `server` must be readable, and not
/// change, during the call. `out` and `error` must each be NULL or valid for writes from any thread
/// until the task has finished or is freed.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_tmux_sessions(
    connection: *const TernConnection,
    server: TernTmuxServer,
    out: *mut TernBuffer,
    error: *mut Option<Box<TernError>>,
) -> NonNull<TernTask> {
    // SAFETY: the caller passes a live connection, and the text is valid during this call.
    let listing = unsafe { (*connection).tmux.sessions(&server.to_server()) };
    // SAFETY: both stay valid for as long as the task exists.
    let (out, error) = unsafe { (Out::new(out), Out::new(error)) };
    task(async move { listing.await.map(lines) }, out, error)
}

/// Ends tmux sessions and everything that runs in them. It waits for its turn like
/// `tern_tmux_open`.
///
/// # Arguments
/// - `connection`: the connection to use.
/// - `server`: the tmux server that has the sessions.
/// - `sessions`: their names as UTF-8, one per line. Those that aren't there are fine. Without any,
///   this only closes `client`.
/// - `client`: a channel from `tern_tmux_open` to close first, which has to wait for its turn as
///   well. NULL if there is none. It still has to be freed, but only once the task has finished or
///   is freed: freeing it closes it at once, without waiting for the turn.
/// - `out`: gets the names of those that were there as UTF-8, one per line, to free with
///   `tern_buffer_free`. Set only on success. NULL if nobody wants it.
/// - `error`: gets why it failed, to free with `tern_error_free`. Set only on failure. NULL if
///   nobody wants it.
///
/// # Returns
/// A task to poll with `tern_task_poll` and to free with `tern_task_free`. Never NULL.
///
/// # Errors
/// - `TmuxFailed`: tmux couldn't run.
/// - `TmuxSilent`: tmux didn't answer in time, this call or one that it was waiting for.
/// - `ChannelRefused`: the server refused to open a channel. The detail says why.
/// - `ExecRefused`: the server refused the command.
/// - `ConnectionClosed`, or what `tern_connection_wait_closed` reports: the connection ended.
/// - `Internal`: something in this library went wrong.
///
/// # Safety
/// `connection` must point to a live connection, and `client` must be NULL or point to a live
/// channel. `sessions` and the text in `server` must be readable, and not change, during the call.
/// `out` and `error` must each be NULL or valid for writes from any thread until the task has
/// finished or is freed.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_tmux_end(
    connection: *const TernConnection,
    server: TernTmuxServer,
    sessions: TernSlice,
    client: *const TernChannel,
    out: *mut TernBuffer,
    error: *mut Option<Box<TernError>>,
) -> NonNull<TernTask> {
    // SAFETY: the caller passes NULL or a live channel.
    let client = match unsafe { client.as_ref() } {
        Some(TernChannel(AnyChannel::Tmux(shell))) => Some(shell.clone()),
        Some(TernChannel(AnyChannel::Plain(channel))) => {
            channel.close();
            None
        }
        None => None,
    };
    // SAFETY: the caller passes a live connection, and the text is valid during this call.
    let ending = unsafe {
        let sessions: Vec<_> = sessions.to_text().lines().map(str::to_owned).collect();
        (*connection)
            .tmux
            .end(&server.to_server(), &sessions, client)
    };
    // SAFETY: both stay valid for as long as the task exists.
    let (out, error) = unsafe { (Out::new(out), Out::new(error)) };
    task(async move { ending.await.map(lines) }, out, error)
}

/// Gets ready to close the connection: waits until everything is done that was to start or end in
/// tmux so far.
///
/// From this call on, shells that `tern_tmux_open` hasn't begun to open fail with
/// `ConnectionClosed`. `tern_tmux_end` still works, but this doesn't wait for calls that come
/// later.
///
/// # Arguments
/// - `connection`: the connection that will be closed.
///
/// # Returns
/// A task to poll with `tern_task_poll` and to free with `tern_task_free`. Never NULL.
///
/// # Safety
/// `connection` must point to a live connection.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_tmux_finish(connection: *const TernConnection) -> NonNull<TernTask> {
    // SAFETY: the caller passes a live connection.
    TernTask::new(unsafe { &*connection }.tmux.finish()).into_raw()
}

/// The way that names go to C.
fn lines(names: Vec<String>) -> TernBuffer {
    TernBuffer::new(names.join("\n").into_bytes())
}

/// Which program has a terminal.
#[repr(C)]
#[non_exhaustive]
#[derive(Debug, Default)]
pub struct TernTmuxOccupant {
    /// It's the shell, which waits at its prompt.
    pub is_shell: bool,
    /// The name of any other program as UTF-8, cleaned so that it's safe to show. Empty if nobody
    /// knows it. To free with `tern_buffer_free`.
    pub program: TernBuffer,
}

impl From<Occupant> for TernTmuxOccupant {
    fn from(occupant: Occupant) -> Self {
        match occupant {
            Occupant::Shell => Self {
                is_shell: true,
                ..Self::default()
            },
            Occupant::Program(name) => Self {
                is_shell: false,
                program: TernBuffer::new(name.into_bytes()),
            },
        }
    }
}

/// Finds out which program has the terminal of a tmux session right now. Unlike the event of kind
/// `Program`, this also knows a script from the shell.
///
/// # Arguments
/// - `connection`: the connection to ask on.
/// - `server`: the tmux server that has the session.
/// - `session`: the session's name, as UTF-8. It is copied.
/// - `out`: gets the program, whose name is to be freed with `tern_buffer_free`. Set only on
///   success. NULL if nobody wants it.
/// - `error`: gets why it failed, to free with `tern_error_free`. Set only on failure. NULL if
///   nobody wants it.
///
/// # Returns
/// A task to poll with `tern_task_poll` and to free with `tern_task_free`. Never NULL.
///
/// # Errors
/// - `TmuxFailed`: the session isn't there, or the server can't tell.
/// - `TmuxSilent`: tmux didn't answer in time.
/// - `ChannelRefused`: the server refused to open a channel. The detail says why.
/// - `ExecRefused`: the server refused the command.
/// - `ConnectionClosed`, or what `tern_connection_wait_closed` reports: the connection ended.
/// - `Internal`: something in this library went wrong.
///
/// # Safety
/// `connection` must point to a live connection. `session` and the text in `server` must be
/// readable, and not change, during the call. `out` and `error` must each be NULL or valid for
/// writes from any thread until the task has finished or is freed.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_tmux_occupant(
    connection: *const TernConnection,
    server: TernTmuxServer,
    session: TernSlice,
    out: *mut TernTmuxOccupant,
    error: *mut Option<Box<TernError>>,
) -> NonNull<TernTask> {
    // SAFETY: the caller passes a live connection, and the text is valid during this call.
    let asking = unsafe {
        (*connection)
            .tmux
            .occupant(&server.to_server(), &session.to_text())
    };
    // SAFETY: both stay valid for as long as the task exists.
    let (out, error) = unsafe { (Out::new(out), Out::new(error)) };
    task(
        async move { asking.await.map(TernTmuxOccupant::from) },
        out,
        error,
    )
}

// MARK: Agents

/// The way that lists and changes go to C. `changes.rs` says what is in the changes.
fn json<T>(value: &T) -> TernBuffer
where
    T: Serialize,
{
    let json = serde_json::to_vec(value).expect("only strings are keys, and nothing else can fail");
    TernBuffer::new(json)
}

/// Looks for programs on the server, without starting them. It looks where the user's own shell
/// does, and in usual places.
///
/// # Arguments
/// - `connection`: the connection to look on.
/// - `names`: the names of the programs as UTF-8, one per line. They are copied.
/// - `out`: gets those that are there as JSON, a list of objects with a `name` and a `path`, to
///   free with `tern_buffer_free`. Set only on success. NULL if nobody wants it.
/// - `error`: gets why it failed, to free with `tern_error_free`. Set only on failure. NULL if
///   nobody wants it.
///
/// # Returns
/// A task to poll with `tern_task_poll` and to free with `tern_task_free`. Never NULL.
///
/// # Errors
/// - `AgentFailed`: the server didn't run the search to its end. Some only offer a menu, say.
/// - `AgentSilent`: the server didn't answer in time.
/// - `ChannelRefused`: the server refused to open a channel. The detail says why.
/// - `ExecRefused`: the server refused the command.
/// - `ConnectionClosed`, or what `tern_connection_wait_closed` reports: the connection ended.
/// - `Internal`: something in this library went wrong.
///
/// # Safety
/// `connection` must point to a live connection. `names` must be readable, and not change, during
/// the call. `out` and `error` must each be NULL or valid for writes from any thread until the task
/// has finished or is freed.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_agents_find(
    connection: *const TernConnection,
    names: TernSlice,
    out: *mut TernBuffer,
    error: *mut Option<Box<TernError>>,
) -> NonNull<TernTask> {
    // SAFETY: the caller passes a live connection.
    let connection = unsafe { &*connection };
    // SAFETY: `names` is valid during this call.
    let names = unsafe { names.to_text() };
    let names: Vec<_> = names.lines().collect();
    let finding = connection.agents.find(&names);
    // SAFETY: `out` stays valid for as long as the task exists.
    let out = unsafe { Out::new(out) };
    // SAFETY: `error` stays valid for as long as the task exists.
    let error = unsafe { Out::new(error) };
    task(
        async move { finding.await.map(|programs| json(&programs)) },
        out,
        error,
    )
}

/// Looks into a folder on the server.
///
/// # Arguments
/// - `connection`: the connection to look on.
/// - `path`: the folder, as UTF-8. `~` is the user's home. It is copied.
/// - `out`: gets the folder as JSON, an object with its full `path` and the names of the `folders`
///   in it, to free with `tern_buffer_free`. Set only on success. NULL if nobody wants it.
/// - `error`: gets why it failed, to free with `tern_error_free`. Set only on failure. NULL if
///   nobody wants it.
///
/// # Returns
/// A task to poll with `tern_task_poll` and to free with `tern_task_free`. Never NULL.
///
/// # Errors
/// - `FolderMissing`: there is no such folder, or the user may not enter it.
/// - `AgentFailed`: the server didn't list it to its end.
/// - `AgentSilent`: the server didn't answer in time.
/// - `ChannelRefused`: the server refused to open a channel. The detail says why.
/// - `ExecRefused`: the server refused the command.
/// - `ConnectionClosed`, or what `tern_connection_wait_closed` reports: the connection ended.
/// - `Internal`: something in this library went wrong.
///
/// # Safety
/// `connection` must point to a live connection. `path` must be readable, and not change, during
/// the call. `out` and `error` must each be NULL or valid for writes from any thread until the task
/// has finished or is freed.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_agents_folder(
    connection: *const TernConnection,
    path: TernSlice,
    out: *mut TernBuffer,
    error: *mut Option<Box<TernError>>,
) -> NonNull<TernTask> {
    // SAFETY: the caller passes a live connection.
    let connection = unsafe { &*connection };
    // SAFETY: `path` is valid during this call.
    let path = unsafe { path.to_text() };
    let looking = connection.agents.folder(&path);
    // SAFETY: `out` stays valid for as long as the task exists.
    let out = unsafe { Out::new(out) };
    // SAFETY: `error` stays valid for as long as the task exists.
    let error = unsafe { Out::new(error) };
    task(
        async move { looking.await.map(|folder| json(&folder)) },
        out,
        error,
    )
}

/// Lists the agents on the server that Tern started, on this phone or another.
///
/// # Arguments
/// - `connection`: the connection to ask on.
/// - `out`: gets them as JSON, a list of objects with an `id`, `isRunning`, a `name` and a
///   `folder`, to free with `tern_buffer_free`. Set only on success. NULL if nobody wants it.
/// - `error`: gets why it failed, to free with `tern_error_free`. Set only on failure. NULL if
///   nobody wants it.
///
/// # Returns
/// A task to poll with `tern_task_poll` and to free with `tern_task_free`. Never NULL.
///
/// # Errors
/// - `AgentFailed`: the server didn't list them to the end.
/// - `AgentSilent`: the server didn't answer in time.
/// - `ChannelRefused`: the server refused to open a channel. The detail says why.
/// - `ExecRefused`: the server refused the command.
/// - `ConnectionClosed`, or what `tern_connection_wait_closed` reports: the connection ended.
/// - `Internal`: something in this library went wrong.
///
/// # Safety
/// `connection` must point to a live connection. `out` and `error` must each be NULL or valid for
/// writes from any thread until the task has finished or is freed.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_agents_list(
    connection: *const TernConnection,
    out: *mut TernBuffer,
    error: *mut Option<Box<TernError>>,
) -> NonNull<TernTask> {
    // SAFETY: the caller passes a live connection.
    let listing = unsafe { &*connection }.agents.list();
    // SAFETY: `out` stays valid for as long as the task exists.
    let out = unsafe { Out::new(out) };
    // SAFETY: `error` stays valid for as long as the task exists.
    let error = unsafe { Out::new(error) };
    task(
        async move { listing.await.map(|agents| json(&agents)) },
        out,
        error,
    )
}

/// What it takes to start an agent. All of it is UTF-8, and borrowed during the call.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct TernAgentStart {
    /// What to call it from here on: letters, digits and hyphens, and nothing that was used before.
    pub id: TernSlice,
    /// The agent's name, for people. One line.
    pub name: TernSlice,
    /// The folder it works in. `~` is the user's home.
    pub folder: TernSlice,
    /// The command line that speaks ACP, for the user's shell. One line.
    pub command: TernSlice,
    /// Where tmux is on the host. Empty to let the agent end with its connection.
    pub tmux_path: TernSlice,
    /// The name of the tmux server's socket. It has to be another one than for `tern_tmux_open`.
    pub tmux_socket: TernSlice,
}

/// Starts an agent. It runs until it's stopped, or without tmux only while Tern is attached to it.
///
/// # Arguments
/// - `connection`: the connection to start it on.
/// - `start`: what to start, and where.
/// - `out`: gets the full path of the folder as UTF-8, to free with `tern_buffer_free`. Set only on
///   success. NULL if nobody wants it.
/// - `error`: gets why it failed, to free with `tern_error_free`. Set only on failure. NULL if
///   nobody wants it.
///
/// # Returns
/// A task to poll with `tern_task_poll` and to free with `tern_task_free`. Never NULL.
///
/// # Errors
/// - `FolderMissing`: there is no such folder, or the user may not enter it.
/// - `AgentFailed`: the server couldn't start it. The detail is its reason, if it gave one. A
///   program that isn't there only shows once Tern is attached.
/// - `AgentSilent`: the server didn't answer in time.
/// - `ChannelRefused`: the server refused to open a channel. The detail says why.
/// - `ExecRefused`: the server refused the command.
/// - `ConnectionClosed`, or what `tern_connection_wait_closed` reports: the connection ended.
/// - `Internal`: the ID isn't valid, or something in this library went wrong.
///
/// # Safety
/// `connection` must point to a live connection. The text in `start` must be readable, and not
/// change, during the call. `out` and `error` must each be NULL or valid for writes from any thread
/// until the task has finished or is freed.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_agents_start(
    connection: *const TernConnection,
    start: TernAgentStart,
    out: *mut TernBuffer,
    error: *mut Option<Box<TernError>>,
) -> NonNull<TernTask> {
    // SAFETY: the caller passes a live connection.
    let connection = unsafe { &*connection };
    // SAFETY: the ID is valid during this call.
    let id = unsafe { start.id.to_text() };
    // SAFETY: the name is valid during this call.
    let name = unsafe { start.name.to_text() };
    // SAFETY: the folder is valid during this call.
    let folder = unsafe { start.folder.to_text() };
    // SAFETY: the command is valid during this call.
    let command = unsafe { start.command.to_text() };
    // SAFETY: the path is valid during this call.
    let path = unsafe { start.tmux_path.to_text() };
    // SAFETY: the socket's name is valid during this call.
    let socket = unsafe { start.tmux_socket.to_text() };
    let starting = connection.agents.start(&Start {
        id,
        name,
        folder,
        command,
        tmux: (!path.is_empty()).then_some(KeepingTmux { path, socket }),
    });
    // SAFETY: `out` stays valid for as long as the task exists.
    let out = unsafe { Out::new(out) };
    // SAFETY: `error` stays valid for as long as the task exists.
    let error = unsafe { Out::new(error) };
    let folder = async move {
        let folder = starting.await?;
        Ok(TernBuffer::new(folder.into_bytes()))
    };
    task(folder, out, error)
}

/// Stops agents, and deletes what the server kept of them. The sessions that the agents saved
/// themselves stay.
///
/// # Arguments
/// - `connection`: the connection to use.
/// - `ids`: their IDs as UTF-8, one per line. Those that aren't there are fine.
/// - `error`: gets why it failed, to free with `tern_error_free`. Set only on failure. NULL if
///   nobody wants it.
///
/// # Returns
/// A task to poll with `tern_task_poll` and to free with `tern_task_free`. Never NULL.
///
/// # Errors
/// - `AgentFailed`: the server couldn't do it.
/// - `AgentSilent`: the server didn't answer in time.
/// - `ChannelRefused`: the server refused to open a channel. The detail says why.
/// - `ExecRefused`: the server refused the command.
/// - `ConnectionClosed`, or what `tern_connection_wait_closed` reports: the connection ended.
/// - `Internal`: something in this library went wrong.
///
/// # Safety
/// `connection` must point to a live connection. `ids` must be readable, and not change, during the
/// call. `error` must be NULL or valid for writes from any thread until the task has finished or is
/// freed.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_agents_stop(
    connection: *const TernConnection,
    ids: TernSlice,
    error: *mut Option<Box<TernError>>,
) -> NonNull<TernTask> {
    // SAFETY: the caller passes a live connection.
    let connection = unsafe { &*connection };
    // SAFETY: `ids` is valid during this call.
    let ids = unsafe { ids.to_text() };
    let ids: Vec<_> = ids.lines().collect();
    let stopping = connection.agents.stop(&ids);
    // SAFETY: there is no result to write, and NULL is always fine.
    let out = unsafe { Out::new(ptr::null_mut()) };
    // SAFETY: `error` stays valid for as long as the task exists.
    let error = unsafe { Out::new(error) };
    task(stopping, out, error)
}

/// An agent that Tern is attached to.
#[derive(Debug)]
pub struct TernAgent(Arc<Agent>);

/// Attaches to an agent, or starts it now if it has no tmux.
///
/// # Arguments
/// - `connection`: the connection to use.
/// - `id`: the agent's ID, as UTF-8. It is copied.
/// - `previous`: an attachment to the same agent, of a connection that may be gone, to go on from
///   there: only what is new since then will be read. It closes. It still has to be freed. NULL if
///   there is none, or if somebody else has attached to the agent since, to read the conversation
///   from its start.
/// - `out`: gets the agent, to free with `tern_agent_free`. Set only on success. NULL if nobody
///   wants it, which lets go of it.
/// - `error`: gets why it failed, to free with `tern_error_free`. Set only on failure. NULL if
///   nobody wants it.
///
/// # Returns
/// A task to poll with `tern_task_poll` and to free with `tern_task_free`. Never NULL.
///
/// # Errors
/// An agent that isn't there is no error: reading it says so.
/// - `ChannelRefused`: the server refused to open a channel. The detail says why.
/// - `ExecRefused`: the server refused the command.
/// - `ConnectionClosed`, or what `tern_connection_wait_closed` reports: the connection ended.
/// - `Internal`: the ID isn't valid, or something in this library went wrong.
///
/// # Safety
/// `connection` must point to a live connection, and `previous` must be NULL or point to a live
/// agent. `id` must be readable, and not change, during the call. `out` and `error` must each be
/// NULL or valid for writes from any thread until the task has finished or is freed.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_agent_open(
    connection: *const TernConnection,
    id: TernSlice,
    previous: *const TernAgent,
    out: *mut Option<Box<TernAgent>>,
    error: *mut Option<Box<TernError>>,
) -> NonNull<TernTask> {
    // SAFETY: the caller passes NULL or a live agent.
    let previous = unsafe { previous.as_ref() }.map(|agent| agent.0.clone());
    // SAFETY: the caller passes a live connection.
    let connection = unsafe { &*connection };
    // SAFETY: `id` is valid during this call.
    let id = unsafe { id.to_text() };
    let opening = connection.agents.open(&id, previous);
    // SAFETY: `out` stays valid for as long as the task exists.
    let out = unsafe { Out::new(out) };
    // SAFETY: `error` stays valid for as long as the task exists.
    let error = unsafe { Out::new(error) };
    object_task(opening, TernAgent, out, error)
}

/// Waits for news from an agent. Nothing comes until all that happened before is read.
///
/// # Arguments
/// - `agent`: the agent to read. One read at a time. Closing or freeing it ends the read.
/// - `changes`: gets the changes as JSON, a list with at least one, to free with
///   `tern_buffer_free`. After one of the type `closed` there is nothing more to read. NULL if
///   nobody wants them, which loses them.
///
/// # Returns
/// A task to poll with `tern_task_poll` and to free with `tern_task_free`. Never NULL.
///
/// # Safety
/// `agent` must point to a live agent. `changes` must be NULL or valid for writes from any thread
/// until the task has finished or is freed.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_agent_read(
    agent: *const TernAgent,
    changes: *mut TernBuffer,
) -> NonNull<TernTask> {
    // SAFETY: the caller passes a live agent.
    let agent = unsafe { &*agent }.0.clone();
    // SAFETY: `changes` stays valid for as long as the task exists.
    let changes = unsafe { Out::new(changes) };
    TernTask::new(async move { changes.set(json(&agent.read().await)) }).into_raw()
}

/// Does what the user wants with an agent. What comes of it is among the changes. If the connection
/// is lost before the agent has heard of it, it will once Tern attaches again.
///
/// # Arguments
/// - `agent`: the agent.
/// - `action`: what to do as JSON, an object with a `type`. It is copied.
///
/// # Returns
/// False if that isn't possible right now, or the action makes no sense. Then nothing happens.
///
/// # Safety
/// `agent` must point to a live agent. `action` must be readable, and not change, during the call.
#[must_use]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_agent_act(agent: *const TernAgent, action: TernSlice) -> bool {
    // SAFETY: the caller passes a live agent.
    let agent = unsafe { &*agent };
    // SAFETY: `action` is valid during this call.
    let action = unsafe { action.bytes() };
    serde_json::from_slice(action).is_ok_and(|action: Action| agent.0.act(action))
}

/// Lets go of an agent. It goes on, unless it has no tmux. Reading it ends at once.
///
/// # Arguments
/// - `agent`: the agent. If it's closed already, nothing happens.
///
/// # Safety
/// `agent` must point to a live agent.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_agent_close(agent: *const TernAgent) {
    // SAFETY: the caller passes a live agent.
    unsafe { &*agent }.0.close();
}

/// Lets go of an agent, if that hasn't happened yet, and frees it.
///
/// # Arguments
/// - `agent`: the agent to free. NULL is fine, and nothing happens.
///
/// # Safety
/// `agent` must be NULL or an agent from this library that nobody freed yet. Nobody may be using
/// it, and nobody may use it again. Its tasks may still be running.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_agent_free(agent: Option<NonNull<TernAgent>>) {
    if let Some(agent) = agent {
        // SAFETY: the caller owns it, so it's live.
        unsafe { tern_agent_close(agent.as_ptr()) };
    }
    // SAFETY: the caller owns it, and nobody uses it again.
    unsafe { free(agent) };
}

// Swift passes these between threads as `nonisolated(unsafe)`. Its compiler takes that on trust, so
// this one checks it.
const _: () = {
    const fn used_by_many_threads<T: Send + Sync>() {}
    const fn used_by_one_thread_at_a_time<T: Send>() {}

    used_by_many_threads::<TernKey>();
    used_by_many_threads::<TernConnection>();
    used_by_many_threads::<TernChannel>();
    used_by_many_threads::<TernAgent>();
    used_by_one_thread_at_a_time::<TernTask>();
    used_by_one_thread_at_a_time::<TernReceiveReply>();
    used_by_one_thread_at_a_time::<TernSendReply>();
    used_by_one_thread_at_a_time::<TernSignReply>();
    used_by_one_thread_at_a_time::<TernHostKeyReply>();
};

/// Calls the functions the way Swift does. These tests stay clear of AWS-LC, so that Miri can run
/// them.
#[cfg(test)]
mod tests {
    use std::sync::Mutex;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::thread::{self, Thread};

    use super::*;
    use crate::task::TernWakerVTable;
    use crate::transport::TernTransportVTable;

    fn text(slice: TernSlice) -> String {
        // SAFETY: the tests only pass slices whose owner is still alive.
        String::from_utf8(unsafe { slice.bytes() }.to_vec()).unwrap()
    }

    fn string(bytes: &[u8]) -> Vec<u8> {
        [&(bytes.len() as u32).to_be_bytes(), bytes].concat()
    }

    /// Takes the error, as Swift does.
    fn take(error: Option<Box<TernError>>) -> Error {
        let error = Box::into_non_null(error.expect("an error"));
        // SAFETY: the error is owned here, and freed once.
        unsafe {
            let taken = Error::new(
                tern_error_code(error.as_ptr()),
                text(tern_error_detail(error.as_ptr())),
            );
            tern_error_free(Some(error));
            taken
        }
    }

    /// Polls a task to its end on this thread, which sleeps until the waker calls.
    fn finish(task: NonNull<TernTask>) {
        extern "C" fn wake(ctx: NonNull<c_void>) {
            // SAFETY: `ctx` is the thread below, alive until it is released.
            unsafe { ctx.cast::<Thread>().as_ref() }.unpark();
        }
        let waker = TernWaker {
            object: TernObject::retaining(&Arc::new(thread::current())),
            vtable: &TernWakerVTable {
                wake,
                release: TernObject::release::<Thread>,
            },
        };
        // SAFETY: the task is owned here, and freed once.
        unsafe {
            tern_task_set_waker(task, waker);
            while !tern_task_poll(task) {
                thread::park();
            }
            tern_task_free(Some(task));
        }
    }

    /// What the callbacks of these tests get as their `ctx`.
    #[derive(Default)]
    struct Swift {
        messages: Mutex<Vec<Vec<u8>>>,
        greeted: AtomicUsize,
        closes: AtomicUsize,
    }

    impl Swift {
        fn from_ctx(ctx: NonNull<c_void>) -> &'static Self {
            // SAFETY: `ctx` comes from `TernObject::retaining`, and is alive until it is released.
            // No callback keeps the reference for longer than its call.
            unsafe { ctx.cast().as_ref() }
        }

        /// Answers from another thread, as the Secure Enclave does.
        extern "C" fn sign(
            ctx: NonNull<c_void>,
            message: TernSlice,
            reply: NonNull<TernSignReply>,
        ) {
            // SAFETY: the message is valid during this call.
            let message = unsafe { message.bytes() }.to_vec();
            let signature: Vec<u8> = message.iter().rev().copied().collect();
            Self::from_ctx(ctx).messages.lock().unwrap().push(message);
            // SAFETY: the reply is owned here.
            let reply = unsafe { Box::from_non_null(reply) };
            thread::spawn(move || {
                // SAFETY: the reply is answered once.
                unsafe { tern_sign_finish(Box::into_non_null(reply), TernSlice::new(&signature)) };
            });
        }

        /// A web server: it answers with something that isn't SSH, and hangs up.
        extern "C" fn receive(ctx: NonNull<c_void>, _: usize, reply: NonNull<TernReceiveReply>) {
            let first = Self::from_ctx(ctx).greeted.fetch_add(1, Ordering::SeqCst) == 0;
            let (data, status) = if first {
                (&b"HTTP/1.1 400 Bad Request\r\n\r\n"[..], TernIoStatus::Ok)
            } else {
                (&[][..], TernIoStatus::EndOfStream)
            };
            // SAFETY: the reply is answered once.
            unsafe { tern_receive_finish(reply, TernSlice::new(data), status) };
        }

        extern "C" fn send(
            ctx: NonNull<c_void>,
            data: *const u8,
            len: usize,
            reply: NonNull<TernSendReply>,
        ) {
            // SAFETY: the bytes are valid during this call, and the reply is answered once.
            unsafe {
                let data = TernSlice { data, len }.bytes().to_vec();
                Self::from_ctx(ctx).messages.lock().unwrap().push(data);
                tern_send_finish(reply, TernIoStatus::Ok);
            }
        }

        extern "C" fn close(ctx: NonNull<c_void>) {
            Self::from_ctx(ctx).closes.fetch_add(1, Ordering::SeqCst);
        }

        extern "C" fn check(
            _: NonNull<c_void>,
            _: TernSlice,
            _: TernSlice,
            reply: NonNull<TernHostKeyReply>,
        ) {
            // SAFETY: the reply is answered once.
            unsafe { tern_host_key_finish(reply, false) };
        }

        /// Signs by turning the message around.
        fn signer(self: &Arc<Self>) -> TernSigner {
            TernSigner {
                object: TernObject::retaining(self),
                vtable: &TernSignerVTable {
                    sign: Self::sign,
                    release: TernObject::release::<Self>,
                },
            }
        }

        fn key(self: &Arc<Self>, blob: &[u8]) -> NonNull<TernKey> {
            let mut error = None;
            // SAFETY: all pointers are valid during the call.
            let key = unsafe { tern_key_external(TernSlice::new(blob), self.signer(), &mut error) };
            assert!(error.is_none());
            key.unwrap()
        }
    }

    fn mldsa_blob() -> Vec<u8> {
        [string(b"ssh-mldsa-65"), string(&[7; 1952])].concat()
    }

    #[test]
    fn null_is_fine_where_the_rules_say_so() {
        // SAFETY: none of these has anything to free or read.
        unsafe {
            tern_buffer_free(TernBuffer::default());
            tern_error_free(None);
            tern_task_free(None);
            tern_key_free(None);
            tern_connection_free(None);
            tern_channel_free(None);
            tern_agent_free(None);
            let nothing = TernSlice::default();
            assert!(nothing.data.is_null());
            assert!(nothing.bytes().is_empty());
            assert!(tern_key_parse(nothing, ptr::null_mut(), ptr::null_mut()).is_none());
        }
    }

    #[test]
    fn a_failure_hands_over_an_error() {
        let mut comment = TernBuffer::default();
        let mut error = None;
        // SAFETY: all pointers are valid during the call.
        let key = unsafe { tern_key_parse(TernSlice::new(b"hello"), &mut comment, &mut error) };
        assert!(key.is_none());
        assert!(comment.data.is_none());
        assert_eq!(take(error).code, TernErrorCode::KeyNotPrivateKey);
    }

    #[test]
    fn a_buffer_belongs_to_the_caller() {
        let blob = [string(b"ssh-ed25519"), string(&[7; 32])].concat();
        // SAFETY: the blob is valid during the call, and the buffer is read before it is freed.
        unsafe {
            let reason = tern_key_policy_violation(TernSlice::new(&blob));
            let data = reason.data.unwrap();
            let bytes = NonNull::slice_from_raw_parts(data, reason.len);
            assert!(!str::from_utf8(bytes.as_ref()).unwrap().is_empty());
            tern_buffer_free(reason);
        }
    }

    #[test]
    fn a_buffer_takes_over_an_allocation() {
        let bytes = Vec::from(Bytes::from(b"output".to_vec()));
        let (data, len) = (bytes.as_ptr(), bytes.len());
        let buffer = TernBuffer::new(bytes);
        assert_eq!(buffer.data.unwrap().as_ptr().cast_const(), data);
        assert_eq!(buffer.len, len);
        // SAFETY: the buffer is owned here, and freed once.
        unsafe { tern_buffer_free(buffer) };
        assert!(TernBuffer::new(Vec::new()).data.is_none());
    }

    /// Takes a buffer's bytes, as Swift does.
    fn bytes(buffer: TernBuffer) -> Vec<u8> {
        let Some(data) = buffer.data else {
            return Vec::new();
        };
        // SAFETY: the buffer is owned here. It's read before it is freed, once.
        unsafe {
            let copy = NonNull::slice_from_raw_parts(data, buffer.len)
                .as_ref()
                .to_vec();
            tern_buffer_free(buffer);
            copy
        }
    }

    #[test]
    fn events_from_tmux_hand_over_all_they_have() {
        let screen = TernChannelEvent::from(Event::Screen {
            output: b"screen".to_vec(),
            unfinished: b"\x1b[".to_vec(),
            is_redraw: true,
        });
        let TernChannelEvent::Screen {
            output,
            unfinished,
            is_redraw: true,
        } = screen
        else {
            panic!("{screen:?}");
        };
        assert_eq!(bytes(output), b"screen");
        assert_eq!(bytes(unfinished), b"\x1b[");

        let row = TernChannelEvent::from(Event::CursorRow(7));
        assert!(matches!(row, TernChannelEvent::CursorRow(7)), "{row:?}");

        for (name, expected) in [(Some("vim".to_owned()), "vim"), (None, "")] {
            let program = TernChannelEvent::from(Event::Program(name));
            let TernChannelEvent::Program(name) = program else {
                panic!("{program:?}");
            };
            assert_eq!(bytes(name), expected.as_bytes());
        }

        let closed = TernChannelEvent::from(Event::Closed {
            exit_status: None,
            connection_lost: true,
        });
        assert!(
            matches!(
                closed,
                TernChannelEvent::Closed {
                    has_exit_status: false,
                    connection_lost: true,
                    ..
                }
            ),
            "{closed:?}"
        );
    }

    #[test]
    fn a_search_hands_over_what_it_found() {
        let found = TernTmuxFindings::from(Search {
            is_conclusive: true,
            found: Some(Program {
                path: "/usr/bin/tmux".to_owned(),
                version: "3.5a".to_owned(),
            }),
            custom: None,
        });
        assert!(found.is_conclusive);
        assert_eq!(bytes(found.found.path), b"/usr/bin/tmux");
        assert_eq!(bytes(found.found.version), b"3.5a");
        assert!(found.custom.path.data.is_none());
    }

    #[test]
    fn lists_go_to_c_as_json() {
        let buffer = json(&["a \"b\"", "é"]);
        assert_eq!(bytes(buffer), r#"["a \"b\"","é"]"#.as_bytes());
    }

    #[test]
    fn an_external_key_signs_through_its_callback() {
        let swift = Arc::new(Swift::default());
        let blob = mldsa_blob();
        let key = swift.key(&blob);
        // SAFETY: the key is alive until it is freed, and so is its blob.
        let signing = unsafe {
            assert_eq!(tern_key_kind(key.as_ptr()), TernKeyKind::MlDsa65);
            assert_eq!(tern_key_bits(key.as_ptr()), 0);
            assert_eq!(tern_key_public_blob(key.as_ptr()).bytes(), blob);
            assert!(tern_key_secret(key.as_ptr()).data.is_none());
            key.as_ref().0.clone()
        };
        let signature = Arc::new(Mutex::new(None));
        let signed = signature.clone();
        finish(
            TernTask::new(async move {
                *signed.lock().unwrap() = signing.sign(b"abc", None).await.ok();
            })
            .into_raw(),
        );
        let expected = [string(b"ssh-mldsa-65"), string(b"cba")].concat();
        assert_eq!(*signature.lock().unwrap(), Some(expected));
        assert_eq!(*swift.messages.lock().unwrap(), [b"abc"]);
        assert_eq!(Arc::strong_count(&swift), 2);
        // SAFETY: the key is owned here, and freed once.
        unsafe { tern_key_free(Some(key)) };
        assert_eq!(Arc::strong_count(&swift), 1);
    }

    #[test]
    fn a_refused_external_key_gives_its_signer_back() {
        let swift = Arc::new(Swift::default());
        let blob = string(b"ssh-rsa");
        let mut error = None;
        // SAFETY: all pointers are valid during the call.
        let key = unsafe { tern_key_external(TernSlice::new(&blob), swift.signer(), &mut error) };
        assert!(key.is_none());
        assert_eq!(take(error).code, TernErrorCode::KeyDisallowed);
        assert_eq!(Arc::strong_count(&swift), 1);
    }

    /// Starts connecting to the web server above.
    fn connect(
        swift: &Arc<Swift>,
        out: &mut Option<Box<TernConnection>>,
        error: &mut Option<Box<TernError>>,
    ) -> NonNull<TernTask> {
        let key = swift.key(&mldsa_blob());
        let options = TernConnectOptions {
            username: TernSlice::new(b"me"),
            key: key.as_ptr(),
            transport: TernTransport {
                object: TernObject::retaining(swift),
                vtable: &TernTransportVTable {
                    receive: Swift::receive,
                    send: Swift::send,
                    close: Swift::close,
                    release: TernObject::release::<Swift>,
                },
            },
            host_key_check: TernHostKeyCheck {
                object: TernObject::retaining(swift),
                vtable: &TernHostKeyCheckVTable {
                    check: Swift::check,
                    release: TernObject::release::<Swift>,
                },
            },
            greeting_timeout_ms: 60_000,
        };
        // SAFETY: the options are valid during the call, and the key may go once it returned.
        unsafe {
            let task = tern_connect(options, out, error);
            tern_key_free(Some(key));
            task
        }
    }

    #[test]
    fn a_failed_connection_hands_over_an_error_and_lets_go_of_everything() {
        let swift = Arc::new(Swift::default());
        let (mut connection, mut error) = (None, None);
        finish(connect(&swift, &mut connection, &mut error));
        assert!(connection.is_none());
        assert_eq!(take(error).code, TernErrorCode::MalformedServerHello);
        assert!(
            swift
                .messages
                .lock()
                .unwrap()
                .concat()
                .starts_with(b"SSH-2.0-")
        );
        assert_eq!(swift.closes.load(Ordering::SeqCst), 1);
        assert_eq!(Arc::strong_count(&swift), 1);
    }

    #[test]
    fn a_connection_can_be_given_up_before_it_starts() {
        let swift = Arc::new(Swift::default());
        let (mut connection, mut error) = (None, None);
        let task = connect(&swift, &mut connection, &mut error);
        // SAFETY: the task is owned here, and freed once.
        unsafe { tern_task_free(Some(task)) };
        assert!(connection.is_none() && error.is_none());
        assert_eq!(Arc::strong_count(&swift), 1);
    }
}
