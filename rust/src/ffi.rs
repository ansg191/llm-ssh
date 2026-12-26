//! The C interface. `include/tern_ssh.h` is generated from this file.
//!
//! Rules that hold everywhere:
//! - A `TernSlice` is borrowed: it only has to stay valid during the call it is passed to.
//! - A `TernBuffer`, and every pointer that a function returns, belongs to the caller, who frees it
//!   with the matching `..._free`. The free functions accept NULL.
//! - A function that starts something slow returns a `TernTask`. Its result goes to the `out` and
//!   `error` pointers while the task is polled, so they have to stay valid until it is freed. Exactly
//!   one of the two is set when it finishes, and both start as NULL.
//! - A callback's `ctx` belongs to Rust from the call that passes it until `release`.
//! - A reply is answered exactly once, from any thread, and is gone afterwards.

use std::ffi::c_void;
use std::future::Future;
use std::ptr::NonNull;
use std::sync::Arc;
use std::time::Duration;

use bytes::Bytes;
use tokio::sync::oneshot;
use zeroize::Zeroize;

use crate::error::{Error, Result, TernErrorCode};
use crate::keys::{self, SigningKey, TernKeyKind};
use crate::ssh::{Channel, Connection, HostKey, Login, Output};
use crate::task::{self, TernSpawner, TernTask, TernWaker};
use crate::transport::{SwiftStream, TernIoStatus, TernReceiveReply, TernSendReply, TernTransport};

// MARK: Bytes

/// Bytes that belong to someone else. `data` may be NULL when `len` is 0.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct TernSlice {
    // Not `Option<NonNull<u8>>`, which would lose the `const` in the header.
    pub data: *const u8,
    pub len: usize,
}

impl TernSlice {
    fn new(bytes: &[u8]) -> Self {
        Self {
            data: bytes.as_ptr(),
            len: bytes.len(),
        }
    }

    /// # Safety
    /// `data` must point to `len` readable bytes that don't change while the result is used.
    unsafe fn bytes<'a>(self) -> &'a [u8] {
        if self.data.is_null() {
            return &[];
        }
        // SAFETY: the caller's promise.
        unsafe { std::slice::from_raw_parts(self.data, self.len) }
    }
}

/// Bytes that the caller owns. Free them with `tern_buffer_free`, which also wipes them.
#[repr(C)]
#[derive(Debug)]
pub struct TernBuffer {
    pub data: Option<NonNull<u8>>,
    pub len: usize,
}

// SAFETY: it owns its bytes, as a `Box<[u8]>` does.
unsafe impl Send for TernBuffer {}

impl TernBuffer {
    const EMPTY: Self = Self { data: None, len: 0 };

    /// Takes over the allocation of a `Vec` without spare room, and copies a slice.
    fn new<B>(bytes: B) -> Self
    where
        B: Into<Box<[u8]>>,
    {
        let bytes = bytes.into();
        if bytes.is_empty() {
            return Self::EMPTY;
        }
        Self {
            len: bytes.len(),
            data: Some(Box::into_non_null(bytes).cast()),
        }
    }
}

/// Wipes a buffer and frees it.
///
/// # Safety
/// `buffer` must have a NULL `data`, or come from this library with both fields unchanged and not be
/// freed yet. Its bytes must not be used again.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_buffer_free(buffer: TernBuffer) {
    if let Some(data) = buffer.data {
        let bytes = NonNull::slice_from_raw_parts(data, buffer.len);
        // SAFETY: `TernBuffer::new` made it from a boxed slice of this length.
        let mut bytes = unsafe { Box::from_non_null(bytes) };
        bytes.zeroize();
    }
}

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
pub struct TernError(Error);

/// What went wrong.
///
/// # Safety
/// `error` must point to a live error.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_error_code(error: *const TernError) -> TernErrorCode {
    // SAFETY: the caller passes a live error.
    unsafe { &*error }.0.code
}

/// Text that goes with the code, or nothing. Valid as long as the error is.
///
/// # Safety
/// `error` must point to a live error. The slice must not be used after the error is freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_error_detail(error: *const TernError) -> TernSlice {
    // SAFETY: the caller passes a live error.
    TernSlice::new(unsafe { &*error }.0.detail.as_bytes())
}

