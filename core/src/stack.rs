//! smoltcp over the in-process node: each mesh TCP connection is spliced to
//! an ordinary loopback TCP stream. Lean copy of Nostr Vault's
//! fips-v2/src/stack.rs (MIT), without its HTTP token gate and caps: a VNC
//! client speaks raw RFB, and the far Mac asks for its own password.

use smoltcp::iface::{Config, Interface, SocketHandle, SocketSet};
use smoltcp::phy::{Device, DeviceCapabilities, Medium, RxToken, TxToken};
use smoltcp::socket::tcp;
use smoltcp::time::Instant;
use smoltcp::wire::{HardwareAddress, IpAddress, IpCidr};
use std::collections::VecDeque;
use std::io::{ErrorKind, Read, Write};
use std::net::{Ipv6Addr, SocketAddr, TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::Receiver;
use std::sync::{Arc, Mutex};
use std::time::Duration;

/// Where packets go into the mesh (the node's send_packet).
pub type ToMesh = Arc<dyn Fn(&[u8]) + Send + Sync>;

const CONNECT_TIMEOUT: Duration = Duration::from_secs(20);
const KEEP_ALIVE: Duration = Duration::from_secs(20);
const IDLE_TIMEOUT: Duration = Duration::from_secs(90);
const BUF: usize = 512 * 1024;

pub enum Cmd {
    /// Local connections on `listener` are spliced to `[peer]:port`.
    Forward { listener: TcpListener, peer: Ipv6Addr, port: u16 },
    /// Mesh connections to `port` from an `allow` address are spliced to `to`.
    Serve { port: u16, to: SocketAddr, allow: Vec<Ipv6Addr> },
}

#[derive(Default)]
pub struct Counters {
    pub opened: AtomicU64,
    pub refused: AtomicU64,
    pub rx: AtomicU64,
    pub tx: AtomicU64,
    /// Live splices.
    pub open: AtomicU64,
    /// Last splice state change, for status ("connecting", "connected", "closed: ...").
    pub last: Mutex<String>,
}

pub struct Control {
    pub cmds: Mutex<Vec<Cmd>>,
    pub stop: AtomicBool,
    pub counters: Counters,
}

impl Control {
    pub fn new() -> Arc<Self> {
        Arc::new(Self { cmds: Mutex::new(Vec::new()), stop: AtomicBool::new(false), counters: Counters::default() })
    }
    fn note(&self, s: impl Into<String>) {
        let s = s.into();
        eprintln!("fipsvnc: {s}");
        *self.counters.last.lock().unwrap() = s;
    }
}

struct Dev {
    to_mesh: ToMesh,
    from_mesh: Receiver<Vec<u8>>,
    mtu: usize,
    rx: VecDeque<Vec<u8>>,
}
struct Rx(Vec<u8>);
struct Tx<'a>(&'a ToMesh);
impl RxToken for Rx {
    fn consume<R, F: FnOnce(&[u8]) -> R>(self, f: F) -> R {
        f(&self.0)
    }
}
impl TxToken for Tx<'_> {
    fn consume<R, F: FnOnce(&mut [u8]) -> R>(self, len: usize, f: F) -> R {
        let mut buf = vec![0u8; len];
        let r = f(&mut buf);
        (self.0)(&buf);
        r
    }
}
impl Device for Dev {
    type RxToken<'a> = Rx;
    type TxToken<'a> = Tx<'a>;
    fn receive(&mut self, _: Instant) -> Option<(Rx, Tx<'_>)> {
        while let Ok(p) = self.from_mesh.try_recv() {
            self.rx.push_back(p);
        }
        let p = self.rx.pop_front()?;
        Some((Rx(p), Tx(&self.to_mesh)))
    }
    fn transmit(&mut self, _: Instant) -> Option<Tx<'_>> {
        Some(Tx(&self.to_mesh))
    }
    fn capabilities(&self) -> DeviceCapabilities {
        let mut c = DeviceCapabilities::default();
        c.medium = Medium::Ip;
        c.max_transmission_unit = self.mtu;
        c
    }
}

