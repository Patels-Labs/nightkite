// SPDX-License-Identifier: Apache-2.0
//! C functions for the iPhone app, declared in `include/night_remote.h`. Each blocks its caller, so call them off
//! the main thread. A link the Mac lets in becomes a plain socket carrying the ordinary frame protocol, which the
//! app reads and writes as it would nightd's own socket.

use std::ffi::{CStr, c_char, c_int};
use std::os::fd::IntoRawFd;
use std::sync::OnceLock;

use crate::link::{self, Handshaken, Via};

/// What a call has to say: the digits to compare while pairing, how the Mac was reached, or what went wrong.
#[repr(C)]
pub struct NightResult {
    pub digits: [c_char; 8],
    pub via: [c_char; 64],
    pub error: [c_char; 256],
}

/// A device past the handshake, waiting for the Mac's verdict.
pub struct NightLink(Handshaken);

fn runtime() -> &'static tokio::runtime::Runtime {
    static RT: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
    RT.get_or_init(|| tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_all().build().expect("a runtime"))
}

/// Copies `s` into a C buffer, cut short at a character boundary if it must be, always NUL-terminated.
fn put(buf: &mut [c_char], s: &str) {
    let mut end = s.len().min(buf.len() - 1);
    while !s.is_char_boundary(end) {
        end -= 1;
    }
    for (d, b) in buf.iter_mut().zip(&s.as_bytes()[..end]) {
        *d = *b as c_char;
    }
    buf[end] = 0;
}

unsafe fn text<'a>(p: *const c_char) -> Option<&'a str> {
    if p.is_null() { None } else { unsafe { CStr::from_ptr(p) }.to_str().ok() }
}

/// A new private key for this device: 32 bytes into `private_key`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn night_new_key(private_key: *mut u8) {
    let key = link::new_key();
    unsafe { std::ptr::copy_nonoverlapping(key.as_ptr(), private_key, 32) };
}

/// Reaches the Mac a `nightkite://pair` link describes and runs the handshake: pairing (`pair`, with the link's
/// one-time secret) or connecting as a paired device (the secret, if any, is ignored). `private_key` is 32 bytes;
/// `name` is what the Mac shows. Returns the link waiting for the Mac's verdict, with the digits and the way it
/// went in `out`; or null, with the reason in `out->error`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn night_dial(url: *const c_char, private_key: *const u8, name: *const c_char, pair: bool, out: *mut NightResult) -> *mut NightLink {
    if out.is_null() {
        return std::ptr::null_mut();
    }
    let out = unsafe { &mut *out };
    put(&mut out.digits, "");
    put(&mut out.via, "");
    put(&mut out.error, "");
    if private_key.is_null() {
        put(&mut out.error, "no key");
        return std::ptr::null_mut();
    }
    let (Some(url), Some(name)) = (unsafe { text(url) }, unsafe { text(name) }) else {
        put(&mut out.error, "a link or name that isn't text");
        return std::ptr::null_mut();
    };
    let me = unsafe { std::slice::from_raw_parts(private_key, 32) };
    let (mac, secret) = match link::parse(url) {
        Ok(m) => m,
        Err(e) => {
            put(&mut out.error, &e);
            return std::ptr::null_mut();
        }
    };
    if pair && secret.is_none() {
        put(&mut out.error, "this link has no pairing code in it");
        return std::ptr::null_mut();
    }
    let secret = if pair { secret } else { None };
    match runtime().block_on(link::dial(&mac, me, secret.as_ref(), name)) {
        Ok(h) => {
            put(&mut out.digits, &h.digits);
            put(&mut out.via, &via(h.via));
            Box::into_raw(Box::new(NightLink(h)))
        }
        Err(e) => {
            put(&mut out.error, &e.to_string());
            std::ptr::null_mut()
        }
    }
}

/// How the Mac was reached, in words for a person.
fn via(v: Via) -> String {
    match v {
        Via::Direct(a) => match a.ip() {
            std::net::IpAddr::V4(ip) if ip.octets()[0] == 100 && (64..128).contains(&ip.octets()[1]) => "direct over Tailscale".into(),
            ip if ip.is_loopback() => "direct, on this Mac".into(),
            _ => "direct on your network".into(),
        },
        Via::Relay => "through your relay".into(),
    }
}

/// Waits for the Mac's verdict and frees `link`. Let in: a socket's file descriptor, carrying the frame protocol
/// (close it to leave). Refused or failed: -1, with the reason in `out->error`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn night_verdict(link: *mut NightLink, out: *mut NightResult) -> c_int {
    if link.is_null() || out.is_null() {
        return -1;
    }
    let out = unsafe { &mut *out };
    put(&mut out.error, "");
    let NightLink(h) = *unsafe { Box::from_raw(link) };
    let rt = runtime();
    match rt.block_on(h.verdict()) {
        Ok(Some(l)) => match rt.block_on(async { l.pump() }) {
            Ok(socket) => socket.into_raw_fd(),
            Err(e) => {
                put(&mut out.error, &e.to_string());
                -1
            }
        },
        Ok(None) => {
            put(&mut out.error, "the Mac refused this device");
            -1
        }
        Err(_) => {
            put(&mut out.error, "the Mac went away before answering");
            -1
        }
    }
}

/// Gives up on a link before its verdict (the Mac drops its prompt) and frees it.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn night_link_free(link: *mut NightLink) {
    if !link.is_null() {
        let NightLink(h) = *unsafe { Box::from_raw(link) };
        h.close();
    }
}