/// Frees an error.
///
/// # Safety
/// `error` must be NULL or an error from this library that nobody freed yet. Nobody may be using it,
/// and nobody may use it again, nor the detail it lent.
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
fn task<F, T>(
    future: F,
    out: Out<Option<Box<T>>>,
    error: Out<Option<Box<TernError>>>,
) -> NonNull<TernTask>
where
    F: Future<Output = Result<T>> + Send + 'static,
    T: Send + 'static,
{
    TernTask::new(async move {
        match future.await {
            Ok(value) => out.set(Some(Box::new(value))),
            Err(e) => error.set(Some(Box::new(TernError(e)))),
        }
    })
    .into_raw()
}

// MARK: Tasks

/// Tells Rust how to start background tasks. Call this once, before anything else.
/// `spawner.ctx` is never released.
#[unsafe(no_mangle)]
pub extern "C" fn tern_runtime_install(spawner: TernSpawner) {
    task::install(spawner);
}

/// Sets who hears that the task can go on. Call this once, before the first poll.
///
/// # Safety
/// `task` must point to a live task. Nobody else may use it during the call. The functions in `waker`
/// must keep the promises of [`TernWaker`], and accept its `ctx` until `release`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_task_set_waker(mut task: NonNull<TernTask>, waker: TernWaker) {
    // SAFETY: the caller passes a live task that nobody else is using.
    unsafe { task.as_mut() }.set_waker(waker);
}

/// Runs the task until it has to wait. True once it has finished; until then, poll again after a wake.
///
/// # Safety
/// `task` must point to a live task. Nobody else may use it during the call. The pointers that its
/// result goes to must still be valid for writes, and nobody else may use what they point to during
/// the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_task_poll(mut task: NonNull<TernTask>) -> bool {
    // SAFETY: the caller passes a live task that nobody else is using.
    unsafe { task.as_mut() }.poll()
}

/// Frees a task. If it hasn't finished, this cancels it.
///
/// # Safety
/// `task` must be NULL or a task from this library that nobody freed yet. Nobody may be using it, and
/// nobody may use it again.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_task_free(task: Option<NonNull<TernTask>>) {
    // SAFETY: the caller owns it.
    unsafe { free(task) };
}

// MARK: Transport

/// Answers a receive. `data` is copied. `Ok` without any bytes just asks for more.
///
/// # Safety
/// `reply` must come from a receive that nobody answered yet, and not be used again. `data` must be
/// readable, and not change, during the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_receive_finish(
    reply: NonNull<TernReceiveReply>,
    data: TernSlice,
    status: TernIoStatus,
) {
    // SAFETY: the caller answers each reply once, with bytes that are valid during this call.
    unsafe { Box::from_non_null(reply).finish(data.bytes(), status) };
}

/// Answers a send.
///
/// # Safety
/// `reply` must come from a send that nobody answered yet, and not be used again.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_send_finish(reply: NonNull<TernSendReply>, status: TernIoStatus) {
    // SAFETY: the caller answers each reply once.
    unsafe { Box::from_non_null(reply).finish(status) };
}

// MARK: Keys

/// A private key to sign in with.
pub struct TernKey(Arc<SigningKey>);

impl From<SigningKey> for TernKey {
    fn from(key: SigningKey) -> Self {
        Self(Arc::new(key))
    }
}

/// Signs with a key that Rust never sees, such as one in the Secure Enclave.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct TernSigner {
    pub ctx: *mut c_void,
    /// Sign `message` and answer with `tern_sign_finish`. It may take as long as a Face ID prompt.
    pub sign: extern "C" fn(ctx: *mut c_void, message: TernSlice, reply: NonNull<TernSignReply>),
    pub release: extern "C" fn(ctx: *mut c_void),
}

/// One outstanding signature.
pub struct TernSignReply(oneshot::Sender<Option<Vec<u8>>>);

struct ForeignSigner(TernSigner);

// SAFETY: `TernSigner` has to work from any thread.
unsafe impl Send for ForeignSigner {}
// SAFETY: as above.
unsafe impl Sync for ForeignSigner {}

impl ForeignSigner {
    fn sign(&self, message: &[u8], reply: NonNull<TernSignReply>) {
        (self.0.sign)(self.0.ctx, TernSlice::new(message), reply);
    }
}

impl Drop for ForeignSigner {
    fn drop(&mut self) {
        (self.0.release)(self.0.ctx);
    }
}

