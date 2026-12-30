//! Runs Rust futures on Swift's concurrency runtime.
//!
//! There is no Rust executor here. A future crosses the C interface as a [`TernTask`]; a Swift
//! `Task` polls it on the cooperative pool and sleeps on a continuation until the future's waker
//! resumes it. Futures that Rust starts on its own (russh's session loop) go to Swift the same way,
//! through the function that Swift installs.
//!
//! russh sets its timers with `tokio::time`, which needs a Tokio clock to be running. One parked
//! thread runs that clock and nothing else: it only ever wakes tasks, which Swift then polls.

use std::ffi::c_void;
use std::pin::{Pin, pin};
use std::ptr::NonNull;
use std::sync::{Arc, OnceLock};
use std::task::{Context, Poll, Wake, Waker};
use std::time::Duration;
use std::{fmt, future, thread};

use tokio::runtime::{self, Handle};
use tokio::time::{self, Instant};

use crate::object::TernObject;

/// A timer that rings this much too late didn't measure anything: iOS had suspended the app.
pub const OVERSLEPT: Duration = Duration::from_secs(1);

/// A future of any kind that can change threads. Its result, if any, goes somewhere else.
pub type BoxFuture = Pin<Box<dyn Future<Output = ()> + Send>>;

/// How Rust tells Swift that a task can make progress.
#[repr(C)]
#[derive(Debug)]
pub struct TernWaker {
    /// What the functions work on. Rust can keep it for longer than the task.
    pub object: TernObject,
    /// The functions. The table must stay valid and unchanged for good.
    pub vtable: &'static TernWakerVTable,
}

/// The functions of a [`TernWaker`].
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct TernWakerVTable {
    /// Asks for another poll. Called from any thread, any number of times, also while the task is
    /// being polled and after it finished.
    ///
    /// # Arguments
    /// - `ctx`: from `object`.
    pub wake: extern "C" fn(ctx: NonNull<c_void>),
    /// Gives the object back. Called exactly once, from any thread, after every `wake` has
    /// returned.
    ///
    /// # Arguments
    /// - `ctx`: from `object`.
    pub release: extern "C" fn(ctx: NonNull<c_void>),
}

/// Runs a task in the background. Called from any thread, also while another task is being polled,
/// so it must not poll `task` before it returns.
///
/// # Arguments
/// - `task`: the task to poll until it finishes, and then to free. It belongs to Swift from here
///   on.
pub type TernSpawn = extern "C" fn(task: NonNull<TernTask>);

/// A Rust future that Swift polls.
///
/// One caller at a time may use a task. Freeing it early cancels it.
#[must_use]
pub struct TernTask {
    future: Option<BoxFuture>,
    waker: Waker,
}

impl Wake for TernWaker {
    fn wake(self: Arc<Self>) {
        self.wake_by_ref();
    }

    fn wake_by_ref(self: &Arc<Self>) {
        (self.vtable.wake)(self.object.ctx());
    }
}

impl Drop for TernWaker {
    fn drop(&mut self) {
        (self.vtable.release)(self.object.ctx());
    }
}

/// What Swift installed.
static SPAWN: OnceLock<TernSpawn> = OnceLock::new();

impl TernTask {
    /// Wraps a future. It does nothing until the first poll.
    pub fn new<F>(future: F) -> Self
    where
        F: Future<Output = ()> + Send + 'static,
    {
        Self {
            future: Some(Box::pin(future)),
            waker: Waker::noop().clone(),
        }
    }

    /// Moves the task to the heap, for `tern_task_free` to free.
    #[must_use]
    pub fn into_raw(self) -> NonNull<TernTask> {
        Box::into_non_null(Box::new(self))
    }

    /// Sets who hears that the task can go on.
    pub fn set_waker(&mut self, waker: TernWaker) {
        self.waker = Waker::from(Arc::new(waker));
    }

    /// Runs the future until it waits for something. True once it has finished.
    #[must_use]
    pub fn poll(&mut self) -> bool {
        let Some(future) = self.future.as_mut() else {
            return true;
        };
        let mut cx = Context::from_waker(&self.waker);
        let _clock = clock().enter();
        let finished = future.as_mut().poll(&mut cx).is_ready();
        if finished {
            self.future = None;
        }
        finished
    }
}

impl fmt::Debug for TernTask {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("TernTask")
            .field("finished", &self.future.is_none())
            .finish_non_exhaustive()
    }
}

impl Drop for TernTask {
    fn drop(&mut self) {
        // Dropping a future runs its destructors, which may touch timers.
        let _clock = clock().enter();
        self.future = None;
    }
}

