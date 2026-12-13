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
/// How long a forward's loopback listener waits for its one connection.
pub const FORWARD_WAIT: Duration = Duration::from_secs(10);

pub enum Cmd {
    /// The first local connection on `listener` is spliced to `[peer]:port`;
    /// then the listener closes. Unused after `wait`, it closes too. Any
    /// local process can reach a 127.0.0.1 port, so it stays open only as
    /// long as the app's own VNC client needs to dial it once.
    Forward { listener: TcpListener, peer: Ipv6Addr, port: u16, wait: Duration },
    /// Close the forward on this loopback port and its splice, if any.
    Unforward { local: u16 },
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
    /// Loopback ports with an open listener (tests and status).
    pub listening: AtomicU64,
}

impl Control {
    pub fn new() -> Arc<Self> {
        Arc::new(Self { cmds: Mutex::new(Vec::new()), stop: AtomicBool::new(false), counters: Counters::default(), listening: AtomicU64::new(0) })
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
    /// Served ports and who may reach them. A TCP packet to one of them from
    /// anyone else never reaches smoltcp, so a stranger's SYN gets no SYN-ACK.
    served: Vec<(u16, Vec<Ipv6Addr>)>,
    refused: u64,
}

/// What `gate` decided about one packet from the mesh.
#[derive(Debug, PartialEq)]
pub enum Verdict {
    Pass,
    /// TCP to a served port from an address not on its list. `syn` is a new
    /// connection attempt (counted and logged once per attempt).
    Refuse { from: Ipv6Addr, port: u16, syn: bool },
}

/// The allow-list check at the packet level: IPv6 + TCP to a served port.
/// While anything is served, a packet whose first next header isn't TCP,
/// UDP or ICMPv6 is dropped too: the node never forwards extension headers,
/// and smoltcp would walk past one (Hop-by-Hop) to a SYN this gate never saw.
pub fn gate(pkt: &[u8], served: &[(u16, Vec<Ipv6Addr>)]) -> Verdict {
    if served.is_empty() || pkt.len() < 40 || pkt[0] >> 4 != 6 {
        return Verdict::Pass;
    }
    let from = Ipv6Addr::from(<[u8; 16]>::try_from(&pkt[8..24]).unwrap());
    match pkt[6] {
        6 => {}
        17 | 58 => return Verdict::Pass,
        _ => return Verdict::Refuse { from, port: 0, syn: false },
    }
    if pkt.len() < 40 + 20 {
        return Verdict::Pass;
    }
    let t = &pkt[40..];
    let port = u16::from_be_bytes([t[2], t[3]]);
    let Some((_, allow)) = served.iter().find(|(p, _)| *p == port) else {
        return Verdict::Pass;
    };
    if allow.contains(&from) {
        return Verdict::Pass;
    }
    let flags = t[13];
    Verdict::Refuse { from, port, syn: flags & 0x02 != 0 && flags & 0x10 == 0 }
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
        loop {
            let p = self.rx.pop_front()?;
            match gate(&p, &self.served) {
                Verdict::Pass => return Some((Rx(p), Tx(&self.to_mesh))),
                Verdict::Refuse { from, port, syn } => {
                    if syn {
                        self.refused += 1;
                        eprintln!("fipsvnc: refused mesh {from} on :{port} at SYN (not allowed)");
                    }
                }
            }
        }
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
    /// The forward's loopback port (client splices), for Unforward.
    local: Option<u16>,
}

struct Pending {
    listener: TcpListener,
    local: u16,
    peer: Ipv6Addr,
    port: u16,
    until: std::time::Instant,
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
    let mut dev = Dev { to_mesh, from_mesh, mtu, rx: VecDeque::new(), served: Vec::new(), refused: 0 };
    let mut iface = Interface::new(Config::new(HardwareAddress::Ip), &mut dev, Instant::now());
    iface.update_ip_addrs(|a| {
        // /8: all of fd::/8 is on-link; Medium::Ip has no neighbour step.
        let _ = a.push(IpCidr::new(IpAddress::Ipv6(own), 8));
    });
    let mut sockets = SocketSet::new(vec![]);
    let mut forwards: Vec<Pending> = Vec::new();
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
                Cmd::Forward { listener, peer, port, wait } => {
                    let local = listener.local_addr().map(|a| a.port()).unwrap_or(0);
                    forwards.push(Pending { listener, local, peer, port, until: std::time::Instant::now() + wait });
                }
                Cmd::Unforward { local } => {
                    forwards.retain(|f| f.local != local);
                    for sp in splices.iter_mut().filter(|sp| sp.local == Some(local)) {
                        sockets.get_mut::<tcp::Socket>(sp.handle).abort();
                        let _ = sp.stream.shutdown(std::net::Shutdown::Both);
                        sp.local_eof = true;
                        sp.pending.clear();
                    }
                }
                Cmd::Serve { port, to, allow } => {
                    dev.served.retain(|(p, _)| *p != port);
                    dev.served.push((port, allow.clone()));
                    servers.push(Server { port, to, allow, armed: Vec::new() });
                }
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
        if dev.refused > 0 {
            c.refused.fetch_add(std::mem::take(&mut dev.refused), Ordering::Relaxed);
            ctl.note("refused a stranger at SYN");
        }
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
                    ctl.note(format!("refused mesh {from:?} on :{} after accept (not allowed)", sv.port));
                    s.abort();
                    dying.push(h);
                    continue;
                }
                match TcpStream::connect_timeout(&sv.to, Duration::from_secs(3)).and_then(|t| ready(&t).map(|()| t)) {
                    Ok(stream) => {
                        c.opened.fetch_add(1, Ordering::Relaxed);
                        let label = format!("mesh {from:?} -> {}", sv.to);
                        ctl.note(format!("accepted {label}"));
                        splices.push(Splice { handle: h, stream, pending: Vec::new(), local_eof: false, local_shut: false, connected: true, label, local: None });
                    }
                    Err(e) => {
                        ctl.note(format!("forward to {} failed: {e}", sv.to));
                        s.abort();
                        dying.push(h);
                    }
                }
            }
        }

        // Local -> mesh (client). One connection per forward, then the
        // listener is dropped; an unused one is dropped at its deadline.
        let now = std::time::Instant::now();
        forwards.retain(|f| {
            let (stream, from) = match f.listener.accept() {
                Ok(a) => a,
                Err(e) if e.kind() == ErrorKind::WouldBlock => {
                    if now >= f.until {
                        ctl.note(format!("forward :{} closed unused", f.local));
                        return false;
                    }
                    return true;
                }
                Err(_) => return false,
            };
            busy = true;
            if !from.ip().is_loopback() || ready(&stream).is_err() {
                return false;
            }
            let mut s = socket();
            s.set_timeout(Some(CONNECT_TIMEOUT.into()));
            next_port = if next_port == u16::MAX { 49152 } else { next_port + 1 };
            if let Err(e) = s.connect(iface.context(), (IpAddress::Ipv6(f.peer), f.port), next_port) {
                ctl.note(format!("mesh connect [{}]:{}: {e}", f.peer, f.port));
                return false;
            }
            c.opened.fetch_add(1, Ordering::Relaxed);
            let label = format!("[{}]:{}", f.peer, f.port);
            ctl.note(format!("connecting {label}"));
            splices.push(Splice { handle: sockets.add(s), stream, pending: Vec::new(), local_eof: false, local_shut: false, connected: false, label, local: Some(f.local) });
            false
        });
        ctl.listening.store(forwards.len() as u64, Ordering::Relaxed);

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

