// SPDX-License-Identifier: Apache-2.0
//! Relay: other devices reach this Mac's agents over QUIC, sealed end to end with Noise (the wire is in
//! `night_remote::wire`). A paired device speaks the ordinary frame protocol, as the app does, through a socket pair into
//! `connection`, which limits what it may ask (`allowed`).
//!
//! Two switches, both off to begin with: `connect` (devices may connect and watch; with it off nothing listens) and
//! `answer` (they may also act: answer prompts, type into terminals, message and stop chats). Saved beside the
//! socket in `nightd.relay.json`, 0600: this Mac's private key, the paired devices, the switches and the relay server.
//!
//! Devices reach this Mac directly (same network, Tailscale) on UDP 7347, or through a nightkite-relay server the user
//! hosts: while `connect` is on and a server is set, the Mac stays registered with it under its public key, and
//! each device the relay joins to it arrives as a stream, handled exactly like a direct device. The relay only ever
//! carries sealed bytes.

use std::collections::HashMap;
use std::io;
use std::net::{Ipv4Addr, SocketAddr};
use std::path::PathBuf;
use std::rc::Rc;
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use night_proto::{ClientMsg, DaemonMsg, RelayDevice};
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::{oneshot, Notify};

use night_remote::wire::{self, hex, unhex};
use crate::{connection, reply, Shared};

const DEFAULT_PORT: u16 = 7347;
const OFFER_SECS: u64 = 600;
/// Devices still in their handshake at once; more are turned away.
const HANDSHAKES: u32 = 16;
const HANDSHAKE_WAIT: Duration = Duration::from_secs(10);
const PAIR_WAIT: Duration = Duration::from_secs(120);

#[derive(Serialize, Deserialize, Default)]
struct Saved {
    key: String,
    devices: Vec<Paired>,
    connect: bool,
    answer: bool,
    #[serde(default)]
    server: Option<String>,
}

#[derive(Serialize, Deserialize, Clone)]
struct Paired {
    name: String,
    key: String,
    added: u64,
}

pub struct Relay {
    path: PathBuf,
    private: Vec<u8>,
    public: Vec<u8>,
    devices: Vec<Paired>,
    connect: bool,
    pub answer: bool,
    offer: Option<Offer>,
    /// The device waiting for you to compare digits, by its digits: true lets it in.
    pending: Option<(String, oneshot::Sender<bool>)>,
    handshakes: u32,
    /// The same, for devices coming through the relay server: kept apart, so whoever has its token can't crowd out
    /// devices nearby.
    relayed_handshakes: u32,
    endpoint: Option<quinn::Endpoint>,
    bound: Option<SocketAddr>,
    /// Connected devices, by their connection's id.
    pub live: HashMap<u64, Live>,
    server: Option<nightkite_relay::Server>,
    /// Counts the times this Mac started reaching the relay; an older attempt that sees a newer number stops.
    reaching: u64,
    /// This Mac's registration with the relay, while it has one.
    registered: Option<quinn::Connection>,
    /// Why the last try to reach the relay failed.
    problem: Option<String>,
}

/// How a device got here: straight to this Mac, or piped through the relay server.
enum Link {
    Direct(quinn::Incoming),
    Relayed(quinn::SendStream, quinn::RecvStream),
}

struct Offer {
    secret: [u8; 32],
    expires: u64,
}

pub struct Live {
    key: String,
    kill: Rc<Notify>,
}

fn builder(pattern: &str) -> snow::Builder<'_> {
    snow::Builder::new(pattern.parse().expect("a valid Noise pattern"))
}

fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

