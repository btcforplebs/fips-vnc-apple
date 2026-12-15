# FIPS VNC

Screen share with a Mac by its FIPS npub, straight over the FIPS mesh. No
system VPN on the client: the app runs its own FIPS node in-process and a
small userspace TCP stack (smoltcp) that turns `<npub>:5900` into a loopback
port. The VNC side is RoyalVNCKit (MIT), which speaks macOS Screen Sharing's
Apple Remote Desktop login.

## Layout

- `core/`: Rust crate `fipsvnc` (lib + C ABI `include/fipsvnc.h`).
  Depends by path on `fipsnode` from
  [fips-apple](https://github.com/btcforplebs/fips-apple), checked out next
  to this repo as `../../fips-apple-tal-vncdep` (see `core/Cargo.toml`; run
  `rust/engine/fetch.sh` there first). It was built and tested against an
  earlier fips-apple commit than the public one (engine PIN 39093adc). `build_apple.sh` makes
  `core/build/FipsVNCCore.xcframework` (macOS, iOS, iOS sim arm64).
  - `fips-vnc-host <key-file> <allowed-npub>...`: test rig. Serves
    127.0.0.1:5900 (or `FIPSVNC_TO`) on the mesh at :5900, to the allowed
    npubs only. Strangers' SYNs are dropped before the TCP stack.
  - `fips-vnc-probe <key-file> <host-npub>`: dials the host and prints the
    RFB version and security types.
- `apple/`: xcodegen project, one shared SwiftUI app for iPhone, iPad and Mac
  (`Shared/`, `iOS/`, `Mac/`) on RoyalVNCKit 090b96e. Saved Macs, Keychain
  node key and passwords, "Use FIPS Node" switch (fd00 route through FIPS
  Node's tunnel), iOS screen with pinch/two-finger pan, tap = click,
  two-finger tap = right click, drag, keyboard + key bar (esc, tab, ⌃⌥⌘,
  arrows). Mac: `FIPS VNC --probe <npub>` is the headless check
  (`FIPSVNC_KEY` file key, `FIPSVNC_USER`/`FIPSVNC_PASS`,
  `FIPSVNC_ROUTE=fipsNode`).
- `tools/test_screen.py`: a no-login RFB stand-in for tests (drawn desktop,
  logs clicks). Never a real Mac.

Test hooks are Debug-only (compiled out of Release): launch args `-fipsvnc.seed "Name|npub"`,
`-fipsvnc.autoconnect YES`, the Mac's `--probe`, and `FIPSVNC_KEY`.

Safety: a forward's 127.0.0.1 port takes one connection within 10 s, then
closes (any local app can reach loopback); it also closes on disconnect.
The Mac app runs in App Sandbox (network + Bluetooth only). The node key is
made only when the Keychain has none; any other Keychain error stops the
connect instead of minting a new npub. Unit tests: `cargo test --lib` in
`core/`, `xcodebuild -scheme FipsVNCTests test` in `apple/`.

## Build

    core/build_apple.sh
    cd apple && xcodegen && xcodebuild -scheme FipsVNC-Mac build
    xcodebuild -scheme FipsVNC-iOS -sdk iphonesimulator build

## Proven 2026-12-12

    probe -> host -> this Mac's Screen Sharing: "RFB 003.889", types [30, 33, 36, 35]
    stranger npub: SYNs dropped at the gate (never connects)
    Mac app (own node) -> rig -> test screen: connected 1280x800
    iPhone 17 Pro + iPad Pro 13 sims (own node) -> rig -> test screen: picture drawn
    Keychain node key: same npub across relaunches (iPhone sim)

Not proven: tap/drag/keys reaching the far side (no tap tooling here),
"Use FIPS Node" live (through this Mac's FIPS DNS app: "Network is
unreachable"), a real Mac login (needs Logen's password).