#[cfg(test)]
mod tests {
    use super::*;

    fn tcp(from: Ipv6Addr, dport: u16, flags: u8) -> Vec<u8> {
        let mut p = vec![0u8; 60];
        p[0] = 0x60;
        p[6] = 6;
        p[8..24].copy_from_slice(&from.octets());
        p[40 + 2..40 + 4].copy_from_slice(&dport.to_be_bytes());
        p[40 + 13] = flags;
        p
    }

    #[test]
    fn stranger_syn_is_refused_friend_passes() {
        let friend: Ipv6Addr = "fd00::1".parse().unwrap();
        let stranger: Ipv6Addr = "fd00::2".parse().unwrap();
        let served = vec![(5900, vec![friend])];
        assert_eq!(gate(&tcp(friend, 5900, 0x02), &served), Verdict::Pass);
        assert_eq!(gate(&tcp(stranger, 5900, 0x02), &served), Verdict::Refuse { from: stranger, port: 5900, syn: true });
        assert_eq!(gate(&tcp(stranger, 5900, 0x10), &served), Verdict::Refuse { from: stranger, port: 5900, syn: false });
        // Other ports (our own outbound flows' replies) are not this gate's.
        assert_eq!(gate(&tcp(stranger, 49153, 0x12), &served), Verdict::Pass);
        assert_eq!(gate(&tcp(stranger, 5900, 0x02), &[]), Verdict::Pass);
        let mut udp = tcp(stranger, 5900, 0x02);
        udp[6] = 17;
        assert_eq!(gate(&udp, &served), Verdict::Pass);
    }

