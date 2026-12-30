//! One SSH connection and its channels, on top of russh.
//!
//! Nothing here knows about Swift or C. The stream, the host key decision and the signing key come
//! in as Rust values, which is also how the tests drive it.

use std::collections::VecDeque;
use std::pin::{Pin, pin};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll, Waker, ready};
use std::time::Duration;
use std::{fmt, future, io, mem};

use bytes::Bytes;
use russh::client::{self, AuthResult, DisconnectReason, Handle, Msg};
use russh::keys::agent::AgentIdentity;
use russh::keys::ssh_key::public::KeyData;
use russh::keys::{Algorithm, HashAlg, PublicKeyOrCertificate};
use russh::{
    ChannelMsg, ChannelOpenFailure, ChannelReadHalf, ChannelWriteHalf, Disconnect, MethodKind,
    Names, SendError,
};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::sync::{mpsc, oneshot, watch};
use tokio::time::{self, Instant};

use crate::algorithms::{self, WINDOW_SIZE};
use crate::error::{self, Error, Result, TernErrorCode};
use crate::keys::SigningKey;
use crate::task;

/// How long a goodbye may take before the socket is closed anyway.
const GOODBYE_TIME: Duration = Duration::from_secs(2);
/// How long keystrokes that were already queued may take to leave when their channel closes.
const LAST_INPUT_TIME: Duration = Duration::from_secs(1);
/// How many bytes may wait for a program that doesn't read. Nobody types or pastes that much.
const INPUT_LIMIT: usize = 64 * 1024 * 1024;
/// RSA host keys below this are breakable enough that a signature from one proves little.
const MINIMUM_RSA_HOST_KEY_BITS: u32 = 2048;

/// Closes the socket. May be called more than once.
type CloseSocket = Arc<dyn Fn() + Send + Sync>;

/// Decides whether to trust a server's host key. It can take as long as a person needs.
type HostKeyCheck =
    Box<dyn Fn(HostKey) -> Pin<Box<dyn Future<Output = bool> + Send>> + Send + Sync>;

/// A server's host key, in OpenSSH form.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostKey {
    /// The SSH name of its type, such as `ssh-ed25519`.
    pub algorithm: String,
    /// The public key, as in a `known_hosts` line but not base64.
    pub blob: Vec<u8>,
}

/// Who is signing in, and with what.
pub struct Login {
    /// The account on the server.
    pub username: String,
    /// The key to sign in with.
    pub key: Arc<SigningKey>,
    /// The server has this long to get as far as showing its host key.
    pub greeting_time: Duration,
}

// MARK: Status

/// What everyone holding a piece of the connection can see of it.
#[derive(Default)]
struct Status {
    greeting: Mutex<Greeting>,
    /// How many times something has arrived.
    arrivals: AtomicU64,
    key_exchange: Mutex<Option<String>>,
    /// The server has shown its host key, so the greeting timer no longer applies.
    greeted: watch::Sender<bool>,
    /// `Some` once the connection has ended, with the reason if it's worth telling.
    ended: watch::Sender<Option<Option<Error>>>,
    /// This side asked for the end.
    closing: AtomicBool,
    /// Nobody waits for the handshake any more.
    abandoned: watch::Sender<bool>,
}

impl Status {
    fn is_open(&self) -> bool {
        self.ended.borrow().is_none()
    }

    /// Records the end. The first reason stays.
    fn end(&self, reason: Option<Error>) {
        self.ended.send_if_modified(|ended| {
            let first = ended.is_none();
            if first {
                *ended = Some(reason);
            }
            first
        });
    }

    /// Waits for the end, then says why, if it's worth telling.
    async fn ended(&self) -> Option<Error> {
        let mut ended = self.ended.subscribe();
        match ended.wait_for(Option::is_some).await {
            Ok(reason) => reason.clone().flatten(),
            Err(_) => None,
        }
    }

    /// Finishes when the server has taken too long to show its host key.
    async fn too_slow(&self, limit: Duration) {
        let mut greeted = self.greeted.subscribe();
        if task::within(limit, greeted.wait_for(|greeted| *greeted))
            .await
            .is_some()
        {
            future::pending::<()>().await;
        }
    }

    /// Finishes when nothing at all has arrived for this long.
    ///
    /// While output still trickles in, an answer may be queued behind it. And when the app was
    /// suspended, what arrived meanwhile hasn't been read yet, so the wait starts over.
    async fn silence(&self, limit: Duration) {
        loop {
            let start = Instant::now();
            let arrivals = self.arrivals.load(Ordering::Relaxed);
            time::sleep(limit).await;
            if start.elapsed() < limit + task::OVERSLEPT
                && self.arrivals.load(Ordering::Relaxed) == arrivals
            {
                break;
            }
        }
    }

