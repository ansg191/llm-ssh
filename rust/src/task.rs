//! Runs Rust futures on Swift's concurrency runtime.
//!
//! There is no Rust executor here. A future crosses the C interface as a [`TernTask`]; a Swift `Task`
//! polls it on the cooperative pool and sleeps on a continuation until the future's waker resumes it.
//! Futures that Rust starts on its own (russh's session loop) go to Swift the same way, through the
//! spawner that Swift installs.
//!
//! russh sets its timers with `tokio::time`, which needs a Tokio clock to be running. One parked
//! thread runs that clock and nothing else: it only ever wakes tasks, which Swift then polls.

use std::ffi::c_void;
use std::future::Future;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::pin::Pin;
use std::ptr::NonNull;
use std::sync::{Arc, OnceLock};
use std::task::{Context, Poll, Wake, Waker};

use tokio::runtime::Handle;

pub type BoxFuture = Pin<Box<dyn Future<Output = ()> + Send>>;

/// How Rust tells Swift that a task can make progress.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct TernWaker {
    /// Passed to every call. Rust doesn't look at it.
    pub ctx: *mut c_void,
    /// Asks for another poll. Called from any thread, any number of times, also while the task is
    /// being polled and after it finished.
    ///
    /// # Arguments
    /// - `ctx`: the field above.
    pub wake: extern "C" fn(ctx: *mut c_void),
    /// Gives `ctx` back. Called exactly once, after the last `wake` returned.
    ///
    /// # Arguments
    /// - `ctx`: the field above.
    pub release: extern "C" fn(ctx: *mut c_void),
}

/// How Rust hands Swift a task to run in the background.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct TernSpawner {
    /// Passed to every call. Rust doesn't look at it.
    pub ctx: *mut c_void,
    /// Runs a task in the background. Called from any thread, also while another task is being
    /// polled, so it must not poll `task` before it returns.
    ///
    /// # Arguments
    /// - `ctx`: the field above.
    /// - `task`: the task to poll until it finishes, and then to free. It belongs to Swift from
    ///   here on.
    pub spawn: extern "C" fn(ctx: *mut c_void, task: NonNull<TernTask>),
}

/// A Rust future that Swift polls.
///
/// One caller at a time may use a task. Freeing it early cancels it.
pub struct TernTask {
    future: Option<BoxFuture>,
    waker: Waker,
}

struct ForeignWaker(TernWaker);

// SAFETY: `TernWaker` promises that both functions may be called from any thread.
unsafe impl Send for ForeignWaker {}
// SAFETY: as above.
unsafe impl Sync for ForeignWaker {}

impl Wake for ForeignWaker {
    fn wake(self: Arc<Self>) {
        self.wake_by_ref();
    }

    fn wake_by_ref(self: &Arc<Self>) {
        (self.0.wake)(self.0.ctx);
    }
}

impl Drop for ForeignWaker {
    fn drop(&mut self) {
        (self.0.release)(self.0.ctx);
    }
}

struct Spawner(TernSpawner);

// SAFETY: `TernSpawner` promises that `spawn` may be called from any thread.
unsafe impl Send for Spawner {}
// SAFETY: as above.
unsafe impl Sync for Spawner {}

static SPAWNER: OnceLock<Spawner> = OnceLock::new();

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
    pub fn into_raw(self) -> NonNull<TernTask> {
        Box::into_non_null(Box::new(self))
    }

    /// Sets who hears that the task can go on.
    pub fn set_waker(&mut self, waker: TernWaker) {
        self.waker = Waker::from(Arc::new(ForeignWaker(waker)));
    }

    /// Runs the future until it waits for something. True once it has finished.
    ///
    /// A panic finishes the task too. It must not unwind into Swift, and a bug that some server
    /// trips over should cost that one connection, not the app.
    pub fn poll(&mut self) -> bool {
        let Some(future) = self.future.as_mut() else {
            return true;
        };
        let mut cx = Context::from_waker(&self.waker);
        let _clock = clock().enter();
        let finished = catch_unwind(AssertUnwindSafe(|| future.as_mut().poll(&mut cx)))
            .map_or(true, |poll| poll == Poll::Ready(()));
        if finished {
            self.discard();
        }
        finished
    }

    fn discard(&mut self) {
        let future = self.future.take();
        let _ = catch_unwind(AssertUnwindSafe(|| drop(future)));
    }
}

