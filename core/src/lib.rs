//! FIPS VNC's mesh half. One in-process FIPS node (no system VPN) and a
//! smoltcp stack: `forward(npub, 5900)` gives a loopback port that reaches
//! the far Mac's Screen Sharing over the mesh; `serve` is the host rig.

pub mod config;
pub mod keyfile;
pub mod stack;
mod c_api;

use anyhow::{Result, bail};
use std::net::{Ipv6Addr, SocketAddr, TcpListener};
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex};
use std::time::Duration;

pub use fipsnode::{generate_nsec, npub_of};

/// A far node's mesh address: `fd` + the first 15 bytes of SHA-256 of its key.
pub fn address_of_npub(npub: &str) -> Result<Ipv6Addr> {
    let n = npub.trim().trim_end_matches('.').trim_end_matches(".fips");
    Ok(fips::fips_core::identity::PeerIdentity::from_npub(n).map_err(|e| anyhow::anyhow!("not a valid npub: {e}"))?.address().to_ipv6())
}

pub struct Mesh {
    node: Arc<fipsnode::FipsNode>,
    ctl: Arc<stack::Control>,
    thread: Mutex<Option<std::thread::JoinHandle<()>>>,
}

impl Mesh {
    pub fn start(nsec: &str, yaml: &str) -> Result<Self> {
        let (tx, rx) = std::sync::mpsc::channel::<Vec<u8>>();
        let tx = Mutex::new(tx);
        let node = Arc::new(fipsnode::FipsNode::start(
            nsec,
            yaml,
            Box::new(move |p: &[u8]| {
                let _ = tx.lock().unwrap().send(p.to_vec());
            }),
        )?);
        let ctl = stack::Control::new();
        let to_mesh: stack::ToMesh = {
            let node = node.clone();
            Arc::new(move |p: &[u8]| {
                // A full queue drops; TCP resends. Give it a moment first.
                for _ in 0..20 {
                    match node.send_packet(p) {
                        Err(fipsnode::SendError::Full) => std::thread::sleep(Duration::from_millis(1)),
                        _ => return,
                    }
                }
            })
        };
        let (own, mtu) = (node.address(), node.mtu());
        let thread = {
            let ctl = ctl.clone();
            std::thread::Builder::new().name("fipsvnc-stack".into()).spawn(move || stack::run(own, mtu, to_mesh, rx, ctl))?
        };
        Ok(Self { node, ctl, thread: Mutex::new(Some(thread)) })
    }

    pub fn npub(&self) -> &str {
        self.node.npub()
    }

    pub fn address(&self) -> Ipv6Addr {
        self.node.address()
    }

    /// Teach the node `npub`'s key: ask its own `.fips` responder, the way an
    /// app on a FIPS Node phone does with getaddrinfo. Without it, a first
    /// packet to a node two or more hops away gets "no route".
    pub fn learn(&self, npub: &str) -> Result<Ipv6Addr> {
        let addr = address_of_npub(npub)?;
        let name = format!("{}.fips", npub.trim().trim_end_matches(".fips"));
        let pkt = dns_query_packet(self.address(), 0xf1b5, &name);
        let _ = self.node.send_packet(&pkt);
        Ok(addr)
    }

    /// Loopback port spliced to `[npub]:port` over the mesh. It takes one
    /// connection, within `stack::FORWARD_WAIT`, then closes.
    pub fn forward(&self, npub: &str, port: u16) -> Result<u16> {
        let peer = self.learn(npub)?;
        let listener = TcpListener::bind("127.0.0.1:0")?;
        listener.set_nonblocking(true)?;
        let local = listener.local_addr()?.port();
        self.ctl.cmds.lock().unwrap().push(stack::Cmd::Forward { listener, peer, port, wait: stack::FORWARD_WAIT });
        Ok(local)
    }

    /// Close a forward (and its connection) by its loopback port.
    pub fn unforward(&self, local: u16) {
        self.ctl.cmds.lock().unwrap().push(stack::Cmd::Unforward { local });
    }