    /// Why the handshake or the sign-in broke off.
    async fn why(&self, error: &russh::Error) -> Error {
        {
            let greeting = self.greeting.lock().expect("no holder panicked");
            if let Some(banner) = &greeting.unsupported {
                return Error::new(TernErrorCode::UnsupportedProtocol, error::printable(banner));
            }
            // Linux ends a refusal with a reset when this side's greeting got there first, so that
            // one counts however the connection broke.
            if let Some(foreign) = greeting.foreign()
                && (greeting.refusal.is_some()
                    || matches!(error, russh::Error::Version | russh::Error::Disconnect))
            {
                return foreign;
            }
        }
        let error = translate(error);
        if error.code != TernErrorCode::ConnectionClosed {
            return error;
        }
        // The session records a better reason, if it has one, just before it goes away.
        time::timeout(Duration::from_secs(1), self.ended())
            .await
            .ok()
            .flatten()
            .unwrap_or(error)
    }
}

/// russh's errors in the app's terms.
fn translate(error: &russh::Error) -> Error {
    match error {
        russh::Error::NoCommonAlgo { kind, theirs, .. } => {
            algorithms::no_common_algorithm(kind, theirs)
        }
        russh::Error::WrongServerSig | russh::Error::Signature(_) => {
            TernErrorCode::BadHostKeySignature.into()
        }
        russh::Error::UnknownKey => TernErrorCode::HostKeyRejected.into(),
        russh::Error::IO(e) if e.kind() == io::ErrorKind::UnexpectedEof => {
            TernErrorCode::ConnectionClosed.into()
        }
        russh::Error::IO(_) => TernErrorCode::TransportFailed.into(),
        russh::Error::Disconnect
        | russh::Error::HUP
        | russh::Error::SendError
        | russh::Error::RecvError => TernErrorCode::ConnectionClosed.into(),
        russh::Error::Join(_) => TernErrorCode::Internal.into(),
        russh::Error::PacketAuth | russh::Error::DecryptionError => Error::new(
            TernErrorCode::Protocol,
            "A packet arrived damaged or was tampered with",
        ),
        // Written here or in russh, in words of its own.
        russh::Error::InvalidConfig(reason) => Error::new(TernErrorCode::Protocol, reason.clone()),
        other => Error::new(
            TernErrorCode::Protocol,
            error::printable(&other.to_string()),
        ),
    }
}

// MARK: Greeting

/// The server's identification line, read off the stream as russh reads it.
///
/// russh skips any line that isn't a greeting it knows, so an SSH-1 server would just look silent.
#[derive(Default)]
struct Greeting {
    line: Vec<u8>,
    heard: bool,
    banner: Option<String>,
    unsupported: Option<String>,
    /// OpenSSH turned this address away, for now.
    refusal: Option<&'static str>,
}

impl Greeting {
    /// Longer than any greeting may be (RFC 4253 §4.2 allows 255 bytes).
    const LONGEST_LINE: usize = 1024;
    /// What OpenSSH says instead of a greeting after too many failed sign-ins from an address
    /// (`PerSourcePenalties`), and while too many sign-ins are going on (`MaxStartups`).
    const REFUSALS: [&str; 2] = ["Not allowed at this time", "Exceeded MaxStartups"];

    /// What to say when the server talks, but hasn't greeted.
    fn foreign(&self) -> Option<Error> {
        if !self.heard || self.banner.is_some() {
            return None;
        }
        Some(match self.refusal {
            Some(refusal) => Error::new(TernErrorCode::ServerDisconnected, refusal),
            None => TernErrorCode::MalformedServerHello.into(),
        })
    }

    /// False once the server has shown that it speaks another version of SSH.
    #[must_use]
    fn read(&mut self, bytes: &[u8]) -> bool {
        self.heard |= !bytes.is_empty();
        for &byte in bytes {
            if self.banner.is_some() {
                break;
            }
            if byte != b'\n' {
                if self.line.len() < Self::LONGEST_LINE {
                    self.line.push(byte);
                }
                continue;
            }
            let line = String::from_utf8_lossy(&mem::take(&mut self.line))
                .trim_end_matches('\r')
                .to_owned();
            if line.starts_with("SSH-2.0-") || line.starts_with("SSH-1.99-") {
                self.banner = Some(line);
            } else if line.starts_with("SSH-") {
                self.unsupported = Some(line);
                return false;
            } else if self.refusal.is_none() {
                self.refusal = Self::REFUSALS.into_iter().find(|refusal| line == *refusal);
            }
        }
        true
    }
}