impl Relay {
    pub fn load(path: PathBuf) -> Relay {
        let saved: Saved = match std::fs::read(&path) {
            Err(_) => Saved::default(),
            Ok(b) => serde_json::from_slice(&b).unwrap_or_else(|e| {
                // A new key would unpair every device: keep the old file for a person to look at.
                let bad = path.with_extension("json.bad");
                eprintln!("nightd: can't read {} ({e}); moved to {}, devices must pair again", path.display(), bad.display());
                let _ = std::fs::rename(&path, &bad);
                Saved::default()
            }),
        };
        let (private, fresh) = match unhex(&saved.key).filter(|k| k.len() == 32) {
            Some(k) => (k, false),
            None => (builder(wire::CONNECT).generate_keypair().expect("randomness").private, true),
        };
        // The public key, from the private one.
        let mut dh = snow::resolvers::CryptoResolver::resolve_dh(&snow::resolvers::DefaultResolver, &snow::params::DHChoice::Curve25519).expect("X25519");
        dh.set(&private);
        let public = dh.pubkey().to_vec();
        let server = saved.server.and_then(|s| s.parse().ok());
        let relay = Relay {
            path,
            private,
            public,
            devices: saved.devices,
            connect: saved.connect,
            answer: saved.answer,
            offer: None,
            pending: None,
            handshakes: 0,
            relayed_handshakes: 0,
            endpoint: None,
            bound: None,
            live: HashMap::new(),
            server,
            reaching: 0,
            registered: None,
            problem: None,
        };
        if fresh {
            relay.save();
        }
        relay
    }

    fn save(&self) {
        let saved = Saved { key: hex(&self.private), devices: self.devices.clone(), connect: self.connect, answer: self.answer, server: self.server.as_ref().map(|s| s.to_string()) };
        let tmp = self.path.with_extension("json.tmp");
        let write = || -> io::Result<()> {
            use std::os::unix::fs::OpenOptionsExt;
            let mut f = std::fs::OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&tmp)?;
            io::Write::write_all(&mut f, &serde_json::to_vec_pretty(&saved).expect("relay state serializes"))?;
            std::fs::rename(&tmp, &self.path)
        };
        if let Err(e) = write() {
            eprintln!("nightd: can't save {}: {e}", self.path.display());
        }
    }

    pub fn status(&self) -> DaemonMsg {
        let online: Vec<&str> = self.live.values().map(|l| l.key.as_str()).collect();
        let devices = self.devices.iter().map(|p| RelayDevice { name: p.name.clone(), key: p.key.clone(), added: p.added, online: online.contains(&p.key.as_str()) }).collect();
        let pairing = self.pending.as_ref().map(|(digits, _)| digits.clone());
        DaemonMsg::Relay {
            connect: self.connect,
            answer: self.answer,
            port: self.bound.map(|a| a.port()),
            devices,
            pairing,
            server: self.server.as_ref().map(|s| s.to_string()),
            reached: self.registered.is_some(),
            problem: self.problem.clone(),
        }
    }
}

/// What a device may ask. Watching always; with `answer` ("Let devices control agents") also answering, messaging
/// and stopping agents, starting and resuming them, ending them and switching their view, as you would on the Mac.
/// Raw programs, resizing (it would reflow the Mac's terminal), folders, deleting, settings and Relay itself stay
/// with the Mac.
/// ponytail: no Search yet: one search at a time daemon-wide, so a device's would cancel the app's.
pub fn allowed(msg: &ClientMsg, answer: bool) -> Result<(), String> {
    use ClientMsg::*;
    match msg {
        // A bare shell from a device would run anything: agents only.
        NewSession { agent: night_proto::Agent::Shell, .. } => Err("devices can start agents, not shells".into()),
        Hello { .. } | Subscribe | Attach { .. } | Detach { .. } | Peek { .. } | Diff { .. } | WatchFiles { .. } | UnwatchFiles { .. } | ChatAttach { .. } | ChatDetach { .. } => Ok(()),
        ChatAnswer { .. } | ChatSend { .. } | ChatSet { .. } | ChatInterrupt { .. } | NewSession { .. } | ResumeSession { .. } | EndSession { .. } | SetView { .. } if answer => Ok(()),
        ChatAnswer { .. } | ChatSend { .. } | ChatSet { .. } | ChatInterrupt { .. } | NewSession { .. } | ResumeSession { .. } | EndSession { .. } | SetView { .. } => {
            Err("controlling agents from devices is turned off on the Mac (Settings › Relay)".into())
        }
        _ => Err("devices can't do that".into()),
    }
}

