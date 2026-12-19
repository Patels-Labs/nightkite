// SPDX-License-Identifier: Apache-2.0
//! Relay's wire, shared by `nightd` (the Mac) and the device (`link`).
//!
//! A device opens one QUIC stream and writes a mode byte: `P` to pair (Noise IKpsk1, the one-time secret from the
//! pairing code as the PSK, checked on the device's first message, so a wrong code never gets an answer) or `C` to connect as a paired device (Noise IK). Then the two Noise handshake messages,
//! each `u16 len | bytes`. After that both directions are sealed messages, `u16 len | ciphertext`, each carrying at
//! most `CHUNK` bytes of a plain byte stream, which is the ordinary frame protocol. The Mac's first sealed message
//! is its verdict: `y` (go on) or `n` (refused, closed).
//!
//! QUIC's own TLS is there because QUIC requires it; its certificate is never checked. Noise is what authenticates
//! both ends, end to end, so a relay in the middle only ever sees sealed bytes.

use std::io;

use snow::StatelessTransportState;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

pub const PAIR: &str = "Noise_IKpsk1_25519_ChaChaPoly_BLAKE2s";
pub const CONNECT: &str = "Noise_IK_25519_ChaChaPoly_BLAKE2s";
pub const ALPN: &[u8] = b"nightkite/1";
const TAG: usize = 16;
/// Plain bytes per sealed message: Noise caps a message at 65,535 bytes, tag included.
pub const CHUNK: usize = 65535 - TAG;

pub async fn send_msg<W: AsyncWrite + Unpin>(w: &mut W, bytes: &[u8]) -> io::Result<()> {
    let len = u16::try_from(bytes.len()).map_err(|_| io::Error::other("message too long"))?;
    w.write_all(&len.to_le_bytes()).await?;
    w.write_all(bytes).await
}

pub async fn recv_msg<R: AsyncRead + Unpin>(r: &mut R) -> io::Result<Vec<u8>> {
    let mut len = [0u8; 2];
    r.read_exact(&mut len).await?;
    let mut buf = vec![0u8; u16::from_le_bytes(len) as usize];
    r.read_exact(&mut buf).await?;
    Ok(buf)
}

/// Seals `plain` in as many messages as it takes. `nonce` counts this direction's messages.
pub async fn write_sealed<W: AsyncWrite + Unpin>(w: &mut W, t: &StatelessTransportState, nonce: &mut u64, plain: &[u8]) -> io::Result<()> {
    let mut msg = vec![0u8; CHUNK + TAG];
    for chunk in plain.chunks(CHUNK) {
        let n = t.write_message(*nonce, chunk, &mut msg).map_err(io::Error::other)?;
        *nonce += 1;
        send_msg(w, &msg[..n]).await?;
    }
    Ok(())
}

/// The next sealed message's plain bytes. A message that doesn't open (tampered, replayed, reordered) is an error.
pub async fn read_sealed<R: AsyncRead + Unpin>(r: &mut R, t: &StatelessTransportState, nonce: &mut u64) -> io::Result<Vec<u8>> {
    let msg = recv_msg(r).await?;
    let mut plain = vec![0u8; msg.len()];
    let n = t.read_message(*nonce, &msg, &mut plain).map_err(io::Error::other)?;
    *nonce += 1;
    plain.truncate(n);
    Ok(plain)
}

/// The 4 digits both screens show while pairing, from the handshake hash: equal only if no one sat in between.
pub fn digits(handshake_hash: &[u8]) -> String {
    let n = u32::from_le_bytes(handshake_hash[..4].try_into().unwrap());
    format!("{:04}", n % 10_000)
}

pub fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

pub fn unhex(s: &str) -> Option<Vec<u8>> {
    if s.len() % 2 != 0 {
        return None;
    }
    (0..s.len()).step_by(2).map(|i| u8::from_str_radix(s.get(i..i + 2)?, 16).ok()).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pair() -> (StatelessTransportState, StatelessTransportState) {
        let b = || snow::Builder::new(CONNECT.parse().unwrap());
        let mac = b().generate_keypair().unwrap();
        let phone = b().generate_keypair().unwrap();
        let mut i = b().local_private_key(&phone.private).unwrap().remote_public_key(&mac.public).unwrap().build_initiator().unwrap();
        let mut r = b().local_private_key(&mac.private).unwrap().build_responder().unwrap();
        let (mut m, mut p) = ([0u8; 200], [0u8; 200]);
        let n = i.write_message(&[], &mut m).unwrap();
        r.read_message(&m[..n], &mut p).unwrap();
        let n = r.write_message(&[], &mut m).unwrap();
        i.read_message(&m[..n], &mut p).unwrap();
        assert_eq!(digits(i.get_handshake_hash()), digits(r.get_handshake_hash()));
        (i.into_stateless_transport_mode().unwrap(), r.into_stateless_transport_mode().unwrap())
    }

    #[tokio::test]
    async fn a_full_size_frame_crosses_in_chunks() {
        let (phone, mac) = pair();
        let (mut a, mut b) = tokio::io::duplex(1 << 16);
        let frame: Vec<u8> = (0..night_proto::MAX_FRAME + 9).map(|i| (i * 7) as u8).collect();
        let sent = frame.clone();
        let writer = tokio::spawn(async move {
            let mut nonce = 0;
            write_sealed(&mut a, &mac, &mut nonce, &sent).await.unwrap();
            nonce
        });
        let (mut got, mut nonce) = (Vec::new(), 0);
        while got.len() < frame.len() {
            got.extend(read_sealed(&mut b, &phone, &mut nonce).await.unwrap());
        }
        assert_eq!(got, frame);
        assert_eq!(writer.await.unwrap(), nonce);
        assert!(nonce > 1, "a frame over 64 KiB takes several messages");
    }

    #[tokio::test]
    async fn a_tampered_message_is_refused() {
        let (phone, mac) = pair();
        let mut wire = Vec::new();
        write_sealed(&mut wire, &mac, &mut 0, b"allow").await.unwrap();
        *wire.last_mut().unwrap() ^= 1;
        assert!(read_sealed(&mut wire.as_slice(), &phone, &mut 0).await.is_err());
    }

    #[test]
    fn hex_round_trips() {
        assert_eq!(unhex(&hex(&[0, 1, 0xab, 0xff])), Some(vec![0, 1, 0xab, 0xff]));
        assert_eq!(unhex("abc"), None);
        assert_eq!(unhex("zz"), None);
    }
}
