#!/usr/bin/env python3
"""A stand-in Mac screen for tests: a tiny RFB 3.8 server with no login
(security type None), raw encoding, one drawn "desktop". Each click draws a
cyan dot and is logged, so a still proves both picture and pointer crossed
the mesh. Never used against a real Mac; Logen's Mac asks for its login.

    python3 tools/test_screen.py [port]   (default 5901, 127.0.0.1 only)

--ask-password wants a VNC password (any is taken; its answer to one fixed
challenge is logged, so tests can tell two passwords apart), --refuse-login
turns every one down. --ask-mac-login wants a Mac login instead (Apple Remote
Desktop, type 30) with a prime so short that every key starts with zero bytes,
and logs what it decrypts: made-up logins only. --copy TEXT puts text on the viewer's clipboard after the
first picture; text the viewer sends is logged.
--size WxH claims another screen size; --then HEX sends those bytes after the
first picture: what a hostile Mac could do.

On a stock upstream FIPS node (fips0 TUN), serve the mesh the upstream way:
bind the fixed port on [::] and let the app itself decide who may stay.

    python3 tools/test_screen.py 5900 --bind :: --own <this node's npub> --allow npub1... [--allow ...]

FIPS has no per-port access control ("not an authorization boundary"), so
the app checks the caller: the engine rebuilds every inbound packet's source
from the authenticated session key, so a peer's fd address IS its npub
(fd + first 15 bytes of SHA-256 of the key). A caller not on --allow is
closed before the first RFB byte. Without --allow, a non-loopback bind is
refused, so the screen is never open to the whole mesh by accident.

The peer address only means "this npub" when the packet came in over FIPS:
a LAN host with an on-link route for an fd /64 could arrive on eth0 using an
allowed npub's address (Tron S1 on e142d5b). So the connection's LOCAL
address must be this node's own fd address (--own, an npub or fd address),
which only fips0 holds; binding [::] without --own is refused.
"""
import argparse, hashlib, ipaddress, secrets, socket, struct, subprocess, sys, threading, time, unicodedata
try:
    from PIL import Image, ImageDraw, ImageFont
except ImportError:   # no Pillow: one flat colour, enough for the unit tests
    Image = None

W, H = 1280, 800

B32 = "qpzry9x8gf2tvdw0s3jn54khce6mua7l"

def npub_key(npub):
    """bech32 'npub1...' -> 32-byte x-only key (checksum verified)."""
    npub = npub.strip().lower()
    if npub.endswith(".fips"):
        npub = npub[:-5]
    hrp, _, data = npub.rpartition("1")
    if hrp != "npub" or any(c not in B32 for c in data):
        raise ValueError(f"not an npub: {npub}")
    v = [B32.index(c) for c in data]
    g = [0x3B6A57B2, 0x26508E6D, 0x1EA119FA, 0x3D4233DD, 0x2A1462B3]
    chk = 1
    for x in [ord(c) >> 5 for c in hrp] + [0] + [ord(c) & 31 for c in hrp] + v:
        top = chk >> 25
        chk = (chk & 0x1FFFFFF) << 5 ^ x
        for i in range(5):
            chk ^= g[i] if (top >> i) & 1 else 0
    if chk != 1:
        raise ValueError(f"bad npub checksum: {npub}")
    acc, bits, out = 0, 0, bytearray()
    for x in v[:-6]:
        acc, bits = (acc << 5) | x, bits + 5
        while bits >= 8:
            bits -= 8
            out.append((acc >> bits) & 0xFF)
    if len(out) != 32:
        raise ValueError(f"npub is not 32 bytes: {npub}")
    return bytes(out)

def fips_address(npub):
    return ipaddress.IPv6Address(b"\xfd" + hashlib.sha256(npub_key(npub)).digest()[:15])

ap = argparse.ArgumentParser()
ap.add_argument("port", nargs="?", type=int, default=5901)
ap.add_argument("--bind", default="127.0.0.1")
ap.add_argument("--allow", action="append", default=[], metavar="NPUB_OR_FD")
ap.add_argument("--own", metavar="NPUB_OR_FD", help="this node's npub or fd address; required with an allow list")
ap.add_argument("--address-of", metavar="NPUB", help="print the npub's fd address and exit")
ap.add_argument("--ask-password", action="store_true")
ap.add_argument("--ask-mac-login", action="store_true")
ap.add_argument("--refuse-login", action="store_true")
ap.add_argument("--copy", metavar="TEXT")
ap.add_argument("--size", metavar="WxH")
ap.add_argument("--then", metavar="HEX")
args = ap.parse_args()
if args.address_of:
    print(fips_address(args.address_of))
    sys.exit(0)