/// Makes a new software key: ECDSA P-384 or P-521, or RSA with `rsa_bits` (3072 or 4096) bits.
/// RSA can take seconds, so don't call this on the main thread.
///
/// # Safety
/// `error` must be NULL or valid for writes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_generate(
    kind: TernKeyKind,
    rsa_bits: u32,
    error: *mut Option<Box<TernError>>,
) -> Option<NonNull<TernKey>> {
    // SAFETY: `error` is valid for writes.
    unsafe {
        give(
            SigningKey::generate(kind, rsa_bits).map(TernKey::from),
            Out::new(error),
        )
    }
}

/// Loads a software key from what `tern_key_secret` returned: the big-endian scalar for ECDSA,
/// PKCS#1 DER for RSA.
///
/// # Safety
/// `secret` must be readable, and not change, during the call. `error` must be NULL or valid for
/// writes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_load(
    kind: TernKeyKind,
    secret: TernSlice,
    error: *mut Option<Box<TernError>>,
) -> Option<NonNull<TernKey>> {
    // SAFETY: `secret` is valid during this call and `error` for writes.
    unsafe {
        give(
            SigningKey::load(kind, secret.bytes()).map(TernKey::from),
            Out::new(error),
        )
    }
}

/// Reads a private key file (OpenSSH, PKCS#8, SEC1 or PKCS#1 PEM) and applies Tern's key policy.
/// `comment` gets the key's comment, which may be empty.
///
/// # Safety
/// `text` must be readable, and not change, during the call. `comment` and `error` must each be NULL
/// or valid for writes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_parse(
    text: TernSlice,
    comment: *mut TernBuffer,
    error: *mut Option<Box<TernError>>,
) -> Option<NonNull<TernKey>> {
    // SAFETY: `text` is valid during this call, `comment` and `error` for writes.
    unsafe {
        let parsed = std::str::from_utf8(text.bytes())
            .map_err(|_| Error::from(TernErrorCode::KeyNotPrivateKey))
            .and_then(keys::parse);
        let key = parsed.and_then(|parsed| {
            let key = SigningKey::software(parsed.key)?;
            Out::new(comment).set(TernBuffer::new(parsed.comment.into_bytes()));
            Ok(TernKey::from(key))
        });
        give(key, Out::new(error))
    }
}

/// Makes a key whose private half stays elsewhere. `public_blob` is its SSH public key.
/// Takes ownership of `signer.ctx`, also when it fails.
///
/// # Safety
/// `public_blob` must be readable, and not change, during the call. The functions in `signer` must
/// keep the promises of [`TernSigner`], from any thread, and accept its `ctx` until `release`.
/// `error` must be NULL or valid for writes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_external(
    public_blob: TernSlice,
    signer: TernSigner,
    error: *mut Option<Box<TernError>>,
) -> Option<NonNull<TernKey>> {
    let signer = ForeignSigner(signer);
    let sign = move |message: Vec<u8>| -> keys::Signing {
        let (sender, answer) = oneshot::channel();
        let reply = Box::into_non_null(Box::new(TernSignReply(sender)));
        signer.sign(&message, reply);
        Box::pin(async move { answer.await.ok().flatten() })
    };
    // SAFETY: `public_blob` is valid during this call and `error` for writes.
    unsafe {
        give(
            SigningKey::external(public_blob.bytes(), Box::new(sign)).map(TernKey::from),
            Out::new(error),
        )
    }
}

/// Answers a signature request with the raw signature. An empty one means that signing failed.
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
/// # Safety
/// `key` must point to a live key.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_kind(key: *const TernKey) -> TernKeyKind {
    // SAFETY: the caller passes a live key.
    unsafe { &*key }.0.kind()
}

/// The size of the curve or the RSA modulus. 0 for ML-DSA.
///
/// # Safety
/// `key` must point to a live key.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_bits(key: *const TernKey) -> u32 {
    // SAFETY: the caller passes a live key.
    unsafe { &*key }.0.bits()
}

/// The SSH public key, as in an `authorized_keys` line but not base64. Valid as long as the key is.
///
/// # Safety
/// `key` must point to a live key. The slice must not be used after the key is freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_public_blob(key: *const TernKey) -> TernSlice {
    // SAFETY: the caller passes a live key.
    TernSlice::new(unsafe { &*key }.0.public_blob())
}

