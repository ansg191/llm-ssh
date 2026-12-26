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
#![allow(clippy::missing_safety_doc)] // The rules above say it for all of them.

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

impl TernBuffer {
    const EMPTY: Self = Self { data: None, len: 0 };

    fn new(bytes: &[u8]) -> Self {
        if bytes.is_empty() {
            return Self::EMPTY;
        }
        Self {
            data: Some(NonNull::from(Box::leak(Box::<[u8]>::from(bytes))).cast()),
            len: bytes.len(),
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_buffer_free(buffer: TernBuffer) {
    if let Some(data) = buffer.data {
        let bytes = NonNull::slice_from_raw_parts(data, buffer.len);
        // SAFETY: `TernBuffer::new` made it from a boxed slice of this length.
        let mut bytes = unsafe { Box::from_raw(bytes.as_ptr()) };
        bytes.zeroize();
    }
}

/// # Safety
/// `pointer` must come from a `Box`, and not be used again.
unsafe fn free<T>(pointer: Option<NonNull<T>>) {
    if let Some(pointer) = pointer {
        // SAFETY: the caller's promise.
        drop(unsafe { Box::from_raw(pointer.as_ptr()) });
    }
}

// MARK: Errors

/// Why something failed.
pub struct TernError(Error);

#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_error_code(error: *const TernError) -> TernErrorCode {
    // SAFETY: the caller passes a live error.
    unsafe { &*error }.0.code
}

/// Text that goes with the code, or nothing. Valid as long as the error is.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_error_detail(error: *const TernError) -> TernSlice {
    // SAFETY: the caller passes a live error.
    TernSlice::new(unsafe { &*error }.0.detail.as_bytes())
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_error_free(error: Option<NonNull<TernError>>) {
    // SAFETY: the caller owns it.
    unsafe { free(error) };
}

/// Where a result goes.
struct Out<T>(*mut T);

// SAFETY: the pointer is only written while its task is polled, by one thread at a time.
unsafe impl<T> Send for Out<T> {}

impl<T> Out<T> {
    /// # Safety
    /// The pointer must be NULL or valid for writes.
    unsafe fn set(&self, value: T) {
        if !self.0.is_null() {
            // SAFETY: the caller's promise.
            unsafe { self.0.write(value) };
        }
    }
}

/// Hands a result over on the spot. `None` if it failed.
///
/// # Safety
/// `error` must be NULL or valid for writes.
unsafe fn give<T>(result: Result<T>, error: *mut *mut TernError) -> Option<NonNull<T>> {
    match result {
        Ok(value) => Some(NonNull::from(Box::leak(Box::new(value)))),
        Err(e) => {
            // SAFETY: the caller's promise.
            unsafe { Out(error).set(Box::into_raw(Box::new(TernError(e)))) };
            None
        }
    }
}

/// Makes a task that hands its result over when it finishes.
fn task<F, T>(future: F, out: *mut *mut T, error: *mut *mut TernError) -> NonNull<TernTask>
where
    F: Future<Output = Result<T>> + Send + 'static,
    T: 'static,
{
    let (out, error) = (Out(out), Out(error));
    TernTask::new(async move {
        let result = future.await;
        let (out, error) = (out, error);
        // SAFETY: both stay valid until the task is freed, and this runs inside a poll.
        unsafe {
            if let Some(value) = give(result, error.0) {
                out.set(value.as_ptr());
            }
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
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_task_set_waker(mut task: NonNull<TernTask>, waker: TernWaker) {
    // SAFETY: the caller passes a live task that nobody else is using.
    unsafe { task.as_mut() }.set_waker(waker);
}

/// Runs the task until it has to wait. True once it has finished; until then, poll again after a wake.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_task_poll(mut task: NonNull<TernTask>) -> bool {
    // SAFETY: the caller passes a live task that nobody else is using.
    unsafe { task.as_mut() }.poll()
}

/// Frees a task. If it hasn't finished, this cancels it.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_task_free(task: Option<NonNull<TernTask>>) {
    // SAFETY: the caller owns it.
    unsafe { free(task) };
}

// MARK: Transport

/// Answers a receive. `data` is copied. `Ok` without any bytes just asks for more.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_receive_finish(
    reply: NonNull<TernReceiveReply>,
    data: TernSlice,
    status: TernIoStatus,
) {
    // SAFETY: the caller answers each reply once, with bytes that are valid during this call.
    unsafe { Box::from_raw(reply.as_ptr()).finish(data.bytes(), status) };
}

/// Answers a send.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_send_finish(reply: NonNull<TernSendReply>, status: TernIoStatus) {
    // SAFETY: the caller answers each reply once.
    unsafe { Box::from_raw(reply.as_ptr()).finish(status) };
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
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_generate(
    kind: TernKeyKind,
    rsa_bits: u32,
    error: *mut *mut TernError,
) -> Option<NonNull<TernKey>> {
    // SAFETY: `error` is valid for writes.
    unsafe {
        give(
            SigningKey::generate(kind, rsa_bits).map(TernKey::from),
            error,
        )
    }
}

/// Loads a software key from what `tern_key_secret` returned: the big-endian scalar for ECDSA,
/// PKCS#1 DER for RSA.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_load(
    kind: TernKeyKind,
    secret: TernSlice,
    error: *mut *mut TernError,
) -> Option<NonNull<TernKey>> {
    // SAFETY: `secret` is valid during this call and `error` for writes.
    unsafe {
        give(
            SigningKey::load(kind, secret.bytes()).map(TernKey::from),
            error,
        )
    }
}

/// Reads a private key file (OpenSSH, PKCS#8, SEC1 or PKCS#1 PEM) and applies Tern's key policy.
/// `comment` gets the key's comment, which may be empty.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_parse(
    text: TernSlice,
    comment: *mut TernBuffer,
    error: *mut *mut TernError,
) -> Option<NonNull<TernKey>> {
    // SAFETY: `text` is valid during this call, `comment` and `error` for writes.
    unsafe {
        let parsed = std::str::from_utf8(text.bytes())
            .map_err(|_| Error::from(TernErrorCode::KeyNotPrivateKey))
            .and_then(keys::parse);
        let key = parsed.and_then(|parsed| {
            let key = SigningKey::software(parsed.key)?;
            Out(comment).set(TernBuffer::new(parsed.comment.as_bytes()));
            Ok(TernKey::from(key))
        });
        give(key, error)
    }
}

/// Makes a key whose private half stays elsewhere. `public_blob` is its SSH public key.
/// Takes ownership of `signer.ctx`, also when it fails.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_external(
    public_blob: TernSlice,
    signer: TernSigner,
    error: *mut *mut TernError,
) -> Option<NonNull<TernKey>> {
    let signer = ForeignSigner(signer);
    let sign = move |message: Vec<u8>| -> keys::Signing {
        let (sender, answer) = oneshot::channel();
        let reply = NonNull::from(Box::leak(Box::new(TernSignReply(sender))));
        signer.sign(&message, reply);
        Box::pin(async move { answer.await.ok().flatten() })
    };
    // SAFETY: `public_blob` is valid during this call and `error` for writes.
    unsafe {
        give(
            SigningKey::external(public_blob.bytes(), Box::new(sign)).map(TernKey::from),
            error,
        )
    }
}

