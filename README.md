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

The bridge is v1, with no pairing: any app on the device may use FIPS Node, and
FIPS Node dropped its pairing. FIPS VNC sends only the contract's v1 `status`
and `stream` requests.

## Set up a Mac

1. On this device: install FIPS Node and turn it on.
2. On the Mac: System Settings › General › Sharing › Screen Sharing on, the Mac
   awake, FIPS Node on.
3. In FIPS Node on the Mac, under Peers, add this device's FIPS Node npub (FIPS
   VNC shows it with a Copy button).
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
- `tools/test_screen.py`: a stand-in screen (RFB, any password). Never a real Mac.
- `tools/test_bridge.py`: a stand-in for FIPS Node's bridge, on 127.0.0.1.

Debug-only launch args: `-fipsvnc.seed "Name|npub"`, `-fipsvnc.autoconnect YES`,
`-fipsvnc.bridgePort <port>`.

## Build and test

    tools/fetch_royalvnc.sh
    cd apple && xcodegen
    xcodebuild -scheme FipsVNCTests -destination 'platform=macOS' test
    xcodebuild -scheme FipsVNC-Mac build
    xcodebuild -scheme FipsVNC-iOS -sdk iphonesimulator build

The tests run whole sessions through the two stand-ins.

## Safety

- The Mac's npub checksum and `fd…` address are worked out in Swift
  (`MeshName.swift`, the same rule as fips-core); the app links no FIPS engine.
- A stream's 127.0.0.1 port takes one connection within 10 s and drops any
  other. The app holds the port until the session ends, so no other app can take
  the number while a login may go there.
- The Mac app runs in App Sandbox (outgoing network only).
- **Known limit:** on iPhone and iPad the app can't tell FIPS Node from another
  app on the same device that answers on 127.0.0.1:4240 while FIPS Node is off.
  Such an app could receive the Mac login. Bridge v2 `hello`, where the node
  signs with its key, could close this; it isn't used yet.

## Not proven yet

A login to a real Mac, live FIPS Node, clicks, drags and keys on a real Mac,
reconnecting after a real phone lock or network change, and whether macOS
Screen Sharing passes copied text to and from this app.