/// The Tokio clock behind `tokio::time`.
///
/// `block_on` parks its thread until the next timer is due, so an idle app isn't woken.
fn clock() -> &'static Handle {
    static CLOCK: OnceLock<Handle> = OnceLock::new();
    CLOCK.get_or_init(|| {
        let runtime = runtime::Builder::new_current_thread()
            .enable_time()
            .build()
            .expect("a runtime without I/O needs nothing from the system");
        let handle = runtime.handle().clone();
        thread::Builder::new()
            .name("tern-ssh-clock".to_owned())
            .stack_size(128 * 1024)
            .spawn(move || runtime.block_on(future::pending::<()>()))
            .expect("the system can start one thread");
        handle
    })
}

/// Sends every future that Rust starts by itself to `spawn`. Only the first call counts.
pub fn install(spawn: TernSpawn) {
    if SPAWN.set(spawn).is_ok() {
        russh_util::runtime::set_spawner(|future| {
            if let Some(spawn) = SPAWN.get() {
                spawn(TernTask::new(future).into_raw());
            }
        });
    }
}

/// Starts a future in the background.
pub fn spawn<F>(future: F)
where
    F: Future<Output = ()> + Send + 'static,
{
    drop(russh_util::runtime::spawn(future));
}

/// Polls a future once during this call, and leaves the rest to whoever awaits what it returns.
///
/// So futures begin in the order of the calls, whichever is polled first after that.
///
/// The first poll must not set a timer: the Tokio clock may not be running here.
pub fn begin<F>(future: F) -> impl Future<Output = F::Output> + Send + use<F>
where
    F: Future<Output: Send> + Send,
{
    let mut future = Box::pin(future);
    let first = future
        .as_mut()
        .poll(&mut Context::from_waker(Waker::noop()));
    async move {
        match first {
            Poll::Ready(output) => output,
            Poll::Pending => future.await,
        }
    }
}

/// Runs a future to its end, or gives up on it once it has taken too long.
///
/// When the app was suspended, what the future waits for may be there but not read yet, so the time
/// starts over.
pub async fn within<F>(limit: Duration, future: F) -> Option<F::Output>
where
    F: Future,
{
    let mut future = pin!(future);
    loop {
        let start = Instant::now();
        if let Ok(output) = time::timeout(limit, future.as_mut()).await {
            return Some(output);
        }
        if start.elapsed() < limit + OVERSLEPT {
            return None;
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicUsize, Ordering};

    use super::*;

    fn counting_waker(wakes: &Arc<AtomicUsize>) -> TernWaker {
        extern "C" fn wake(ctx: NonNull<c_void>) {
            // SAFETY: `ctx` is the counter below, alive until it is released.
            unsafe { ctx.cast::<AtomicUsize>().as_ref() }.fetch_add(1, Ordering::SeqCst);
        }
        TernWaker {
            object: TernObject::retaining(wakes),
            vtable: &TernWakerVTable {
                wake,
                release: TernObject::release::<AtomicUsize>,
            },
        }
    }

    #[test]
    fn timers_run_without_a_tokio_runtime_on_this_thread() {
        let wakes = Arc::new(AtomicUsize::new(0));
        let mut task = TernTask::new(tokio_sleep(20));
        task.set_waker(counting_waker(&wakes));
        assert!(!task.poll());
        while wakes.load(Ordering::SeqCst) == 0 {
            thread::sleep(Duration::from_millis(1));
        }
        assert!(task.poll());
        assert!(task.poll(), "a finished task stays finished");
        drop(task);
        assert_eq!(Arc::strong_count(&wakes), 1);
    }

    #[test]
    fn freeing_a_pending_task_drops_its_future_and_gives_the_waker_back() {
        let wakes = Arc::new(AtomicUsize::new(0));
        let held = Arc::new(());
        let inside = held.clone();
        let mut task = TernTask::new(async move {
            tokio_sleep(60_000).await;
            drop(inside);
        });
        task.set_waker(counting_waker(&wakes));
        assert!(!task.poll());
        drop(task);
        assert_eq!(Arc::strong_count(&held), 1);
        assert_eq!(Arc::strong_count(&wakes), 1);
    }

    #[test]
    fn a_future_begins_during_the_call() {
        let steps = Arc::new(AtomicUsize::new(0));
        let inside = steps.clone();
        let future = begin(async move {
            inside.fetch_add(1, Ordering::SeqCst);
            tokio::task::yield_now().await;
            inside.fetch_add(1, Ordering::SeqCst)
        });
        assert_eq!(steps.load(Ordering::SeqCst), 1);
        // Without Tokio's I/O, which Miri can't run on macOS.
        let runtime = runtime::Builder::new_current_thread().build().unwrap();
        assert_eq!(runtime.block_on(future), 1);
        assert_eq!(runtime.block_on(begin(future::ready(2))), 2);
    }

    async fn tokio_sleep(milliseconds: u64) {
        time::sleep(Duration::from_millis(milliseconds)).await;
    }
}
