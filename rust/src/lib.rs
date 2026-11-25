//! PokeChat in Rust: the part that can be embedded in a **native** host.
//!
//! The original PokeChat is a browser overlay (`pokechat.js`) plus a tiny
//! Python server and a `data/` directory. A native host (for example the
//! Artilume Studio desktop app) cannot use a browser overlay, so this crate
//! provides the same pieces as libraries:
//!
//! - [`model::Feedback`] — one entry, byte-compatible with `data/<ts>.json`
//!   written by the web client;
//! - [`store::Store`] — the `pending -> processing -> done` file protocol, so
//!   `scripts/watch.py` keeps working against the same inbox;
//! - [`registry::Registry`] — per-frame list of pickable components with
//!   hit-testing, which is how a native host turns "click this widget" into a
//!   [`model::Feedback`].
//!
//! Nothing here depends on a UI toolkit: the host draws its own overlay and
//! composer, and calls the registry to decide what was picked. The egui widget
//! layer for the reference host lives outside this crate.

#![forbid(unsafe_code)]
#![warn(missing_docs)]

pub mod model;
pub mod registry;
pub mod store;

pub use model::Feedback;
pub use registry::{Bounds, Registry, Target};
pub use store::{timestamp_utc, Error, Status, Store};