struct Splice {
    handle: SocketHandle,
    stream: TcpStream,
    pending: Vec<u8>,
    local_eof: bool,
    local_shut: bool,
    connected: bool,
    label: String,
}

struct Server {
    port: u16,
    to: SocketAddr,
    allow: Vec<Ipv6Addr>,
    armed: Vec<SocketHandle>,
}

fn socket() -> tcp::Socket<'static> {
    let mut s = tcp::Socket::new(tcp::SocketBuffer::new(vec![0; BUF]), tcp::SocketBuffer::new(vec![0; BUF]));
    s.set_nagle_enabled(false);
    s.set_keep_alive(Some(KEEP_ALIVE.into()));
    s.set_timeout(Some(IDLE_TIMEOUT.into()));
    s
}

fn ready(s: &TcpStream) -> std::io::Result<()> {
    s.set_nonblocking(true)?;
    s.set_nodelay(true)
}

pub fn run(own: Ipv6Addr, mtu: usize, to_mesh: ToMesh, from_mesh: Receiver<Vec<u8>>, ctl: Arc<Control>) {
    let mut dev = Dev { to_mesh, from_mesh, mtu, rx: VecDeque::new() };
    let mut iface = Interface::new(Config::new(HardwareAddress::Ip), &mut dev, Instant::now());
    iface.update_ip_addrs(|a| {
        // /8: all of fd::/8 is on-link; Medium::Ip has no neighbour step.
        let _ = a.push(IpCidr::new(IpAddress::Ipv6(own), 8));
    });
    let mut sockets = SocketSet::new(vec![]);
    let mut forwards: Vec<(TcpListener, Ipv6Addr, u16)> = Vec::new();
    let mut servers: Vec<Server> = Vec::new();
    let mut splices: Vec<Splice> = Vec::new();
    let mut dying: Vec<SocketHandle> = Vec::new();
    let mut next_port: u16 = 49152;
    let c = &ctl.counters;
    let mut buf = vec![0u8; 64 * 1024];

    loop {
        if ctl.stop.load(Ordering::SeqCst) {
            return;
        }
        for cmd in ctl.cmds.lock().unwrap().drain(..) {
            match cmd {
                Cmd::Forward { listener, peer, port } => forwards.push((listener, peer, port)),
                Cmd::Serve { port, to, allow } => servers.push(Server { port, to, allow, armed: Vec::new() }),
            }
        }
        for sv in &mut servers {
            while sv.armed.len() < 2 {
                let mut s = socket();
                if s.listen(sv.port).is_err() {
                    break;
                }
                sv.armed.push(sockets.add(s));
            }
        }

        iface.poll(Instant::now(), &mut dev, &mut sockets);
        for h in dying.drain(..) {
            sockets.remove(h);
        }
        let mut busy = false;

        // Mesh -> local (host rig).
        for sv in &mut servers {
            let mut i = 0;
            while i < sv.armed.len() {
                let h = sv.armed[i];
                let s = sockets.get_mut::<tcp::Socket>(h);
                if !s.is_active() {
                    i += 1;
                    continue;
                }
                sv.armed.swap_remove(i);
                busy = true;
                let from = s.remote_endpoint().map(|e| e.addr);
                let allowed = matches!(from, Some(IpAddress::Ipv6(a)) if sv.allow.contains(&a));
                if !allowed {
                    c.refused.fetch_add(1, Ordering::Relaxed);
                    ctl.note(format!("refused mesh {from:?} on :{} (not allowed)", sv.port));
                    s.abort();
                    dying.push(h);
                    continue;
                }
                match TcpStream::connect_timeout(&sv.to, Duration::from_secs(3)).and_then(|t| ready(&t).map(|()| t)) {
                    Ok(stream) => {
                        c.opened.fetch_add(1, Ordering::Relaxed);
                        let label = format!("mesh {from:?} -> {}", sv.to);
                        ctl.note(format!("accepted {label}"));
                        splices.push(Splice { handle: h, stream, pending: Vec::new(), local_eof: false, local_shut: false, connected: true, label });
                    }
                    Err(e) => {
                        ctl.note(format!("forward to {} failed: {e}", sv.to));
                        s.abort();
                        dying.push(h);
                    }
                }
            }
        }

        // Local -> mesh (client).
        for (listener, peer, port) in &forwards {
            while let Ok((stream, from)) = listener.accept() {
                busy = true;
                if !from.ip().is_loopback() || ready(&stream).is_err() {
                    continue;
                }
                let mut s = socket();
                s.set_timeout(Some(CONNECT_TIMEOUT.into()));
                next_port = if next_port == u16::MAX { 49152 } else { next_port + 1 };
                if let Err(e) = s.connect(iface.context(), (IpAddress::Ipv6(*peer), *port), next_port) {
                    ctl.note(format!("mesh connect [{peer}]:{port}: {e}"));
                    continue;
                }
                c.opened.fetch_add(1, Ordering::Relaxed);
                let label = format!("[{peer}]:{port}");
                ctl.note(format!("connecting {label}"));
                splices.push(Splice { handle: sockets.add(s), stream, pending: Vec::new(), local_eof: false, local_shut: false, connected: false, label });
            }
        }

        let mut notes = Vec::new();
        splices.retain_mut(|sp| {
            let s = sockets.get_mut::<tcp::Socket>(sp.handle);
            if !sp.connected && s.may_send() {
                sp.connected = true;
                s.set_timeout(Some(IDLE_TIMEOUT.into()));
                notes.push(format!("connected {}", sp.label));
            }
            if sp.pending.is_empty() && s.can_recv() {
                if let Ok(n) = s.recv_slice(&mut buf) {
                    sp.pending.extend_from_slice(&buf[..n]);
                    c.rx.fetch_add(n as u64, Ordering::Relaxed);
                    busy |= n > 0;
                }
            }
            if !sp.pending.is_empty() {
                match sp.stream.write(&sp.pending) {
                    Ok(n) => {
                        sp.pending.drain(..n);
                        busy = true;
                    }
                    Err(e) if e.kind() == ErrorKind::WouldBlock => {}
                    Err(_) => {
                        sp.pending.clear();
                        s.abort();
                    }
                }
            }
            if !sp.local_eof && s.may_send() && s.send_capacity() > s.send_queue() {
                let room = (s.send_capacity() - s.send_queue()).min(buf.len());
                match sp.stream.read(&mut buf[..room]) {
                    Ok(0) => {
                        sp.local_eof = true;
                        s.close();
                    }
                    Ok(n) => {
                        let _ = s.send_slice(&buf[..n]);
                        c.tx.fetch_add(n as u64, Ordering::Relaxed);
                        busy = true;
                    }
                    Err(e) if e.kind() == ErrorKind::WouldBlock => {}
                    Err(_) => {
                        sp.local_eof = true;
                        s.abort();
                    }
                }
            }
            let mesh_fin = matches!(s.state(), tcp::State::CloseWait | tcp::State::LastAck | tcp::State::Closing | tcp::State::TimeWait);
            if mesh_fin && !s.can_recv() && sp.pending.is_empty() && !sp.local_shut {
                sp.local_shut = true;
                let _ = sp.stream.shutdown(std::net::Shutdown::Write);
            }
            let done = matches!(s.state(), tcp::State::Closed | tcp::State::TimeWait) && !s.can_recv() && sp.pending.is_empty();
            if done {
                if !sp.local_shut {
                    let _ = sp.stream.shutdown(std::net::Shutdown::Both);
                }
                notes.push(format!("closed {}{}", sp.label, if sp.connected { "" } else { " (never connected: no route, refused, or timed out)" }));
                sockets.remove(sp.handle);
            }
            !done
        });
        for n in notes {
            ctl.note(n);
        }
        c.open.store(splices.len() as u64, Ordering::Relaxed);

        if !busy {
            let wait = iface
                .poll_delay(Instant::now(), &sockets)
                .map(|d| Duration::from_micros(d.total_micros()))
                .unwrap_or(Duration::from_millis(5))
                .min(Duration::from_millis(5));
            if let Ok(p) = dev.from_mesh.recv_timeout(wait) {
                dev.rx.push_back(p);
            }
        }
    }
}
