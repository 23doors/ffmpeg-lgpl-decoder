"""The TLS checks' servers: one port for each certificate of certs.sh, and one
for plain http, all with the same paths. The request log says for each
connection whether its handshake went through and what was asked for.

usage: server.py CERTS PORT
  PORT      plain http
  PORT + n  https with the certificate KINDS[n - 1]:
    named   for media.test only, shown only to a client that asks for that
            name (SNI); self-signed otherwise
    swap    good for the first connection, self-signed from the second on

paths (K: a kind, the server its links lead to; default the one asked):
  /a.aac                    2 min of silence, ranges served
  /to/K/PATH                302 to PATH on K
  /at/K/PATH                302 to PATH on K, by its address
  /hls.m3u8?seg=K&key=K&live  ten 2 s segments, AES-128 with key=, no
                            ENDLIST with live
  /master.m3u8?variant=K&audio=K&audioseg=K&sub=K  two variants, /hls.m3u8 on
                            variant=, with an audio or a subtitle rendition
  /dash.mpd?seg=K
  /inter.der                the intermediate nointer's server does not send
  /hang                     never answered
"""
import http.server
import os
import socketserver
import ssl
import subprocess
import sys
import threading
import time
from urllib.parse import parse_qs, urlsplit

CERTS, PORT = sys.argv[1], int(sys.argv[2])
KINDS = ["good", "self", "expired", "wrongname", "named", "swap", "cnonly", "client", "nointer", "nointer-hang", "nointer-expired"]
FRAME_SECONDS = 1024 / 48000
SEGMENTS = 10
FRAMES = 94  # 2 s
lock = threading.Lock()


def log(*args):
    with lock:
        print(*args, flush=True)


def adts(frames, size=400):
    """AAC-LC, 48 kHz, stereo: silence, each frame filled up to size bytes."""
    header = bytes([0xFF, 0xF1, 0x4C, 0x80 | size >> 11, size >> 3 & 0xFF, (size & 7) << 5 | 0x1F, 0xFC])
    silence = bytes([0x21, 0x00, 0x49, 0x90, 0x02, 0x19, 0x00, 0x23, 0x80])
    return (header + silence + bytes(size - len(header) - len(silence))) * frames


FILM = adts(60 * FRAMES)
SEGMENT = adts(FRAMES)
ENCRYPTED = subprocess.run(["openssl", "enc", "-aes-128-cbc", "-K", bytes(range(16)).hex(), "-iv", "00" * 16],
                           input=SEGMENT, capture_output=True, check=True).stdout


