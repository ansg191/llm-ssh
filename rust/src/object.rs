//! Swift objects that Rust holds on to.

use std::ffi::c_void;
use std::ptr::NonNull;

/// A Swift object that Rust holds a reference to. The callbacks next to it get its `ctx`.
///
/// Rust uses the object from any thread, also from several at once. In Swift, make one with
/// `TernObject(retaining:)`, which only takes `Sendable` objects.
#[repr(C)]
#[derive(Debug)]
pub struct TernObject {
    /// The object. Rust doesn't look at it.
    ctx: NonNull<c_void>,
    /// Gives the reference back. Called exactly once, from any thread, after every callback that
    /// got `ctx` has returned.
    ///
    /// # Arguments
    /// - `ctx`: the field above.
    release: extern "C" fn(ctx: NonNull<c_void>),
}

// Only Swift can make one: the fields are private, and nothing here but the tests has a constructor.
// SAFETY: every function that takes one from Swift asks for an object that any thread may use.
unsafe impl Send for TernObject {}
// SAFETY: as above, also from several threads at once.
unsafe impl Sync for TernObject {}

impl TernObject {
    /// What to pass to the callbacks. Valid as long as this is.
    pub fn ctx(&self) -> NonNull<c_void> {
        self.ctx
    }

    /// Stands in for Swift's `TernObject(retaining:)`. `ctx` points to the `T`.
    #[cfg(test)]
    pub fn retaining<T>(object: &std::sync::Arc<T>) -> Self
    where
        T: Send + Sync,
    {
        use std::sync::Arc;

        extern "C" fn release<T>(ctx: NonNull<c_void>) {
            // SAFETY: called once, for the reference that `into_raw` gave away.
            drop(unsafe { Arc::from_raw(ctx.cast::<T>().as_ptr()) });
        }
        let ctx = Arc::into_raw(object.clone()).cast_mut().cast();
        Self {
            ctx: NonNull::new(ctx).unwrap(),
            release: release::<T>,
        }
    }
}

impl Drop for TernObject {
    fn drop(&mut self) {
        (self.release)(self.ctx);
    }
}