/// The `Relay…` requests, from the app.
pub fn handle(msg: ClientMsg, daemon: &Shared) -> Result<DaemonMsg, String> {
    match msg {
        ClientMsg::RelaySet { connect, answer, server } => {
            let server = match server.as_deref().map(str::trim) {
                None => None,
                Some("") => Some(None),
                Some(s) => Some(Some(s.parse::<nightkite_relay::Server>()?)),
            };
            let (was, is, moved) = {
                let mut d = daemon.borrow_mut();
                let was = d.relay.connect;
                d.relay.connect = connect.unwrap_or(was);
                d.relay.answer = answer.unwrap_or(d.relay.answer);
                let moved = server.as_ref().is_some_and(|s| *s != d.relay.server);
                if let Some(s) = server {
                    d.relay.server = s;
                }
                d.relay.save();
                (was, d.relay.connect, moved)
            };
            match (was, is) {
                (false, true) => start(daemon),
                (true, false) => stop(daemon),
                (true, true) if moved => {
                    leave(daemon);
                    reach(daemon);
                    tell(daemon);
                }
                _ => tell(daemon),
            }
            Ok(DaemonMsg::Done)
        }
        ClientMsg::RelayPair { name } => {
            let mut d = daemon.borrow_mut();
            if !d.relay.connect || (d.relay.bound.is_none() && d.relay.server.is_none()) {
                return Err("turn on “Allow devices to connect” first".into());
            }
            let mut secret = [0u8; 32];
            unsafe { libc::arc4random_buf(secret.as_mut_ptr().cast(), secret.len()) };
            let expires = now() + OFFER_SECS;
            d.relay.offer = Some(Offer { secret, expires });
            let mut url = format!("nightkite://pair?key={}&secret={}", hex(&d.relay.public), hex(&secret));
            if let Some(bound) = d.relay.bound {
                let hosts = if bound.ip().is_unspecified() { hosts() } else { vec![bound.ip().to_string()] };
                url += &format!("&port={}&hosts={}", bound.port(), hosts.join(","));
            }
            if let Some(name) = name.as_deref().map(str::trim).filter(|n| !n.is_empty()) {
                url += &format!("&name={}", escape(&name.chars().take(60).collect::<String>()));
            }
            if let Some(server) = &d.relay.server {
                url += &format!("&relay={server}"); // the token, host and port use no character a link would escape (check_token)
            }
            Ok(DaemonMsg::RelayOffer { url, expires })
        }
        ClientMsg::RelayConfirm { digits, accept } => {
            let mut d = daemon.borrow_mut();
            // The digits say which device this answers, so a newer one that took its place can't be let in by it.
            if d.relay.pending.as_ref().is_none_or(|(p, _)| *p != digits) {
                return Err("that device is no longer pairing".into());
            }
            let (_, pending) = d.relay.pending.take().expect("checked");
            pending.send(accept).map_err(|_| "that device gave up".to_string())?;
            Ok(DaemonMsg::Done)
        }
        ClientMsg::RelayForget { key } => {
            {
                let mut d = daemon.borrow_mut();
                d.relay.devices.retain(|p| p.key != key);
                d.relay.save();
                d.relay.live.values().filter(|l| l.key == key).for_each(|l| l.kill.notify_one());
            }
            tell(daemon);
            Ok(DaemonMsg::Done)
        }
        _ => unreachable!("only Relay requests come here"),
    }
}

/// Sends Relay's state to the app's subscribers (never to devices).
/// ponytail: a full queue drops it, so Settings can lag until the next change; resync it with the rest if that shows.
pub fn tell(daemon: &Shared) {
    tell_msg(daemon, daemon.borrow().relay.status());
}

fn tell_msg(daemon: &Shared, msg: DaemonMsg) {
    let frame = reply(None, msg);
    let d = daemon.borrow();
    for (conn, out) in &d.subscribers {
        if !d.relay.live.contains_key(conn) {
            let _ = out.try_send(frame.clone());
        }
    }
}