/// What to store so that `tern_key_load` can bring a software key back. Empty for an external key.
///
/// # Safety
/// `key` must point to a live key.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_secret(key: *const TernKey) -> TernBuffer {
    // SAFETY: the caller passes a live key.
    let secret = unsafe { &*key }.0.secret();
    // A copy, while the original is wiped. Taking it over could move it, and leave the old bytes behind.
    secret.map_or(TernBuffer::EMPTY, |secret| {
        TernBuffer::new(secret.as_slice())
    })
}

/// Frees a key. Connections that sign in with it keep what they need.
///
/// # Safety
/// `key` must be NULL or a key from this library that nobody freed yet. Nobody may be using it, and
/// nobody may use it again, nor the public key it lent.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_free(key: Option<NonNull<TernKey>>) {
    // SAFETY: the caller owns it.
    unsafe { free(key) };
}

/// Why a public key breaks Tern's policy for sign-in keys. Empty if it's fine.
///
/// # Safety
/// `public_blob` must be readable, and not change, during the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_policy_violation(public_blob: TernSlice) -> TernBuffer {
    // SAFETY: `public_blob` is valid during this call.
    let reason = keys::violation(unsafe { public_blob.bytes() });
    reason.map_or(TernBuffer::EMPTY, |reason| {
        TernBuffer::new(reason.into_bytes())
    })
}

// MARK: Connections

/// Decides whether to trust a server.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct TernHostKeyCheck {
    pub ctx: *mut c_void,
    /// Look at the server's host key and answer with `tern_host_key_finish`. The signature that proves
    /// the server owns it has been checked. It may take as long as a person needs.
    pub check: extern "C" fn(
        ctx: *mut c_void,
        algorithm: TernSlice,
        blob: TernSlice,
        reply: NonNull<TernHostKeyReply>,
    ),
    pub release: extern "C" fn(ctx: *mut c_void),
}

/// One outstanding decision about a host key.
pub struct TernHostKeyReply(oneshot::Sender<bool>);

struct ForeignCheck(TernHostKeyCheck);

// SAFETY: `TernHostKeyCheck` has to work from any thread.
unsafe impl Send for ForeignCheck {}
// SAFETY: as above.
unsafe impl Sync for ForeignCheck {}

impl ForeignCheck {
    fn check(&self, host_key: &HostKey, reply: NonNull<TernHostKeyReply>) {
        (self.0.check)(
            self.0.ctx,
            TernSlice::new(host_key.algorithm.as_bytes()),
            TernSlice::new(&host_key.blob),
            reply,
        );
    }
}

impl Drop for ForeignCheck {
    fn drop(&mut self) {
        (self.0.release)(self.0.ctx);
    }
}

/// Answers a host key check.
///
/// # Safety
/// `reply` must come from a check that nobody answered yet, and not be used again.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_host_key_finish(reply: NonNull<TernHostKeyReply>, trusted: bool) {
    // SAFETY: the caller answers each reply once.
    let _ = unsafe { Box::from_non_null(reply) }.0.send(trusted);
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct TernConnectOptions {
    pub username: TernSlice,
    /// Borrowed during the call.
    pub key: *const TernKey,
    /// An open socket to the server.
    pub transport: TernTransport,
    pub host_key_check: TernHostKeyCheck,
    /// How long the server may take to show its host key.
    pub greeting_timeout_ms: u32,
}

/// An authenticated SSH connection.
pub struct TernConnection(Connection);

/// Runs the SSH handshake over an open socket and signs in. Freeing the task early closes the socket.
/// Takes ownership of the `ctx` of both callbacks.
///
/// # Safety
/// `options` must point to valid options: `username` must be readable, and not change, during the
/// call, and `key` must point to a live key. The functions in `transport` and `host_key_check` must
/// keep the promises of [`TernTransport`] and [`TernHostKeyCheck`], from any thread, and accept their
/// `ctx` until `release`. `out` and `error` must each be NULL or valid for writes from any thread
/// until the task has finished or is freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connect(
    options: *const TernConnectOptions,
    out: *mut Option<Box<TernConnection>>,
    error: *mut Option<Box<TernError>>,
) -> NonNull<TernTask> {
    // SAFETY: the options and what they borrow are valid during this call.
    let (options, username, key) = unsafe {
        let options = *options;
        (
            options,
            String::from_utf8_lossy(options.username.bytes()).into_owned(),
            (*options.key).0.clone(),
        )
    };
    let stream = SwiftStream::new(options.transport);
    let closer = stream.closer();
    let check = ForeignCheck(options.host_key_check);
    let login = Login {
        username,
        key,
        greeting_time: Duration::from_millis(options.greeting_timeout_ms.into()),
    };
    let ask = move |host_key: HostKey| -> std::pin::Pin<Box<dyn Future<Output = bool> + Send>> {
        let (sender, answer) = oneshot::channel();
        let reply = Box::into_non_null(Box::new(TernHostKeyReply(sender)));
        check.check(&host_key, reply);
        Box::pin(async move { answer.await.unwrap_or(false) })
    };
    let connecting = Connection::open(
        stream,
        Arc::new(move || closer.close()),
        login,
        Box::new(ask),
    );
    // SAFETY: both stay valid for as long as the task exists.
    let (out, error) = unsafe { (Out::new(out), Out::new(error)) };
    task(
        async move { connecting.await.map(TernConnection) },
        out,
        error,
    )
}

