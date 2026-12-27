//! The byte stream under SSH. Swift owns the socket; this is Rust's end of it.
//!
//! Rust never opens a connection, looks up a name or touches a file descriptor. It asks Swift to
//! receive or send, and Swift answers once through a one-shot reply. At most one receive and one
//! send are outstanding, so a slow terminal slows the socket down instead of filling memory.
//!
//! russh polls a stream, while Swift calls back when it's done. One [`Shared`] per connection links
//! the two, and the other types are handles to it, each with an owner of its own:
//!
//! ```text
//! russh ──owns──> SwiftStream ───────┐
//! cancel, close > Closer ────────────┤
//!                                    ├─Arc─> Shared ─┬─ TernTransport ──> Swift's socket
//! Swift holds ──> TernReceiveReply ──┤               └─ Mutex<State>
//! Swift holds ──> TernSendReply ─────┘
//! ```
//!
//! A read asks Swift to receive, leaves its waker in the [`State`] and waits. Swift's answer puts
//! the bytes there and wakes it. A write hands its bytes over and returns at once; the next one
//! waits for Swift's answer. Swift gets its socket back when the last handle is gone, so an answer
//! may come after russh dropped the stream.

use std::ffi::c_void;
use std::pin::Pin;
use std::ptr::NonNull;
use std::sync::{Arc, Mutex, MutexGuard};
use std::task::{Context, Poll, Waker};
use std::{fmt, io};

use bitflags::bitflags;
use bytes::Bytes;
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};

use crate::object::TernObject;

/// The most bytes asked for at once.
const RECEIVE_SIZE: usize = 64 * 1024;
/// The most bytes handed over in one send.
const SEND_SIZE: usize = 256 * 1024;

/// A connected socket, as Swift offers it.
#[repr(C)]
#[derive(Debug)]
pub struct TernTransport {
    /// The socket.
    pub object: TernObject,
    /// What it can do. The table must stay valid and unchanged for good.
    pub vtable: &'static TernTransportVTable,
}

/// The functions of a [`TernTransport`]. Each may be called from any thread, and none may block or
/// call back into the connection before it returns, except to answer its reply.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct TernTransportVTable {
    /// Receives at least one byte, then answers with `tern_receive_finish`. The next receive only
    /// comes after the answer.
    ///
    /// # Arguments
    /// - `ctx`: from `object`.
    /// - `max`: the most bytes to receive.
    /// - `reply`: where the answer goes. It has to be answered exactly once.
    pub receive: extern "C" fn(ctx: NonNull<c_void>, max: usize, reply: NonNull<TernReceiveReply>),
    /// Sends all the bytes, then answers with `tern_send_finish`. The next send only comes after
    /// the answer.
    ///
    /// # Arguments
    /// - `ctx`: from `object`.
    /// - `data`: the first byte to send. Only valid during the call.
    /// - `len`: how many bytes to send. Never 0.
    /// - `reply`: where the answer goes. It has to be answered exactly once.
    pub send: extern "C" fn(
        ctx: NonNull<c_void>,
        data: *const u8,
        len: usize,
        reply: NonNull<TernSendReply>,
    ),
    /// Closes the socket. Called at most once. Outstanding replies must still be answered.
    ///
    /// # Arguments
    /// - `ctx`: from `object`.
    pub close: extern "C" fn(ctx: NonNull<c_void>),
    /// Gives the socket back. Called exactly once, after `close`, and once every reply was answered
    /// and every other function has returned.
    ///
    /// # Arguments
    /// - `ctx`: from `object`.
    pub release: extern "C" fn(ctx: NonNull<c_void>),
}

impl Drop for TernTransport {
    fn drop(&mut self) {
        (self.vtable.release)(self.object.ctx());
    }
}

/// How a receive or a send went.
#[repr(C)]
#[non_exhaustive]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum TernIoStatus {
    /// It worked.
    Ok = 0,
    /// The other side finished sending. Bytes that came with it still count.
    EndOfStream = 1,
    /// It didn't work, and the socket is of no more use.
    Failed = 2,
}

/// One outstanding receive.
#[derive(Debug)]
pub struct TernReceiveReply(Arc<Shared>);

/// One outstanding send.
#[derive(Debug)]
pub struct TernSendReply(Arc<Shared>);