/// Starts listening, if `connect` is on. The port can still be held for a moment by a daemon handing over to this
/// one, so it retries for a couple of seconds.
pub fn start(daemon: &Shared) {
    if !daemon.borrow().relay.connect {
        return;
    }
    reach(daemon);
    let addr = std::env::var("NIGHTKITE_DEVICE_ADDR").ok().and_then(|a| a.parse().ok()).unwrap_or(SocketAddr::from((Ipv4Addr::UNSPECIFIED, DEFAULT_PORT)));
    let daemon = daemon.clone();
    tokio::task::spawn_local(async move {
        let mut tries = 0;
        let endpoint = loop {
            match server_config().and_then(|c| quinn::Endpoint::server(c, addr)) {
                Ok(e) => break e,
                Err(e) if e.kind() == io::ErrorKind::AddrInUse && tries < 10 => tries += 1,
                // ponytail: gives up until the switch is turned off and on; retry in the background if that shows.
                Err(e) => {
                    eprintln!("nightd: relay can't listen on {addr}: {e}");
                    return tell(&daemon);
                }
            }
            tokio::time::sleep(Duration::from_millis(200)).await;
        };
        {
            let mut d = daemon.borrow_mut();
            // Turned off (or handing over) while this was binding.
            if !d.relay.connect || d.handing_over || d.relay.endpoint.is_some() {
                return endpoint.close(0u32.into(), b"off");
            }
            d.relay.bound = endpoint.local_addr().ok();
            d.relay.endpoint = Some(endpoint.clone());
        }
        eprintln!("nightd: relay listening on {:?}", daemon.borrow().relay.bound);
        tell(&daemon);
        while let Some(incoming) = endpoint.accept().await {
            {
                let mut d = daemon.borrow_mut();
                if d.handing_over || d.relay.handshakes >= HANDSHAKES {
                    incoming.refuse();
                    continue;
                }
                d.relay.handshakes += 1;
            }
            let d = daemon.clone();
            tokio::task::spawn_local(async move {
                if let Err(e) = device(Link::Direct(incoming), d).await {
                    eprintln!("nightd: relay: {e}");
                }
            });
        }
    });
}

/// Stops listening, leaves the relay server and disconnects every device.
pub fn stop(daemon: &Shared) {
    leave(daemon);
    {
        let mut d = daemon.borrow_mut();
        if let Some(e) = d.relay.endpoint.take() {
            e.close(0u32.into(), b"off");
        }
        d.relay.bound = None;
        d.relay.offer = None;
        d.relay.pending = None;
        d.relay.live.values().for_each(|l| l.kill.notify_one());
    }
    tell(daemon);
}

fn server_config() -> io::Result<quinn::ServerConfig> {
    let ck = rcgen::generate_simple_self_signed(vec!["nightkite".into()]).map_err(io::Error::other)?;
    let key = rustls::pki_types::PrivatePkcs8KeyDer::from(ck.signing_key.serialize_der());
    // ring, not aws-lc (which needs cmake to build). Its lack of post-quantum key exchange doesn't matter here: this
    // TLS only carries QUIC, and Noise inside it is what protects the bytes.
    #[allow(deprecated)]
    let provider = rustls::crypto::ring::default_provider();
    let mut tls = rustls::ServerConfig::builder_with_provider(Arc::new(provider))
        .with_protocol_versions(&[&rustls::version::TLS13])
        .map_err(io::Error::other)?
        .with_no_client_auth()
        .with_single_cert(vec![ck.cert.der().clone()], key.into())
        .map_err(io::Error::other)?;
    tls.alpn_protocols = vec![wire::ALPN.to_vec()];
    let crypto = quinn::crypto::rustls::QuicServerConfig::try_from(tls).map_err(io::Error::other)?;
    let mut config = quinn::ServerConfig::with_crypto(Arc::new(crypto));
    let mut transport = quinn::TransportConfig::default();
    // A device that went away is noticed within 25 s; keep-alives hold NAT mappings open meanwhile.
    transport.keep_alive_interval(Some(Duration::from_secs(10)));
    transport.max_idle_timeout(Some(Duration::from_secs(25).try_into().expect("in range")));
    transport.max_concurrent_uni_streams(0u8.into());
    transport.max_concurrent_bidi_streams(1u8.into());
    config.transport_config(Arc::new(transport));
    Ok(config)
}

