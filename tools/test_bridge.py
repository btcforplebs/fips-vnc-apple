#!/usr/bin/env python3
"""A stand-in for FIPS Node's bridge, for tests: v1 `status` and `stream` as
fips-apple docs/BRIDGE_CONTRACT.md describes them, on 127.0.0.1 only, each
stream spliced to a local port (tools/test_screen.py) instead of the mesh.

    python3 tools/test_bridge.py --to 5901 [--port 0]

Prints "bridge on <port>", then a line per event. Commands on stdin:
    drop          end every open stream
    freeze        keep streams open but pass nothing on (a dead line)
    refuse CODE   answer `stream` with that error; "refuse ok" stops
    badproof      answer the token with a wrong proof; "goodproof" stops
    mute          answer nothing (FIPS Node off); "unmute" stops
"""
import argparse, json, secrets, socket, sys, threading, time

ap = argparse.ArgumentParser()
ap.add_argument("--to", type=int, required=True)
ap.add_argument("--port", type=int, default=0)
args = ap.parse_args()
OWN = "npub10xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqpkge6d"
OWN_ADDR = "fd13:2f39:a98c:31ba:addb:a652:5f5d:43f2"
state = {"mute": False, "refuse": None, "badproof": False, "frozen": set()}
open_streams = []

def say(*a):
    print(*a, flush=True)

def line(c):
    b = b""
    while not b.endswith(b"\n") and len(b) < 64:
        k = c.recv(1)
        if not k:
            break
        b += k
    return b

def copy(a, b, key):
    try:
        while True:
            d = a.recv(65536)
            if not d:
                break
            while key in state["frozen"]:
                time.sleep(0.05)
            b.sendall(d)
    except OSError:
        pass
    for s in (a, b):
        try:
            s.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass

def serve(l, token, proof):
    l.settimeout(10)
    try:
        while True:
            c, _ = l.accept()
            if line(c) == token.encode() + b"\n":
                break
            say("bad token")
            c.close()
    except socket.timeout:
        return say("stream expired")
    finally:
        l.close()
    if state["badproof"]:
        proof = "0" * 32
    c.settimeout(None)
    c.sendall(proof.encode() + b"\n")
    say("stream open")
    try:
        far = socket.create_connection(("127.0.0.1", args.to), 5)
        far.settimeout(None)
    except OSError:
        c.close()   # as FIPS Node: the far side never answered
        return say("far side refused")
    key = object()
    open_streams.append((c, far, key))
    threading.Thread(target=copy, args=(c, far, key), daemon=True).start()
    copy(far, c, key)
    say("stream closed")

def reply(o):
    if o.get("v") != 1:
        return None
    if o.get("op") == "status":
        return {"v": 1, "op": "status", "ok": "status", "running": True, "npub": OWN, "address": OWN_ADDR, "peers_total": 0, "peers": []}
    if o.get("op") != "stream":
        return None
    if state["refuse"]:
        return {"v": 1, "op": "stream", "error": state["refuse"], "message": "test"}
    l = socket.create_server(("127.0.0.1", 0))
    t, p = secrets.token_hex(16), secrets.token_hex(16)
    threading.Thread(target=serve, args=(l, t, p), daemon=True).start()
    return {"v": 1, "op": "stream", "ok": "stream", "npub": o["npub"], "port": o["port"], "local": l.getsockname()[1], "token": t, "proof": p}

def commands():
    for cmd in sys.stdin:
        w = cmd.split()
        if not w:
            continue
        if w[0] == "drop":
            for a, b, _ in open_streams:
                for s in (a, b):
                    try:
                        s.shutdown(socket.SHUT_RDWR)
                    except OSError:
                        pass
            open_streams.clear()
        elif w[0] == "freeze":
            state["frozen"].update(k for _, _, k in open_streams)
        elif w[0] == "refuse":
            state["refuse"] = None if w[1] == "ok" else w[1]
        elif w[0] in ("badproof", "goodproof"):
            state["badproof"] = w[0] == "badproof"
        elif w[0] in ("mute", "unmute"):
            state["mute"] = w[0] == "mute"
        say("did", cmd.strip())

u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
u.bind(("127.0.0.1", args.port))
say("bridge on", u.getsockname()[1])
threading.Thread(target=commands, daemon=True).start()
while True:
    d, who = u.recvfrom(512)
    say("ask", d.decode(errors="replace"))
    if state["mute"]:
        continue
    r = reply(json.loads(d))
    if r:
        u.sendto(json.dumps(r).encode(), who)
