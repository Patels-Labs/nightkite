// SPDX-License-Identifier: Apache-2.0
//! The device's end: reach the Mac (on its own network or Tailscale first, then through its relay server), run the
//! Noise handshake, hear its verdict, then carry the ordinary frame protocol over a plain socket.

use std::io;
use std::net::{IpAddr, SocketAddr};
use std::sync::Arc;
use std::time::Duration;

use snow::StatelessTransportState;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use crate::wire;

/// How long the Mac's own addresses get before the relay is tried.
const DIRECT_WAIT: Duration = Duration::from_secs(3);
const HANDSHAKE_WAIT: Duration = Duration::from_secs(10);

/// A Mac, as its pairing link describes it.
/// ponytail: its addresses are the ones it had when you paired; Bonjour would find it again after they change.
/// No `Debug`: the relay's token is in it.
#[derive(Clone, PartialEq, Eq)]
pub struct Mac {
    pub key: [u8; 32],
    pub port: Option<u16>,
    pub hosts: Vec<IpAddr>,
    pub relay: Option<nightkite_relay::Server>,
}

/// Reads a `nightkite://pair?key=…&secret=…&port=…&hosts=…&relay=…` link: the Mac, and the one-time secret if it has
/// one (a link kept after pairing needn't). A device paired before the app was renamed kept a `loom://` one.
pub fn parse(link: &str) -> Result<(Mac, Option<[u8; 32]>), String> {
    let query = ["nightkite", "loom"].iter().find_map(|s| link.strip_prefix(s)?.strip_prefix("://pair?")).ok_or("not a Nightkite pairing link")?;
    let (mut key, mut secret, mut port, mut hosts, mut relay) = (None, None, None, Vec::new(), None);
    for pair in query.split('&') {
        let (k, v) = pair.split_once('=').ok_or("a broken pairing link")?;
        let bytes32 = |v: &str| wire::unhex(v).and_then(|b| <[u8; 32]>::try_from(b).ok()).ok_or("a broken pairing link");
        match k {
            "key" => key = Some(bytes32(v)?),
            "secret" => secret = Some(bytes32(v)?),
            "port" => port = Some(v.parse::<u16>().ok().filter(|p| *p != 0).ok_or("a broken pairing link")?),
            "hosts" => hosts = v.split(',').filter(|h| !h.is_empty()).map(|h| h.parse::<IpAddr>().map_err(|_| "a broken pairing link")).collect::<Result<_, _>>()?,
            "relay" => relay = Some(v.parse::<nightkite_relay::Server>()?),
            _ => {} // from a newer Nightkite
        }
    }
    let key = key.ok_or("a pairing link without the Mac's key")?;
    // A link is only a QR code away from a stranger: a few addresses, never thousands to dial at once.
    if hosts.len() > 8 {
        return Err("a pairing link with too many addresses".into());
    }
    if (port.is_none() || hosts.is_empty()) && relay.is_none() {
        return Err("the link doesn't say how to reach the Mac".into());
    }
    Ok((Mac { key, port, hosts, relay }, secret))
}

/// The way a device reached its Mac.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Via {
    Direct(SocketAddr),
    Relay,
}

/// A device past the handshake, waiting for the Mac's verdict. While pairing, both screens show `digits` now.
pub struct Handshaken {
    link: Link,
    pub digits: String,
    pub via: Via,
}

/// A device the Mac let in.
pub struct Link {
    conn: quinn::Connection,
    tx: quinn::SendStream,
    rx: quinn::RecvStream,
    t: StatelessTransportState,
    sent: u64,
    got: u64,
    _endpoint: Option<quinn::Endpoint>,
}