struct Handshake {
    /// None through the relay: then the device is just this stream.
    quic: Option<quinn::Connection>,
    tx: quinn::SendStream,
    rx: quinn::RecvStream,
    t: snow::StatelessTransportState,
    /// The device's public key, hex.
    key: String,
    name: String,
    digits: String,
    pairing: bool,
}

/// The QUIC connection and Noise handshake. A wrong pairing secret fails here, on the device's first message, and
/// leaves the code in place: it's 256 bits, so there's nothing to gain by guessing, and a cap on tries would only let
/// a stranger cancel your code.
async fn handshake(link: Link, daemon: &Shared) -> io::Result<Handshake> {
    let (quic, mut tx, mut rx) = match link {
        Link::Direct(incoming) => {
            let quic = incoming.await.map_err(io::Error::other)?;
            let (tx, rx) = quic.accept_bi().await.map_err(io::Error::other)?;
            (Some(quic), tx, rx)
        }
        Link::Relayed(tx, rx) => (None, tx, rx),
    };
    let mut mode = [0u8; 1];
    AsyncReadExt::read_exact(&mut rx, &mut mode).await?;
    let pairing = match mode[0] {
        b'P' => true,
        b'C' => false,
        _ => return Err(io::Error::other("unknown mode")),
    };
    let msg1 = wire::recv_msg(&mut rx).await?;
    let private = daemon.borrow().relay.private.clone();
    let mut hs = if pairing {
        let secret = match &daemon.borrow().relay.offer {
            Some(o) if o.expires > now() => o.secret,
            _ => return Err(io::Error::other("pairing without a current code")),
        };
        builder(wire::PAIR).local_private_key(&private).and_then(|b| b.psk(1, &secret)).and_then(|b| b.build_responder())
    } else {
        builder(wire::CONNECT).local_private_key(&private).and_then(|b| b.build_responder())
    }
    .map_err(io::Error::other)?;
    let mut payload = vec![0u8; msg1.len()];
    let n = hs.read_message(&msg1, &mut payload).map_err(|e| io::Error::other(format!("handshake: {e}")))?;
    let key = hex(hs.get_remote_static().ok_or_else(|| io::Error::other("no device key"))?);
    let name: String = String::from_utf8_lossy(&payload[..n]).trim().chars().take(40).collect();
    if pairing {
        daemon.borrow_mut().relay.offer = None; // good once
    } else if !daemon.borrow().relay.devices.iter().any(|p| p.key == key) {
        return Err(io::Error::other("a device that isn't paired"));
    }
    let mut msg2 = [0u8; 128];
    let n = hs.write_message(&[], &mut msg2).map_err(io::Error::other)?;
    wire::send_msg(&mut tx, &msg2[..n]).await?;
    let digits = wire::digits(hs.get_handshake_hash());
    let t = hs.into_stateless_transport_mode().map_err(io::Error::other)?;
    Ok(Handshake { quic, tx, rx, t, key, name, digits, pairing })
}

