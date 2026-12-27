//! Swift objects that Rust holds on to.
//!
//! An object crosses the C interface together with a table of the functions that work on it, like
//! the two halves of a `RawWaker`: [`TernWaker`](crate::TernWaker) and the like. There is one table
//! for each Swift class, and it is never freed. Its `release` gives the object back.

use std::ffi::c_void;
use std::ptr::NonNull;
#[cfg(test)]
use std::sync::Arc;

/// A Swift object that Rust holds a reference to. The functions in the table next to it get its
/// `ctx`.
///
/// Rust uses the object from any thread, also from several at once. In Swift, make one with
/// `TernObject(retaining:)`, which only takes `Sendable` objects.
#[repr(C)]
#[derive(Debug)]
pub struct TernObject {
    /// The object. Rust doesn't look at it.
    ctx: NonNull<c_void>,
}

// Only Swift can make one: the field is private, and nothing here but the tests has a constructor.
// SAFETY: every function that takes one from Swift asks for an object that any thread may use.
unsafe impl Send for TernObject {}
// SAFETY: as above, also from several threads at once.
unsafe impl Sync for TernObject {}

impl TernObject {
    /// What to pass to the functions in the table. Valid until `release` got it.
    #[must_use]
    pub fn ctx(&self) -> NonNull<c_void> {
        self.ctx
    }
}

/// Stands in for Swift's side.
#[cfg(test)]
impl TernObject {
    /// Swift's `TernObject(retaining:)`. `ctx` points to the `T`.
    pub fn retaining<T>(object: &Arc<T>) -> Self
    where
        T: Send + Sync,
    {
        let ctx = Arc::into_raw(object.clone()).cast_mut().cast();
        Self {
            ctx: NonNull::new(ctx).unwrap(),
        }
    }

    /// The `release` that goes with `retaining`, for the same `T`.
    pub extern "C" fn release<T>(ctx: NonNull<c_void>) {
        // SAFETY: called once, for the reference that `into_raw` gave away.
        drop(unsafe { Arc::from_raw(ctx.cast::<T>().as_ptr()) });
    }
}
