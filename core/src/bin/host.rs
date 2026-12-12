//! Host rig: serve this Mac's Screen Sharing (127.0.0.1:5900) on the mesh at
//! :5900, to the allowed npubs only. Its own node, no system VPN.
//!
//!   fips-vnc-host <key-file> <allowed-npub>...
//! The key file holds an nsec; it is created if missing. Prints the npub.

use std::time::Duration;

fn main() -> anyhow::Result<()> {
    let mut args = std::env::args().skip(1);
    let key = args.next().ok_or_else(|| anyhow::anyhow!("usage: fips-vnc-host <key-file> <allowed-npub>..."))?;
    let allow: Vec<String> = args.collect();
    let nsec = match std::fs::read_to_string(&key) {
        Ok(k) => k.trim().to_owned(),
        Err(_) => {
            let k = fipsvnc::generate_nsec();
            std::fs::write(&key, &k)?;
            k
        }
    };
    let mesh = fipsvnc::Mesh::start(&nsec, fipsvnc::config::STARTER)?;
    println!("host npub {} address {}", mesh.npub(), mesh.address());
    mesh.wait_for_peer(Duration::from_secs(30))?;
    println!("peered");
    // FIPSVNC_TO points the rig at another local server (a test screen).
    let to = std::env::var("FIPSVNC_TO").unwrap_or_else(|_| "127.0.0.1:5900".into());
    mesh.serve(5900, to.parse()?, &allow)?;
    println!("serving mesh :5900 -> {to} for {} npub(s)", allow.len());
    loop {
        std::thread::sleep(Duration::from_secs(10));
        println!("{}", mesh.status_json());
    }
}