/// One device: the handshake, pairing if it's new, then its connection until it leaves or is forgotten.
async fn device(link: Link, daemon: Shared) -> io::Result<()> {
    let relayed = matches!(link, Link::Relayed(..));
    let shook = tokio::time::timeout(HANDSHAKE_WAIT, handshake(link, &daemon)).await;
    {
        let mut d = daemon.borrow_mut();
        let count = if relayed { &mut d.relay.relayed_handshakes } else { &mut d.relay.handshakes };
        *count -= 1;
    }
    let Handshake { quic, mut tx, mut rx, t, key, name, digits, pairing } = shook.map_err(|_| io::Error::other("handshake timed out"))??;
    let (mut sent, mut got) = (0u64, 0u64);

    if pairing {
        let (yes, answer) = oneshot::channel();
        daemon.borrow_mut().relay.pending = Some((digits.clone(), yes)); // an older one still waiting is refused
        let name = if name.is_empty() { "A device".to_string() } else { name };
        tell(&daemon); // first: the app shows the prompt only while Relay's status names these digits
        // Awaited, not dropped on a full queue: this one isn't sent again.
        let outs: Vec<crate::Out> = {
            let d = daemon.borrow();
            d.subscribers.iter().filter(|(c, _)| !d.relay.live.contains_key(c)).map(|(_, o)| o.clone()).collect()
        };
        let frame = reply(None, DaemonMsg::RelayPairing { name: name.clone(), digits: digits.clone() });
        for out in outs {
            let _ = out.send(frame.clone()).await;
        }
        // Your answer, or the device giving up, or two minutes.
        let accepted = tokio::select! {
            r = tokio::time::timeout(PAIR_WAIT, answer) => r.ok().and_then(|r| r.ok()).unwrap_or(false),
            _ = tx.stopped() => false, // the device hung up (directly, or the relay says so)
        };
        {
            let mut d = daemon.borrow_mut();
            if d.relay.pending.as_ref().is_some_and(|(p, _)| *p == digits) {
                d.relay.pending = None;
            }
        }
        // It may have gone (or Relay was turned off) while you were looking.
        let gone = tokio::time::timeout(Duration::ZERO, tx.stopped()).await.is_ok();
        if !accepted || gone || !daemon.borrow().relay.connect {
            tell(&daemon);
            let _ = wire::write_sealed(&mut tx, &t, &mut sent, b"n").await;
            let _ = tx.finish();
            let _ = tokio::time::timeout(Duration::from_secs(2), tx.stopped()).await;
            return Ok(());
        }
        let mut d = daemon.borrow_mut();
        d.relay.devices.retain(|p| p.key != key);
        d.relay.devices.push(Paired { name, key: key.clone(), added: now() });
        d.relay.save();
        drop(d);
        tell(&daemon);
    }
    wire::write_sealed(&mut tx, &t, &mut sent, b"y").await?;
    // Noise IK's first message can be replayed by anyone who saw it, so the device counts as connected only once
    // it has sent something sealed with this session's keys.
    let first = tokio::time::timeout(HANDSHAKE_WAIT, wire::read_sealed(&mut rx, &t, &mut got)).await.map_err(|_| io::Error::other("no first message"))??;

    let (ours, theirs) = tokio::net::UnixStream::pair()?;
    let kill = Rc::new(Notify::new());
    let conn = {
        let mut d = daemon.borrow_mut();
        // Forgotten, or Relay turned off, since the handshake.
        if !d.relay.connect || !d.relay.devices.iter().any(|p| p.key == key) {
            return Err(io::Error::other("a device that isn't paired"));
        }
        d.next_conn += 1;
        let conn = d.next_conn;
        d.relay.live.insert(conn, Live { key: key.clone(), kill: kill.clone() });
        conn
    };
    tell(&daemon);
    tokio::task::spawn_local(connection(ours, conn, daemon.clone()));
    let (mut from_daemon, mut to_daemon) = theirs.into_split();
    let up = async {
        to_daemon.write_all(&first).await?;
        loop {
            let plain = wire::read_sealed(&mut rx, &t, &mut got).await?;
            to_daemon.write_all(&plain).await?;
        }
        #[allow(unreachable_code)]
        io::Result::Ok(())
    };
    let down = async {
        let mut buf = vec![0u8; wire::CHUNK];
        loop {
            let n = from_daemon.read(&mut buf).await?;
            if n == 0 {
                return io::Result::Ok(());
            }
            wire::write_sealed(&mut tx, &t, &mut sent, &buf[..n]).await?;
        }
    };
    let ended = tokio::select! {
        r = up => r,
        r = down => r,
        _ = kill.notified() => Ok(()),
    };
    match &quic {
        Some(q) => q.close(0u32.into(), b"bye"),
        None => {
            let _ = tx.reset(0u32.into());
            let _ = rx.stop(0u32.into());
        }
    }
    daemon.borrow_mut().relay.live.remove(&conn);
    tell(&daemon);
    ended.or_else(|e| if e.kind() == io::ErrorKind::UnexpectedEof { Ok(()) } else { Err(e) })
}