/// Answers a signature request with the raw signature. An empty one means that signing failed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_sign_finish(reply: NonNull<TernSignReply>, signature: TernSlice) {
    // SAFETY: the caller answers each reply once, with bytes that are valid during this call.
    unsafe {
        let signature = signature.bytes();
        let _ = Box::from_raw(reply.as_ptr())
            .0
            .send((!signature.is_empty()).then(|| signature.to_vec()));
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_kind(key: *const TernKey) -> TernKeyKind {
    // SAFETY: the caller passes a live key.
    unsafe { &*key }.0.kind()
}

/// The size of the curve or the RSA modulus. 0 for ML-DSA.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_bits(key: *const TernKey) -> u32 {
    // SAFETY: the caller passes a live key.
    unsafe { &*key }.0.bits()
}

/// The SSH public key, as in an `authorized_keys` line but not base64. Valid as long as the key is.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_public_blob(key: *const TernKey) -> TernSlice {
    // SAFETY: the caller passes a live key.
    TernSlice::new(unsafe { &*key }.0.public_blob())
}

/// What to store so that `tern_key_load` can bring a software key back. Empty for an external key.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_secret(key: *const TernKey) -> TernBuffer {
    // SAFETY: the caller passes a live key.
    let secret = unsafe { &*key }.0.secret();
    secret.map_or(TernBuffer::EMPTY, |secret| TernBuffer::new(&secret))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_free(key: Option<NonNull<TernKey>>) {
    // SAFETY: the caller owns it.
    unsafe { free(key) };
}

/// Why a public key breaks Tern's policy for sign-in keys. Empty if it's fine.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_key_policy_violation(public_blob: TernSlice) -> TernBuffer {
    // SAFETY: `public_blob` is valid during this call.
    let reason = keys::violation(unsafe { public_blob.bytes() });
    reason.map_or(TernBuffer::EMPTY, |reason| {
        TernBuffer::new(reason.as_bytes())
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

#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_host_key_finish(reply: NonNull<TernHostKeyReply>, trusted: bool) {
    // SAFETY: the caller answers each reply once.
    let _ = unsafe { Box::from_raw(reply.as_ptr()) }.0.send(trusted);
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
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connect(
    options: *const TernConnectOptions,
    out: *mut *mut TernConnection,
    error: *mut *mut TernError,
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
        let reply = NonNull::from(Box::leak(Box::new(TernHostKeyReply(sender))));
        check.check(&host_key, reply);
        Box::pin(async move { answer.await.unwrap_or(false) })
    };
    let connecting = Connection::open(
        stream,
        Arc::new(move || closer.close()),
        login,
        Box::new(ask),
    );
    task(
        async move { connecting.await.map(TernConnection) },
        out,
        error,
    )
}

/// The negotiated key exchange, by its SSH name. Valid as long as the connection is.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connection_key_exchange(
    connection: *const TernConnection,
) -> TernSlice {
    // SAFETY: the caller passes a live connection.
    TernSlice::new(unsafe { &*connection }.0.key_exchange().as_bytes())
}

