# FIPS VNC

Screen share with a Mac by its FIPS npub, over the FIPS mesh. FIPS VNC has
no node of its own: it connects only through
[FIPS Node](https://github.com/btcforplebs/fips-apple) on the same device.
With FIPS Node off or missing, the app says "Install or turn on FIPS Node" and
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

There is no pairing: any app on the device may use FIPS Node. FIPS VNC sends only
the contract's v1 `status` and `stream` and v2 `hello` requests.

Any app on the device can also answer on that port while FIPS Node is off, so
FIPS Node proves its key first (`NodeProof.swift`), on iPhone, iPad and Mac:

- The first time, you tap Copy on FIPS Node's Home and Paste in FIPS VNC. The app
  checks every character against the npub that signed the `hello` (only spaces and
  line breaks around the pasted text are ignored), then keeps it in the Keychain. The
  system's Paste button hands over the text; the app doesn't read the clipboard. A different npub stops there and
  sends nothing. Keys compared by eye in build 2 must be pasted once.
- FIPS VNC shows or copies this device's npub only after that, so it can't offer a
  stand-in's npub to paste.
- Every connection asks `hello`, opens the route, and asks `hello` again just
  before the login leaves. Both must be signed by that key and name the same run
  of the node; otherwise nothing is sent.
- Another key is never taken by itself. If you set FIPS Node up again, tap Forget
  under FIPS Node and paste the new npub.

## Set up a Mac

1. On this device: install FIPS Node and turn it on.
2. On the Mac: System Settings › General › Sharing › Screen Sharing on, the Mac
   awake, FIPS Node on.
3. In FIPS Node on the Mac, under Peers, add this device's FIPS Node npub (Copy on
   FIPS Node's Home here).
4. In FIPS VNC: Add a Mac with the Mac's FIPS npub, then log in with your Mac
   user name and password.

When a connection fails, the app marks a step only if it knows that step failed.
A Mac that is asleep, not sharing, or doesn't trust this device looks the same
from here, and the app says so.

Upgrading from a build with its own node: remove the old "FIPS VNC" trust from
the far Mac's FIPS Node. The old build's node key is left in the Keychain.

## What it does when the line drops

A session that was up is dialed again up to 5 times (after 1, 2, 4, 8 and 15 s),
each time over a new route from FIPS Node, checked again before a login leaves.
In the background (phone lock) it waits and goes on when the app is back; there,
and after a network change, it asks the Mac for one pixel to find a dead line.
A saved password is read from the Keychain for each try. Without one, the Mac's
prompt asks you again: a typed password is never kept. A refused login is never
sent again by itself. Cancel stops everything.

## Copy and paste

Off by default, plain text only. When on: text copied on the Mac lands on this
device's clipboard, and this device's text goes to the Mac only when you tap
Send. Screen Sharing's clipboard is Latin-1; text it can't carry is refused, not
changed.

## Layout

- `apple/`: xcodegen project, one shared SwiftUI app for iPhone, iPad and Mac
  (`Shared/`, `iOS/`, `Mac/`). iOS screen with pinch/two-finger pan, tap =
  click, two-finger tap = right click, drag, keyboard + key bar (esc, tab, ⌃⌥⌘,
  arrows). Mac, Debug: `FIPS VNC --probe <npub>` is the headless check
  (`FIPSVNC_USER`/`FIPSVNC_PASS`).
- `tools/fetch_royalvnc.sh`: RoyalVNCKit (MIT) at a pinned revision, with
  `tools/royalvnc.patch`.
- `tools/fetch_secp256k1.sh`: bitcoin-core's libsecp256k1 (MIT) at a pinned
  revision, to check FIPS Node's signature.
- `tools/test_screen.py`: a stand-in screen (RFB, any password or made-up Mac login). Never a real Mac.
- `tools/test_bridge.py`: a stand-in for FIPS Node's bridge, on 127.0.0.1.

Debug-only launch args: `-fipsvnc.seed "Name|npub"`, `-fipsvnc.autoconnect YES`,
`-fipsvnc.bridgePort <port>`.

## Build and test

    tools/fetch_royalvnc.sh
    tools/fetch_secp256k1.sh
    cd apple && xcodegen
    xcodebuild -scheme FipsVNCTests -destination 'platform=macOS' test
    xcodebuild -scheme FipsVNCTests -destination 'platform=macOS' -configuration Release ENABLE_TESTABILITY=YES test
    xcodebuild -scheme FipsVNC-Mac build
    xcodebuild -scheme FipsVNC-iOS -sdk iphonesimulator build

The tests run whole sessions through the two stand-ins. Run them in Release too:
`HostileMacTests` checks what ships, without RoyalVNCKit's debug-only checks.

## Safety

- The Mac's npub checksum and `fd…` address are worked out in Swift
  (`MeshName.swift`, the same rule as fips-core); the app links no FIPS engine.
- A stream's 127.0.0.1 port takes one connection within 10 s and drops any
  other. The app holds the port until the session ends, so no other app can take
  the number while a login may go there.
- A Mac that sends something the app can't read (a picture that ends too soon or
  lies outside any screen, impossible sizes or login numbers) ends the session with
  an error and isn't dialed again by itself. A screen may have up to 67 million
  pixels, more than three 6K displays side by side.
- The Mac app runs in App Sandbox (outgoing network only).
- The FIPS Node key you pasted once must sign before any login leaves (above).
  The node's run number isn't part of its signature.

## Not proven yet

A login to a real Mac, live FIPS Node and its `hello`, clicks, drags and keys on a real Mac,
reconnecting after a real phone lock or network change, and whether macOS
Screen Sharing passes copied text to and from this app.
