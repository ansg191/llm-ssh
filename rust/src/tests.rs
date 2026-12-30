//! Tests of the session layer against an SSH server in the same process.
#![expect(
    clippy::unwrap_used,
    reason = "clippy.toml allows it in tests, but clippy misses `all(test, not(miri))`"
)]

use std::borrow::Cow;
use std::pin::Pin;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll};
use std::time::{Duration, Instant};
use std::{future, mem};

use bytes::Bytes;
use russh::keys::{Algorithm, EcdsaCurve, HashAlg, PrivateKey};
use russh::server::{self, Auth, ChannelOpenHandle, VerifiedPublicKey};
use russh::{
    Channel as ServerChannel, ChannelId, ChannelOpenFailure, Disconnect, MethodKind, MethodSet,
    Preferred, Sig, SshId, cipher, compression, kex, mac,
};
use tokio::io::{self, AsyncRead, AsyncWrite, DuplexStream, ReadBuf, ReadHalf, WriteHalf};
use tokio::sync::{mpsc, watch};
use tokio::time;

use crate::agents::tests::Programs;
use crate::error::{Error, TernErrorCode};
use crate::keys::{SigningKey, TernKeyKind};
use crate::ssh::{Channel, Connection, HostKey, Login, Output};
use crate::tmux::tests::FakeTmux;

// MARK: Server

#[derive(Debug, thiserror::Error)]
pub(crate) enum ServerError {
    #[error(transparent)]
    Russh(#[from] russh::Error),
    #[error("the server gave up")]
    GaveUp,
}

#[derive(Clone, Copy, Default, PartialEq)]
enum SignIn {
    #[default]
    Accept,
    Reject,
    /// Only passwords, please.
    PasswordOnly,
    /// The key is right, and now something else as well.
    Partial,
    /// Ends the session instead of answering.
    HangUp,
}

#[derive(Default)]
pub(crate) struct Log(Mutex<Vec<String>>);

impl Log {
    pub(crate) fn push(&self, line: String) {
        self.0.lock().unwrap().push(line);
    }

    pub(crate) fn lines(&self) -> Vec<String> {
        self.0.lock().unwrap().clone()
    }

    pub(crate) async fn wait_for(&self, line: &str) {
        for _ in 0..500 {
            if self.lines().iter().any(|l| l == line) {
                return;
            }
            time::sleep(Duration::from_millis(10)).await;
        }
        panic!("no {line:?} in {:?}", self.lines());
    }
}

#[derive(Clone, Default)]
pub(crate) struct Server {
    sign_in: SignIn,
    refuse_channels: bool,
    refuse_terminals: bool,
    refuse_shells: bool,
    /// How many more channels to refuse.
    pub(crate) refusals: Arc<AtomicUsize>,
    pub(crate) tmux: Arc<FakeTmux>,
    /// Runs commands for real, if there is one.
    pub(crate) programs: Option<Programs>,
    log: Arc<Log>,
}

impl server::Handler for Server {
    type Error = ServerError;

    async fn auth_publickey(
        &mut self,
        user: &str,
        key: VerifiedPublicKey<'_>,
    ) -> Result<Auth, ServerError> {
        self.log.push(format!("auth {user} {}", key.algorithm));
        let reject = |methods: &[MethodKind], partial_success| Auth::Reject {
            proceed_with_methods: Some(MethodSet::from(methods)),
            partial_success,
        };
        Ok(match self.sign_in {
            SignIn::Accept => Auth::Accept,
            SignIn::Reject => reject(
                &[MethodKind::PublicKey, MethodKind::Password],
                /* partial_success */ false,
            ),
            SignIn::PasswordOnly => {
                reject(&[MethodKind::Password], /* partial_success */ false)
            }
            SignIn::Partial => reject(
                &[MethodKind::KeyboardInteractive],
                /* partial_success */ true,
            ),
            SignIn::HangUp => return Err(ServerError::GaveUp),
        })
    }

    async fn channel_open_session(
        &mut self,
        _channel: ServerChannel<server::Msg>,
        reply: ChannelOpenHandle,
        _session: &mut server::Session,
    ) -> Result<(), ServerError> {
        let refusals = &self.refusals;
        let is_refused =
            refusals.try_update(Ordering::SeqCst, Ordering::SeqCst, |n| n.checked_sub(1));
        if self.refuse_channels || is_refused.is_ok() {
            reply.reject(ChannelOpenFailure::ResourceShortage).await;
        } else {
            reply.accept().await;
        }
        Ok(())
    }

    async fn pty_request(
        &mut self,
        channel: ChannelId,
        term: &str,
        columns: u32,
        rows: u32,
        _width: u32,
        _height: u32,
        _modes: &[(russh::Pty, u32)],
        session: &mut server::Session,
    ) -> Result<(), ServerError> {
        self.log.push(format!("pty {term} {columns}x{rows}"));
        if self.refuse_terminals {
            session.channel_failure(channel)?;
        } else {
            session.channel_success(channel)?;
        }
        Ok(())
    }

    async fn env_request(
        &mut self,
        _channel: ChannelId,
        name: &str,
        value: &str,
        _session: &mut server::Session,
    ) -> Result<(), ServerError> {
        self.log.push(format!("env {name}={value}"));
        Ok(())
    }

    async fn shell_request(
        &mut self,
        channel: ChannelId,
        session: &mut server::Session,
    ) -> Result<(), ServerError> {
        if self.refuse_shells {
            session.channel_failure(channel)?;
        } else {
            session.channel_success(channel)?;
            session.data(channel, &b"$ "[..])?;
        }
        Ok(())
    }

    async fn window_change_request(
        &mut self,
        _channel: ChannelId,
        columns: u32,
        rows: u32,
        _width: u32,
        _height: u32,
        _session: &mut server::Session,
    ) -> Result<(), ServerError> {
        self.log.push(format!("resize {columns}x{rows}"));
        Ok(())
    }