bitflags! {
    #[derive(Default, Clone, Copy)]
    struct Flags: u8 {
        /// Swift owes an answer to a receive.
        const RECEIVING = 1 << 0;
        /// Swift owes an answer to a send.
        const SENDING = 1 << 1;
        /// The other side finished sending.
        const END_OF_STREAM = 1 << 2;
        const FAILED = 1 << 3;
        /// Closed from this side.
        const CLOSED = 1 << 4;
        /// Of no more use.
        const BROKEN = Self::FAILED.bits() | Self::CLOSED.bits();
    }
}

#[derive(Default)]
struct State {
    flags: Flags,
    /// What Swift received and russh hasn't read yet.
    received: Bytes,
    /// Who waits for bytes.
    reader: Option<Waker>,
    /// Who waits for the last send to finish.
    writer: Option<Waker>,
}

/// What all the handles to one connection share.
struct Shared {
    transport: TernTransport,
    state: Mutex<State>,
}

impl fmt::Debug for Shared {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Shared")
            .field("transport", &self.transport)
            .finish_non_exhaustive()
    }
}

impl Shared {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().expect("no holder panicked")
    }

    /// Closes the socket, and fails whatever waits for it.
    fn close(&self) {
        let (first, reader, writer) = {
            let mut state = self.state();
            let first = !state.flags.contains(Flags::CLOSED);
            state.flags.insert(Flags::CLOSED);
            (first, state.reader.take(), state.writer.take())
        };
        if first {
            (self.transport.vtable.close)(self.transport.object.ctx());
        }
        let waiting = [reader, writer].into_iter().flatten();
        for waker in waiting {
            waker.wake();
        }
    }
}

/// What a read or a write gets once the socket is of no more use.
fn broken() -> io::Error {
    io::ErrorKind::ConnectionAborted.into()
}

/// Swift's socket as an async stream.
pub struct SwiftStream(Arc<Shared>);

/// Closes the socket from outside the stream, which russh owns once the handshake starts.
#[derive(Clone)]
pub struct Closer(Arc<Shared>);

impl SwiftStream {
    /// Takes over a connected socket.
    #[must_use]
    pub fn new(transport: TernTransport) -> Self {
        Self(Arc::new(Shared {
            transport,
            state: Mutex::default(),
        }))
    }

    /// A way to close the socket once russh has the stream.
    #[must_use]
    pub fn closer(&self) -> Closer {
        Closer(self.0.clone())
    }
}

impl Closer {
    /// Closes the socket. Reads and writes that wait for it fail. Later calls do nothing.
    pub fn close(&self) {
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
        use bytes::Buf;

        let shared = &self.0;
        {
            let mut state = shared.state();
            if !state.received.is_empty() {
                let n = state.received.len().min(buf.remaining());
                buf.put_slice(&state.received[..n]);
                state.received.advance(n);
                return Poll::Ready(Ok(()));
            }
            if state.flags.contains(Flags::END_OF_STREAM) {
                return Poll::Ready(Ok(()));
            }
            if state.flags.intersects(Flags::BROKEN) {
                return Poll::Ready(Err(broken()));
            }
            state.reader = Some(cx.waker().clone());
            if state.flags.contains(Flags::RECEIVING) {
                return Poll::Pending;
            }
            state.flags.insert(Flags::RECEIVING);
        }
        // Outside the lock: Swift may answer before this returns.
        let reply = Box::into_non_null(Box::new(TernReceiveReply(shared.clone())));
        (shared.transport.vtable.receive)(shared.transport.object.ctx(), RECEIVE_SIZE, reply);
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
        // Only the start of a long write. The count returned below says so, and the caller comes
        // back with the rest.
        let data = &data[..data.len().min(SEND_SIZE)];
        {
            let mut state = shared.state();
            if state.flags.intersects(Flags::BROKEN) {
                return Poll::Ready(Err(broken()));
            }
            if data.is_empty() {
                return Poll::Ready(Ok(0));
            }
            if state.flags.contains(Flags::SENDING) {
                state.writer = Some(cx.waker().clone());
                return Poll::Pending;
            }
            state.flags.insert(Flags::SENDING);
        }
        let reply = Box::into_non_null(Box::new(TernSendReply(shared.clone())));
        (shared.transport.vtable.send)(
            shared.transport.object.ctx(),
            data.as_ptr(),
            data.len(),
            reply,
        );
        Poll::Ready(Ok(data.len()))
    }

    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        let mut state = self.0.state();
        if state.flags.intersects(Flags::BROKEN) {
            return Poll::Ready(Err(broken()));
        }
        if state.flags.contains(Flags::SENDING) {
            state.writer = Some(cx.waker().clone());
            return Poll::Pending;
        }
        Poll::Ready(Ok(()))
    }

    /// Lets the last bytes (russh's goodbye) out, then closes.
    fn poll_shutdown(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        {
            let mut state = self.0.state();
            if state.flags.contains(Flags::SENDING) && !state.flags.intersects(Flags::BROKEN) {
                state.writer = Some(cx.waker().clone());
                return Poll::Pending;
            }
        }
        self.0.close();
        Poll::Ready(Ok(()))
    }
}

