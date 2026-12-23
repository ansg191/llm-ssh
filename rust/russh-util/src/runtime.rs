//! Changed for Tern: upstream always calls `tokio::spawn`. Here the program can install its own
//! spawner, so russh's session loop runs on Swift's concurrency runtime.

use std::future::Future;
use std::pin::Pin;
use std::sync::OnceLock;
use std::task::{Context, Poll};

/// Starts a future in the background and returns at once, without polling it.
pub type Spawner = fn(Pin<Box<dyn Future<Output = ()> + Send>>);

static SPAWNER: OnceLock<Spawner> = OnceLock::new();

/// Sends every future spawned from now on to `spawner`. Only the first call counts.
pub fn set_spawner(spawner: Spawner) {
    let _ = SPAWNER.set(spawner);
}

#[derive(Debug)]
pub struct JoinError;

impl std::fmt::Display for JoinError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "JoinError")
    }
}

impl std::error::Error for JoinError {}

pub struct JoinHandle<T>
where
    T: Send,
{
    handle: tokio::sync::oneshot::Receiver<T>,
}

pub fn spawn<F, T>(future: F) -> JoinHandle<T>
where
    F: Future<Output = T> + 'static + Send,
    T: Send + 'static,
{
    let (sender, receiver) = tokio::sync::oneshot::channel();
    let task = async move {
        let result = future.await;
        let _ = sender.send(result);
    };
    match SPAWNER.get() {
        Some(spawner) => spawner(Box::pin(task)),
        None => {
            tokio::spawn(task);
        }
    }
    JoinHandle { handle: receiver }
}

impl<T> Future for JoinHandle<T>
where
    T: Send,
{
    type Output = Result<T, JoinError>;

    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        match Pin::new(&mut self.handle).poll(cx) {
            Poll::Ready(Ok(val)) => Poll::Ready(Ok(val)),
            Poll::Ready(Err(_)) => Poll::Ready(Err(JoinError)),
            Poll::Pending => Poll::Pending,
        }
    }
}