    async fn exec_request(
        &mut self,
        channel: ChannelId,
        command: &[u8],
        session: &mut server::Session,
    ) -> Result<(), ServerError> {
        let command = String::from_utf8_lossy(command).into_owned();
        self.log.push(format!("exec {command}"));
        let (name, argument) = command.split_once(' ').unwrap_or((&command, ""));
        match name {
            "refuse" => {
                session.channel_failure(channel)?;
                return Ok(());
            }
            // Not a word.
            "ignore" => return Ok(()),
            // Output, and never an answer to the request.
            "babble" => {
                let size: usize = argument.parse().unwrap();
                session.data(channel, vec![b'x'; size])?;
                return Ok(());
            }
            // Output before the answer.
            "eager" => session.data(channel, &b"early "[..])?,
            _ => {}
        }
        if self.tmux.is_deaf.load(Ordering::SeqCst) {
            return Ok(());
        }
        session.channel_success(channel)?;
        if let Some(programs) = &self.programs {
            programs.run(channel, &command, session.handle());
            return Ok(());
        }
        if self.tmux.run(channel, &command, &self.log, session)? {
            return Ok(());
        }
        match name {
            "full" | "eager" => {
                session.data(channel, &b"out"[..])?;
                session.extended_data(channel, 1, &b"err"[..])?;
                session.exit_status_request(channel, 7)?;
                session.eof(channel)?;
                session.close(channel)?;
            }
            "killed" => {
                session.exit_signal_request(
                    channel,
                    Sig::KILL,
                    /* core_dumped */ false,
                    "",
                    "",
                )?;
                session.eof(channel)?;
                session.close(channel)?;
            }
            // Output ends first, the exit status comes later, and the channel is never closed.
            "early-end" => {
                session.data(channel, &b"bye"[..])?;
                session.eof(channel)?;
                let handle = session.handle();
                tokio::spawn(async move {
                    time::sleep(Duration::from_millis(100)).await;
                    let _ = handle.exit_status_request(channel, 3).await;
                });
            }
            "flood" => {
                let size: usize = argument.parse().unwrap();
                session.data(channel, vec![b'x'; size])?;
                session.exit_status_request(channel, 0)?;
                session.eof(channel)?;
            }
            "hang-up" => {
                session.disconnect(Disconnect::ByApplication, "Closing\r\nfor lunch", "")?;
            }
            "crash" => return Err(ServerError::GaveUp),
            // "wait": runs until the channel closes.
            _ => {}
        }
        Ok(())
    }

    async fn data(
        &mut self,
        channel: ChannelId,
        data: &[u8],
        session: &mut server::Session,
    ) -> Result<(), ServerError> {
        if let Some(programs) = &self.programs {
            programs.receive(channel, data);
            return Ok(());
        }
        if self.tmux.receive(channel, data, &self.log, session)? {
            return Ok(());
        }
        self.log.push(format!("data {}", data.len()));
        if data.starts_with(b"echo ") {
            session.data(channel, data[5..].to_vec())?;
        }
        Ok(())
    }

    async fn channel_eof(
        &mut self,
        channel: ChannelId,
        _session: &mut server::Session,
    ) -> Result<(), ServerError> {
        if let Some(programs) = &self.programs {
            programs.close(channel);
        }
        self.log.push("eof".to_owned());
        Ok(())
    }

    async fn channel_close(
        &mut self,
        channel: ChannelId,
        _session: &mut server::Session,
    ) -> Result<(), ServerError> {
        if let Some(programs) = &self.programs {
            programs.close(channel);
        }
        self.log.push("close".to_owned());
        Ok(())
    }
}

fn host_key(algorithm: Algorithm) -> PrivateKey {
    PrivateKey::random(&mut rand::rng(), algorithm).unwrap()
}

pub(crate) fn server_config() -> server::Config {
    let mut config = server::Config::default();
    config.preferred = Preferred {
        kex: Cow::Borrowed(&[
            kex::MLKEM1024NISTP384_SHA384,
            kex::MLKEM768X25519_SHA256,
            kex::CURVE25519,
            kex::ECDH_SHA2_NISTP256,
            kex::ECDH_SHA2_NISTP384,
            kex::ECDH_SHA2_NISTP521,
            kex::EXTENSION_SUPPORT_AS_SERVER,
            kex::EXTENSION_OPENSSH_STRICT_KEX_AS_SERVER,
        ]),
        cipher: Cow::Borrowed(&[
            cipher::CHACHA20_POLY1305,
            cipher::AES_128_GCM,
            cipher::AES_256_GCM,
        ]),
        mac: Cow::Borrowed(&[mac::HMAC_SHA256_ETM]),
        compression: Cow::Borrowed(&[compression::NONE]),
        ..Preferred::DEFAULT
    };
    config.auth_rejection_time = Duration::ZERO;
    config.auth_rejection_time_initial = Some(Duration::ZERO);
    config.inactivity_timeout = None;
    config.keys = vec![host_key(Algorithm::Ed25519)];
    config
}

pub(crate) fn serve(config: server::Config, server: Server, stream: DuplexStream) {
    let log = server.log.clone();
    tokio::spawn(async move {
        if let Ok((_handle, session)) = server::start_stream(Arc::new(config), stream, server).await
        {
            let _ = session.await;
        }
        log.push("ended".to_owned());
    });
}

// MARK: Link

#[derive(Clone, Copy, PartialEq)]
pub(crate) enum Link {
    Up,
    /// Nothing gets through any more, and nobody is told: the phone lost its signal.
    Frozen,
    /// Both ends see the stream end.
    Cut,
}

/// A stream for each side, and a way to break what's between them.
fn link() -> (DuplexStream, DuplexStream, Arc<watch::Sender<Link>>) {
    let (client, near) = io::duplex(64 * 1024);
    let (far, server) = io::duplex(64 * 1024);
    let state = Arc::new(watch::Sender::new(Link::Up));
    let (near_read, near_write) = io::split(near);
    let (far_read, far_write) = io::split(far);
    tokio::spawn(carry(near_read, far_write, state.subscribe()));
    tokio::spawn(carry(far_read, near_write, state.subscribe()));
    (client, server, state)
}

async fn carry(
    mut from: ReadHalf<DuplexStream>,
    mut to: WriteHalf<DuplexStream>,
    mut link: watch::Receiver<Link>,
) {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let mut buffer = vec![0; 16 * 1024];
    loop {
        if link.wait_for(|state| *state != Link::Frozen).await.is_err()
            || *link.borrow() == Link::Cut
        {
            break;
        }
        tokio::select! {
            read = from.read(&mut buffer) => match read {
                Ok(n) if n > 0 => {
                    if to.write_all(&buffer[..n]).await.is_err() {
                        break;
                    }
                }
                _ => break,
            },
            _ = async { link.wait_for(|state| *state != Link::Up).await.map(drop) } => {}
        }
    }
    let _ = to.shutdown().await;
}

/// A phone's link: every byte takes `delay` to arrive, and at most `rate` bytes a second get
/// through towards the phone.
pub(crate) fn slow_link(delay: Duration, rate: usize) -> (DuplexStream, DuplexStream) {
    async fn carry(
        mut from: ReadHalf<DuplexStream>,
        mut to: WriteHalf<DuplexStream>,
        delay: Duration,
        rate: usize,
    ) {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        let (sender, mut queue) = mpsc::channel::<(time::Instant, Vec<u8>)>(4096);
        tokio::spawn(async move {
            while let Some((due, bytes)) = queue.recv().await {
                time::sleep_until(due).await;
                if to.write_all(&bytes).await.is_err() {
                    break;
                }
            }
            let _ = to.shutdown().await;
        });
        let mut buffer = vec![0; 16 * 1024];
        while let Ok(n @ 1..) = from.read(&mut buffer).await {
            time::sleep(Duration::from_secs_f64(n as f64 / rate as f64)).await;
            let due = time::Instant::now() + delay;
            if sender.send((due, buffer[..n].to_vec())).await.is_err() {
                break;
            }
        }
    }
    let (client, near) = io::duplex(64 * 1024);
    let (far, server) = io::duplex(64 * 1024);
    let (near_read, near_write) = io::split(near);
    let (far_read, far_write) = io::split(far);
    tokio::spawn(carry(near_read, far_write, delay, usize::MAX));
    tokio::spawn(carry(far_read, near_write, delay, rate));
    (client, server)
}

// MARK: Client

pub(crate) fn p384() -> SigningKey {
    SigningKey::generate(TernKeyKind::EcdsaP384, 0).unwrap()
}

pub(crate) fn login(key: SigningKey) -> Login {
    Login {
        username: "me".into(),
        key: Arc::new(key),
        greeting_time: Duration::from_secs(10),
    }
}

/// Any host key check.
type HostKeyCheck =
    Box<dyn Fn(HostKey) -> Pin<Box<dyn Future<Output = bool> + Send>> + Send + Sync>;

pub(crate) fn trusting() -> HostKeyCheck {
    Box::new(|_| Box::pin(async { true }))
}

pub(crate) struct Setup {
    config: server::Config,
    pub(crate) server: Server,
    key: SigningKey,
    check: HostKeyCheck,
}

impl Default for Setup {
    fn default() -> Self {
        Self {
            config: server_config(),
            server: Server::default(),
            key: p384(),
            check: trusting(),
        }
    }
}

pub(crate) struct Live {
    pub(crate) connection: Connection,
    pub(crate) log: Arc<Log>,
    pub(crate) link: Arc<watch::Sender<Link>>,
    socket_closes: Arc<AtomicUsize>,
}

impl Setup {
    pub(crate) async fn connect(self) -> Result<Live, Error> {
        let (client, server, link) = link();
        let log = self.server.log.clone();
        serve(self.config, self.server, server);
        let socket_closes = Arc::new(AtomicUsize::new(0));
        let close_socket = {
            let (link, closes) = (link.clone(), socket_closes.clone());
            move || {
                closes.fetch_add(1, Ordering::SeqCst);
                link.send_replace(Link::Cut);
            }
        };
        let connection =
            Connection::open(client, close_socket, login(self.key), self.check).await?;
        Ok(Live {
            connection,
            log,
            link,
            socket_closes,
        })
    }