/// The stream that russh gets: the socket, with an eye on the greeting and on signs of life.
struct Watched<S> {
    stream: S,
    status: Arc<Status>,
    greeted: bool,
}

impl<S: AsyncRead + Unpin> AsyncRead for Watched<S> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let start = buf.filled().len();
        ready!(Pin::new(&mut self.stream).poll_read(cx, buf))?;
        self.status.arrivals.fetch_add(1, Ordering::Relaxed);
        if !self.greeted {
            let status = self.status.clone();
            let mut greeting = status.greeting.lock().expect("no holder panicked");
            if !greeting.read(&buf.filled()[start..]) {
                return Poll::Ready(Err(io::ErrorKind::Unsupported.into()));
            }
            self.greeted = greeting.banner.is_some();
        }
        Poll::Ready(Ok(()))
    }
}

impl<S: AsyncWrite + Unpin> AsyncWrite for Watched<S> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.stream).poll_write(cx, buf)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.stream).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.stream).poll_shutdown(cx)
    }
}

// MARK: russh's callbacks

struct Callbacks {
    status: Arc<Status>,
    check: HostKeyCheck,
}

impl client::Handler for Callbacks {
    type Error = russh::Error;

    /// russh has already checked the server's signature with this key.
    async fn check_server_key(
        &mut self,
        key: &PublicKeyOrCertificate,
    ) -> Result<bool, Self::Error> {
        self.status.greeted.send_replace(true);
        let PublicKeyOrCertificate::PublicKey { key, .. } = key else {
            // Tern never asks for certificates.
            return Ok(false);
        };
        if let KeyData::Rsa(rsa) = key.key_data()
            && rsa.key_size() < MINIMUM_RSA_HOST_KEY_BITS
        {
            return Err(russh::Error::InvalidConfig(format!(
                "The server's RSA host key has only {} bits",
                rsa.key_size()
            )));
        }
        let host_key = HostKey {
            algorithm: key.algorithm().to_string(),
            blob: key.to_bytes()?,
        };
        // russh doesn't look at the stream while this runs, so a closed socket wouldn't end the
        // wait.
        let mut abandoned = self.status.abandoned.subscribe();
        tokio::select! {
            trusted = (self.check)(host_key) => Ok(trusted),
            _ = abandoned.wait_for(|abandoned| *abandoned) => Err(russh::Error::Disconnect),
        }
    }

    async fn kex_done(
        &mut self,
        _shared_secret: Option<&[u8]>,
        names: &Names,
        _session: &mut client::Session,
    ) -> Result<(), Self::Error> {
        self.status
            .key_exchange
            .lock()
            .expect("no holder panicked")
            .get_or_insert_with(|| names.kex.as_ref().to_owned());
        Ok(())
    }

    async fn disconnected(
        &mut self,
        reason: DisconnectReason<Self::Error>,
    ) -> Result<(), Self::Error> {
        let reason = match reason {
            // Asked for from here.
            _ if self.status.closing.load(Ordering::SeqCst) => None,
            DisconnectReason::ReceivedDisconnect(info) => {
                let message = error::printable(&info.message);
                (!message.is_empty())
                    .then(|| Error::new(TernErrorCode::ServerDisconnected, message))
            }
            DisconnectReason::Error(russh::Error::UnknownKey) => Some(Error::new(
                TernErrorCode::Protocol,
                "Its host key changed during the session",
            )),
            DisconnectReason::Error(e) => {
                Some(translate(&e)).filter(|e| e.code != TernErrorCode::ConnectionClosed)
            }
        };
        self.status.end(reason);
        Ok(())
    }
}

impl Drop for Callbacks {
    fn drop(&mut self) {
        // The session is gone, however it went.
        self.status.end(None);
    }
}

// MARK: Signing in

#[derive(Debug)]
enum SignFailure {
    Session,
    Key(Error),
}

impl From<SendError> for SignFailure {
    fn from(_: SendError) -> Self {
        Self::Session
    }
}

struct Signer<'key>(&'key SigningKey);

impl russh::Signer for Signer<'_> {
    type Error = SignFailure;

    /// Returns what was signed with the signature after it, as one more SSH string.
    async fn auth_sign(
        &mut self,
        _key: &AgentIdentity,
        hash: Option<HashAlg>,
        mut message: Vec<u8>,
    ) -> Result<Vec<u8>, SignFailure> {
        let signature = self
            .0
            .sign(&message, hash)
            .await
            .map_err(SignFailure::Key)?;
        message.extend_from_slice(&(signature.len() as u32).to_be_bytes());
        message.extend_from_slice(&signature);
        Ok(message)
    }
}

