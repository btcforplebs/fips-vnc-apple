# FIPS VNC

Screen share with a Mac by its FIPS npub, over the FIPS mesh. FIPS VNC has
no node of its own: it connects only through
[FIPS Node](https://github.com/btcforplebs/fips-apple) on the same device.
With FIPS Node off or missing, the app says "Install/turn on FIPS Node" and
dials nothing. The VNC side is RoyalVNCKit (MIT), which speaks macOS Screen
Sharing's Apple Remote Desktop login.

## Routes

- iPhone and iPad: FIPS Node's bridge `stream` op (127.0.0.1:4240, fips-apple
  `docs/BRIDGE_CONTRACT.md`). FIPS Node's node opens the link to the Mac's
  npub:5900; the app checks the offer's token/proof before RoyalVNCKit sends a
  byte (`StreamHop.swift`).
- Mac: FIPS Node's tunnel, straight to the Mac's `fd…` address, with
  `RouteGuard` checking the kernel really routes it through FIPS Node's
  tunnel before the login leaves (`FipsNodeRoute.swift`).

The far Mac must trust this device's **FIPS Node** npub (FIPS Node shows it
on Home). Upgrading from an older build: the app's own npub is no longer
used, so remove the old "FIPS VNC" trust from the far Mac's FIPS Node. The npub checksum and its `fd…` address are worked out in Swift
(`MeshName.swift`, the same rule as fips-core), so the app links no FIPS
engine at all.

## Layout

- `apple/`: xcodegen project, one shared SwiftUI app for iPhone, iPad and Mac
  (`Shared/`, `iOS/`, `Mac/`) on RoyalVNCKit 090b96e. Saved Macs, Keychain
  passwords, iOS screen with pinch/two-finger pan, tap = click, two-finger
  tap = right click, drag, keyboard + key bar (esc, tab, ⌃⌥⌘, arrows). Mac:
  `FIPS VNC --probe <npub>` is the headless check (`FIPSVNC_USER`/`FIPSVNC_PASS`).
- `tools/test_screen.py`: a no-login RFB stand-in for tests (drawn desktop,
  logs clicks). Never a real Mac.
- The old in-process node (`core/`: Rust `fipsvnc`, its C ABI and the
  `fips-vnc-host`/`fips-vnc-probe` rigs) was removed; it is in git history
  before this change.

Test hooks are Debug-only (compiled out of Release): launch args `-fipsvnc.seed "Name|npub"`,
`-fipsvnc.autoconnect YES`, and the Mac's `--probe`.

Safety: a stream's 127.0.0.1 port takes one connection within 10 s, then
closes (any local app can reach loopback); it also closes on disconnect.
Bridge answers are untrusted (any local app can answer on 4240), so the route
is checked again when the login would leave. The Mac app runs in App Sandbox
(outgoing network only). Unit tests: `xcodebuild -scheme FipsVNCTests test`
in `apple/`.

## Build

    cd apple && xcodegen && xcodebuild -scheme FipsVNC-Mac build
    xcodebuild -scheme FipsVNC-iOS -sdk iphonesimulator build

## Proven 2026-12-12 (old own-node build, before FIPS Node became the only route)

    probe -> host -> this Mac's Screen Sharing: "RFB 003.889", types [30, 33, 36, 35]
    stranger npub: SYNs dropped at the gate (never connects)
    Mac app (own node) -> rig -> test screen: connected 1280x800
    iPhone 17 Pro + iPad Pro 13 sims (own node) -> rig -> test screen: picture drawn
    Keychain node key: same npub across relaunches (iPhone sim)

Not proven: tap/drag/keys reaching the far side (no tap tooling here),
"Use FIPS Node" live (through this Mac's FIPS DNS app: "Network is
unreachable"), a real Mac login (needs Logen's password).