/// The negotiated key exchange, by its SSH name. Valid as long as the connection is.
///
/// # Safety
/// `connection` must point to a live connection. The slice must not be used after the connection is
/// freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connection_key_exchange(
    connection: *const TernConnection,
) -> TernSlice {
    // SAFETY: the caller passes a live connection.
    TernSlice::new(unsafe { &*connection }.0.key_exchange().as_bytes())
}

/// The server's identification line. Valid as long as the connection is.
///
/// # Safety
/// `connection` must point to a live connection. The slice must not be used after the connection is
/// freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connection_server_banner(
    connection: *const TernConnection,
) -> TernSlice {
    // SAFETY: the caller passes a live connection.
    TernSlice::new(unsafe { &*connection }.0.banner().as_bytes())
}

/// False as soon as either side has started to close.
///
/// # Safety
/// `connection` must point to a live connection.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connection_is_active(connection: *const TernConnection) -> bool {
    // SAFETY: the caller passes a live connection.
    unsafe { &*connection }.0.is_active()
}

/// Waits for the connection to end. `error` says why, and stays NULL if it was simply closed.
///
/// # Safety
/// `connection` must point to a live connection. `error` must be NULL or valid for writes from any
/// thread until the task has finished or is freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connection_wait_closed(
    connection: *const TernConnection,
    error: *mut Option<Box<TernError>>,
) -> NonNull<TernTask> {
    // SAFETY: the caller passes a live connection.
    let ended = unsafe { &*connection }.0.ended();
    // SAFETY: `error` stays valid for as long as the task exists.
    let error = unsafe { Out::new(error) };
    TernTask::new(async move {
        if let Some(reason) = ended.await {
            error.set(Some(Box::new(TernError(reason))));
        }
    })
    .into_raw()
}

/// Asks the server for a sign of life. `alive` is set when the task finishes.
///
/// False once nothing at all has arrived for `timeout_ms`. While output still arrives, the answer may
/// be queued behind it, so the wait goes on.
///
/// # Safety
/// `connection` must point to a live connection. `alive` must be NULL or valid for writes from any
/// thread until the task has finished or is freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connection_ping(
    connection: *const TernConnection,
    timeout_ms: u32,
    alive: *mut bool,
) -> NonNull<TernTask> {
    // SAFETY: the caller passes a live connection.
    let ping = unsafe { &*connection }
        .0
        .ping(Duration::from_millis(timeout_ms.into()));
    // SAFETY: `alive` stays valid for as long as the task exists.
    let alive = unsafe { Out::new(alive) };
    TernTask::new(async move { alive.set(ping.await) }).into_raw()
}

/// Says goodbye and closes. Returns at once; if the network is stuck, the socket closes soon anyway.
///
/// # Safety
/// `connection` must point to a live connection.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connection_close(connection: *const TernConnection) {
    // SAFETY: the caller passes a live connection.
    unsafe { &*connection }.0.close();
}

/// Closes the connection, if it's still open, and frees it.
///
/// # Safety
/// `connection` must be NULL or a connection from this library that nobody freed yet. Nobody may be
/// using it, and nobody may use it again, nor the text it lent.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connection_free(connection: Option<NonNull<TernConnection>>) {
    // SAFETY: the caller owns it.
    unsafe { free(connection) };
}

// MARK: Channels

/// One shell or command.
pub struct TernChannel(Arc<Channel>);

impl From<Channel> for TernChannel {
    fn from(channel: Channel) -> Self {
        Self(Arc::new(channel))
    }
}