PORT = args.port
def address_or_npub(x):
    return fips_address(x) if x.lower().startswith("npub") else ipaddress.IPv6Address(x)

ALLOWED = {address_or_npub(n): n for n in args.allow}
if not ALLOWED and not ipaddress.ip_address(args.bind).is_loopback:
    sys.exit("refusing a non-loopback bind with no --allow: FIPS lets any npub reach an open port")
OWN = None
if args.own:
    OWN = fips_address(args.own) if args.own.lower().startswith("npub") else ipaddress.IPv6Address(args.own)
elif ALLOWED:
    sys.exit("--allow needs --own: a caller's address only names its npub if it arrived over FIPS")

def font(size):
    for f in ("/System/Library/Fonts/SFNS.ttf", "/System/Library/Fonts/Helvetica.ttc"):
        try:
            return ImageFont.truetype(f, size)
        except OSError:
            pass
    return ImageFont.load_default()

class Flat:
    def tobytes(self):
        return bytes((20, 40, 90)) * (W * H)

def desktop():
    if Image is None:
        return Flat()
    im = Image.new("RGB", (W, H))
    d = ImageDraw.Draw(im)
    for y in range(H):
        t = y / H
        d.line([(0, y), (W, y)], fill=(int(20 + 30 * t), int(40 + 60 * t), int(90 + 80 * t)))
    d.rectangle([0, 0, W, 28], fill=(236, 236, 236))
    d.text((16, 5), "  Finder   File   Edit   View   Go   Window   Help", fill=(20, 20, 20), font=font(15))
    d.rounded_rectangle([220, 160, 1060, 640], radius=14, fill=(246, 246, 246), outline=(180, 180, 180))
    d.rounded_rectangle([220, 160, 1060, 200], radius=14, fill=(228, 228, 228))
    for i, c in enumerate([(255, 95, 87), (254, 188, 46), (40, 200, 64)]):
        d.ellipse([240 + i * 22, 173, 254 + i * 22, 187], fill=c)
    d.text((300, 250), "Test screen, served over FIPS", fill=(20, 20, 20), font=font(40))
    d.text((300, 320), "No Mac login: this is the test rig's stand-in,", fill=(80, 80, 80), font=font(22))
    d.text((300, 352), "reached through two FIPS nodes and the droplet.", fill=(80, 80, 80), font=font(22))
    d.text((300, 420), "Tap anywhere: a dot appears where the click landed.", fill=(30, 110, 160), font=font(22))
    return im