    /// Host rig: mesh connections to `port` from `allow` npubs go to `to`.
    /// Opens `port` in the node's inbound filter; the allow-list is checked here.
    pub fn serve(&self, port: u16, to: SocketAddr, allow: &[String]) -> Result<()> {
        if allow.is_empty() {
            bail!("serve needs at least one allowed npub");
        }
        let allow = allow.iter().map(|n| address_of_npub(n)).collect::<Result<Vec<_>>>()?;
        self.node.set_listen_ports(&[port]);
        self.ctl.cmds.lock().unwrap().push(stack::Cmd::Serve { port, to, allow });
        Ok(())
    }

    pub fn status_json(&self) -> String {
        let c = &self.ctl.counters;
        let peers = self
            .node
            .control("show_peers", serde_json::Value::Null, Duration::from_secs(2))
            .ok()
            .and_then(|v| v.get("peers").and_then(|p| p.as_array()).map(|a| a.len()))
            .unwrap_or(0);
        serde_json::json!({
            "npub": self.npub(),
            "address": self.address().to_string(),
            "peers": peers,
            "opened": c.opened.load(Ordering::Relaxed),
            "refused": c.refused.load(Ordering::Relaxed),
            "open": c.open.load(Ordering::Relaxed),
            "rx": c.rx.load(Ordering::Relaxed),
            "tx": c.tx.load(Ordering::Relaxed),
            "last": c.last.lock().unwrap().clone(),
        })
        .to_string()
    }

    /// Wait until the node has at least one peer, or `timeout`.
    pub fn wait_for_peer(&self, timeout: Duration) -> Result<()> {
        let end = std::time::Instant::now() + timeout;
        while std::time::Instant::now() < end {
            let v: serde_json::Value = serde_json::from_str(&self.status_json())?;
            if v["peers"].as_u64().unwrap_or(0) > 0 {
                return Ok(());
            }
            std::thread::sleep(Duration::from_millis(250));
        }
        bail!("no mesh peer after {timeout:?}")
    }
}

impl Drop for Mesh {
    fn drop(&mut self) {
        self.ctl.stop.store(true, Ordering::SeqCst);
        if let Some(t) = self.thread.lock().unwrap().take() {
            let _ = t.join();
        }
    }
}

/// An IPv6/UDP DNS query (AAAA, RD) from `own` to the in-tunnel resolver fd00::53.
fn dns_query_packet(own: Ipv6Addr, id: u16, name: &str) -> Vec<u8> {
    let mut dns = Vec::new();
    dns.extend_from_slice(&id.to_be_bytes());
    dns.extend_from_slice(&[0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]);
    for label in name.split('.').filter(|l| !l.is_empty()) {
        dns.push(label.len() as u8);
        dns.extend_from_slice(label.as_bytes());
    }
    dns.extend_from_slice(&[0, 0, 28, 0, 1]);
    let resolver = Ipv6Addr::new(0xfd00, 0, 0, 0, 0, 0, 0, 0x53);
    let udp_len = (8 + dns.len()) as u16;
    let (sport, dport) = (53_535u16, 53u16);
    let mut udp = Vec::new();
    udp.extend_from_slice(&sport.to_be_bytes());
    udp.extend_from_slice(&dport.to_be_bytes());
    udp.extend_from_slice(&udp_len.to_be_bytes());
    udp.extend_from_slice(&[0, 0]);
    udp.extend_from_slice(&dns);
    // Pseudo-header checksum.
    let mut sum: u32 = 0;
    let mut add = |b: &[u8]| {
        for ch in b.chunks(2) {
            sum += u16::from_be_bytes([ch[0], *ch.get(1).unwrap_or(&0)]) as u32;
        }
    };
    add(&own.octets());
    add(&resolver.octets());
    add(&(udp_len as u32).to_be_bytes());
    add(&[0, 0, 0, 17]);
    add(&udp);
    while sum >> 16 != 0 {
        sum = (sum & 0xffff) + (sum >> 16);
    }
    let ck = !(sum as u16);
    let ck = if ck == 0 { 0xffff } else { ck };
    udp[6..8].copy_from_slice(&ck.to_be_bytes());
    let mut p = vec![0x60, 0, 0, 0];
    p.extend_from_slice(&udp_len.to_be_bytes());
    p.push(17);
    p.push(64);
    p.extend_from_slice(&own.octets());
    p.extend_from_slice(&resolver.octets());
    p.extend_from_slice(&udp);
    p
}