/// Opens a login shell in a terminal of this size.
///
/// # Safety
/// `connection` must point to a live connection. `out` and `error` must each be NULL or valid for
/// writes from any thread until the task has finished or is freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connection_open_shell(
    connection: *const TernConnection,
    columns: u32,
    rows: u32,
    out: *mut Option<Box<TernChannel>>,
    error: *mut Option<Box<TernError>>,
) -> NonNull<TernTask> {
    // SAFETY: the caller passes a live connection.
    let opening = unsafe { &*connection }.0.open_shell(columns, rows);
    // SAFETY: both stay valid for as long as the task exists.
    let (out, error) = unsafe { (Out::new(out), Out::new(error)) };
    task(
        async move { opening.await.map(TernChannel::from) },
        out,
        error,
    )
}

/// Runs a command with an empty stdin and no terminal.
///
/// # Safety
/// `connection` must point to a live connection. `command` must be readable, and not change, during
/// the call. `out` and `error` must each be NULL or valid for writes from any thread until the task
/// has finished or is freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connection_exec(
    connection: *const TernConnection,
    command: TernSlice,
    out: *mut Option<Box<TernChannel>>,
    error: *mut Option<Box<TernError>>,
) -> NonNull<TernTask> {
    // SAFETY: the caller passes a live connection, and `command` is valid during this call.
    let opening = unsafe { (*connection).0.exec(command.bytes().to_vec()) };
    // SAFETY: both stay valid for as long as the task exists.
    let (out, error) = unsafe { (Out::new(out), Out::new(error)) };
    task(
        async move { opening.await.map(TernChannel::from) },
        out,
        error,
    )
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TernChannelEventKind {
    /// The program wrote `output`. stdout and stderr come interleaved.
    Output = 1,
    /// The channel is closed. There is nothing more to read.
    Closed = 2,
}

/// What reading a channel gives.
#[repr(C)]
#[derive(Debug)]
pub struct TernChannelEvent {
    pub kind: TernChannelEventKind,
    pub output: TernBuffer,
    pub has_exit_status: bool,
    pub exit_status: u32,
    /// The channel closed because the whole connection went away.
    pub connection_lost: bool,
}

/// Waits for the next event. The server is only allowed to send as much as gets read, so a slow
/// reader slows down this channel and no other. One read at a time.
///
/// # Safety
/// `channel` must point to a live channel. `event` must be NULL or valid for writes from any thread
/// until the task has finished or is freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_channel_read(
    channel: *const TernChannel,
    event: *mut TernChannelEvent,
) -> NonNull<TernTask> {
    // SAFETY: the caller passes a live channel.
    let channel = unsafe { &*channel }.0.clone();
    // SAFETY: `event` stays valid for as long as the task exists.
    let event = unsafe { Out::new(event) };
    TernTask::new(async move {
        let read = match channel.read().await {
            Output::Bytes(bytes) => TernChannelEvent {
                kind: TernChannelEventKind::Output,
                output: TernBuffer::new(Vec::from(bytes)),
                has_exit_status: false,
                exit_status: 0,
                connection_lost: false,
            },
            Output::Closed {
                exit_status,
                connection_lost,
            } => TernChannelEvent {
                kind: TernChannelEventKind::Closed,
                output: TernBuffer::EMPTY,
                has_exit_status: exit_status.is_some(),
                exit_status: exit_status.unwrap_or(0),
                connection_lost,
            },
        };
        event.set(read);
    })
    .into_raw()
}

/// Queues bytes for the program's stdin. They are copied, and leave in the order they were written.
///
/// # Safety
/// `channel` must point to a live channel. `data` must be readable, and not change, during the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_channel_write(channel: *const TernChannel, data: TernSlice) {
    // SAFETY: the caller passes a live channel, and `data` is valid during this call.
    unsafe {
        (*channel).0.write(Bytes::copy_from_slice(data.bytes()));
    }
}

/// Tells the program that its terminal has a new size.
///
/// # Safety
/// `channel` must point to a live channel.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_channel_resize(channel: *const TernChannel, columns: u32, rows: u32) {
    // SAFETY: the caller passes a live channel.
    unsafe { &*channel }.0.resize(columns, rows);
}

/// False once the channel is closed, or its connection.
///
/// # Safety
/// `channel` must point to a live channel.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_channel_is_active(channel: *const TernChannel) -> bool {
    // SAFETY: the caller passes a live channel.
    unsafe { &*channel }.0.is_active()
}