/// While `connect` is on and a relay server is set, keeps this Mac registered with it, trying again (1 s, doubling
/// to 30 s) whenever the link drops. Each stream the relay opens is one device.
fn reach(daemon: &Shared) {
    let (server, private, attempt) = {
        let mut d = daemon.borrow_mut();
        let Some(server) = d.relay.server.clone() else { return };
        if !d.relay.connect || d.handing_over {
            return;
        }
        d.relay.reaching += 1;
        (server, d.relay.private.clone(), d.relay.reaching)
    };
    let daemon = daemon.clone();
    tokio::task::spawn_local(async move {
        let current = |d: &Shared| {
            let d = d.borrow();
            d.relay.reaching == attempt && d.relay.connect && !d.handing_over
        };
        let mut wait = Duration::from_secs(1);
        while current(&daemon) {
            let reg = nightkite_relay::register(&server, &private).await;
            if !current(&daemon) {
                if let Ok(reg) = reg {
                    reg.conn.close(0u32.into(), b"off");
                }
                return;
            }
            match reg {
                Err(e) => {
                    eprintln!("nightd: relay server {}:{}: {e}", server.host, server.port);
                    let why = match e.to_string().as_str() {
                        "token" => "it doesn’t accept that token".to_string(),
                        other => other.to_string(),
                    };
                    daemon.borrow_mut().relay.problem = Some(why);
                    tell(&daemon);
                }
                Ok(reg) => {
                    wait = Duration::from_secs(1);
                    {
                        let mut d = daemon.borrow_mut();
                        d.relay.registered = Some(reg.conn.clone());
                        d.relay.problem = None;
                    }
                    tell(&daemon);
                    while let Ok((mut tx, mut rx)) = reg.conn.accept_bi().await {
                        {
                            let mut d = daemon.borrow_mut();
                            if d.handing_over || d.relay.relayed_handshakes >= HANDSHAKES {
                                let _ = tx.reset(0u32.into());
                                let _ = rx.stop(0u32.into());
                                continue;
                            }
                            d.relay.relayed_handshakes += 1;
                        }
                        let d = daemon.clone();
                        tokio::task::spawn_local(async move {
                            if let Err(e) = device(Link::Relayed(tx, rx), d).await {
                                eprintln!("nightd: relay (through the server): {e}");
                            }
                        });
                    }
                    if !current(&daemon) {
                        return;
                    }
                    let mut d = daemon.borrow_mut();
                    d.relay.registered = None;
                    d.relay.problem = Some("lost the connection".into());
                    drop(d);
                    tell(&daemon);
                }
            }
            tokio::time::sleep(wait).await;
            wait = (wait * 2).min(Duration::from_secs(30));
        }
    });
}

/// Leaves the relay server: devices that came through it are cut off with it.
fn leave(daemon: &Shared) {
    let mut d = daemon.borrow_mut();
    d.relay.reaching += 1;
    d.relay.problem = None;
    if let Some(conn) = d.relay.registered.take() {
        conn.close(0u32.into(), b"off");
    }
}

/// Percent-escapes all but letters, digits and `-._~`, for a value in the pairing link.
fn escape(s: &str) -> String {
    s.bytes().map(|b| if b.is_ascii_alphanumeric() || b"-._~".contains(&b) { (b as char).to_string() } else { format!("%{b:02X}") }).collect()
}

