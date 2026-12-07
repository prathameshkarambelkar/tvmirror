#!/usr/bin/env python3
"""tvmirror — mirror your Mac screen to a DLNA smart TV over Wi-Fi.

How it works:
  1. Finds a DLNA MediaRenderer (your TV) via SSDP, or uses --tv IP.
  2. Runs a tiny HTTP server on this Mac that serves a live MPEG-TS stream:
     ffmpeg captures the screen (AVFoundation) and hardware-encodes H.264
     (VideoToolbox), padded to 16:9 so the TV doesn't stretch it.
  3. Tells the TV (UPnP AVTransport SOAP) to play that URL.

Usage:
  python3 tvmirror.py              # discover TV, mirror main screen
  python3 tvmirror.py --test       # send a test pattern (no screen permission needed)
  python3 tvmirror.py --file movie.mp4   # cast a video file instead
  python3 tvmirror.py --res 1280x720 --fps 30 --bitrate 4M
  python3 tvmirror.py --stop       # tell the TV to stop
Ctrl+C stops mirroring and stops playback on the TV.

Needs: ffmpeg (brew install ffmpeg) and, for mirroring, Screen Recording
permission for the terminal app you run this from (System Settings >
Privacy & Security > Screen & System Audio Recording).
"""
import argparse, re, signal, socket, subprocess, sys, threading, time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urljoin
from xml.etree import ElementTree as ET

VERBOSE = False
FAKE_SIZE = 50 * 1024**3
import os, shutil, tempfile
SCKCAP = os.path.join(os.path.dirname(os.path.abspath(__file__)), "sckcap")
AVT = "urn:schemas-upnp-org:service:AVTransport:1"
DLNA_FEATURES = ("DLNA.ORG_PN=MPEG_TS_HD_NA_ISO;DLNA.ORG_OP=00;DLNA.ORG_CI=0;"
                 "DLNA.ORG_FLAGS=01700000000000000000000000000000")


# ---------------------------------------------------------------- discovery
def local_ip_towards(host):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect((host, 1900))
        return s.getsockname()[0]
    finally:
        s.close()


def ssdp_discover(timeout=3.0):
    msg = ("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\n"
           'MAN: "ssdp:discover"\r\nMX: 2\r\n'
           "ST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n\r\n").encode()
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(timeout)
    try:
        s.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF,
                     socket.inet_aton(local_ip_towards("239.255.255.250")))
    except OSError:
        pass
    s.sendto(msg, ("239.255.255.250", 1900))
    s.sendto(msg, ("239.255.255.250", 1900))
    locs = []
    end = time.time() + timeout
    while time.time() < end:
        try:
            data, _ = s.recvfrom(4096)
        except socket.timeout:
            break
        m = re.search(r"(?im)^location:\s*(\S+)", data.decode(errors="ignore"))
        if m and m.group(1) not in locs:
            locs.append(m.group(1))
    return locs


def describe(location):
    xml = urllib.request.urlopen(location, timeout=4).read()
    root = ET.fromstring(xml)
    ns = {"d": "urn:schemas-upnp-org:device-1-0"}
    dev = root.find(".//d:device", ns)
    name = dev.findtext("d:friendlyName", "?", ns)
    base = root.findtext("d:URLBase", None, ns) or location
    for svc in root.iter("{urn:schemas-upnp-org:device-1-0}service"):
        if svc.findtext("d:serviceType", "", ns).startswith(
                "urn:schemas-upnp-org:service:AVTransport"):
            return name, urljoin(base, svc.findtext("d:controlURL", "", ns))
    return name, None


def find_tv(ip=None):
    locs = ssdp_discover()
    tvs = []
    for loc in locs:
        try:
            name, ctrl = describe(loc)
        except Exception:
            continue
        if ctrl:
            tvs.append((name, loc, ctrl))
    if ip:
        tvs = [t for t in tvs if f"//{ip}:" in t[1]]
    if not tvs:
        sys.exit("No DLNA TV found. Is the TV on and on the same Wi-Fi?")
    if len(tvs) > 1:
        print("Found several renderers, using the first:",
              ", ".join(t[0] for t in tvs))
    return tvs[0]


# ---------------------------------------------------------------- control
def soap(ctrl, action, args="", timeout=6):
    body = (f'<?xml version="1.0" encoding="utf-8"?>'
            f'<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
            f's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>'
            f'<u:{action} xmlns:u="{AVT}"><InstanceID>0</InstanceID>{args}'
            f'</u:{action}></s:Body></s:Envelope>').encode()
    req = urllib.request.Request(ctrl, data=body, headers={
        "Content-Type": 'text/xml; charset="utf-8"',
        "SOAPACTION": f'"{AVT}#{action}"'})
    try:
        return urllib.request.urlopen(req, timeout=timeout).read().decode(errors="ignore")
    except urllib.error.HTTPError as e:
        return f"HTTP {e.code}: {e.read().decode(errors='ignore')[:300]}"
    except (socket.timeout, OSError) as e:
        return f"ERR {e}"