/// Closes the channel. A read that is waiting finishes at once.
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

/// Calls the functions the way Swift does. These tests stay clear of AWS-LC, so that Miri can run them.
#[cfg(test)]
mod tests {
    use std::ptr::{null, null_mut};
    use std::sync::Mutex;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::thread::{self, Thread};

    use super::*;

    fn text(slice: TernSlice) -> String {
        // SAFETY: the tests only pass slices whose owner is still alive.
        String::from_utf8(unsafe { slice.bytes() }.to_vec()).unwrap()
    }

    fn string(bytes: &[u8]) -> Vec<u8> {
        [&(bytes.len() as u32).to_be_bytes(), bytes].concat()
    }

    /// Takes the error, as Swift does.
    fn take(error: Option<Box<TernError>>) -> (TernErrorCode, String) {
        let error = Box::into_non_null(error.expect("an error"));
        // SAFETY: the error is owned here, and freed once.
        unsafe {
            let taken = (
                tern_error_code(error.as_ptr()),
                text(tern_error_detail(error.as_ptr())),
            );
            tern_error_free(Some(error));
            taken
        }
    }

    /// Polls a task to its end on this thread, which sleeps until the waker calls.
    fn finish(task: NonNull<TernTask>) {
        extern "C" fn wake(ctx: *mut c_void) {
            // SAFETY: `ctx` is the box below, alive until `release`.
            unsafe { &*ctx.cast::<Thread>() }.unpark();
        }
        extern "C" fn release(ctx: *mut c_void) {
            // SAFETY: called once, for the box below.
            drop(unsafe { Box::from_raw(ctx.cast::<Thread>()) });
        }
        let waker = TernWaker {
            ctx: Box::into_raw(Box::new(thread::current())).cast(),
            wake,
            release,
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
        releases: AtomicUsize,
    }

    impl Swift {
        fn ctx(self: &Arc<Self>) -> *mut c_void {
            Arc::into_raw(self.clone()).cast_mut().cast()
        }

        fn from(ctx: *mut c_void) -> &'static Self {
            // SAFETY: `ctx` comes from `Swift::ctx`, and is alive until `release`. No callback keeps the
            // reference for longer than its call.
            unsafe { &*ctx.cast() }
        }

        extern "C" fn release(ctx: *mut c_void) {
            // SAFETY: called once for each `Swift::ctx`.
            let swift = unsafe { Arc::from_raw(ctx.cast::<Self>()) };
            swift.releases.fetch_add(1, Ordering::SeqCst);
        }

        /// Answers from another thread, as the Secure Enclave does.
        extern "C" fn sign(ctx: *mut c_void, message: TernSlice, reply: NonNull<TernSignReply>) {
            // SAFETY: the message is valid during this call.
            let message = unsafe { message.bytes() }.to_vec();
            let signature: Vec<u8> = message.iter().rev().copied().collect();
            Self::from(ctx).messages.lock().unwrap().push(message);
            // SAFETY: the reply is owned here.
            let reply = unsafe { Box::from_non_null(reply) };
            thread::spawn(move || {
                // SAFETY: the reply is answered once.
                unsafe { tern_sign_finish(Box::into_non_null(reply), TernSlice::new(&signature)) };
            });
        }

        /// A web server: it answers with something that isn't SSH, and hangs up.
        extern "C" fn receive(ctx: *mut c_void, _: usize, reply: NonNull<TernReceiveReply>) {
            let first = Self::from(ctx).greeted.fetch_add(1, Ordering::SeqCst) == 0;
            let (data, status) = if first {
                (&b"HTTP/1.1 400 Bad Request\r\n\r\n"[..], TernIoStatus::Ok)
            } else {
                (&[][..], TernIoStatus::EndOfStream)
            };
            // SAFETY: the reply is answered once.
            unsafe { tern_receive_finish(reply, TernSlice::new(data), status) };
        }

        extern "C" fn send(
            ctx: *mut c_void,
            data: *const u8,
            len: usize,
            reply: NonNull<TernSendReply>,
        ) {
            // SAFETY: the bytes are valid during this call, and the reply is answered once.
            unsafe {
                let data = TernSlice { data, len }.bytes().to_vec();
                Self::from(ctx).messages.lock().unwrap().push(data);
                tern_send_finish(reply, TernIoStatus::Ok);
            }
        }

        extern "C" fn close(ctx: *mut c_void) {
            Self::from(ctx).closes.fetch_add(1, Ordering::SeqCst);
        }

        extern "C" fn check(
            _: *mut c_void,
            _: TernSlice,
            _: TernSlice,
            reply: NonNull<TernHostKeyReply>,
        ) {
            // SAFETY: the reply is answered once.
            unsafe { tern_host_key_finish(reply, false) };
        }

        /// A key that signs by turning the message around.
        fn key(self: &Arc<Self>, blob: &[u8]) -> NonNull<TernKey> {
            let signer = TernSigner {
                ctx: self.ctx(),
                sign: Self::sign,
                release: Self::release,
            };
            let mut error = None;
            // SAFETY: all pointers are valid during the call.
            let key = unsafe { tern_key_external(TernSlice::new(blob), signer, &mut error) };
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
            tern_buffer_free(TernBuffer::EMPTY);
            tern_error_free(None);
            tern_task_free(None);
            tern_key_free(None);
            tern_connection_free(None);
            tern_channel_free(None);
            let nothing = TernSlice {
                data: null(),
                len: 0,
            };
            assert!(nothing.bytes().is_empty());
            assert!(tern_key_parse(nothing, null_mut(), null_mut()).is_none());
        }
    }