impl Drop for TernTask {
    fn drop(&mut self) {
        // Dropping a future runs its destructors, which may touch timers.
        let _clock = clock().enter();
        self.discard();
    }
}

/// The Tokio clock behind `tokio::time`.
///
/// `block_on` parks its thread until the next timer is due, so an idle app isn't woken.
fn clock() -> &'static Handle {
    static CLOCK: OnceLock<Handle> = OnceLock::new();
    CLOCK.get_or_init(|| {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .build()
            .expect("a runtime without I/O needs nothing from the system");
        let handle = runtime.handle().clone();
        std::thread::Builder::new()
            .name("tern-ssh-clock".into())
            .stack_size(128 * 1024)
            .spawn(move || runtime.block_on(std::future::pending::<()>()))
            .expect("the system can start one thread");
        handle
    })
}

/// Sends every future that Rust starts by itself to `spawner`. Only the first call counts.
pub fn install(spawner: TernSpawner) {
    if SPAWNER.set(Spawner(spawner)).is_ok() {
        russh_util::runtime::set_spawner(|future| {
            if let Some(Spawner(spawner)) = SPAWNER.get() {
                (spawner.spawn)(spawner.ctx, TernTask::new(future).into_raw());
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

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::time::Duration;

    use super::*;

    #[derive(Default)]
    struct Counts {
        wakes: AtomicUsize,
        releases: AtomicUsize,
    }

    fn counting_waker(counts: &Arc<Counts>) -> TernWaker {
        extern "C" fn wake(ctx: *mut c_void) {
            // SAFETY: `ctx` is the `Arc<Counts>` below, alive until `release`.
            unsafe { &*ctx.cast::<Counts>() }
                .wakes
                .fetch_add(1, Ordering::SeqCst);
        }
        extern "C" fn release(ctx: *mut c_void) {
            // SAFETY: called once, for the reference that `into_raw` gave away.
            let counts = unsafe { Arc::from_raw(ctx.cast::<Counts>()) };
            counts.releases.fetch_add(1, Ordering::SeqCst);
        }
        TernWaker {
            ctx: Arc::into_raw(counts.clone()).cast_mut().cast(),
            wake,
            release,
        }
    }

    #[test]
    fn timers_run_without_a_tokio_runtime_on_this_thread() {
        let counts = Arc::new(Counts::default());
        let mut task = TernTask::new(tokio_sleep(20));
        task.set_waker(counting_waker(&counts));
        assert!(!task.poll());
        while counts.wakes.load(Ordering::SeqCst) == 0 {
            std::thread::sleep(Duration::from_millis(1));
        }
        assert!(task.poll());
        assert!(task.poll(), "a finished task stays finished");
        drop(task);
        assert_eq!(counts.releases.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn a_panic_finishes_the_task() {
        let mut task = TernTask::new(async { panic!("expected by this test") });
        assert!(task.poll());
    }

    #[test]
    fn freeing_a_pending_task_drops_its_future_and_gives_the_waker_back() {
        let counts = Arc::new(Counts::default());
        let held = Arc::new(());
        let inside = held.clone();
        let mut task = TernTask::new(async move {
            tokio_sleep(60_000).await;
            drop(inside);
        });
        task.set_waker(counting_waker(&counts));
        assert!(!task.poll());
        drop(task);
        assert_eq!(Arc::strong_count(&held), 1);
        assert_eq!(counts.releases.load(Ordering::SeqCst), 1);
    }

    async fn tokio_sleep(ms: u64) {
        tokio::time::sleep(Duration::from_millis(ms)).await;
    }
}