/// This Mac's IPv4 addresses, for the pairing code: the home network's and Tailscale's (100.x) among them.
fn hosts() -> Vec<String> {
    let mut out = Vec::new();
    unsafe {
        let mut ifs = std::ptr::null_mut();
        if libc::getifaddrs(&mut ifs) != 0 {
            return out;
        }
        let mut p = ifs;
        while !p.is_null() {
            let i = &*p;
            let up = i.ifa_flags & libc::IFF_UP as u32 != 0 && i.ifa_flags & libc::IFF_LOOPBACK as u32 == 0;
            if up && !i.ifa_addr.is_null() && (*i.ifa_addr).sa_family as i32 == libc::AF_INET {
                let sin = &*(i.ifa_addr as *const libc::sockaddr_in);
                let ip = Ipv4Addr::from(u32::from_be(sin.sin_addr.s_addr)).to_string();
                if !out.contains(&ip) {
                    out.push(ip);
                }
            }
            p = i.ifa_next;
        }
        libc::freeifaddrs(ifs);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn devices_can_watch_but_only_act_when_allowed() {
        assert!(allowed(&ClientMsg::Attach { id: 1 }, false).is_ok());
        assert!(allowed(&ClientMsg::ChatAnswer { session: "s".into(), request: "r".into(), allow: true }, false).is_err());
        assert!(allowed(&ClientMsg::ChatAnswer { session: "s".into(), request: "r".into(), allow: true }, true).is_ok());
        let start = ClientMsg::NewSession { folder: 1, agent: night_proto::Agent::Claude, title: None, prompt: Some("hi".into()), chat: true, acp: None, model: None, cols: 100, rows: 30 };
        assert!(allowed(&start, false).is_err() && allowed(&start, true).is_ok(), "starting agents needs the second switch");
        let shell = ClientMsg::NewSession { folder: 1, agent: night_proto::Agent::Shell, title: None, prompt: None, chat: false, acp: None, model: None, cols: 80, rows: 24 };
        assert!(allowed(&shell, true).is_err(), "never a bare shell");
        for never in [
            ClientMsg::Open { program: Some("/bin/sh".into()), args: vec![], cwd: None, cols: 80, rows: 24 },
            ClientMsg::SetAgentPath { agent: night_proto::Agent::Claude, path: Some("/tmp/x".into()) },
            // An agent is a command line: a device can't add one, or take one away.
            ClientMsg::AddAgent { name: "x".into(), command: "/bin/sh -c id".into() },
            ClientMsg::RemoveAgent { id: "x".into() },
            ClientMsg::Resize { id: 1, cols: 10, rows: 10 },
            ClientMsg::RelayPair { name: None },
            ClientMsg::AddFolder { path: "/".into() },
            ClientMsg::DeleteSession { id: "s".into() },
            // A repository's past can hold what was since taken out of it.
            ClientMsg::Log { folder: 1, tips: None },
            ClientMsg::Commit { folder: 1, hash: "abcd".into() },
            ClientMsg::CommitDiff { folder: 1, hash: "abcd".into(), path: "a".into(), old: None },
            // GitHub, as whoever is signed in on the Mac.
            ClientMsg::Pulls { folder: 1 },
            ClientMsg::Pull { folder: 1, number: 1 },
            ClientMsg::PullDiff { folder: 1, number: 1, hash: "abcd".into(), path: "a".into() },
            ClientMsg::RelayForget { key: "k".into() },
        ] {
            assert!(allowed(&never, true).is_err(), "{never:?}");
        }
    }

    #[test]
    fn the_key_survives_a_reload_and_the_file_is_private() {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("nightkite-relay-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("nightd.relay.json");
        let a = Relay::load(path.clone());
        let b = Relay::load(path.clone());
        assert_eq!((a.private.len(), a.public.len()), (32, 32));
        assert_eq!(a.public, b.public);
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
        // The public key matches what a Noise handshake sees.
        let phone = builder(wire::CONNECT).generate_keypair().unwrap();
        let mut i = builder(wire::CONNECT).local_private_key(&phone.private).unwrap().remote_public_key(&a.public).unwrap().build_initiator().unwrap();
        let mut r = builder(wire::CONNECT).local_private_key(&a.private).unwrap().build_responder().unwrap();
        let (mut m, mut p) = ([0u8; 200], [0u8; 200]);
        let n = i.write_message(&[], &mut m).unwrap();
        assert!(r.read_message(&m[..n], &mut p).is_ok());
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