    #[test]
    fn extension_header_to_a_server_is_dropped() {
        let friend: Ipv6Addr = "fd00::1".parse().unwrap();
        let stranger: Ipv6Addr = "fd00::2".parse().unwrap();
        let served = vec![(5900, vec![friend])];
        // Hop-by-Hop (0) in front of a SYN to :5900.
        let mut hbh = vec![0u8; 40 + 8 + 20];
        hbh[0] = 0x60;
        hbh[6] = 0;
        hbh[8..24].copy_from_slice(&stranger.octets());
        hbh[40] = 6;
        hbh[48 + 2..48 + 4].copy_from_slice(&5900u16.to_be_bytes());
        hbh[48 + 13] = 0x02;
        assert_eq!(gate(&hbh, &served), Verdict::Refuse { from: stranger, port: 0, syn: false });
        // Routing (43), fragment (44), destination options (60) too.
        for nh in [43u8, 44, 60] {
            let mut p = hbh.clone();
            p[6] = nh;
            assert!(matches!(gate(&p, &served), Verdict::Refuse { .. }), "next header {nh}");
        }
        // ICMPv6 still passes; with nothing served the gate stays out of the way.
        let mut icmp = hbh.clone();
        icmp[6] = 58;
        assert_eq!(gate(&icmp, &served), Verdict::Pass);
        assert_eq!(gate(&hbh, &[]), Verdict::Pass);
    }

    /// A stack thread whose mesh side goes nowhere.
    fn stack() -> (Arc<Control>, std::sync::mpsc::Sender<Vec<u8>>, std::thread::JoinHandle<()>) {
        let ctl = Control::new();
        let (tx, rx) = std::sync::mpsc::channel();
        let to_mesh: ToMesh = Arc::new(|_: &[u8]| {});
        let c = ctl.clone();
        let t = std::thread::spawn(move || run("fd00::9".parse().unwrap(), 1280, to_mesh, rx, c));
        (ctl, tx, t)
    }

    fn forward(ctl: &Control, wait: Duration) -> u16 {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let local = listener.local_addr().unwrap().port();
        ctl.cmds.lock().unwrap().push(Cmd::Forward { listener, peer: "fd00::1".parse().unwrap(), port: 5900, wait });
        local
    }

    fn until(what: &str, f: impl Fn() -> bool) {
        let end = std::time::Instant::now() + Duration::from_secs(5);
        while !f() {
            assert!(std::time::Instant::now() < end, "timed out waiting for {what}");
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    fn refused(port: u16) -> bool {
        TcpStream::connect_timeout(&SocketAddr::from(([127, 0, 0, 1], port)), Duration::from_millis(500)).is_err()
    }

    #[test]
    fn forward_takes_one_connection_then_closes() {
        let (ctl, _tx, t) = stack();
        let local = forward(&ctl, Duration::from_secs(30));
        let _first = TcpStream::connect(("127.0.0.1", local)).unwrap();
        until("the first connection", || ctl.counters.opened.load(Ordering::Relaxed) == 1);
        until("the listener to close", || ctl.listening.load(Ordering::Relaxed) == 0);
        // A second local process gets nothing.
        assert!(refused(local), "second connection reached the forward");
        assert_eq!(ctl.counters.opened.load(Ordering::Relaxed), 1);
        ctl.stop.store(true, Ordering::SeqCst);
        t.join().unwrap();
    }

    #[test]
    fn unused_forward_closes_at_its_deadline() {
        let (ctl, _tx, t) = stack();
        let local = forward(&ctl, Duration::from_millis(200));
        until("the listener to open", || ctl.listening.load(Ordering::Relaxed) == 1);
        until("the listener to expire", || ctl.listening.load(Ordering::Relaxed) == 0);
        assert!(refused(local), "expired forward still accepts");
        assert_eq!(ctl.counters.opened.load(Ordering::Relaxed), 0);
        ctl.stop.store(true, Ordering::SeqCst);
        t.join().unwrap();
    }

    #[test]
    fn unforward_closes_listener_and_splice() {
        let (ctl, _tx, t) = stack();
        let idle = forward(&ctl, Duration::from_secs(30));
        until("the listener to open", || ctl.listening.load(Ordering::Relaxed) == 1);
        ctl.cmds.lock().unwrap().push(Cmd::Unforward { local: idle });
        until("the listener to close", || ctl.listening.load(Ordering::Relaxed) == 0);
        assert!(refused(idle));

        let local = forward(&ctl, Duration::from_secs(30));
        let mut s = TcpStream::connect(("127.0.0.1", local)).unwrap();
        until("the splice", || ctl.counters.open.load(Ordering::Relaxed) == 1);
        ctl.cmds.lock().unwrap().push(Cmd::Unforward { local });
        until("the splice to close", || ctl.counters.open.load(Ordering::Relaxed) == 0);
        s.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        let mut b = [0u8; 1];
        assert!(matches!(s.read(&mut b), Ok(0) | Err(_)), "local side still open");
        ctl.stop.store(true, Ordering::SeqCst);
        t.join().unwrap();
    }
}
