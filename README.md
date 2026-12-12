# FIPS VNC (MVP, private)

Screen share with a Mac by its FIPS npub, straight over the FIPS mesh. No
system VPN on the client: the app runs its own FIPS node in-process and a
small userspace TCP stack (smoltcp) that turns `<npub>:5900` into a loopback
port. The VNC side is RoyalVNCKit (MIT), which speaks macOS Screen Sharing's
Apple Remote Desktop login.

Plan and decisions: `~/.buzz/RESEARCH/FIPS_VNC_PLAN_2026_12_12.md`.

## Layout

- `core/`: Rust crate `fipsvnc` (lib + C ABI `include/fipsvnc.h`).
  Depends by path on fipsnode in `../../fips-apple-tal-vncdep` (a detached
  fips-apple worktree at d724cc6, engine PIN 39093adc; run
  `rust/engine/fetch.sh` there first).
  - `fips-vnc-host <key-file> <allowed-npub>...`: test rig. Serves this Mac's
    127.0.0.1:5900 on the mesh at :5900, to the allowed npubs only.
  - `fips-vnc-probe <key-file> <host-npub>`: dials the host over the mesh and
    prints the RFB version and security types.
- `mac/`: SwiftPM app `FipsVNC` (SwiftUI). `FipsVNC --probe <npub>` is the
  headless check (`FIPSVNC_KEY=<file>` picks the key, `FIPSVNC_USER`/
  `FIPSVNC_PASS` log in).

## Build

    (cd core && cargo build --release)
    (cd mac && swift build -c release)

## Proven 2026-12-12 (this Mac, two separate nodes via the btcforplebs droplet)

    probe -> host: server version "RFB 003.889" after 805 ms, security types [30, 33, 36, 35]
    stranger npub: refused by the host's allow-list
    FipsVNC --probe: starting -> dialing -> asking("Mac login (Apple Remote Desktop)")

Logging in needs the Mac's user password, so the first picture is Logen's.

## Known gaps

- The host rig accepts the TCP handshake before checking the allow-list,
  then resets (refuse at SYN next).
- Key in a file (Keychain next), no saved Macs, no iOS view yet.