/// The server's identification line. Valid as long as the connection is.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connection_server_banner(
    connection: *const TernConnection,
) -> TernSlice {
    // SAFETY: the caller passes a live connection.
    TernSlice::new(unsafe { &*connection }.0.banner().as_bytes())
}

/// False as soon as either side has started to close.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connection_is_active(connection: *const TernConnection) -> bool {
    // SAFETY: the caller passes a live connection.
    unsafe { &*connection }.0.is_active()
}

/// Waits for the connection to end. `error` says why, and stays NULL if it was simply closed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connection_wait_closed(
    connection: *const TernConnection,
    error: *mut *mut TernError,
) -> NonNull<TernTask> {
    // SAFETY: the caller passes a live connection.
    let ended = unsafe { &*connection }.0.ended();
    let error = Out(error);
    TernTask::new(async move {
        let reason = ended.await;
        let error = error;
        if let Some(reason) = reason {
            // SAFETY: `error` stays valid until the task is freed, and this runs inside a poll.
            unsafe { error.set(Box::into_raw(Box::new(TernError(reason)))) };
        }
    })
    .into_raw()
}

/// Asks the server for a sign of life. `alive` is set when the task finishes.
///
/// False once nothing at all has arrived for `timeout_ms`. While output still arrives, the answer may
/// be queued behind it, so the wait goes on.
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
    let alive = Out(alive);
    TernTask::new(async move {
        let answered = ping.await;
        let alive = alive;
        // SAFETY: `alive` stays valid until the task is freed, and this runs inside a poll.
        unsafe { alive.set(answered) };
    })
    .into_raw()
}

/// Says goodbye and closes. Returns at once; if the network is stuck, the socket closes soon anyway.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connection_close(connection: *const TernConnection) {
    // SAFETY: the caller passes a live connection.
    unsafe { &*connection }.0.close();
}

/// Closes the connection, if it's still open, and frees it.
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
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connection_open_shell(
    connection: *const TernConnection,
    columns: u32,
    rows: u32,
    out: *mut *mut TernChannel,
    error: *mut *mut TernError,
) -> NonNull<TernTask> {
    // SAFETY: the caller passes a live connection.
    let opening = unsafe { &*connection }.0.open_shell(columns, rows);
    task(
        async move { opening.await.map(TernChannel::from) },
        out,
        error,
    )
}

/// Runs a command with an empty stdin and no terminal.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_connection_exec(
    connection: *const TernConnection,
    command: TernSlice,
    out: *mut *mut TernChannel,
    error: *mut *mut TernError,
) -> NonNull<TernTask> {
    // SAFETY: the caller passes a live connection, and `command` is valid during this call.
    let opening = unsafe { (*connection).0.exec(command.bytes().to_vec()) };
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
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_channel_read(
    channel: *const TernChannel,
    event: *mut TernChannelEvent,
) -> NonNull<TernTask> {
    // SAFETY: the caller passes a live channel.
    let channel = unsafe { &*channel }.0.clone();
    let event = Out(event);
    TernTask::new(async move {
        let read = match channel.read().await {
            Output::Bytes(bytes) => TernChannelEvent {
                kind: TernChannelEventKind::Output,
                output: TernBuffer::new(&bytes),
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
        let event = event;
        // SAFETY: `event` stays valid until the task is freed, and this runs inside a poll.
        unsafe { event.set(read) };
    })
    .into_raw()
}

/// Queues bytes for the program's stdin. They are copied, and leave in the order they were written.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_channel_write(channel: *const TernChannel, data: TernSlice) {
    // SAFETY: the caller passes a live channel, and `data` is valid during this call.
    unsafe {
        (*channel).0.write(Bytes::copy_from_slice(data.bytes()));
    }
}

/// Tells the program that its terminal has a new size.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_channel_resize(channel: *const TernChannel, columns: u32, rows: u32) {
    // SAFETY: the caller passes a live channel.
    unsafe { &*channel }.0.resize(columns, rows);
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_channel_is_active(channel: *const TernChannel) -> bool {
    // SAFETY: the caller passes a live channel.
    unsafe { &*channel }.0.is_active()
}

/// Closes the channel. A read that is waiting finishes at once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tern_channel_close(channel: *const TernChannel) {
    // SAFETY: the caller passes a live channel.
    unsafe { &*channel }.0.close();
}

/// Closes the channel, if it's still open, and frees it.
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