async fn sign_in(handle: &mut Handle<Callbacks>, status: &Status, login: &Login) -> Result<()> {
    let public_key = login.key.public_key();
    let hash = if matches!(public_key.algorithm(), Algorithm::Rsa { .. }) {
        match handle.best_supported_rsa_hash().await {
            Ok(Some(Some(hash))) => Some(hash),
            Ok(Some(None)) => return Err(TernErrorCode::RsaSha1Only.into()),
            // The server didn't say. Servers that old take SHA-256 if they take SHA-2 at all.
            Ok(None) => Some(HashAlg::Sha256),
            Err(e) => return Err(status.why(&e).await),
        }
    } else {
        None
    };
    let answer = handle
        .authenticate_publickey_with(
            &login.username,
            public_key.clone(),
            hash,
            &mut Signer(&login.key),
        )
        .await;
    match answer {
        Ok(AuthResult::Success) => Ok(()),
        // russh also answers "failure" when the connection went away.
        Err(SignFailure::Session) => Err(status.why(&russh::Error::Disconnect).await),
        Ok(AuthResult::Failure { .. }) if handle.is_closed() => {
            Err(status.why(&russh::Error::Disconnect).await)
        }
        Ok(AuthResult::Failure {
            partial_success: true,
            ..
        }) => Err(TernErrorCode::MoreAuthenticationNeeded.into()),
        Ok(AuthResult::Failure {
            remaining_methods, ..
        }) => Err(if remaining_methods.contains(&MethodKind::PublicKey) {
            TernErrorCode::AuthenticationFailed.into()
        } else {
            TernErrorCode::PublicKeyNotAccepted.into()
        }),
        Err(SignFailure::Key(e)) => Err(e),
    }
}

// MARK: Connection

/// An authenticated connection. Dropping it closes it.
pub struct Connection(Arc<Inner>);

struct Inner {
    handle: Handle<Callbacks>,
    status: Arc<Status>,
    close_socket: CloseSocket,
    key_exchange: String,
    banner: String,
}

/// Ends russh's session unless the handshake finishes, so a cancelled connect leaves nothing
/// behind.
struct Unfinished {
    status: Arc<Status>,
    close_socket: Option<CloseSocket>,
}

impl Drop for Unfinished {
    fn drop(&mut self) {
        if let Some(close_socket) = self.close_socket.take() {
            self.status.abandoned.send_replace(true);
            close_socket();
        }
    }
}

impl fmt::Debug for Connection {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Connection")
            .field("key_exchange", &self.key_exchange())
            .field("banner", &self.banner())
            .field("is_active", &self.is_active())
            .finish_non_exhaustive()
    }
}

impl Connection {
    /// Runs the handshake and signs in over a stream that is already connected.
    ///
    /// `close_socket` may be called more than once. `check` decides whether to trust the server's
    /// host key, and can take as long as a person needs.
    pub async fn open<S, C, H, F>(
        stream: S,
        close_socket: C,
        login: Login,
        check: H,
    ) -> Result<Self>
    where
        S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
        C: Fn() + Send + Sync + 'static,
        H: Fn(HostKey) -> F + Send + Sync + 'static,
        F: Future<Output = bool> + Send + 'static,
    {
        let close_socket: CloseSocket = Arc::new(close_socket);
        let status = Arc::new(Status::default());
        let mut unfinished = Unfinished {
            status: status.clone(),
            close_socket: Some(close_socket.clone()),
        };
        let stream = Watched {
            stream,
            status: status.clone(),
            greeted: false,
        };
        let callbacks = Callbacks {
            status: status.clone(),
            check: Box::new(move |host_key| Box::pin(check(host_key))),
        };
        let connecting = client::connect_stream(algorithms::client_config(), stream, callbacks);
        let mut handle = tokio::select! {
            handle = connecting => match handle {
                Ok(handle) => handle,
                Err(e) => return Err(status.why(&e).await),
            },
            () = status.too_slow(login.greeting_time) => {
                // A mail server, say, greets and then waits.
                let foreign = status.greeting.lock().expect("no holder panicked").foreign();
                return Err(foreign.unwrap_or(TernErrorCode::ServerSilent.into()));
            }
        };
        sign_in(&mut handle, &status, &login).await?;
        unfinished.close_socket = None;

        let key_exchange = status
            .key_exchange
            .lock()
            .expect("no holder panicked")
            .clone()
            .unwrap_or_default();
        let banner = status
            .greeting
            .lock()
            .expect("no holder panicked")
            .banner
            .as_deref()
            .map(error::printable)
            .unwrap_or_default();
        Ok(Self(Arc::new(Inner {
            handle,
            status,
            close_socket,
            key_exchange,
            banner,
        })))
    }

