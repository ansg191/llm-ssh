//! The byte stream under SSH. Swift owns the socket; this is Rust's end of it.
//!
//! Rust never opens a connection, looks up a name or touches a file descriptor. It asks Swift to
//! receive or send, and Swift answers once through a one-shot reply. At most one receive and one
//! send are outstanding, so a slow terminal slows the socket down instead of filling memory.

use std::ffi::c_void;
use std::io;
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard};
use std::task::{Context, Poll, Waker};

use bytes::{Buf, Bytes};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};

/// The most bytes asked for at once.
const RECEIVE_SIZE: usize = 64 * 1024;
/// The most bytes handed over in one send.
const SEND_SIZE: usize = 256 * 1024;

/// A connected socket, as Swift offers it. Every function may be called from any thread, and none
/// may block or call back into the connection before it returns, except to answer its reply.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct TernTransport {
    pub ctx: *mut c_void,
    /// Receive between 1 and `max` bytes, then answer with `tern_receive_finish`.
    pub receive: extern "C" fn(ctx: *mut c_void, max: usize, reply: *mut TernReceiveReply),
    /// Send all of `data`, then answer with `tern_send_finish`. `data` is only valid during the call.
    pub send:
        extern "C" fn(ctx: *mut c_void, data: *const u8, len: usize, reply: *mut TernSendReply),
    /// Close the socket. Outstanding replies must still be answered. May be called more than once.
    pub close: extern "C" fn(ctx: *mut c_void),
    /// Gives `ctx` back. Called exactly once, after every other call returned.
    pub release: extern "C" fn(ctx: *mut c_void),
}

/// How a receive or a send went.
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TernIoStatus {
    Ok = 0,
    /// The other side finished sending. Bytes that came with it still count.
    EndOfStream = 1,
    Failed = 2,
}

/// One outstanding receive.
pub struct TernReceiveReply(Arc<Shared>);
/// One outstanding send.
pub struct TernSendReply(Arc<Shared>);

struct Foreign(TernTransport);

// SAFETY: `TernTransport` promises that its functions may be called from any thread.
unsafe impl Send for Foreign {}
// SAFETY: as above.
unsafe impl Sync for Foreign {}

impl Drop for Foreign {
    fn drop(&mut self) {
        (self.0.release)(self.0.ctx);
    }
}

#[derive(Default)]
struct State {
    receiving: bool,
    received: Bytes,
    end_of_stream: bool,
    sending: bool,
    failed: bool,
    closed: bool,
    reader: Option<Waker>,
    writer: Option<Waker>,
}

struct Shared {
    foreign: Foreign,
    state: Mutex<State>,
}

impl Shared {
    fn state(&self) -> MutexGuard<'_, State> {
        // Nothing panics while holding the lock.
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Closes the socket, and fails whatever waits for it.
    fn close(&self) {
        let (first, reader, writer) = {
            let mut state = self.state();
            let first = !std::mem::replace(&mut state.closed, true);
            (first, state.reader.take(), state.writer.take())
        };
        if first {
            (self.foreign.0.close)(self.foreign.0.ctx);
        }
        wake(reader);
        wake(writer);
    }
}

fn wake(waker: Option<Waker>) {
    if let Some(waker) = waker {
        waker.wake();
    }
}

fn broken() -> io::Error {
    io::ErrorKind::ConnectionAborted.into()
}

/// Swift's socket as an async stream.
pub(crate) struct SwiftStream(Arc<Shared>);

/// Closes the socket from outside the stream, which russh owns once the handshake starts.
#[derive(Clone)]
pub(crate) struct Closer(Arc<Shared>);

impl SwiftStream {
    pub(crate) fn new(transport: TernTransport) -> Self {
        Self(Arc::new(Shared {
            foreign: Foreign(transport),
            state: Mutex::default(),
        }))
    }

    pub(crate) fn closer(&self) -> Closer {
        Closer(self.0.clone())
    }
}

impl Closer {
    pub(crate) fn close(&self) {
        self.0.close();
    }
}

impl Drop for SwiftStream {
    fn drop(&mut self) {
        self.0.close();
    }
}

impl AsyncRead for SwiftStream {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let shared = &self.0;
        {
            let mut state = shared.state();
            if !state.received.is_empty() {
                let n = state.received.len().min(buf.remaining());
                buf.put_slice(&state.received[..n]);
                state.received.advance(n);
                return Poll::Ready(Ok(()));
            }
            if state.end_of_stream {
                return Poll::Ready(Ok(()));
            }
            if state.failed || state.closed {
                return Poll::Ready(Err(broken()));
            }
            state.reader = Some(cx.waker().clone());
            if std::mem::replace(&mut state.receiving, true) {
                return Poll::Pending;
            }
        }
        // Outside the lock: Swift may answer before this returns.
        let reply = Box::into_raw(Box::new(TernReceiveReply(shared.clone())));
        (shared.foreign.0.receive)(shared.foreign.0.ctx, RECEIVE_SIZE, reply);
        Poll::Pending
    }
}

impl AsyncWrite for SwiftStream {
    /// Hands `data` over and returns at once; the next write waits until Swift has sent it.
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        data: &[u8],
    ) -> Poll<io::Result<usize>> {
        let shared = &self.0;
        let data = &data[..data.len().min(SEND_SIZE)];
        {
            let mut state = shared.state();
            if state.failed || state.closed {
                return Poll::Ready(Err(broken()));
            }
            if data.is_empty() {
                return Poll::Ready(Ok(0));
            }
            if state.sending {
                state.writer = Some(cx.waker().clone());
                return Poll::Pending;
            }
            state.sending = true;
        }
        let reply = Box::into_raw(Box::new(TernSendReply(shared.clone())));
        (shared.foreign.0.send)(shared.foreign.0.ctx, data.as_ptr(), data.len(), reply);
        Poll::Ready(Ok(data.len()))
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let mut state = self.0.state();
        if state.failed || state.closed {
            return Poll::Ready(Err(broken()));
        }
        if state.sending {
            state.writer = Some(cx.waker().clone());
            return Poll::Pending;
        }
        Poll::Ready(Ok(()))
    }

    /// Lets the last bytes (russh's goodbye) out, then closes.
    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        {
            let mut state = self.0.state();
            if state.sending && !state.failed && !state.closed {
                state.writer = Some(cx.waker().clone());
                return Poll::Pending;
            }
        }
        self.0.close();
        Poll::Ready(Ok(()))
    }
}

impl TernReceiveReply {
    pub(crate) fn finish(self, data: &[u8], status: TernIoStatus) {
        let reader = {
            let mut state = self.0.state();
            state.receiving = false;
            state.received = Bytes::copy_from_slice(data);
            match status {
                TernIoStatus::Ok => {}
                TernIoStatus::EndOfStream => state.end_of_stream = true,
                TernIoStatus::Failed => state.failed = true,
            }
            state.reader.take()
        };
        wake(reader);
    }
}

impl TernSendReply {
    pub(crate) fn finish(self, status: TernIoStatus) {
        let (reader, writer) = {
            let mut state = self.0.state();
            state.sending = false;
            if status == TernIoStatus::Ok {
                (None, state.writer.take())
            } else {
                // A socket that can't send is of no use to the reader either.
                state.failed = true;
                (state.reader.take(), state.writer.take())
            }
        };
        wake(reader);
        wake(writer);
    }
}