def esc(s):
    return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace('"', "&quot;")


def play_on_tv(ctrl, url, title="Mac Screen"):
    meta = (f'<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
            f'xmlns:dc="http://purl.org/dc/elements/1.1/" '
            f'xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">'
            f'<item id="0" parentID="-1" restricted="1"><dc:title>{title}</dc:title>'
            f'<upnp:class>object.item.videoItem</upnp:class>'
            f'<res protocolInfo="http-get:*:video/mpeg:{DLNA_FEATURES}">{url}</res>'
            f'</item></DIDL-Lite>')
    soap(ctrl, "Stop")
    r = soap(ctrl, "SetAVTransportURI",
             f"<CurrentURI>{esc(url)}</CurrentURI>"
             f"<CurrentURIMetaData>{esc(meta)}</CurrentURIMetaData>")
    if "HTTP " in r[:6]:
        print("SetAVTransportURI failed:", r)
    r = soap(ctrl, "Play", "<Speed>1</Speed>", timeout=20)
    if "HTTP " in r[:6]:
        print("Play failed:", r)


# ---------------------------------------------------------------- capture
def screen_index():
    out = subprocess.run(["ffmpeg", "-hide_banner", "-f", "avfoundation",
                          "-list_devices", "true", "-i", ""],
                         capture_output=True, text=True).stderr
    m = re.search(r"\[(\d+)\] Capture screen 0", out)
    if not m:
        sys.exit("ffmpeg can't see a screen capture device.")
    return m.group(1)


def ffmpeg_cmd(a, audio_fifo=None):
    w, h = a.res.split("x")
    vf = (f"scale={w}:{h}:force_original_aspect_ratio=decrease,"
          f"pad={w}:{h}:(ow-iw)/2:(oh-ih)/2,format=yuv420p")
    if a.file:
        src = ["-re", "-i", a.file]
        maps = ["-map", "0:v:0", "-map", "0:a:0?"]
    else:
        if a.test:
            src = ["-re", "-f", "lavfi", "-i", f"testsrc2=size={a.res}:rate={a.fps}"]
        else:
            src = ["-thread_queue_size", "64", "-f", "rawvideo", "-pix_fmt", "nv12",
                   "-s", a.res, "-framerate", str(a.fps), "-i", "pipe:0"]
        if audio_fifo:
            # the Mac's own sound, captured alongside the picture
            src += ["-thread_queue_size", "64", "-f", "f32le", "-ar", "48000",
                    "-ac", "2", "-i", audio_fifo]
        else:
            # a silent audio track: many TVs refuse to start a stream without one
            src += ["-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo"]
        maps = ["-map", "0:v", "-map", "1:a"]
    return (["ffmpeg", "-hide_banner", "-loglevel", "error", "-fflags", "nobuffer"]
            + src + maps +
            ["-vf", vf, "-r", str(a.fps),
             ] + VCODEC[a.codec] + [
             "-b:v", a.bitrate, "-maxrate", a.bitrate, "-bufsize", a.bitrate,
             "-g", str(a.fps), "-bf", "0",
             ] + ACODEC[a.codec] + ["-b:a", "192k", "-ar", "48000",
             "-f", "mpegts", "-muxdelay", "0", "-muxpreload", "0",
             "-flush_packets", "1", "pipe:1"])


VCODEC = {
    "h264": ["-c:v", "h264_videotoolbox", "-realtime", "1", "-prio_speed", "1",
             "-profile:v", "high", "-level", "4.1"],
    "mpeg2": ["-c:v", "mpeg2video", "-qmin", "2"],
}
ACODEC = {"h264": ["-c:a", "aac"], "mpeg2": ["-c:a", "mp2"]}


