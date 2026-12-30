//! Whose turn it is to start or end something in tmux, and how long tmux gets for it.

use std::sync::Arc;
use std::task::{Context, Poll, Waker};
use std::time::Duration;

use tokio::sync::OwnedMutexGuard;
use tokio::time::Instant;

use crate::error::{Result, TernErrorCode};

/// How long tmux gets if it didn't answer the last time, or while somebody waits for a dialog.
pub(super) const SHORT_TIME: Duration = Duration::from_secs(3);

/// Lets one at a time start or end something, since tmux may crash otherwise: see
/// [`Server::start_command`](super::Server::start_command).
///
/// Holds when tmux last didn't answer in time, unless it has since.
#[derive(Debug, Clone, Default)]
pub(super) struct Turns(Arc<tokio::sync::Mutex<Option<Instant>>>);

impl Turns {
    /// Queues up. The turn ends when it's dropped.
    ///
    /// It's in the queue once this returns, so turns come in the order of the calls, whichever
    /// future is polled first.
    pub(super) fn queue_up(&self) -> impl Future<Output = Turn> + Send + use<> {
        let asked = Instant::now();
        let mut lock = Box::pin(self.0.clone().lock_owned());
        let free = lock.as_mut().poll(&mut Context::from_waker(Waker::noop()));
        async move {
            let last_timeout = match free {
                Poll::Ready(guard) => guard,
                Poll::Pending => lock.await,
            };
            Turn {
                last_timeout,
                asked,
            }
        }
    }
}

/// The turn of one who had to wait for it.
pub(super) struct Turn {
    last_timeout: OwnedMutexGuard<Option<Instant>>,
    asked: Instant,
}

impl Turn {
    /// Fails if tmux didn't answer somebody else while this one was waiting.
    ///
    /// So when tmux hangs, one finds out, and those behind it don't try.
    pub(super) fn check(&self) -> Result<()> {
        match *self.last_timeout {
            Some(last) if self.asked < last => Err(TernErrorCode::TmuxSilent.into()),
            _ => Ok(()),
        }
    }

    /// How long tmux gets, which isn't long if it didn't answer the last time.
    #[must_use]
    pub(super) fn limit(&self, usual: Duration) -> Duration {
        self.last_timeout.map_or(usual, |_| SHORT_TIME)
    }

    /// Remembers whether tmux answered, for those who come later.
    pub(super) fn record<T>(&mut self, result: &Result<T>) {
        match result {
            Ok(_) => *self.last_timeout = None,
            Err(e) if e.code == TernErrorCode::TmuxSilent => {
                *self.last_timeout = Some(Instant::now());
            }
            // Says nothing about tmux.
            Err(_) => {}
        }
    }
}
