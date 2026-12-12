#!/usr/bin/env python3
"""A stand-in Mac screen for tests: a tiny RFB 3.8 server with no login
(security type None), raw encoding, one drawn "desktop". Each click draws a
cyan dot and is logged, so a still proves both picture and pointer crossed
the mesh. Never used against a real Mac; Logen's Mac asks for its login.

    python3 tools/test_screen.py [port]   (default 5901, 127.0.0.1 only)
"""
import socket, struct, sys, threading, time
from PIL import Image, ImageDraw, ImageFont

W, H = 1280, 800
PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 5901

def font(size):
    for f in ("/System/Library/Fonts/SFNS.ttf", "/System/Library/Fonts/Helvetica.ttc"):
        try:
            return ImageFont.truetype(f, size)
        except OSError:
            pass
    return ImageFont.load_default()

def desktop():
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
            c.sendall(bytes([1, 1]))          # one type: None
            self.rx(1)
            c.sendall(struct.pack(">I", 0))   # OK
            self.rx(1)                        # ClientInit
            name = b"Test screen (FIPS rig)"
            c.sendall(struct.pack(">HHBBBBHHHBBB3x", W, H, *self.fmt) + struct.pack(">I", len(name)) + name)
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
                    if inc and not self.dirty:
                        time.sleep(0.1)
                        c.sendall(struct.pack(">BxH", 0, 0))
                        continue
                    self.dirty = False
                    c.sendall(struct.pack(">BxH", 0, 1) + struct.pack(">HHHHi", 0, 0, W, H, 0) + self.pixels())
                elif t == 4:
                    self.rx(7)
                elif t == 5:
                    mask, x, y = struct.unpack(">BHH", self.rx(5))
                    if mask & 1:
                        print(f"click at {x},{y}", flush=True)
                        ImageDraw.Draw(self.im).ellipse([x - 9, y - 9, x + 9, y + 9], fill=(90, 183, 224))
                        self.dirty = True
                elif t == 6:
                    n = struct.unpack(">3xI", self.rx(7))[0]
                    self.rx(n)
                else:
                    print("unknown message", t, flush=True)
                    return
        except (EOFError, ConnectionError):
            pass
        finally:
            c.close()

s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", PORT))
s.listen()
print(f"test screen on 127.0.0.1:{PORT}", flush=True)
while True:
    conn, _ = s.accept()
    print("client connected", flush=True)
    Client(conn).start()
