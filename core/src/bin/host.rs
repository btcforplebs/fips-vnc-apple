//! Host rig: serve this Mac's Screen Sharing (127.0.0.1:5900) on the mesh at
//! :5900, to the allowed npubs only. Its own node, no system VPN.
//!
//!   fips-vnc-host [<key-file>] <allowed-npub>...
//! The key file holds an nsec; it is created (0600) only if missing, so the
//! npub survives restarts. Default: ~/Library/Application Support/FIPS VNC/host.nsec.
//! Prints the npub.

use std::time::Duration;

fn main() -> anyhow::Result<()> {
    let mut args: Vec<String> = std::env::args().skip(1).collect();
    let key = match args.first() {
        Some(a) if !a.starts_with("npub1") => std::path::PathBuf::from(args.remove(0)),
        Some(_) => fipsvnc::keyfile::default_path("host.nsec")?,
        None => anyhow::bail!("usage: fips-vnc-host [<key-file>] <allowed-npub>..."),
    };
    let allow = args;
    let nsec = fipsvnc::keyfile::load_or_create(&key, fipsvnc::generate_nsec)?;
    println!("key {}", key.display());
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