    async fn error(self) -> Error {
        match self.connect().await {
            Ok(_) => panic!("connected"),
            Err(e) => e,
        }
    }
}

async fn live() -> Live {
    Setup::default().connect().await.unwrap()
}

/// Everything a channel says until it closes.
#[derive(Debug, PartialEq, Eq)]
struct Transcript {
    output: Vec<u8>,
    exit_status: Option<u32>,
    connection_lost: bool,
}

/// Reads a channel until it closes.
async fn read_all(channel: &Channel) -> Transcript {
    let mut output = Vec::new();
    loop {
        match channel.read().await {
            Output::Bytes(bytes) => output.extend_from_slice(&bytes),
            Output::Closed {
                exit_status,
                connection_lost,
            } => {
                return Transcript {
                    output,
                    exit_status,
                    connection_lost,
                };
            }
        }
    }
}

pub(crate) async fn within<T>(limit: Duration, what: impl Future<Output = T>) -> T {
    time::timeout(limit, what).await.expect("too slow")
}

pub(crate) const SOON: Duration = Duration::from_secs(5);

// MARK: Handshake

#[tokio::test]
async fn prefers_the_post_quantum_exchange() {
    let live = live().await;
    assert_eq!(live.connection.key_exchange(), "mlkem1024nistp384-sha384");
    assert!(live.connection.banner().starts_with("SSH-2.0-russh"));
    assert!(live.connection.is_active());
    live.log.wait_for("auth me ecdsa-sha2-nistp384").await;
}

#[tokio::test]
async fn takes_every_exchange_it_offers() {
    for name in [
        kex::MLKEM1024NISTP384_SHA384,
        kex::MLKEM768X25519_SHA256,
        kex::ECDH_SHA2_NISTP384,
        kex::ECDH_SHA2_NISTP521,
    ] {
        let mut setup = Setup::default();
        setup.config.preferred.kex = Cow::Owned(vec![name]);
        let live = setup.connect().await.unwrap();
        assert_eq!(live.connection.key_exchange(), name.as_ref());
    }
}

#[tokio::test]
async fn refuses_256_bit_exchanges_by_name() {
    let mut setup = Setup::default();
    setup.config.preferred.kex = Cow::Borrowed(&[kex::CURVE25519, kex::ECDH_SHA2_NISTP256]);
    assert_eq!(
        setup.error().await,
        Error::new(TernErrorCode::WeakKeyExchange, "ecdh-sha2-nistp256")
    );
}

#[tokio::test]
async fn takes_every_cipher_it_offers_and_no_other() {
    for name in [
        cipher::AES_256_GCM,
        cipher::AES_128_GCM,
        cipher::CHACHA20_POLY1305,
    ] {
        let mut setup = Setup::default();
        setup.config.preferred.cipher = Cow::Owned(vec![name]);
        let live = setup.connect().await.unwrap();
        let channel = live.connection.exec(b"full".to_vec()).await.unwrap();
        assert_eq!(read_all(&channel).await.output, b"outerr");
    }
}

#[tokio::test]
async fn host_keys_arrive_in_openssh_form() {
    for (algorithm, name) in [
        (Algorithm::Ed25519, "ssh-ed25519"),
        (
            Algorithm::Ecdsa {
                curve: EcdsaCurve::NistP256,
            },
            "ecdsa-sha2-nistp256",
        ),
        (
            Algorithm::Ecdsa {
                curve: EcdsaCurve::NistP384,
            },
            "ecdsa-sha2-nistp384",
        ),
        (
            Algorithm::Ecdsa {
                curve: EcdsaCurve::NistP521,
            },
            "ecdsa-sha2-nistp521",
        ),
        (
            Algorithm::Rsa {
                hash: Some(HashAlg::Sha256),
            },
            "ssh-rsa",
        ),
    ] {
        let key = host_key(algorithm);
        let expected = HostKey {
            algorithm: name.into(),
            blob: key.public_key().to_bytes().unwrap(),
        };
        let seen = Arc::new(Mutex::new(None));
        let mut setup = Setup::default();
        setup.config.keys = vec![key];
        let sink = seen.clone();
        setup.check = Box::new(move |key| {
            *sink.lock().unwrap() = Some(key);
            Box::pin(async { true })
        });
        setup.connect().await.unwrap();
        assert_eq!(seen.lock().unwrap().take(), Some(expected));
    }
}

/// With several host keys, the server shows the one that people already trust.
#[tokio::test]
async fn asks_for_ed25519_first() {
    let mut setup = Setup::default();
    setup.config.keys = vec![
        host_key(Algorithm::Ecdsa {
            curve: EcdsaCurve::NistP256,
        }),
        host_key(Algorithm::Ecdsa {
            curve: EcdsaCurve::NistP384,
        }),
        host_key(Algorithm::Ed25519),
    ];
    setup.check = Box::new(|key| Box::pin(async move { key.algorithm == "ssh-ed25519" }));
    setup.connect().await.unwrap();
}

#[tokio::test]
async fn a_rejected_host_key_ends_it_before_signing_in() {
    let mut setup = Setup::default();
    let log = setup.server.log.clone();
    setup.check = Box::new(|_| Box::pin(async { false }));
    assert_eq!(setup.error().await, TernErrorCode::HostKeyRejected.into());
    log.wait_for("ended").await;
    assert_eq!(log.lines(), ["ended"]);
}

/// Someone reading a fingerprint takes longer than a server gets for its greeting.
#[tokio::test]
async fn the_host_key_check_is_not_timed() {
    let (client, server, _link) = link();
    serve(server_config(), Server::default(), server);
    let mut login = login(p384());
    login.greeting_time = Duration::from_millis(400);
    let check: HostKeyCheck = Box::new(|_| {
        Box::pin(async {
            time::sleep(Duration::from_millis(900)).await;
            true
        })
    });
    Connection::open(client, || {}, login, check).await.unwrap();
}

/// What a server does after its first words.
#[derive(Debug, Clone, Copy)]
enum Then {
    HangUp,
    KeepSilent,
}

/// Feeds the client these bytes and nothing else.
async fn greeted_with(bytes: &[u8], then: Then) -> Error {
    use tokio::io::AsyncWriteExt;

    let (client, mut server) = io::duplex(64 * 1024);
    server.write_all(bytes).await.unwrap();
    let server = match then {
        Then::HangUp => {
            server.shutdown().await.unwrap();
            None
        }
        Then::KeepSilent => Some(server),
    };
    let mut login = login(p384());
    login.greeting_time = Duration::from_millis(300);
    let result = Connection::open(client, || {}, login, trusting()).await;
    drop(server);
    result.expect_err("connected")
}

#[tokio::test]
async fn servers_that_do_not_speak_ssh_2() {
    assert_eq!(
        greeted_with(b"SSH-1.5-Ancient\r\n", Then::KeepSilent).await,
        Error::new(TernErrorCode::UnsupportedProtocol, "SSH-1.5-Ancient")
    );
    assert_eq!(
        greeted_with(b"HTTP/1.1 400 Bad Request\r\n\r\n", Then::HangUp).await,
        TernErrorCode::MalformedServerHello.into()
    );
    let chatter = b"hello\n".repeat(100);
    assert_eq!(
        greeted_with(&chatter, Then::KeepSilent).await,
        TernErrorCode::MalformedServerHello.into()
    );
    assert_eq!(
        greeted_with(b"220 mail.example.com ESMTP\r\n", Then::KeepSilent).await,
        TernErrorCode::MalformedServerHello.into(),
        "a mail server greets, then waits for the client"
    );
    assert_eq!(
        greeted_with(b"", Then::KeepSilent).await,
        TernErrorCode::ServerSilent.into()
    );
    assert_eq!(
        greeted_with(b"", Then::HangUp).await,
        TernErrorCode::ConnectionClosed.into()
    );
    for refusal in ["Not allowed at this time", "Exceeded MaxStartups"] {
        for then in [Then::HangUp, Then::KeepSilent] {
            assert_eq!(
                greeted_with(format!("{refusal}\r\n").as_bytes(), then).await,
                Error::new(TernErrorCode::ServerDisconnected, refusal),
                "OpenSSH turns an address away in plain text, before its greeting: {then:?}"
            );
        }
    }
    assert_eq!(
        greeted_with(b"SSH-2.0-Slow\r\n", Then::KeepSilent).await,
        TernErrorCode::ServerSilent.into(),
        "a greeting, then nothing"
    );
    let mut junk = b"SSH-2.0-Junk\r\n".to_vec();
    junk.extend([0xff; 64]);
    assert_eq!(
        greeted_with(&junk, Then::KeepSilent).await.code,
        TernErrorCode::Protocol
    );
}

/// A server that says one thing and resets the connection, as Linux does when what the client sent
/// was never read.
struct ThenReset(&'static [u8]);

impl AsyncRead for ThenReset {
    fn poll_read(
        mut self: Pin<&mut Self>,
        _: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        if self.0.is_empty() {
            return Poll::Ready(Err(io::ErrorKind::ConnectionReset.into()));
        }
        buf.put_slice(mem::take(&mut self.0));
        Poll::Ready(Ok(()))
    }
}

impl AsyncWrite for ThenReset {
    fn poll_write(
        self: Pin<&mut Self>,
        _: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        Poll::Ready(Ok(buf.len()))
    }

    fn poll_flush(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<io::Result<()>> {
        Poll::Ready(Ok(()))
    }

    fn poll_shutdown(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<io::Result<()>> {
        Poll::Ready(Ok(()))
    }
}

#[tokio::test]
async fn a_refusal_survives_a_reset() {
    let error = async |says| {
        Connection::open(ThenReset(says), || {}, login(p384()), trusting())
            .await
            .expect_err("connected")
    };
    assert_eq!(
        error(b"Not allowed at this time\r\n").await,
        Error::new(
            TernErrorCode::ServerDisconnected,
            "Not allowed at this time"
        )
    );
    assert_eq!(
        error(b"hello\r\n").await,
        TernErrorCode::TransportFailed.into(),
        "the network failed, whatever this server speaks"
    );
}

#[tokio::test]
async fn the_servers_greeting_is_safe_to_show() {
    let mut setup = Setup::default();
    setup.config.server_id = SshId::Standard("SSH-2.0-x\u{202e}y\u{2028}z\u{1b}[31m".into());
    let live = setup.connect().await.unwrap();
    assert_eq!(live.connection.banner(), "SSH-2.0-x y z [31m");
}

/// Giving up at any point must end russh's session too, not only the wait for it.
#[tokio::test]
async fn giving_up_on_a_connect_leaves_nothing_behind() {
    use tokio::io::AsyncWriteExt;

    // The session owns the host key check, so this token lives as long as the session does.
    let token = Arc::new(());
    let gone = async |token: &Arc<()>| {
        for _ in 0..200 {
            if Arc::strong_count(token) == 1 {
                return;
            }
            time::sleep(Duration::from_millis(10)).await;
        }
        panic!("the session is still there");
    };
    let limit = Duration::from_millis(300);

    // While a person looks at the host key.
    let mut setup = Setup::default();
    let log = setup.server.log.clone();
    let held = token.clone();
    setup.check = Box::new(move |_| {
        let _ = &held;
        Box::pin(future::pending())
    });
    assert!(time::timeout(limit, setup.connect()).await.is_err());
    gone(&token).await;
    log.wait_for("ended").await;

    // While Face ID waits for a face.
    let mut setup = Setup {
        key: SigningKey::try_new_external(&mldsa_blob("ssh-mldsa-65", &[7; 1952]), |_| {
            future::pending()
        })
        .unwrap(),
        ..Setup::default()
    };
    let log = setup.server.log.clone();
    let held = token.clone();
    setup.check = Box::new(move |_| {
        let _ = &held;
        Box::pin(async { true })
    });
    assert!(time::timeout(limit, setup.connect()).await.is_err());
    gone(&token).await;
    log.wait_for("ended").await;

    // While the server says hello and nothing more.
    let (client, mut server, link) = link();
    server.write_all(b"SSH-2.0-Slow\r\n").await.unwrap();
    let held = token.clone();
    let check: HostKeyCheck = Box::new(move |_| {
        let _ = &held;
        Box::pin(async { true })
    });
    let close = move || {
        link.send_replace(Link::Cut);
    };
    let connecting = Connection::open(client, close, login(p384()), check);
    assert!(time::timeout(limit, connecting).await.is_err());
    gone(&token).await;
}

// MARK: Signing in

#[tokio::test]
async fn sign_in_failures_are_told_apart() {
    for (sign_in, code) in [
        (SignIn::Reject, TernErrorCode::AuthenticationFailed),
        (SignIn::PasswordOnly, TernErrorCode::PublicKeyNotAccepted),
        (SignIn::Partial, TernErrorCode::MoreAuthenticationNeeded),
        (SignIn::HangUp, TernErrorCode::ConnectionClosed),
    ] {
        let mut setup = Setup::default();
        setup.server.sign_in = sign_in;
        assert_eq!(setup.error().await, code.into());
    }
}

#[tokio::test]
async fn signs_in_with_every_software_key() {
    for (kind, bits, algorithm) in [
        (TernKeyKind::EcdsaP384, 0, "ecdsa-sha2-nistp384"),
        (TernKeyKind::EcdsaP521, 0, "ecdsa-sha2-nistp521"),
        (TernKeyKind::Rsa, 3072, "rsa-sha2-512"),
    ] {
        let setup = Setup {
            key: SigningKey::generate(kind, bits).unwrap(),
            ..Setup::default()
        };
        let live = setup.connect().await.unwrap();
        live.log.wait_for(&format!("auth me {algorithm}")).await;
    }
}

fn mldsa_blob(name: &str, public_key: &[u8]) -> Vec<u8> {
    let mut blob = Vec::new();
    for part in [name.as_bytes(), public_key] {
        blob.extend((part.len() as u32).to_be_bytes());
        blob.extend(part);
    }
    blob
}

/// An ML-DSA key signs outside this crate, as the Secure Enclave does.
#[tokio::test]
async fn signs_in_with_an_external_key() {
    use aws_lc_rs::signature::{KeyPair as _, ML_DSA_65_SIGNING, ML_DSA_87_SIGNING, PqdsaKeyPair};
    for (algorithm, name) in [
        (&ML_DSA_65_SIGNING, "ssh-mldsa-65"),
        (&ML_DSA_87_SIGNING, "ssh-mldsa-87"),
    ] {
        let pair = Arc::new(PqdsaKeyPair::generate(algorithm).unwrap());
        let blob = mldsa_blob(name, pair.public_key().as_ref());
        let sign = move |message: Vec<u8>| {
            let pair = pair.clone();
            async move {
                let mut signature = vec![0; pair.algorithm().signature_len()];
                pair.sign(&message, &mut signature).ok()?;
                Some(signature)
            }
        };
        let setup = Setup {
            key: SigningKey::try_new_external(&blob, sign).unwrap(),
            ..Setup::default()
        };
        let live = setup.connect().await.unwrap();
        live.log.wait_for(&format!("auth me {name}")).await;
    }
}

#[tokio::test]
async fn a_cancelled_signature_is_not_a_rejected_key() {
    let blob = mldsa_blob("ssh-mldsa-65", &[7; 1952]);
    let setup = Setup {
        key: SigningKey::try_new_external(&blob, |_| async { None }).unwrap(),
        ..Setup::default()
    };
    assert_eq!(setup.error().await, TernErrorCode::SigningFailed.into());
}

// MARK: Channels

#[tokio::test]
async fn exec_collects_output_and_status() {
    let live = live().await;
    let channel = live.connection.exec(b"full".to_vec()).await.unwrap();
    assert_eq!(
        read_all(&channel).await,
        Transcript {
            output: b"outerr".to_vec(),
            exit_status: Some(7),
            connection_lost: false
        }
    );
    assert!(!channel.is_active());
    assert!(live.connection.is_active());
    // stdin ends at once, so commands that read it don't wait.
    let waiting = live.connection.exec(b"wait".to_vec()).await.unwrap();
    live.log.wait_for("eof").await;
    drop(waiting);
}

/// This is how Tern talks to tmux: over plain pipes, for as long as the tab is open.
#[tokio::test]
async fn exec_with_input_keeps_stdin_open() {
    let live = live().await;
    let command = b"wait for input".to_vec();
    let channel = live.connection.exec_with_input(command).await.unwrap();
    for word in ["one", "two"] {
        channel.write(Bytes::from(format!("echo {word}")));
        assert_eq!(channel.read().await, Output::Bytes(Bytes::from(word)));
    }
    let log = live.log.lines();
    assert!(!log.contains(&"eof".into()), "{log:?}");
    assert!(!log.iter().any(|line| line.starts_with("pty")), "{log:?}");
    let position = |line: &str| log.iter().position(|l| l == line);
    assert!(
        position("env LANG=en_US.UTF-8").unwrap() < position("exec wait for input").unwrap(),
        "the language has to be there before the command starts: {log:?}"
    );

    channel.close();
    live.log.wait_for("close").await;
    assert!(live.connection.is_active());

    let refused = live.connection.exec_with_input(b"refuse".to_vec()).await;
    assert_eq!(refused.err().unwrap(), TernErrorCode::ExecRefused.into());
}

#[tokio::test]
async fn exit_status_after_the_output_ended() {
    let live = live().await;
    let channel = live.connection.exec(b"early-end".to_vec()).await.unwrap();
    // The server never closes this channel; it's done once the output and the program are.
    let read = within(SOON, read_all(&channel)).await;
    assert_eq!(
        read,
        Transcript {
            output: b"bye".to_vec(),
            exit_status: Some(3),
            connection_lost: false
        }
    );
}

#[tokio::test]
async fn a_killed_command_has_no_status() {
    let live = live().await;
    let channel = live.connection.exec(b"killed".to_vec()).await.unwrap();
    assert_eq!(
        read_all(&channel).await,
        Transcript {
            output: Vec::new(),
            exit_status: None,
            connection_lost: false
        }
    );
}

#[tokio::test]
async fn refusals_are_told_apart() {
    let refusing = |change: fn(&mut Server)| async move {
        let mut setup = Setup::default();
        change(&mut setup.server);
        setup.connect().await.unwrap()
    };
    let live = refusing(|s| s.refuse_channels = true).await;
    let error = live.connection.exec(b"full".to_vec()).await.err().unwrap();
    assert_eq!(error.code, TernErrorCode::ChannelRefused);

    let live = refusing(|s| s.refuse_terminals = true).await;
    let error = live.connection.open_shell(80, 24).await.err().unwrap();
    assert_eq!(error, TernErrorCode::PtyRefused.into());

    let live = refusing(|s| s.refuse_shells = true).await;
    let error = live.connection.open_shell(80, 24).await.err().unwrap();
    assert_eq!(error, TernErrorCode::ShellRefused.into());

    let live = refusing(|_| {}).await;
    let error = live
        .connection
        .exec(b"refuse".to_vec())
        .await
        .err()
        .unwrap();
    assert_eq!(error, TernErrorCode::ExecRefused.into());
    assert!(
        live.connection.is_active(),
        "a refusal costs the channel, not the connection"
    );
    let channel = live.connection.exec(b"full".to_vec()).await.unwrap();
    assert_eq!(read_all(&channel).await.exit_status, Some(7));
}

/// The server hears of them in the order of the calls, whichever future is polled first. This one
/// refuses the first two, and a real one those over its limit.
#[tokio::test]
async fn channels_open_in_the_order_of_the_calls() {
    let setup = Setup::default();
    setup.server.refusals.store(2, Ordering::SeqCst);
    let live = setup.connect().await.unwrap();
    let first = live.connection.open_shell(80, 24);
    let second = live.connection.exec(b"wait".to_vec());
    let third = live.connection.open_shell(80, 24);
    assert!(
        within(SOON, third).await.is_ok(),
        "the last one was refused"
    );
    let error = within(SOON, second).await.err().unwrap();
    assert_eq!(error.code, TernErrorCode::ChannelRefused);
    let error = within(SOON, first).await.err().unwrap();
    assert_eq!(error.code, TernErrorCode::ChannelRefused);
}

/// Output may come before the answer to the request, but only so much of it.
#[tokio::test]
async fn output_before_the_answer() {
    let live = live().await;
    let channel = live.connection.exec(b"eager".to_vec()).await.unwrap();
    assert_eq!(read_all(&channel).await.output, b"early outerr");

    let babble = live.connection.exec(b"babble 4000000".to_vec());
    let error = within(SOON, babble).await.err().unwrap();
    assert_eq!(error, TernErrorCode::ExecRefused.into());
    live.log.wait_for("close").await;
    assert!(live.connection.ping(SOON).await);
}

#[tokio::test]
async fn a_shell_echoes_resizes_and_closes() {
    let live = live().await;
    let shell = live.connection.open_shell(100, 30).await.unwrap();
    assert_eq!(shell.read().await, Output::Bytes(Bytes::from("$ ")));
    shell.write(Bytes::from("echo hi"));
    assert_eq!(shell.read().await, Output::Bytes(Bytes::from("hi")));
    shell.resize(120, 40);
    live.log.wait_for("resize 120x40").await;
    let log = live.log.lines();
    assert!(log.contains(&"pty xterm-256color 100x30".into()));
    assert!(log.contains(&"env LANG=en_US.UTF-8".into()));
    assert!(log.contains(&"env COLORTERM=truecolor".into()));

    assert!(shell.is_active());
    shell.write(Bytes::from("last words"));
    shell.close();
    assert!(!shell.is_active());
    let closed = within(SOON, shell.read()).await;
    assert_eq!(
        closed,
        Output::Closed {
            exit_status: None,
            connection_lost: false
        }
    );
    // What was typed before the close still arrives.
    live.log.wait_for("data 10").await;
    live.log.wait_for("close").await;
    // Typing into a closed shell is harmless.
    shell.write(Bytes::from("echo nobody"));
    shell.resize(1, 1);
    assert!(live.connection.ping(SOON).await);
}

#[tokio::test]
async fn dropping_a_channel_closes_it() {
    let live = live().await;
    drop(live.connection.exec(b"wait".to_vec()).await.unwrap());
    live.log.wait_for("close").await;
}

/// Cancelling at any point of opening a channel must not leave one behind on the server, and a
/// command that hasn't left yet must not run.
#[tokio::test]
async fn giving_up_on_a_channel_closes_it() {
    let live = live().await;
    let mut opening = Box::pin(live.connection.exec(b"wait".to_vec()));
    assert!(poll_once(&mut opening).await.is_none());
    drop(opening);
    live.log.wait_for("close").await;
    assert!(!live.log.lines().contains(&"exec wait".into()));
    assert!(live.connection.is_active());
}

/// The server is asked for the channel before the first poll.
#[tokio::test]
async fn giving_up_before_the_first_poll_closes_the_channel() {
    let live = live().await;
    drop(live.connection.exec(b"wait".to_vec()));
    live.log.wait_for("close").await;
    assert!(!live.log.lines().contains(&"exec wait".into()));
    assert!(live.connection.is_active());
}

/// A server may never answer the request to run something.
#[tokio::test]
async fn giving_up_on_an_ignored_request_closes_the_channel() {
    let live = live().await;
    let mut opening = Box::pin(live.connection.exec(b"ignore".to_vec()));
    assert!(poll_once(&mut opening).await.is_none());
    live.log.wait_for("exec ignore").await;
    drop(opening);
    live.log.wait_for("close").await;
    assert!(live.connection.is_active());
}

pub(crate) async fn poll_once<F: Future + Unpin>(future: &mut F) -> Option<F::Output> {
    future::poll_fn(|cx| {
        Poll::Ready(match Pin::new(&mut *future).poll(cx) {
            Poll::Ready(value) => Some(value),
            Poll::Pending => None,
        })
    })
    .await
}

/// A terminal that nobody reads must not hold up a command in another channel.
#[tokio::test]
async fn an_unread_channel_does_not_block_the_others() {
    let live = live().await;
    let size = 20 * 1024 * 1024;
    let flood = live
        .connection
        .exec(format!("flood {size}").into_bytes())
        .await
        .unwrap();
    for _ in 0..3 {
        let other = live.connection.exec(b"full".to_vec()).await.unwrap();
        let read = within(SOON, read_all(&other)).await;
        assert_eq!(read.exit_status, Some(7));
    }
    assert!(live.connection.ping(SOON).await);
    let read = within(Duration::from_secs(60), read_all(&flood)).await;
    assert_eq!((read.output.len(), read.exit_status), (size, Some(0)));
}

// MARK: Endings

#[tokio::test]
async fn closing_says_goodbye() {
    let live = live().await;
    let shell = live.connection.open_shell(80, 24).await.unwrap();
    assert_eq!(shell.read().await, Output::Bytes(Bytes::from("$ ")));
    let ended = live.connection.ended();
    live.connection.close();
    assert!(!live.connection.is_active());
    assert!(!shell.is_active());
    assert_eq!(within(SOON, ended).await, None);
    let closed = within(SOON, shell.read()).await;
    assert_eq!(
        closed,
        Output::Closed {
            exit_status: None,
            connection_lost: false
        }
    );
    live.log.wait_for("ended").await;
    let error = live.connection.open_shell(80, 24).await.err().unwrap();
    assert_eq!(error, TernErrorCode::ConnectionClosed.into());
}

#[tokio::test]
async fn dropping_the_connection_closes_it() {
    let Live {
        connection, log, ..
    } = live().await;
    drop(connection);
    log.wait_for("ended").await;
}

#[tokio::test]
async fn a_lost_link_is_reported_as_lost() {
    let live = live().await;
    let shell = live.connection.open_shell(80, 24).await.unwrap();
    assert_eq!(shell.read().await, Output::Bytes(Bytes::from("$ ")));
    live.link.send_replace(Link::Cut);
    assert_eq!(within(SOON, live.connection.ended()).await, None);
    let closed = within(SOON, shell.read()).await;
    assert_eq!(
        closed,
        Output::Closed {
            exit_status: None,
            connection_lost: true
        }
    );
    assert!(!live.connection.is_active());
}

#[tokio::test]
async fn a_server_that_hangs_up_may_say_why() {
    let live = live().await;
    let channel = live.connection.exec(b"hang-up".to_vec()).await.unwrap();
    assert_eq!(
        within(SOON, live.connection.ended()).await,
        Some(Error::new(
            TernErrorCode::ServerDisconnected,
            "Closing  for lunch"
        ))
    );
    assert!(within(SOON, read_all(&channel)).await.connection_lost);
}

#[tokio::test]
async fn a_server_that_crashes_ends_every_wait() {
    let live = live().await;
    let shell = live.connection.open_shell(80, 24).await.unwrap();
    assert_eq!(shell.read().await, Output::Bytes(Bytes::from("$ ")));
    let _ = within(SOON, live.connection.exec(b"crash".to_vec())).await;
    within(SOON, live.connection.ended()).await;
    assert!(within(SOON, read_all(&shell)).await.connection_lost);
}

/// Nothing gets through, not even the goodbye. The socket closes anyway.
#[tokio::test]
async fn closing_over_a_dead_link_does_not_hang() {
    let live = live().await;
    let shell = live.connection.open_shell(80, 24).await.unwrap();
    live.link.send_replace(Link::Frozen);
    // More than the link buffers, so the session is stuck in a write.
    shell.write(Bytes::from(vec![b'x'; 1024 * 1024]));
    time::sleep(Duration::from_millis(50)).await;

    let start = Instant::now();
    assert!(!live.connection.ping(Duration::from_millis(200)).await);
    assert!(start.elapsed() < Duration::from_secs(1));
    live.connection.close();
    within(SOON, live.connection.ended()).await;
    assert_eq!(live.socket_closes.load(Ordering::SeqCst), 1);
    within(SOON, read_all(&shell)).await;
}

/// Input that the server never takes must not outlive the session, even if nobody reads the shell.
#[tokio::test]
async fn stuck_input_ends_with_the_session() {
    // A window that fits through the link, so what blocks is the wait for more of it.
    let mut setup = Setup::default();
    setup.config.window_size = 32 * 1024;
    let live = setup.connect().await.unwrap();
    let shell = live.connection.open_shell(80, 24).await.unwrap();
    live.link.send_replace(Link::Frozen);
    shell.write(Bytes::from(vec![b'x'; 256 * 1024]));
    time::sleep(Duration::from_millis(50)).await;
    live.link.send_replace(Link::Cut);
    within(SOON, live.connection.ended()).await;
    within(SOON, async {
        while shell.has_writer() {
            time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await;
}

/// Input for a program that reads nothing must not fill the memory.
#[tokio::test]
async fn too_much_input_closes_the_channel() {
    const PIECE: usize = 1 << 20;
    let live = live().await;
    let piece = Bytes::from(vec![b'x'; PIECE]);
    let received = || -> usize {
        let lines = live.log.lines().into_iter();
        let counts = lines.filter_map(|line| line.strip_prefix("data ")?.parse::<usize>().ok());
        counts.sum()
    };

    // What the server takes doesn't count, however much it is.
    let shell = live.connection.open_shell(80, 24).await.unwrap();
    for round in 1..=3 {
        for _ in 0..30 {
            shell.write(piece.clone());
        }
        within(Duration::from_secs(60), async {
            while received() < round * 30 * PIECE {
                time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await;
    }
    assert!(shell.is_active());

    live.link.send_replace(Link::Frozen);
    let mut count = 0;
    while shell.is_active() {
        shell.write(piece.clone());
        count += 1;
        assert!(count < 1000);
    }
    assert!(count > 30, "closed after {count}");
    let read = within(SOON, read_all(&shell)).await;
    assert!(!read.connection_lost);
    assert!(live.connection.is_active());
}

#[tokio::test]
async fn ping_needs_a_live_connection() {
    let live = live().await;
    assert!(live.connection.ping(SOON).await);
    live.link.send_replace(Link::Cut);
    within(SOON, live.connection.ended()).await;
    assert!(!live.connection.ping(SOON).await);
}

/// An app that was suspended finds its timers long overdue, before anything that arrived meanwhile.
#[tokio::test(start_paused = true)]
async fn a_ping_outlives_a_suspension() {
    let limit = Duration::from_secs(10);
    let (client, server) = slow_link(Duration::from_millis(100), usize::MAX);
    serve(server_config(), Server::default(), server);
    let connection = Connection::open(client, || {}, login(p384()), trusting())
        .await
        .unwrap();
    let mut ping = Box::pin(connection.ping(limit));
    assert!(poll_once(&mut ping).await.is_none());
    time::advance(Duration::from_secs(300)).await;
    assert!(ping.await);
}

/// Switching to another app while connecting takes nothing off the server's time.
#[tokio::test(start_paused = true)]
async fn a_greeting_outlives_a_suspension() {
    let (client, server) = slow_link(Duration::from_millis(100), usize::MAX);
    serve(server_config(), Server::default(), server);
    let login = login(p384());
    let limit = login.greeting_time;
    let mut opening = Box::pin(Connection::open(client, || {}, login, trusting()));
    assert!(poll_once(&mut opening).await.is_none());
    time::advance(limit * 30).await;
    opening.await.unwrap();
}

/// A suspension only starts the wait over. It doesn't make it endless.
#[tokio::test(start_paused = true)]
async fn a_silent_server_is_given_up_after_a_suspension() {
    let (client, _server) = io::duplex(64 * 1024);
    let login = login(p384());
    let limit = login.greeting_time;
    let mut opening = Box::pin(Connection::open(client, || {}, login, trusting()));
    assert!(poll_once(&mut opening).await.is_none());
    time::advance(limit * 30).await;
    let resumed = time::Instant::now();
    let error = opening.await.expect_err("connected");
    assert_eq!(error, TernErrorCode::ServerSilent.into());
    let waited = resumed.elapsed();
    assert!(waited >= limit && waited < limit * 2, "{waited:?}");
}

/// The answer waits behind output that takes longer than the limit to arrive.
#[tokio::test(start_paused = true)]
async fn a_ping_waits_while_output_arrives() {
    let limit = Duration::from_secs(2);
    let (client, server) = slow_link(Duration::from_millis(100), 25_000);
    serve(server_config(), Server::default(), server);
    let connection = Connection::open(client, || {}, login(p384()), trusting())
        .await
        .unwrap();
    let flood = connection.exec(b"flood 1000000".to_vec()).await.unwrap();
    assert!(matches!(flood.read().await, Output::Bytes(_)));
    let start = time::Instant::now();
    assert!(connection.ping(limit).await);
    assert!(start.elapsed() > limit, "{:?}", start.elapsed());
}

/// What arrived before the link froze doesn't count as an answer.
#[tokio::test(start_paused = true)]
async fn a_ping_over_a_frozen_link_gives_up() {
    let limit = Duration::from_secs(10);
    let live = live().await;
    live.link.send_replace(Link::Frozen);
    let start = time::Instant::now();
    assert!(!live.connection.ping(limit).await);
    assert!(start.elapsed() < limit * 2, "{:?}", start.elapsed());
    assert!(live.connection.is_active());
}

/// New session keys in the middle of a session must go unnoticed.
#[tokio::test]
async fn survives_new_session_keys() {
    let mut setup = Setup::default();
    setup.config.limits.rekey_write_limit = 256 * 1024;
    let live = setup.connect().await.unwrap();
    let size = 3 * 1024 * 1024;
    let flood = live
        .connection
        .exec(format!("flood {size}").into_bytes())
        .await
        .unwrap();
    let read = within(Duration::from_secs(30), read_all(&flood)).await;
    assert_eq!((read.output.len(), read.exit_status), (size, Some(0)));
    assert!(live.connection.ping(SOON).await);
}

// MARK: On a phone

/// Every round trip shows on a cellular link. The clock is simulated, so this counts nothing else.
#[tokio::test(start_paused = true)]
async fn round_trips_to_a_prompt() {
    let round_trip = Duration::from_millis(200);
    let (client, server) = slow_link(round_trip / 2, usize::MAX);
    serve(server_config(), Server::default(), server);
    let start = time::Instant::now();
    let trips = || start.elapsed().as_secs_f64() / round_trip.as_secs_f64();

    let connection = Connection::open(client, || {}, login(p384()), trusting())
        .await
        .unwrap();
    let signed_in = trips();
    assert!(
        signed_in < 5.1,
        "{signed_in} trips to sign in. It takes one each for the greetings and offers, the key \
         exchange, the sign-in service, the key, and the signature"
    );

    let shell = connection.open_shell(80, 24).await.unwrap();
    assert_eq!(shell.read().await, Output::Bytes(Bytes::from("$ ")));
    let prompt = trips() - signed_in;
    assert!(
        prompt < 2.1,
        "{prompt} trips to a prompt. It takes one for the channel, and one for everything else"
    );
}

/// Output that's already on its way when the user presses Ctrl-C has to arrive before anything
/// else.
#[tokio::test(start_paused = true)]
async fn little_output_is_on_its_way_at_once() {
    for (round_trip, rate, lag, use_of_link) in [
        // 5 Mbit/s with little delay, and 10 Mbit/s from far away.
        (Duration::from_millis(100), 625_000, 0.6, 0.9),
        (Duration::from_millis(200), 1_250_000, 0.5, 0.6),
    ] {
        let (client, server) = slow_link(round_trip / 2, rate);
        serve(server_config(), Server::default(), server);
        let connection = Connection::open(client, || {}, login(p384()), trusting())
            .await
            .unwrap();
        let flood = connection.exec(b"flood 8000000".to_vec()).await.unwrap();
        let start = time::Instant::now();
        let mut received = 0;
        while received < 4_000_000 {
            match flood.read().await {
                Output::Bytes(bytes) => received += bytes.len(),
                closed => panic!("{closed:?}"),
            }
        }
        let used = received as f64 / start.elapsed().as_secs_f64() / rate as f64;
        let start = time::Instant::now();
        assert!(connection.ping(Duration::from_secs(60)).await);
        let waited = start.elapsed().as_secs_f64();
        println!("{used:.2} of the link, {waited:.2} s behind");
        assert!(used > use_of_link, "{used}");
        assert!(waited < lag, "{waited}");
    }
}
