#!/usr/bin/env python3
"""A stand-in for FIPS Node's bridge, for tests: v1 `status` and `stream`, and
v2 `hello` (signed with a throwaway key: secret 1, 2, …), as fips-apple docs/BRIDGE_CONTRACT.md describes them, on 127.0.0.1 only, each
stream spliced to a local port (tools/test_screen.py) instead of the mesh.

    python3 tools/test_bridge.py --to 5901 [--port 0]

Prints "bridge on <port>", then a line per event. Commands on stdin:
    drop          end every open stream
    freeze        keep streams open but pass nothing on (a dead line)
    refuse CODE   answer `stream` with that error; "refuse ok" stops
    badproof      answer the token with a wrong proof; "goodproof" stops
    mute          answer nothing (FIPS Node off); "unmute" stops
    key N         answer as another node, whose secret key is N
    restart       a new run, as after a node restart
    badsig        sign hellos wrong; "goodsig" stops
    nohello       answer no hello (an old FIPS Node); "hello" stops
    late S        send the next answer S seconds late
    after CMD     run CMD right after the next stream offer
"""
import argparse, hashlib, ipaddress, json, secrets, socket, sys, threading, time

ap = argparse.ArgumentParser()
ap.add_argument("--to", type=int, required=True)
ap.add_argument("--port", type=int, default=0)
args = ap.parse_args()

# BIP-340 signing, the plain textbook way: for throwaway test keys only.
P = 2**256 - 2**32 - 977
N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141
G = (0x79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798,
     0x483ADA7726A3C4655DA4FBFC0E1108A8FD17B448A68554199C47D08FFB10D4B8)
B32 = "qpzry9x8gf2tvdw0s3jn54khce6mua7l"

def add(a, b):
    if a is None or b is None:
        return a or b
    if a[0] == b[0]:
        if a[1] != b[1]:
            return None
        m = 3 * a[0] * a[0] * pow(2 * a[1], P - 2, P) % P
    else:
        m = (b[1] - a[1]) * pow(b[0] - a[0], P - 2, P) % P
    x = (m * m - a[0] - b[0]) % P
    return x, (m * (a[0] - x) - a[1]) % P

def mul(k):
    r, q = None, G
    while k:
        if k & 1:
            r = add(r, q)
        q, k = add(q, q), k >> 1
    return r

def even(k):
    """(k or its negative, x) such that the point's y is even."""
    x, y = mul(k)
    return (k if y % 2 == 0 else N - k), x.to_bytes(32, "big")

def tagged(tag, m):
    t = hashlib.sha256(tag.encode()).digest()
    return hashlib.sha256(t + t + m).digest()

def sign(sk, digest):
    d, x = even(sk)
    k, r = even(int.from_bytes(tagged("BIP0340/nonce", d.to_bytes(32, "big") + x + digest), "big") % N)
    e = int.from_bytes(tagged("BIP0340/challenge", r + x + digest), "big") % N
    return r + ((k + e * d) % N).to_bytes(32, "big")

def polymod(v):
    chk = 1
    for x in v:
        top = chk >> 25
        chk = (chk & 0x1FFFFFF) << 5 ^ x
        for i, g in enumerate([0x3B6A57B2, 0x26508E6D, 0x1EA119FA, 0x3D4233DD, 0x2A1462B3]):
            chk ^= g if (top >> i) & 1 else 0
    return chk

HRP = [ord(c) >> 5 for c in "npub"] + [0] + [ord(c) & 31 for c in "npub"]

def npub(x):
    n = int.from_bytes(x, "big") << 4
    v = [n >> (5 * (51 - i)) & 31 for i in range(52)]
    c = polymod(HRP + v + [0] * 6) ^ 1
    return "npub1" + "".join(B32[i] for i in v + [c >> (5 * (5 - i)) & 31 for i in range(6)])

def unnpub(s):
    v = [B32.index(c) for c in s[5:]]
    assert s.startswith("npub1") and len(v) == 58 and polymod(HRP + v) == 1
    n = 0
    for i in v[:52]:
        n = n << 5 | i
    return (n >> 4).to_bytes(32, "big")

def hello(o):
    sk = state["key"]
    ns = secrets.token_bytes(16)
    digest = hashlib.sha256(b"fipsnode-bridge/1/node" + bytes.fromhex(o["nc"]) + ns + unnpub(o["app"])).digest()
    if state["badsig"]:
        digest = bytes(32)
    return {"v": 2, "op": "hello", "ok": "hello", "api": 1, "node": npub(even(sk)[1]), "run": state["run"], "ns": ns.hex(), "sig": sign(sk, digest).hex()}

state = {"key": 1, "run": secrets.token_hex(8), "badsig": False, "nohello": False, "after": None, "late": 0, "mute": False, "refuse": None, "badproof": False, "frozen": set()}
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
    if o.get("v") == 2 and o.get("op") == "hello" and not state["nohello"]:
        return hello(o)
    if o.get("v") != 1:
        return None
    if o.get("op") == "status":
        x = even(state["key"])[1]
        OWN, OWN_ADDR = npub(x), str(ipaddress.IPv6Address(b"\xfd" + hashlib.sha256(x).digest()[:15]))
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
        if cmd.strip():
            command(cmd.strip())

def command(cmd):
    w = cmd.split()
    if w[0] == "after":
        state["after"] = cmd.split(None, 1)[1]
    elif w[0] == "late":
        state["late"] = float(w[1])
    elif w[0] == "key":
        state["key"] = int(w[1])
    elif w[0] == "restart":
        state["run"] = secrets.token_hex(8)
    elif w[0] in ("badsig", "goodsig"):
        state["badsig"] = w[0] == "badsig"
    elif w[0] in ("nohello", "hello"):
        state["nohello"] = w[0] == "nohello"
    elif w[0] == "drop":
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
        wait, state["late"] = state["late"], 0
        threading.Timer(wait, u.sendto, (json.dumps(r).encode(), who)).start()
    if r and r.get("ok") == "stream" and state["after"]:
        cmd, state["after"] = state["after"], None
        command(cmd)
