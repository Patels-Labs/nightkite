// SPDX-License-Identifier: Apache-2.0
// The device's end of Nightkite's Relay, from the loom-remote crate (core/loom-remote/src/ffi.rs).
// Every call blocks: make them off the main thread.
#pragma once
#include <stdbool.h>
#include <stdint.h>

typedef struct LoomLink LoomLink;

typedef struct {
    char digits[8];   // while pairing: the 4 digits both screens show
    char via[64];     // how the Mac was reached: "direct to 192.168.1.20", "through your relay"
    char error[256];  // what went wrong, in words for a person
} LoomResult;

// A new private key for this device: 32 bytes. Keep it in the Keychain.
void loom_new_key(uint8_t private_key[32]);

// Reaches the Mac in a nightkite://pair link and runs the handshake: pairing (with the link's one-time code) or
// connecting as a paired device. Null on failure, with out->error. `out` must not be null.
// The returned link is freed by exactly one of loom_verdict or loom_link_free, never both.
LoomLink *loom_dial(const char *url, const uint8_t private_key[32], const char *name, bool pair, LoomResult *out);

// Waits for the Mac's verdict (at most 150 s) and frees the link. Let in: a socket carrying the frame protocol,
// yours to close. Else -1. While it waits, don't free the link from another thread: to give up, close the app's
// pairing screen and let this return.
int loom_verdict(LoomLink *link, LoomResult *out);

// Gives up before the verdict and frees the link.
void loom_link_free(LoomLink *link);
