//! SSH for Tern: the protocol from russh, the cryptography from AWS-LC where russh allows it.
//!
//! The app is Swift. This crate gives it a C interface (`include/tern_ssh.h`) and leaves three
//! things on the Swift side:
//! - **I/O.** Swift opens the socket with Network.framework and hands over the bytes, so
//!   connections follow the phone's network settings: VPN, private relay, cellular and local
//!   network permission.
//! - **Scheduling.** Swift's concurrency runtime polls the futures. See [`task`].
//! - **Secrets at rest.** The Keychain, Face ID and the Secure Enclave. A key in the enclave signs
//!   through a callback.
#![warn(
    missing_docs,
    unsafe_op_in_unsafe_fn,
    clippy::must_use_candidate,
    clippy::needless_for_each,
    clippy::undocumented_unsafe_blocks,
    clippy::unwrap_used
)]

mod algorithms;
mod error;
pub mod ffi;
mod keys;
mod object;
mod ssh;
mod task;
// Miri can't run AWS-LC, which is C and assembly.
#[cfg(all(test, not(miri)))]
mod tests;
mod transport;

pub use error::TernErrorCode;
pub use keys::TernKeyKind;
pub use object::TernObject;
pub use task::{TernSpawn, TernTask, TernWaker, TernWakerVTable};
pub use transport::{
    TernIoStatus, TernReceiveReply, TernSendReply, TernTransport, TernTransportVTable,
};
