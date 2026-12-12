//! Client probe: dial <host-npub>:5900 over the mesh and print what the far
//! RFB server says (its version line, then its security types). No password.
//!
//!   fips-vnc-probe <key-file> <host-npub>

use std::io::{Read, Write};
use std::time::{Duration, Instant};

fn main() -> anyhow::Result<()> {
    let mut args = std::env::args().skip(1);
    let key = args.next().ok_or_else(|| anyhow::anyhow!("usage: fips-vnc-probe <key-file> <host-npub>"))?;
    let host = args.next().ok_or_else(|| anyhow::anyhow!("usage: fips-vnc-probe <key-file> <host-npub>"))?;
    let nsec = match std::fs::read_to_string(&key) {
        Ok(k) => k.trim().to_owned(),
        Err(_) => {
            let k = fipsvnc::generate_nsec();
            std::fs::write(&key, &k)?;
            k
        }
    };
    let mesh = fipsvnc::Mesh::start(&nsec, fipsvnc::config::STARTER)?;
    println!("client npub {} address {}", mesh.npub(), mesh.address());
    mesh.wait_for_peer(Duration::from_secs(30))?;
    println!("peered; dialing {host} :5900 over the mesh");
    let t0 = Instant::now();
    let local = mesh.forward(&host, 5900)?;
    // Let the learn (.fips lookup) land before the SYN.
    std::thread::sleep(Duration::from_millis(500));
    let mut s = std::net::TcpStream::connect(("127.0.0.1", local))?;
    s.set_read_timeout(Some(Duration::from_secs(25)))?;
    let mut ver = [0u8; 12];
    s.read_exact(&mut ver)?;
    println!("server version {:?} after {:?}", String::from_utf8_lossy(&ver), t0.elapsed());
    s.write_all(b"RFB 003.008\n")?;
    let mut n = [0u8; 1];
    s.read_exact(&mut n)?;
    let mut types = vec![0u8; n[0] as usize];
    s.read_exact(&mut types)?;
    println!("security types {types:?} (30 = Apple Remote Desktop, 2 = VNC password)");
    println!("{}", mesh.status_json());
    Ok(())
}