    #[test]
    fn a_failure_hands_over_an_error() {
        let mut comment = TernBuffer::EMPTY;
        let mut error = None;
        // SAFETY: all pointers are valid during the call.
        let key = unsafe { tern_key_parse(TernSlice::new(b"hello"), &mut comment, &mut error) };
        assert!(key.is_none());
        assert!(comment.data.is_none());
        assert_eq!(take(error).0, TernErrorCode::KeyNotPrivateKey);
    }

    #[test]
    fn a_buffer_belongs_to_the_caller() {
        let blob = [string(b"ssh-ed25519"), string(&[7; 32])].concat();
        // SAFETY: the blob is valid during the call, and the buffer is read before it is freed.
        unsafe {
            let reason = tern_key_policy_violation(TernSlice::new(&blob));
            let data = reason.data.unwrap();
            let bytes = NonNull::slice_from_raw_parts(data, reason.len);
            assert!(!std::str::from_utf8(bytes.as_ref()).unwrap().is_empty());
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
        assert_eq!(swift.releases.load(Ordering::SeqCst), 0);
        // SAFETY: the key is owned here, and freed once.
        unsafe { tern_key_free(Some(key)) };
        assert_eq!(swift.releases.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn a_refused_external_key_gives_its_signer_back() {
        let swift = Arc::new(Swift::default());
        let signer = TernSigner {
            ctx: swift.ctx(),
            sign: Swift::sign,
            release: Swift::release,
        };
        let mut error = None;
        // SAFETY: all pointers are valid during the call.
        let key =
            unsafe { tern_key_external(TernSlice::new(&string(b"ssh-rsa")), signer, &mut error) };
        assert!(key.is_none());
        take(error);
        assert_eq!(swift.releases.load(Ordering::SeqCst), 1);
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
                ctx: swift.ctx(),
                receive: Swift::receive,
                send: Swift::send,
                close: Swift::close,
                release: Swift::release,
            },
            host_key_check: TernHostKeyCheck {
                ctx: swift.ctx(),
                check: Swift::check,
                release: Swift::release,
            },
            greeting_timeout_ms: 60_000,
        };
        // SAFETY: the options are valid during the call, and the key may go once it returned.
        unsafe {
            let task = tern_connect(&options, out, error);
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
        assert_eq!(take(error).0, TernErrorCode::MalformedServerHello);
        assert!(
            swift
                .messages
                .lock()
                .unwrap()
                .concat()
                .starts_with(b"SSH-2.0-")
        );
        assert_eq!(swift.closes.load(Ordering::SeqCst), 1);
        assert_eq!(swift.releases.load(Ordering::SeqCst), 3);
    }

    #[test]
    fn a_connection_can_be_given_up_before_it_starts() {
        let swift = Arc::new(Swift::default());
        let (mut connection, mut error) = (None, None);
        let task = connect(&swift, &mut connection, &mut error);
        // SAFETY: the task is owned here, and freed once.
        unsafe { tern_task_free(Some(task)) };
        assert!(connection.is_none() && error.is_none());
        assert_eq!(swift.releases.load(Ordering::SeqCst), 3);
    }
}