def make_handler(a):
    class H(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.0"  # stream until close, no chunking

        def _range(self):
            m = re.match(r"bytes=(\d*)-(\d*)", self.headers.get("Range", ""))
            if not m:
                return None
            start = int(m.group(1) or 0)
            end = int(m.group(2)) if m.group(2) else FAKE_SIZE - 1
            return start, min(end, FAKE_SIZE - 1)

        def _headers(self, rng=None):
            if a.mode == "file":
                # pretend the live stream is a huge seekable file: picky TV
                # players buffer, hang up, then resume with a Range request
                if rng:
                    self.send_response(206)
                    self.send_header("Content-Range",
                                     f"bytes {rng[0]}-{rng[1]}/{FAKE_SIZE}")
                    self.send_header("Content-Length", str(rng[1] - rng[0] + 1))
                else:
                    self.send_response(200)
                    self.send_header("Content-Length", str(FAKE_SIZE))
                self.send_header("Accept-Ranges", "bytes")
                feats = ("DLNA.ORG_OP=01;DLNA.ORG_CI=0;"
                         "DLNA.ORG_FLAGS=01700000000000000000000000000000")
            else:
                self.send_response(200)
                feats = DLNA_FEATURES
            self.send_header("Content-Type", "video/mpeg")
            self.send_header("transferMode.dlna.org", "Streaming")
            self.send_header("contentFeatures.dlna.org", feats)
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "close")
            self.end_headers()

        def do_HEAD(self):
            if VERBOSE:
                print("  ", self.requestline, dict(self.headers))
            self._headers()

        def do_GET(self):
            if not self.path.startswith("/live.ts"):
                self.send_error(404)
                return
            print(f"TV connected from {self.client_address[0]} — streaming")
            if VERBOSE:
                print("  ", self.requestline, dict(self.headers))
            rng = self._range() if a.mode == "file" else None
            self._headers(rng)
            if rng and rng[0] > FAKE_SIZE // 2:
                # player probing the "end of file" for duration: give it
                # MPEG-TS null packets so it doesn't stall
                null = b"\x47\x1f\xff\x10" + b"\xff" * 184
                n = min(rng[1] - rng[0] + 1, 188 * 2000)
                try:
                    self.wfile.write((null * (n // 188 + 1))[:n])
                except OSError:
                    pass
                return
            sent, t0 = 0, time.time()
            cap, fifo = None, None
            if not (a.test or a.file):
                w, h = a.res.split("x")
                cmd = [SCKCAP, w, h, str(a.fps)]
                if a.fit == "crop":
                    cmd.append("--crop16x9")
                if not a.no_audio:
                    fifo = os.path.join(tempfile.mkdtemp(prefix="tvmirror"), "audio.pcm")
                    os.mkfifo(fifo)
                    cmd += ["--audio", fifo]
                cap = subprocess.Popen(cmd, stdout=subprocess.PIPE)
            p = subprocess.Popen(ffmpeg_cmd(a, fifo), stdout=subprocess.PIPE,
                                 stdin=cap.stdout if cap else None)
            try:
                while True:
                    chunk = p.stdout.read1(65536)
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    sent += len(chunk)
            except (BrokenPipeError, ConnectionResetError) as e:
                if VERBOSE:
                    print("   TV closed the connection:", type(e).__name__)
            finally:
                p.kill()
                p.wait()
                if cap:
                    cap.kill()
                    cap.wait()
                if fifo:
                    shutil.rmtree(os.path.dirname(fifo), ignore_errors=True)
                print(f"TV disconnected ({sent/1e6:.1f} MB sent, "
                      f"{time.time()-t0:.1f}s, ffmpeg rc={p.returncode})")

        def log_message(self, *args):
            pass
    return H


# ---------------------------------------------------------------- main
def main():
    ap = argparse.ArgumentParser(description="Mirror your Mac screen to a DLNA TV")
    ap.add_argument("--tv", help="TV IP address (default: auto-discover)")
    ap.add_argument("--res", default="1920x1080")
    ap.add_argument("--fps", type=int, default=30)
    ap.add_argument("--bitrate", default="8M")
    ap.add_argument("--port", type=int, default=8765)
    ap.add_argument("--test", action="store_true", help="send a test pattern")
    ap.add_argument("--file", help="cast a video file instead of the screen")
    ap.add_argument("--stop", action="store_true", help="stop playback on the TV")
    ap.add_argument("--mode", choices=["file", "live"], default="file",
                    help="file: fake seekable file (works with picky TVs); live: plain stream")
    ap.add_argument("--fit", choices=["crop", "fit"], default="crop",
                    help="crop: fill the 16:9 TV with the middle of the screen (best for "
                         "full-screen video); fit: show the whole screen with bars")
    ap.add_argument("--no-audio", action="store_true", help="don't send the Mac's sound")
    ap.add_argument("--codec", choices=["h264", "mpeg2"], default="h264")
    ap.add_argument("-v", "--verbose", action="store_true")
    a = ap.parse_args()
    global VERBOSE
    VERBOSE = a.verbose

    name, loc, ctrl = find_tv(a.tv)
    print(f"TV: {name}  ({loc.split('/')[2]})")
    if a.stop:
        soap(ctrl, "Stop")
        print("Stopped.")
        return
    if not (a.test or a.file):
        if subprocess.run([SCKCAP, "--check"], capture_output=True).returncode != 0:
            sys.exit("Screen capture got no frames. Grant Screen Recording permission "
                     "to the app running this (System Settings > Privacy & Security > "
                     "Screen & System Audio Recording), then restart that app.")

    tv_host = loc.split("/")[2].split(":")[0]
    me = local_ip_towards(tv_host)
    srv = ThreadingHTTPServer(("0.0.0.0", a.port), make_handler(a))
    srv.daemon_threads = True
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    url = f"http://{me}:{a.port}/live.ts?t={int(time.time())}"
    print(f"Serving {url}")
    play_on_tv(ctrl, url, "Mac Screen" if not a.file else a.file.split("/")[-1])
    print("Playing on TV. Ctrl+C to stop.")

    def bye(*_):
        print("\nStopping…")
        soap(ctrl, "Stop")
        srv.shutdown()
        sys.exit(0)
    signal.signal(signal.SIGINT, bye)
    signal.signal(signal.SIGTERM, bye)
    while True:
        time.sleep(1)


if __name__ == "__main__":
    main()
