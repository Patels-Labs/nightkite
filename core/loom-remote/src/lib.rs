// SPDX-License-Identifier: Apache-2.0
//! loom-remote: the Relay wire, shared by loomd and its devices, and the device's end of it (`link`), with C
//! functions for the iPhone app (`ffi`, declared in `include/loom_remote.h`).

pub mod ffi;
pub mod link;
pub mod wire;
