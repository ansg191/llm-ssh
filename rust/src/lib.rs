//! SSH for Tern: the protocol from russh, the cryptography from AWS-LC where russh allows it.
//!
//! The app is Swift. This crate gives it a C interface (`include/tern_ssh.h`) and leaves three
//! things on the Swift side:
//! - **I/O.** Swift opens the socket with Network.framework and hands over the bytes, so
//!   connections follow the phone's network settings: VPN, private relay, cellular and local
//!   network permission.
//! - **Scheduling.** Swift's concurrency runtime polls the futures. See [`TernTask`].
//! - **Secrets at rest.** The Keychain, Face ID and the Secure Enclave. A key in the enclave signs
//!   through a callback.
//!
//! It also reads tmux's control mode, which keeps shells running on the server between connections.
// Without `clippy::exhaustive_structs`: callers fill in most of the structs themselves, and in C a
// new field breaks them either way. The one that only Rust fills in is `non_exhaustive`.
#![warn(
    missing_debug_implementations,
    missing_docs,
    unsafe_op_in_unsafe_fn,
    clippy::exhaustive_enums,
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
mod tmux;
mod transport;

pub use error::TernErrorCode;
pub use keys::TernKeyKind;
pub use object::TernObject;
pub use task::{TernSpawn, TernTask, TernWaker, TernWakerVTable};
pub use transport::{
    TernIoStatus, TernReceiveReply, TernSendReply, TernTransport, TernTransportVTable,
};