/// Reaches the Mac and runs the handshake: pairing with `secret` (from a fresh link), else as a paired device.
/// `me` is this device's private key; `name` is what the Mac shows while pairing.
pub async fn dial(mac: &Mac, me: &[u8], secret: Option<&[u8; 32]>, name: &str) -> io::Result<Handshaken> {
    let (conn, mut tx, mut rx, via, endpoint) = reach(mac).await?;
    let shake = async {
        let b = snow::Builder::new(if secret.is_some() { wire::PAIR } else { wire::CONNECT }.parse().expect("valid pattern"));
        let b = b.local_private_key(me).and_then(|b| b.remote_public_key(&mac.key)).map_err(io::Error::other)?;
        let mut hs = match secret {
            Some(s) => b.psk(1, s).and_then(|b| b.build_initiator()),
            None => b.build_initiator(),
        }
        .map_err(io::Error::other)?;
        tx.write_all(if secret.is_some() { b"P" } else { b"C" }).await?;
        let mut m = [0u8; 256];
        // At most 64 bytes, cut at a character: the whole first message must fit its 256.
        let mut end = name.len().min(64);
        while !name.is_char_boundary(end) {
            end -= 1;
        }
        let name = &name[..end];
        let n = hs.write_message(name.as_bytes(), &mut m).map_err(io::Error::other)?;
        wire::send_msg(&mut tx, &m[..n]).await?;
        // The Mac closes without answering when the code is wrong, used or old, or this device isn't paired.
        let msg2 = wire::recv_msg(&mut rx).await.map_err(|e| match e.kind() {
            io::ErrorKind::UnexpectedEof => io::Error::other(refusal(secret.is_some())),
            _ => io::Error::other("lost the connection to the Mac"),
        })?;
        hs.read_message(&msg2, &mut m).map_err(io::Error::other)?;
        let digits = wire::digits(hs.get_handshake_hash());
        io::Result::Ok((digits, hs.into_stateless_transport_mode().map_err(io::Error::other)?))
    };
    let (digits, t) = tokio::time::timeout(HANDSHAKE_WAIT, shake).await.map_err(|_| io::Error::other("the Mac didn't answer"))??;
    Ok(Handshaken { link: Link { conn, tx, rx, t, sent: 0, got: 0, _endpoint: endpoint }, digits, via })
}

fn refusal(pairing: bool) -> &'static str {
    match pairing {
        true => "the Mac didn't take this code: it may have been used or expired, so show a new one",
        false => "the Mac doesn't know this device any more: pair it again",
    }
}

type Path = (quinn::Connection, quinn::SendStream, quinn::RecvStream, Via, Option<quinn::Endpoint>);

/// The Mac's own addresses at once (the first to answer wins), then its relay server.
/// ponytail: the race is won by the first QUIC connection, not the first handshake, so another Nightkite Mac that now
/// has one of these addresses wins it and the handshake fails; fall back to the relay then if that shows.
async fn reach(mac: &Mac) -> io::Result<Path> {
    let mut why = Vec::new();
    if let Some(port) = mac.port.filter(|_| !mac.hosts.is_empty()) {
        let mut tries = tokio::task::JoinSet::new();
        for ip in &mac.hosts {
            tries.spawn(direct(SocketAddr::new(*ip, port)));
        }
        let first = tokio::time::timeout(DIRECT_WAIT, async {
            while let Some(r) = tries.join_next().await {
                if let Ok(Ok(path)) = r {
                    return Some(path);
                }
            }
            None
        })
        .await;
        tries.abort_all();
        match first {
            Ok(Some(path)) => return Ok(path),
            _ => why.push("not on its network"),
        }
    }
    if let Some(server) = &mac.relay {
        match nightkite_relay::join(server, &mac.key).await {
            Ok(p) => return Ok((p.conn, p.tx, p.rx, Via::Relay, None)),
            Err(e) if e.to_string() == "offline" => return Err(io::Error::other("the Mac isn't connected to its relay: is it asleep, or is Relay off?")),
            Err(e) => return Err(io::Error::other(format!("can't reach the Mac's relay ({e})"))),
        }
    }
    why.push("no relay server set");
    Err(io::Error::other(format!("can't reach the Mac: {}", why.join(", "))))
}