    /// The key exchange that was negotiated, by its SSH name.
    #[must_use]
    pub fn key_exchange(&self) -> &str {
        &self.0.key_exchange
    }

    /// The server's identification line, safe to show.
    #[must_use]
    pub fn banner(&self) -> &str {
        &self.0.banner
    }

    /// False as soon as either side has started to close.
    #[must_use]
    pub fn is_active(&self) -> bool {
        self.0.is_active()
    }

    /// Waits until the connection has ended. The error is why, unless it was just closed.
    pub fn ended(&self) -> impl Future<Output = Option<Error>> + Send + 'static {
        let status = self.0.status.clone();
        async move { status.ended().await }
    }

    /// Asks the server for any answer at all, to see whether the link still works.
    ///
    /// Gives up once nothing has arrived for `limit`. While something does, it keeps waiting.
    pub fn ping(&self, limit: Duration) -> impl Future<Output = bool> + Send + 'static {
        let inner = self.0.clone();
        async move {
            let answered = tokio::select! {
                biased;
                answer = inner.handle.send_ping() => answer.is_ok(),
                _ = inner.status.ended() => false,
                () = inner.status.silence(limit) => false,
            };
            answered && inner.is_active()
        }
    }

    /// Opens a login shell in a terminal of this size, in characters.
    ///
    /// The server is asked for a channel during this call, so channels open in the order of the
    /// calls, whichever future is polled first. That counts if the server allows only so many. If
    /// ten messages are waiting to leave already, the order isn't certain.
    ///
    /// Dropping the future closes the shell.
    pub fn open_shell(
        &self,
        columns: u32,
        rows: u32,
    ) -> impl Future<Output = Result<Channel>> + Send + 'static {
        self.start(Program::Shell { columns, rows })
    }

    /// Runs a command line with an empty stdin and no terminal.
    ///
    /// It gets its channel in the order of the calls, as [`open_shell`](Self::open_shell) does.
    ///
    /// Dropping the future closes its channel. A command that hasn't left yet doesn't run.
    pub fn exec(&self, command: Vec<u8>) -> impl Future<Output = Result<Channel>> + Send + 'static {
        self.start(Program::Command(command))
    }

    /// Runs a command line without a terminal, and leaves its stdin open for [`Channel::write`].
    ///
    /// It asks for the same language as a shell does, since the command may well start one. Only
    /// closing the channel ends its stdin.
    ///
    /// Dropping the future closes its channel. A command that hasn't left yet doesn't run.
    pub fn exec_with_input(
        &self,
        command: Vec<u8>,
    ) -> impl Future<Output = Result<Channel>> + Send + 'static {
        self.start(Program::Conversation(command))
    }

    fn start(&self, program: Program) -> impl Future<Output = Result<Channel>> + Send + 'static {
        let inner = self.0.clone();
        // Asks right away. The tasks below start in any order.
        let opening = inner.is_active().then(|| {
            let inner = inner.clone();
            task::begin(async move { inner.handle.channel_open_session().await })
        });
        // In a task of its own, so that giving up halfway still closes the channel: a finished
        // channel that nobody takes is dropped, and dropping it closes it.
        let (mut done, channel) = oneshot::channel();
        task::spawn(async move {
            let started = match opening {
                Some(opening) => inner.start(program, opening, &mut done).await,
                None => Err(TernErrorCode::ConnectionClosed.into()),
            };
            let _ = done.send(started);
        });
        async move {
            channel
                .await
                .unwrap_or_else(|_| Err(TernErrorCode::Internal.into()))
        }
    }

    /// Says goodbye and closes. If the network is stuck, the socket closes after a moment anyway.
    pub fn close(&self) {
        let inner = self.0.clone();
        if inner.status.closing.swap(true, Ordering::SeqCst) || !inner.status.is_open() {
            return;
        }
        task::spawn(async move {
            let goodbye = async {
                let _ = inner
                    .handle
                    .disconnect(Disconnect::ByApplication, "", "")
                    .await;
                inner.status.ended().await;
            };
            let _ = time::timeout(GOODBYE_TIME, goodbye).await;
            (inner.close_socket)();
        });
    }
}

impl Drop for Connection {
    fn drop(&mut self) {
        self.close();
    }
}

// MARK: Channels

enum Program {
    Shell {
        columns: u32,
        rows: u32,
    },
    /// A command that has nothing to read.
    Command(Vec<u8>),
    /// A command that reads what is written to its channel.
    Conversation(Vec<u8>),
}

impl Inner {
    fn is_active(&self) -> bool {
        !self.status.closing.load(Ordering::SeqCst) && self.status.is_open()
    }