impl TernReceiveReply {
    /// Hands over what arrived, and lets the next receive start.
    pub fn finish(self, data: &[u8], status: TernIoStatus) {
        let reader = {
            let mut state = self.0.state();
            state.flags.remove(Flags::RECEIVING);
            state.received = Bytes::copy_from_slice(data);
            match status {
                TernIoStatus::Ok => {}
                TernIoStatus::EndOfStream => state.flags.insert(Flags::END_OF_STREAM),
                TernIoStatus::Failed => state.flags.insert(Flags::FAILED),
            }
            state.reader.take()
        };
        if let Some(reader) = reader {
            reader.wake();
        }
    }
}

impl TernSendReply {
    /// Lets the next send start, or fails the connection.
    pub fn finish(self, status: TernIoStatus) {
        let (reader, writer) = {
            let mut state = self.0.state();
            state.flags.remove(Flags::SENDING);
            if status == TernIoStatus::Ok {
                (None, state.writer.take())
            } else {
                // A socket that can't send is of no use to the reader either.
                state.flags.insert(Flags::FAILED);
                (state.reader.take(), state.writer.take())
            }
        };
        let waiting = [reader, writer].into_iter().flatten();
        for waker in waiting {
            waker.wake();
        }
    }
}

#[cfg(test)]
mod tests {
    use std::slice;

    use tokio::runtime;

    use super::*;

    /// A socket that takes everything at once and remembers each send.
    type Sent = Mutex<Vec<Vec<u8>>>;

    extern "C" fn ignore_receive(_: NonNull<c_void>, _: usize, reply: NonNull<TernReceiveReply>) {
        // SAFETY: the reply is owned here.
        drop(unsafe { Box::from_non_null(reply) });
    }

    extern "C" fn send(
        ctx: NonNull<c_void>,
        data: *const u8,
        len: usize,
        reply: NonNull<TernSendReply>,
    ) {
        // SAFETY: `ctx` is the `Sent` of the test, alive until it is released; `data` is valid
        // during this call, and the reply is owned here.
        unsafe {
            let data = slice::from_raw_parts(data, len).to_vec();
            ctx.cast::<Sent>().as_ref().lock().unwrap().push(data);
            Box::from_non_null(reply).finish(TernIoStatus::Ok);
        }
    }

    extern "C" fn ignore(_: NonNull<c_void>) {}

    #[test]
    fn a_long_write_goes_out_whole_in_pieces() {
        use tokio::io::AsyncWriteExt;

        let sent = Arc::new(Sent::default());
        let mut stream = SwiftStream::new(TernTransport {
            object: TernObject::retaining(&sent),
            vtable: &TernTransportVTable {
                receive: ignore_receive,
                send,
                close: ignore,
                release: TernObject::release::<Sent>,
            },
        });
        let data: Vec<u8> = (0..SEND_SIZE * 2 + 1000).map(|i| (i % 251) as u8).collect();
        // Without Tokio's I/O, which Miri can't run on macOS.
        let runtime = runtime::Builder::new_current_thread().build().unwrap();
        runtime.block_on(async {
            stream.write_all(&data).await.unwrap();
            stream.flush().await.unwrap();
        });
        drop(stream);
        let sent = Arc::into_inner(sent).unwrap().into_inner().unwrap();
        let sizes: Vec<usize> = sent.iter().map(Vec::len).collect();
        assert_eq!(sizes, [SEND_SIZE, SEND_SIZE, 1000]);
        assert!(sent.concat() == data);
    }
}