async fn direct(addr: SocketAddr) -> io::Result<Path> {
    let local = if addr.is_ipv6() { SocketAddr::from(([0u16; 8], 0)) } else { SocketAddr::from(([0, 0, 0, 0], 0)) };
    let endpoint = quinn::Endpoint::client(local)?;
    let conn = endpoint.connect_with(client_config()?, addr, "loom").map_err(io::Error::other)?.await.map_err(io::Error::other)?;
    let (tx, rx) = conn.open_bi().await.map_err(io::Error::other)?;
    Ok((conn, tx, rx, Via::Direct(addr), Some(endpoint)))
}

impl Handshaken {
    /// The Mac's answer: let in, or refused (None). While pairing it comes once you accept or refuse on the Mac.
    pub async fn verdict(mut self) -> io::Result<Option<Link>> {
        let l = &mut self.link;
        // The Mac waits two minutes for you to answer; a little longer here, so its own "no" arrives first.
        let answer = tokio::time::timeout(Duration::from_secs(150), wire::read_sealed(&mut l.rx, &l.t, &mut l.got))
            .await
            .map_err(|_| io::Error::other("the Mac didn't answer"))??;
        Ok((answer == b"y").then_some(self.link))
    }

    /// Gives up: the Mac drops its prompt at once.
    pub fn close(&self) {
        self.link.conn.close(0u32.into(), b"gone");
    }
}

impl Link {
    /// Carries the frame protocol between the sealed stream and a plain socket, in the background on the current
    /// tokio runtime, and gives the other end of that socket. Closing it ends the link.
    pub fn pump(self) -> io::Result<std::os::unix::net::UnixStream> {
        let (ours, theirs) = std::os::unix::net::UnixStream::pair()?;
        // A write after the other end has gone must fail, not raise SIGPIPE: nothing in an iPhone app ignores it.
        for s in [&ours, &theirs] {
            let on: libc::c_int = 1;
            let fd = std::os::fd::AsRawFd::as_raw_fd(s);
            unsafe { libc::setsockopt(fd, libc::SOL_SOCKET, libc::SO_NOSIGPIPE, (&on as *const libc::c_int).cast(), size_of::<libc::c_int>() as libc::socklen_t) };
        }
        ours.set_nonblocking(true)?;
        let ours = tokio::net::UnixStream::from_std(ours)?;
        let Link { conn, mut tx, mut rx, t, mut sent, mut got, _endpoint } = self;
        tokio::spawn(async move {
            let (mut from_app, mut to_app) = ours.into_split();
            let up = async {
                let mut buf = vec![0u8; wire::CHUNK];
                loop {
                    let n = from_app.read(&mut buf).await?;
                    if n == 0 {
                        return io::Result::Ok(());
                    }
                    wire::write_sealed(&mut tx, &t, &mut sent, &buf[..n]).await?;
                }
            };
            let down = async {
                loop {
                    let plain = wire::read_sealed(&mut rx, &t, &mut got).await?;
                    to_app.write_all(&plain).await?;
                }
                #[allow(unreachable_code)]
                io::Result::Ok(())
            };
            let app_left = tokio::select! { r = up => r.is_ok(), _ = down => false };
            if app_left {
                // What the app wrote last (ending a session, say) still reaches the Mac.
                let _ = tx.finish();
                let _ = tokio::time::timeout(Duration::from_secs(2), tx.stopped()).await;
            }
            conn.close(0u32.into(), b"bye");
            drop(_endpoint);
        });
        Ok(theirs)
    }
}

/// This device's public key, from its private one.
pub fn public_key(private: &[u8]) -> [u8; 32] {
    let mut dh = snow::resolvers::CryptoResolver::resolve_dh(&snow::resolvers::DefaultResolver, &snow::params::DHChoice::Curve25519).expect("X25519");
    dh.set(private);
    dh.pubkey().try_into().expect("32 bytes")
}

/// A new private key for this device.
pub fn new_key() -> [u8; 32] {
    let kp = snow::Builder::new(wire::CONNECT.parse().expect("valid pattern")).generate_keypair().expect("randomness");
    kp.private.try_into().expect("32 bytes")
}