    /// Runs a program in the channel that is `opening`, for whoever holds the other end of `done`.
    async fn start(
        &self,
        program: Program,
        opening: impl Future<Output = Result<russh::Channel<Msg>, russh::Error>>,
        done: &mut oneshot::Sender<Result<Channel>>,
    ) -> Result<Channel> {
        let channel = match opening.await {
            Ok(channel) => channel,
            Err(russh::Error::ChannelOpenFailure(reason)) => {
                return Err(Error::new(
                    TernErrorCode::ChannelRefused,
                    open_failure(&reason),
                ));
            }
            Err(e) => return Err(self.status.why(&e).await),
        };
        let (half, writer) = channel.split();
        // Opening took a round trip. Someone who gave up meanwhile doesn't want the program to run.
        if done.is_closed() {
            let _ = writer.close().await;
            return Err(TernErrorCode::ConnectionClosed.into());
        }
        let mut reader = Reader::new(half);
        let mut input = None;
        let start = async {
            match program {
                Program::Shell { columns, rows } => {
                    reader.start_shell(&writer, columns, rows).await
                }
                Program::Command(command) => {
                    // Nothing to type: end stdin, so commands that read it don't wait forever.
                    input = Some(Input::End);
                    reader.start_command(&writer, command).await
                }
                Program::Conversation(command) => {
                    set_env(&writer, &[LANGUAGE]).await?;
                    reader.start_command(&writer, command).await
                }
            }
        };
        let started = tokio::select! {
            started = start => started,
            // The server may never answer, and nobody would be left to close the channel.
            () = done.closed() => Err(TernErrorCode::ConnectionClosed.into()),
        };
        match started {
            Ok(()) => Ok(Channel::new(reader, writer, self.status.clone(), input)),
            Err(e) => {
                let _ = writer.close().await;
                if self.is_active() {
                    Err(e)
                } else {
                    Err(self.status.why(&russh::Error::Disconnect).await)
                }
            }
        }
    }
}

fn open_failure(reason: &ChannelOpenFailure) -> String {
    match reason {
        ChannelOpenFailure::AdministrativelyProhibited => "Not allowed by the server".to_owned(),
        ChannelOpenFailure::ConnectFailed => "The connection failed".to_owned(),
        ChannelOpenFailure::UnknownChannelType => "Sessions aren't supported".to_owned(),
        ChannelOpenFailure::ResourceShortage => "The server is out of resources".to_owned(),
        ChannelOpenFailure::Other { reason, .. } => error::printable(reason),
    }
}

enum Input {
    Bytes(Bytes),
    Resize {
        columns: u32,
        rows: u32,
    },
    /// No more bytes (end of stdin).
    End,
    /// Nothing at all after this.
    Close,
}

/// What reading a channel gives.
#[derive(Debug, PartialEq, Eq)]
pub enum Output {
    /// What the program wrote. stdout and stderr come interleaved.
    Bytes(Bytes),
    /// The channel is closed.
    Closed {
        /// `None` if a signal ended the program, or the channel closed first.
        exit_status: Option<u32>,
        /// The whole connection went away, not just this channel.
        connection_lost: bool,
    },
}

/// One shell or command. Dropping it closes it.
pub struct Channel {
    input: mpsc::UnboundedSender<Input>,
    /// How many bytes of input haven't left yet.
    waiting: Arc<AtomicUsize>,
    closed: Arc<watch::Sender<bool>>,
    reader: tokio::sync::Mutex<Reader>,
    status: Arc<Status>,
}

impl fmt::Debug for Channel {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Channel")
            .field("is_active", &self.is_active())
            .finish_non_exhaustive()
    }
}

impl Channel {
    fn new(
        reader: Reader,
        writer: ChannelWriteHalf<Msg>,
        status: Arc<Status>,
        first: Option<Input>,
    ) -> Self {
        let (input, queue) = mpsc::unbounded_channel();
        if let Some(first) = first {
            let _ = input.send(first);
        }
        let waiting = Arc::new(AtomicUsize::new(0));
        let closed = Arc::new(watch::Sender::new(false));
        task::spawn(write_input(
            writer,
            queue,
            waiting.clone(),
            closed.subscribe(),
            status.clone(),
        ));
        Self {
            input,
            waiting,
            closed,
            reader: tokio::sync::Mutex::new(reader),
            status,
        }
    }

    /// False once the channel is closed, or its connection.
    #[must_use]
    pub fn is_active(&self) -> bool {
        !*self.closed.borrow()
            && self.status.is_open()
            && !self.status.closing.load(Ordering::SeqCst)
    }