class Client(threading.Thread):
    def __init__(self, conn):
        super().__init__(daemon=True)
        self.c = conn
        self.im = desktop()
        self.dirty = True
        self.copied = False
        self.fmt = (32, 24, 0, 1, 255, 255, 255, 16, 8, 0)  # bpp depth big true rmax gmax bmax rs gs bs

    def rx(self, n):
        b = b""
        while len(b) < n:
            k = self.c.recv(n - len(b))
            if not k:
                raise EOFError
            b += k
        return b

    def pixels(self):
        bpp, depth, big, true, rm, gm, bm, rs, gs, bs = self.fmt
        assert bpp == 32 and true
        raw = self.im.tobytes()
        out = bytearray(W * H * 4)
        o = "big" if big else "little"
        # Fast path for the two common layouts.
        if (rs, gs, bs, big) == (16, 8, 0, 0):
            out[0::4], out[1::4], out[2::4] = raw[2::3], raw[1::3], raw[0::3]
        elif (rs, gs, bs, big) == (0, 8, 16, 0):
            out[0::4], out[1::4], out[2::4] = raw[0::3], raw[1::3], raw[2::3]
        else:
            for i in range(W * H):
                r, g, b = raw[3 * i:3 * i + 3]
                v = ((r * rm // 255) << rs) | ((g * gm // 255) << gs) | ((b * bm // 255) << bs)
                out[4 * i:4 * i + 4] = v.to_bytes(4, o)
        return bytes(out)

    def run(self):
        c = self.c
        try:
            c.sendall(b"RFB 003.008\n")
            self.rx(12)
            if args.ask_password:
                c.sendall(bytes([1, 2]))      # one type: VNC password
                self.rx(1)
                c.sendall(bytes(range(16)))
                print("login", self.rx(16).hex(), flush=True)
                if args.refuse_login:
                    why = b"no"
                    c.sendall(struct.pack(">II", 1, len(why)) + why)
                    return
            elif args.ask_mac_login:
                c.sendall(bytes([1, 30]))     # one type: Apple Remote Desktop
                self.rx(1)
                p, n = 2**64 - 59, 16
                b = secrets.randbelow(p - 2) + 1
                c.sendall(struct.pack(">HH", 2, n) + p.to_bytes(n, "big") + pow(2, b, p).to_bytes(n, "big"))
                box, key = self.rx(128), int.from_bytes(self.rx(n), "big")
                k = hashlib.md5(pow(key, b, p).to_bytes(n, "big")).hexdigest()
                t = subprocess.run(["/usr/bin/openssl", "enc", "-d", "-aes-128-ecb", "-nopad", "-K", k], input=box, stdout=subprocess.PIPE).stdout
                print("login", ascii([t[i:i + 64].split(b"\0")[0].decode("latin-1") for i in (0, 64)]), flush=True)
            else:
                c.sendall(bytes([1, 1]))      # one type: None
                self.rx(1)
            c.sendall(struct.pack(">I", 0))   # OK
            self.rx(1)                        # ClientInit
            name = b"Test screen (FIPS rig)"
            w, h = map(int, args.size.split("x")) if args.size else (W, H)
            c.sendall(struct.pack(">HHBBBBHHHBBB3x", w, h, *self.fmt) + struct.pack(">I", len(name)) + name)
            while True:
                t = self.rx(1)[0]
                if t == 0:
                    b = self.rx(19)
                    self.fmt = struct.unpack(">BBBBHHHBBB", b[3:16])
                    print("pixel format", self.fmt, flush=True)
                elif t == 2:
                    n = struct.unpack(">xH", self.rx(3))[0]
                    self.rx(4 * n)
                elif t == 3:
                    inc, x, y, w, h = struct.unpack(">BHHHH", self.rx(9))
                    if (w, h) == (1, 1):      # the viewer checks the line is alive
                        print("liveness", flush=True)
                        c.sendall(struct.pack(">BxH", 0, 1) + struct.pack(">HHHHi", x, y, 1, 1, 0) + self.pixels()[:4])
                        continue
                    if inc and not self.dirty:
                        time.sleep(0.1)
                        c.sendall(struct.pack(">BxH", 0, 0))
                        continue
                    self.dirty = False
                    c.sendall(struct.pack(">BxH", 0, 1) + struct.pack(">HHHHi", 0, 0, W, H, 0) + self.pixels())
                    if args.then:
                        c.sendall(bytes.fromhex(args.then))
                    if args.copy is not None and not self.copied:
                        self.copied = True
                        t = unicodedata.normalize("NFC", args.copy).encode("latin-1")
                        c.sendall(struct.pack(">BxxxI", 3, len(t)) + t)
                elif t == 4:
                    self.rx(7)
                elif t == 5:
                    mask, x, y = struct.unpack(">BHH", self.rx(5))
                    if mask & 1:
                        print(f"click at {x},{y}", flush=True)
                        if Image is None:
                            continue
                        ImageDraw.Draw(self.im).ellipse([x - 9, y - 9, x + 9, y + 9], fill=(90, 183, 224))
                        self.dirty = True
                elif t == 6:
                    n = struct.unpack(">3xI", self.rx(7))[0]
                    print("clipboard", ascii(self.rx(n).decode("latin-1")), flush=True)
                else:
                    print("unknown message", t, flush=True)
                    return
        except (EOFError, ConnectionError):
            pass
        finally:
            c.close()

def caller(peer):
    """The peer's address with any IPv4-mapped form and zone dropped."""
    a = ipaddress.ip_address(peer[0].split("%")[0])
    return a.ipv4_mapped or a if isinstance(a, ipaddress.IPv6Address) else a

fam = socket.AF_INET6 if ":" in args.bind else socket.AF_INET
s = socket.socket(fam)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
if fam == socket.AF_INET6:
    s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
s.bind((args.bind, PORT))
s.listen()
print(f"test screen on [{args.bind}]:{s.getsockname()[1]}, allow {sorted(ALLOWED.values()) or 'loopback only'}", flush=True)
while True:
    conn, peer = s.accept()
    who = caller(peer)
    if OWN is not None and caller(conn.getsockname()) != OWN:
        print(f"REFUSED {who}: arrived on {caller(conn.getsockname())}, not this node's FIPS address", flush=True)
        conn.close()
        continue
    if ALLOWED and who not in ALLOWED:
        print(f"REFUSED {who}: not on the allow list", flush=True)
        conn.close()
        continue
    print(f"client connected from {who} ({ALLOWED.get(who, 'loopback')})", flush=True)
    Client(conn).start()