/// QUIC's certificate is never checked: Noise authenticates the Mac by the key in the pairing link.
fn client_config() -> io::Result<quinn::ClientConfig> {
    let mut tls = rustls::ClientConfig::builder_with_provider(provider())
        .with_protocol_versions(&[&rustls::version::TLS13])
        .map_err(io::Error::other)?
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(AnyCert))
        .with_no_client_auth();
    tls.alpn_protocols = vec![wire::ALPN.to_vec()];
    let mut config = quinn::ClientConfig::new(Arc::new(quinn::crypto::rustls::QuicClientConfig::try_from(tls).map_err(io::Error::other)?));
    let mut transport = quinn::TransportConfig::default();
    transport.keep_alive_interval(Some(Duration::from_secs(10)));
    transport.max_idle_timeout(Some(Duration::from_secs(25).try_into().expect("in range")));
    // How much the Mac may have on its way to here: more would be old screens a slow link has yet to show.
    transport.stream_receive_window((256u32 << 10).into());
    config.transport_config(Arc::new(transport));
    Ok(config)
}

fn provider() -> Arc<rustls::crypto::CryptoProvider> {
    #[allow(deprecated)]
    Arc::new(rustls::crypto::ring::default_provider())
}

#[derive(Debug)]
struct AnyCert;

use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};

impl ServerCertVerifier for AnyCert {
    fn verify_server_cert(&self, _: &CertificateDer<'_>, _: &[CertificateDer<'_>], _: &ServerName<'_>, _: &[u8], _: UnixTime) -> Result<ServerCertVerified, rustls::Error> {
        Ok(ServerCertVerified::assertion())
    }
    fn verify_tls12_signature(&self, _: &[u8], _: &CertificateDer<'_>, _: &rustls::DigitallySignedStruct) -> Result<HandshakeSignatureValid, rustls::Error> {
        Ok(HandshakeSignatureValid::assertion())
    }
    fn verify_tls13_signature(&self, _: &[u8], _: &CertificateDer<'_>, _: &rustls::DigitallySignedStruct) -> Result<HandshakeSignatureValid, rustls::Error> {
        Ok(HandshakeSignatureValid::assertion())
    }
    fn supported_verify_schemes(&self) -> Vec<rustls::SignatureScheme> {
        provider().signature_verification_algorithms.supported_schemes()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pairing_links_read_strictly() {
        let k = "ab".repeat(32);
        let (mac, secret) = parse(&format!("nightkite://pair?key={k}&secret={}&port=7347&hosts=192.168.1.20,100.64.0.1", "01".repeat(32))).unwrap();
        assert_eq!((mac.port, mac.hosts.len(), mac.relay.is_none(), secret), (Some(7347), 2, true, Some([1; 32])));
        let (mac, secret) = parse(&format!("nightkite://pair?key={k}&relay=0123456789abcdef@relay.example.com:9")).unwrap();
        assert_eq!((mac.relay.unwrap().port, secret), (9, None), "kept after pairing: no secret");
        let old = parse(&format!("loom://pair?key={k}&port=7347&hosts=192.168.1.20")).unwrap().0;
        assert_eq!(old.port, Some(7347), "kept from before the rename");
        assert!(parse("https://example.com").is_err());
        assert!(parse(&format!("nightkite://pair?key={k}")).is_err(), "no way to reach it");
        assert!(parse("nightkite://pair?key=zz&port=1&hosts=1.2.3.4").is_err());
        assert!(parse(&format!("nightkite://pair?key={k}&port=1&hosts=not-an-ip")).is_err());
        assert!(parse(&format!("nightkite://pair?key={k}&port=0&hosts=1.2.3.4")).is_err());
        let many = (1..=9).map(|i| format!("10.0.0.{i}")).collect::<Vec<_>>().join(",");
        assert!(parse(&format!("nightkite://pair?key={k}&port=1&hosts={many}")).is_err(), "a few addresses, not thousands");
    }

    #[test]
    fn the_public_key_matches_the_private_one() {
        let kp = snow::Builder::new(wire::CONNECT.parse().unwrap()).generate_keypair().unwrap();
        assert_eq!(public_key(&kp.private).to_vec(), kp.public);
        assert_ne!(new_key(), new_key());
    }
}