    /// Whether the task that sends this channel's input is still there.
    #[cfg(all(test, not(miri)))]
    #[must_use]
    pub fn has_writer(&self) -> bool {
        !self.input.is_closed()
    }

    /// Queues bytes for the program's stdin. They leave in order, as fast as the server takes them.
    ///
    /// If it takes none for long enough, the channel closes rather than fill the phone's memory.
    pub fn write(&self, bytes: Bytes) {
        let count = bytes.len();
        if self.waiting.fetch_add(count, Ordering::Relaxed) + count > INPUT_LIMIT {
            self.close();
        } else {
            let _ = self.input.send(Input::Bytes(bytes));
        }
    }

    /// Tells the program that its terminal has a new size, in characters.
    pub fn resize(&self, columns: u32, rows: u32) {
        let _ = self.input.send(Input::Resize { columns, rows });
    }

    /// Closes the channel. Reading it ends at once; the server may take longer to stop the program.
    pub fn close(&self) {
        close_channel(&self.closed, &self.input);
    }

    /// Waits for the next output. The server can only send as much as is read here.
    pub async fn read(&self) -> Output {
        let mut reader = self.reader.lock().await;
        let output = reader.next(self.closed.subscribe(), &self.status).await;
        if matches!(output, Output::Closed { .. }) {
            self.close();
        }
        output
    }
}

impl Drop for Channel {
    fn drop(&mut self) {
        self.close();
    }
}

fn close_channel(closed: &watch::Sender<bool>, input: &mpsc::UnboundedSender<Input>) {
    if !closed.send_replace(true) {
        let _ = input.send(Input::Close);
    }
}

/// Sends queued input until the channel closes.
async fn write_input(
    writer: ChannelWriteHalf<Msg>,
    mut queue: mpsc::UnboundedReceiver<Input>,
    waiting: Arc<AtomicUsize>,
    mut closed: watch::Receiver<bool>,
    status: Arc<Status>,
) {
    let send = async {
        while let Some(input) = queue.recv().await {
            let sent = match input {
                Input::Bytes(bytes) => {
                    let count = bytes.len();
                    let sent = writer.data_bytes(bytes).await;
                    waiting.fetch_sub(count, Ordering::Relaxed);
                    sent
                }
                Input::Resize { columns, rows } => writer.window_change(columns, rows, 0, 0).await,
                Input::End => writer.eof().await,
                Input::Close => break,
            };
            if sent.is_err() {
                break;
            }
        }
    };
    // Input can be stuck for good behind a program that reads nothing. Don't let it hold up a
    // close.
    let too_late = async {
        let _ = closed.wait_for(|closed| *closed).await;
        time::sleep(LAST_INPUT_TIME).await;
    };
    tokio::select! {
        () = send => {}
        () = too_late => {}
        // russh leaves a write that waits for the server hanging when the session ends.
        _ = status.ended() => {}
    }
    let _ = writer.close().await;
}

/// The language that programs start with, which also says that the terminal takes UTF-8.
const LANGUAGE: (&str, &str) = ("LANG", "en_US.UTF-8");

/// Sets environment variables for the program that is about to start.
///
/// Most servers only take LANG and LC_* (AcceptEnv). A refusal does no harm.
async fn set_env(writer: &ChannelWriteHalf<Msg>, variables: &[(&str, &str)]) -> Result<()> {
    for (name, value) in variables {
        writer
            .set_env(/* want_reply */ false, *name, *value)
            .await
            .map_err(|e| translate(&e))?;
    }
    Ok(())
}

struct Reader {
    half: ChannelReadHalf,
    /// Output that came before the answer to a request.
    early: VecDeque<Bytes>,
    exit_status: Option<u32>,
    /// The program has exited or was killed.
    exited: bool,
    /// The program's output has ended.
    output_ended: bool,
}

impl Drop for Reader {
    /// russh keeps the queue of a channel that was closed from here until the connection ends, so
    /// every stopped command would hold on to up to a window of output. Empty it.
    fn drop(&mut self) {
        let mut context = Context::from_waker(Waker::noop());
        while let Poll::Ready(Some(_)) = pin!(self.half.wait()).poll(&mut context) {}
    }
}

impl Reader {
    fn new(half: ChannelReadHalf) -> Self {
        Self {
            half,
            early: VecDeque::new(),
            exit_status: None,
            exited: false,
            output_ended: false,
        }
    }