def base(kind, host="localhost"):
    if kind == "http":
        return f"http://127.0.0.1:{PORT}"
    return f"https://{host}:{PORT + 1 + KINDS.index(kind)}"


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    kind = "http"

    def log_message(self, *args):
        pass

    def link(self, query, name, path):
        return base(query[name][0]) + path if query.get(name, [""])[0] else path

    def do_GET(self):
        url = urlsplit(self.path)
        query = parse_qs(url.query, keep_blank_values=True)
        log("GET", self.kind, self.path, "host=" + self.headers.get("Host", ""))
        if url.path == "/a.aac":
            self.answer(FILM)
        elif url.path.startswith("/seg/"):
            self.answer(SEGMENT)
        elif url.path.startswith("/enc/"):
            self.answer(ENCRYPTED)
        elif url.path == "/key.bin":
            self.answer(bytes(range(16)))
        elif url.path.startswith(("/to/", "/at/")):
            _, how, kind, rest = self.path.split("/", 3)
            host = "127.0.0.1" if how == "at" else "localhost"
            self.send_response(302)
            self.send_header("Location", f"{base(kind, host)}/{rest}")
            self.send_header("Content-Length", "0")
            self.end_headers()
        elif url.path == "/hls.m3u8":
            lines = ["#EXTM3U", "#EXT-X-VERSION:3", "#EXT-X-TARGETDURATION:2", "#EXT-X-MEDIA-SEQUENCE:0"]
            if "key" in query:
                lines.append(f'#EXT-X-KEY:METHOD=AES-128,URI="{self.link(query, "key", "/key.bin")}",IV=0x{0:032x}')
            for n in range(SEGMENTS):
                lines.append("#EXTINF:2.0,")
                lines.append(self.link(query, "seg", f"/{'enc' if 'key' in query else 'seg'}/{n}.aac"))
            if "live" not in query:
                lines.append("#EXT-X-ENDLIST")
            self.answer("\n".join(lines).encode() + b"\n", "application/vnd.apple.mpegurl")
        elif url.path == "/master.m3u8":
            lines, groups = ["#EXTM3U"], ""
            if "audio" in query or "audioseg" in query:
                path = "/hls.m3u8" + (f"?seg={query['audioseg'][0]}" if "audioseg" in query else "")
                lines.append('#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="other",DEFAULT=YES,'
                             f'URI="{self.link(query, "audio", path)}"')
                groups += ',AUDIO="a"'
            if "sub" in query:
                lines.append('#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="s",NAME="text",DEFAULT=YES,AUTOSELECT=YES,'
                             f'URI="{self.link(query, "sub", "/sub.m3u8")}"')
                groups += ',SUBTITLES="s"'
            for n in 1, 2:
                lines += [f'#EXT-X-STREAM-INF:BANDWIDTH={n}00000,CODECS="mp4a.40.2"{groups}',
                          self.link(query, "variant", f"/hls.m3u8?n={n}")]
            self.answer("\n".join(lines).encode() + b"\n", "application/vnd.apple.mpegurl")
        elif url.path == "/sub.m3u8":
            self.answer(b"#EXTM3U\n#EXT-X-TARGETDURATION:20\n#EXTINF:20.0,\n/sub.vtt\n#EXT-X-ENDLIST\n",
                        "application/vnd.apple.mpegurl")
        elif url.path == "/sub.vtt":
            self.answer(b"WEBVTT\n\n00:01.000 --> 00:02.000\ntext\n", "text/vtt")
        elif url.path == "/dash.mpd":
            media = self.link(query, "seg", "/seg/$Number$.aac")
            self.answer(f"""<?xml version="1.0"?>
<MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT20S" minBufferTime="PT2S"
 profiles="urn:mpeg:dash:profile:isoff-live:2011"><Period><AdaptationSet contentType="audio" mimeType="audio/mp4">
<SegmentTemplate media="{media}" startNumber="1" duration="2" timescale="1"/>
<Representation id="1" bandwidth="100000" codecs="mp4a.40.2" audioSamplingRate="48000"/>
</AdaptationSet></Period></MPD>""".encode(), "application/dash+xml")
        elif url.path == "/inter.der":
            with open(os.path.join(CERTS, "inter.der"), "rb") as der:
                self.answer(der.read(), "application/pkix-cert")
        elif url.path == "/hang":
            time.sleep(60)
        else:
            self.send_error(404)

    def answer(self, data, mime="audio/aac"):
        first, last = 0, len(data) - 1
        asked = self.headers.get("Range")
        if asked:
            a, b = asked.split("=")[1].split("-")
            first, last = int(a), int(b) if b else last
            if first >= len(data):
                self.send_error(416)
                return
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {first}-{last}/{len(data)}")
        else:
            self.send_response(200)
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(last - first + 1))
        self.end_headers()
        self.wfile.write(data[first:last + 1])


def context(name):
    made = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    made.load_cert_chain(os.path.join(CERTS, name + ".pem"))
    return made


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    kind = "http"
    connections = 0

    def handle_error(self, request, address):
        pass

    def finish_request(self, request, address):
        request.settimeout(70)
        if self.kind != "http":
            with lock:
                self.connections += 1
                shown = self.kind if self.kind != "swap" else "good" if self.connections == 1 else "self"
            tls = context("self" if self.kind == "named" else shown)
            asked = []

            def by_name(sock, name, _):
                asked.append(name)
                if self.kind == "named" and name == "media.test":
                    sock.context = context("named")

            tls.sni_callback = by_name
            try:
                request = tls.wrap_socket(request, server_side=True)
            except (OSError, ssl.SSLError) as error:
                log("TLS", self.kind, "refused", "sni=" + str(asked[0] if asked else None),
                    getattr(error, "reason", None) or type(error).__name__)
                return
            log("TLS", self.kind, "ok", "sni=" + str(asked[0] if asked else None))
        handler = type("KindHandler", (Handler,), {"kind": self.kind})
        handler(request, address, self)


for index, kind in enumerate(["http"] + KINDS):
    server = Server(("127.0.0.1", PORT + index), Handler)
    server.kind = kind
    threading.Thread(target=server.serve_forever, daemon=True).start()
log("listening")
threading.Event().wait()
