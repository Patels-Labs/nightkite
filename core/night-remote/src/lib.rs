// SPDX-License-Identifier: Apache-2.0
//! night-remote: the Relay wire, shared by nightd and its devices, and the device's end of it (`link`), with C
//! functions for the iPhone app (`ffi`, declared in `include/night_remote.h`).

pub mod ffi;
pub mod link;
pub mod wire;