    async fn start_shell(
        &mut self,
        writer: &ChannelWriteHalf<Msg>,
        columns: u32,
        rows: u32,
    ) -> Result<()> {
        writer
            .request_pty(
                /* want_reply */ true,
                "xterm-256color",
                columns,
                rows,
                0,
                0,
                &[],
            )
            .await
            .map_err(|e| translate(&e))?;
        set_env(writer, &[LANGUAGE, ("COLORTERM", "truecolor")]).await?;
        writer
            .request_shell(/* want_reply */ true)
            .await
            .map_err(|e| translate(&e))?;
        // Only now the answers, which come in order: waiting for each would cost a round trip more.
        if !self.accepted().await {
            return Err(TernErrorCode::PtyRefused.into());
        }
        if !self.accepted().await {
            return Err(TernErrorCode::ShellRefused.into());
        }
        Ok(())
    }

    async fn start_command(
        &mut self,
        writer: &ChannelWriteHalf<Msg>,
        command: Vec<u8>,
    ) -> Result<()> {
        writer
            .exec(/* want_reply */ true, command)
            .await
            .map_err(|e| translate(&e))?;
        if !self.accepted().await {
            return Err(TernErrorCode::ExecRefused.into());
        }
        Ok(())
    }

    /// Waits for the server's answer to a request. No answer counts as a refusal, and so does more
    /// output than fits in one window: a program that isn't running yet has little to say.
    async fn accepted(&mut self) -> bool {
        let mut held = 0;
        loop {
            match self.half.wait().await {
                Some(ChannelMsg::Success) => return true,
                Some(ChannelMsg::Failure | ChannelMsg::Close) | None => return false,
                Some(ChannelMsg::Data { data } | ChannelMsg::ExtendedData { data, .. }) => {
                    held += data.len();
                    if held > WINDOW_SIZE as usize {
                        return false;
                    }
                    self.early.push_back(data);
                }
                Some(other) => self.note(&other),
            }
        }
    }

    fn note(&mut self, message: &ChannelMsg) {
        match message {
            ChannelMsg::ExitStatus { exit_status } => {
                self.exit_status = Some(*exit_status);
                self.exited = true;
            }
            ChannelMsg::ExitSignal { .. } => self.exited = true,
            ChannelMsg::Eof => self.output_ended = true,
            _ => {}
        }
    }

    async fn next(&mut self, mut closed: watch::Receiver<bool>, status: &Status) -> Output {
        if let Some(bytes) = self.early.pop_front() {
            return Output::Bytes(bytes);
        }
        let connection_lost = loop {
            // Output can end before the program exits. Closing then could make the server drop the
            // exit status, so wait for both.
            if self.exited && self.output_ended {
                break false;
            }
            let message = tokio::select! {
                biased;
                _ = closed.wait_for(|closed| *closed) => break false,
                message = self.half.wait() => message,
            };
            match message {
                Some(ChannelMsg::Data { data } | ChannelMsg::ExtendedData { data, .. }) => {
                    return Output::Bytes(data);
                }
                Some(ChannelMsg::Close) => break false,
                Some(other) => self.note(&other),
                None => {
                    // The session is gone. Wait until everyone can see that.
                    let _ = time::timeout(Duration::from_secs(1), status.ended()).await;
                    break !status.closing.load(Ordering::SeqCst);
                }
            }
        };
        Output::Closed {
            exit_status: self.exit_status,
            connection_lost,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn greeting_split_across_reads_after_other_lines() {
        let mut greeting = Greeting::default();
        assert!(greeting.read(b"Welcome!\r\nSSH-2."));
        assert!(greeting.banner.is_none());
        assert!(greeting.read(b"0-OpenSSH_10.0\r\n\0\0\x05binary\n"));
        assert_eq!(greeting.banner.as_deref(), Some("SSH-2.0-OpenSSH_10.0"));
    }

    #[test]
    fn ssh_1_is_named() {
        let mut greeting = Greeting::default();
        assert!(!greeting.read(b"SSH-1.5-old\n"));
        assert_eq!(greeting.unsupported.as_deref(), Some("SSH-1.5-old"));
        assert!(Greeting::default().read(b"SSH-1.99-both\n"));
    }

    /// russh words this one as a mistake in the settings, which it isn't here.
    #[test]
    fn a_weak_host_key_is_named_plainly() {
        let reason = "The server's RSA host key has only 1024 bits";
        assert_eq!(
            translate(&russh::Error::InvalidConfig(reason.into())),
            Error::new(TernErrorCode::Protocol, reason)
        );
    }

    #[test]
    fn a_line_without_an_end_stays_small() {
        let mut greeting = Greeting::default();
        // Miri is slow.
        let reads = if cfg!(miri) { 20 } else { 1000 };
        for _ in 0..reads {
            assert!(greeting.read(&[b'x'; 1024]));
        }
        assert!(greeting.line.len() <= Greeting::LONGEST_LINE);
    }
}
