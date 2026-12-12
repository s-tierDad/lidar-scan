#!/usr/bin/env python3
"""LiDAR Scan PC receiver.

Run it (Start_Receiver.bat) and leave the window open. The iPhone app finds this PC on the
same Wi-Fi (or phone hotspot) automatically and uploads scans with one tap. Each scan is
unzipped into Documents\\LiDAR Scans and, if asked, Build_Model.bat starts RealityScan on it.

Security: uploads need the 6-digit PIN shown in this window (typed once on the phone).
Only standard library + optional `zeroconf` (for automatic discovery).
"""
from __future__ import annotations

import json
import os
import random
import re
import shutil
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, quote, unquote, urlparse

PORT = int(os.environ.get("LIDARSCAN_PORT", "8765"))
# Installed as an .exe (PyInstaller) the program lives next to Build_Model.bat; settings go in AppData.
FROZEN = getattr(sys, "frozen", False)
HERE = Path(sys.executable).resolve().parent if FROZEN else Path(__file__).resolve().parent
_appdata = Path(os.environ.get("APPDATA") or (Path.home() / ".config")) / "LiDAR Scan"
DATA = _appdata if FROZEN else HERE
DATA.mkdir(parents=True, exist_ok=True)
CONFIG = DATA / "receiver_config.json"
VERSION = "3.5.0"
SERVICE = "_lidarscan._tcp.local."


def default_root() -> Path:
    home = Path(os.environ.get("USERPROFILE") or Path.home())
    docs = home / "Documents"
    return (docs if docs.exists() else home) / "LiDAR Scans"


def load_config() -> dict:
    cfg = {}
    if CONFIG.exists():
        try:
            cfg = json.loads(CONFIG.read_text())
        except Exception:
            cfg = {}
    if not re.fullmatch(r"\d{6}", str(cfg.get("pin", ""))):
        cfg["pin"] = f"{random.SystemRandom().randrange(0, 10**6):06d}"
    cfg.setdefault("root", str(default_root()))
    CONFIG.write_text(json.dumps(cfg, indent=2))
    return cfg


def lan_ip() -> str:
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("10.255.255.255", 1))  # no packet is sent; just picks the outgoing interface
        return s.getsockname()[0]
    except Exception:
        return "127.0.0.1"
    finally:
        s.close()


def safe_name(name: str) -> str:
    name = Path(unquote(name)).name
    name = re.sub(r"[^A-Za-z0-9._ -]", "_", name).strip(" .")
    if not name.lower().endswith(".zip"):
        name += ".zip"
    return name or f"Scan_{int(time.time())}.zip"


def safe_extract(zip_path: Path, dest: Path) -> Path:
    """Unzips without letting entries escape `dest`. Returns the folder holding images/."""
    dest.mkdir(parents=True, exist_ok=True)
    base = dest.resolve()
    with zipfile.ZipFile(zip_path) as z:
        for m in z.infolist():
            target = (dest / m.filename).resolve()
            if target != base and base not in target.parents:
                raise ValueError(f"unsafe path in zip: {m.filename}")
        z.extractall(dest)
    if (dest / "images").is_dir():
        return dest
    # The phone zips the scan folder itself, so flatten that single extra level.
    kids = [c for c in dest.iterdir() if not c.name.startswith(("_", "."))]
    if len(kids) == 1 and kids[0].is_dir() and (kids[0] / "images").is_dir():
        inner = kids[0]
        for item in list(inner.iterdir()):
            shutil.move(str(item), str(dest / item.name))
        inner.rmdir()
        return dest
    for child in dest.iterdir():
        if (child / "images").is_dir():
            return child
    return dest


class State:
    cfg: dict = {}
    name: str = socket.gethostname()
    builds: list[str] = []


def start_build(folder: Path) -> None:
    bat = HERE / "Build_Model.bat"
    if os.name == "nt" and bat.exists():
        # new console window so the RealityScan progress text is visible
        subprocess.Popen(["cmd", "/c", "start", "LiDAR Scan build", str(bat), str(folder)],
                         cwd=str(HERE))
        print(f"   -> started RealityScan build for {folder.name}")
    else:
        print(f"   -> (auto-build is Windows only) would run Build_Model.bat {folder}")
    State.builds.append(str(folder))


class Handler(BaseHTTPRequestHandler):
    server_version = "LidarScanReceiver/1.0"

    def log_message(self, fmt, *args):  # keep the window readable
        pass

    def _json(self, code: int, obj: dict) -> None:
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _pin_ok(self) -> bool:
        return self.headers.get("X-Pin", "") == State.cfg["pin"]

    def do_GET(self):
        path = urlparse(self.path).path
        if path == "/ping":
            self._json(200, {"ok": True, "name": State.name, "pin_ok": self._pin_ok(), "version": VERSION})
        elif path == "/wifi/networks":
            if not self._pin_ok():
                return self._json(403, {"ok": False, "error": "wrong PIN"})
            nets = parse_networks(_netsh(["show", "networks", "mode=bssid"]))
            me = parse_interface(_netsh(["show", "interfaces"]))
            self._json(200, {"ok": True, "pc": State.name, "networks": nets, "pc_link": me,
                             "supported": os.name == "nt"})
        elif path == "/speed":
            # download test for the phone's Signal Map: sends n bytes as fast as the link allows
            if not self._pin_ok():
                return self._json(403, {"ok": False, "error": "wrong PIN"})
            try:
                n = max(1, min(int(parse_qs(urlparse(self.path).query).get("n", ["262144"])[0]), 8 << 20))
            except ValueError:
                n = 262144
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(n))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            block = os.urandom(65536)            # random so nothing on the path can compress it
            sent = 0
            while sent < n:
                k = min(len(block), n - sent)
                self.wfile.write(block[:k])
                sent += k
        else:
            self._json(404, {"ok": False, "error": "not found"})

    def _debug(self, url) -> None:
        if not self._pin_ok():
            return self._json(403, {"ok": False, "error": "wrong PIN"})
        length = int(self.headers.get("Content-Length", "0") or 0)
        if length <= 0 or length > 8 << 20:
            return self._json(400, {"ok": False, "error": "bad size"})
        data = self.rfile.read(length)
        scan = re.sub(r"[^A-Za-z0-9._-]", "_", parse_qs(url.query).get("scan", ["live"])[0])[:80] or "live"
        d = Path(State.cfg["root"]) / "_debug" / scan
        d.mkdir(parents=True, exist_ok=True)
        if url.path == "/debug/frame":
            n = len(list(d.glob("frame_*.jpg"))) + 1
            (d / f"frame_{n:04d}.jpg").write_bytes(data)
            (d / "latest.jpg").write_bytes(data)
        else:
            line = data.decode("utf-8", "replace").strip().replace("\n", " ")
            with open(d / "stats.jsonl", "a", encoding="utf-8") as f:
                f.write(line + "\n")
            (d / "latest.json").write_text(line, encoding="utf-8")
            try:
                st = json.loads(line)
                print(f"   live {scan}: {st.get('photos')} photos, surface {st.get('surface', -1):.0%}, "
                      f"tracking {st.get('tracking')}", end="\r", flush=True)
            except Exception:
                pass
        self._json(200, {"ok": True})

    def do_POST(self):
        url = urlparse(self.path)
        if url.path in ("/debug/frame", "/debug/stats"):
            return self._debug(url)
        if url.path != "/upload":
            return self._json(404, {"ok": False, "error": "not found"})
        if not self._pin_ok():
            return self._json(403, {"ok": False, "error": "wrong PIN"})
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            length = 0
        if length <= 0:
            return self._json(411, {"ok": False, "error": "missing Content-Length"})
        q = parse_qs(url.query)
        name = safe_name(q.get("name", [f"Scan_{int(time.time())}.zip"])[0])
        auto = self.headers.get("X-Auto-Build", "0") == "1"
        root = Path(State.cfg["root"])
        incoming = root / "_incoming"
        incoming.mkdir(parents=True, exist_ok=True)
        tmp = incoming / (name + ".part")

        print(f"\n<- receiving {name} ({length / 1e6:.0f} MB) from {self.client_address[0]}")
        remaining, done, last = length, 0, time.time()
        try:
            with open(tmp, "wb") as f:
                while remaining > 0:
                    chunk = self.rfile.read(min(1 << 20, remaining))
                    if not chunk:
                        raise ConnectionError("upload interrupted")
                    f.write(chunk)
                    remaining -= len(chunk)
                    done += len(chunk)
                    if time.time() - last > 1:
                        print(f"   {done * 100 // length:3d}%", end="\r", flush=True)
                        last = time.time()
        except Exception as e:
            tmp.unlink(missing_ok=True)
            print(f"   failed: {e}")
            return self._json(400, {"ok": False, "error": str(e)})

        zip_path = root / name
        if zip_path.exists():
            zip_path = root / f"{zip_path.stem}_{int(time.time())}.zip"
        shutil.move(str(tmp), zip_path)
        try:
            folder = safe_extract(zip_path, root / zip_path.stem)
        except Exception as e:
            print(f"   saved {zip_path.name}, but unzip failed: {e}")
            return self._json(422, {"ok": False, "error": f"unzip failed: {e}", "saved": str(zip_path)})
        photos = len(list((folder / "images").glob("*.jpg"))) if (folder / "images").is_dir() else 0
        print(f"   saved -> {folder}  ({photos} photos)")
        if auto and photos:
            start_build(folder)
        self._json(200, {"ok": True, "folder": str(folder), "photos": photos, "building": bool(auto and photos),
                         "pc": State.name})


def advertise(ip: str):
    """Announce this PC on the network so the phone finds it without typing anything."""
    try:
        from zeroconf import ServiceInfo, Zeroconf
    except ImportError:
        print("   (zeroconf not installed: the phone can still connect with the address below)")
        return None
    info = ServiceInfo(
        SERVICE,
        f"{State.name}.{SERVICE}",
        addresses=[socket.inet_aton(ip)],
        port=PORT,
        properties={"url": f"http://{ip}:{PORT}", "name": State.name},
        server=f"{State.name.lower()}.local.",
    )
    zc = Zeroconf()
    try:
        zc.register_service(info, allow_name_change=True)
    except Exception as e:
        print(f"   (couldn't announce on the network: {e})")
        zc.close()
        return None
    return zc, info


# ---------- Wi-Fi tools (Windows "netsh"; returns empty lists elsewhere) ----------

def _netsh(args: list[str]) -> str:
    if os.name != "nt":
        return ""
    try:
        r = subprocess.run(["netsh", "wlan", *args], capture_output=True, text=True, timeout=12,
                           creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
        return r.stdout
    except Exception:
        return ""


def parse_networks(text: str) -> list[dict]:
    """Parses `netsh wlan show networks mode=bssid` into one row per access point (BSSID)."""
    nets, ssid, auth, ap = [], "", "", None
    for raw in text.splitlines():
        line = raw.strip()
        if ":" not in line:
            continue
        key, val = [x.strip() for x in line.split(":", 1)]
        k = key.lower()
        if re.match(r"^ssid \d+$", k):
            ssid, auth, ap = val, "", None
        elif k.startswith("authentication"):
            auth = val
        elif re.match(r"^bssid \d+$", k):
            ap = {"ssid": ssid or "(hidden)", "bssid": val, "auth": auth, "signal": 0, "channel": 0, "band": "", "radio": ""}
            nets.append(ap)
        elif ap is not None:
            if k.startswith("signal"):
                m = re.search(r"(\d+)", val)
                ap["signal"] = int(m.group(1)) if m else 0
            elif k.startswith("channel") and "utilization" not in k:
                m = re.search(r"(\d+)", val)
                ap["channel"] = int(m.group(1)) if m else 0
            elif k.startswith("band"):
                ap["band"] = val
            elif k.startswith("radio type"):
                ap["radio"] = val
    for ap in nets:
        if not ap["band"]:
            ap["band"] = "2.4 GHz" if 0 < ap["channel"] <= 14 else ("5 GHz" if ap["channel"] else "")
    return sorted(nets, key=lambda a: -a["signal"])


def parse_interface(text: str) -> dict:
    out = {}
    for raw in text.splitlines():
        if ":" in raw:
            k, v = [x.strip() for x in raw.split(":", 1)]
            kl = k.lower()
            if kl in ("ssid", "signal", "channel", "band", "radio type", "receive rate (mbps)", "transmit rate (mbps)", "state"):
                out[kl] = v
    return out


def pairing_url(ip: str) -> str:
    return f"lidarscan://pair?u={quote(f'http://{ip}:{PORT}', safe='')}&p={State.cfg['pin']}&n={quote(State.name, safe='')}"


def show_pairing_qr(url: str) -> None:
    """QR code in the console and as a picture window: the phone scans it once, no typing."""
    try:
        import qrcode
    except ImportError:
        print("   (qrcode not installed: pair by PIN instead)")
        return
    qr = qrcode.QRCode(border=2, error_correction=qrcode.constants.ERROR_CORRECT_M)
    qr.add_data(url)
    qr.make(fit=True)
    try:
        qr.print_ascii(invert=True)
    except Exception:
        pass
    try:
        img_path = DATA / "pair_qr.png"
        qr.make_image(fill_color="black", back_color="white").save(img_path)
        if os.name == "nt":
            os.startfile(img_path)  # opens in Photos so it's big and easy to scan
    except Exception:
        pass


def selftest() -> int:
    """Starts the server on a spare port, uploads a tiny scan, checks it lands and unzips. Used by CI."""
    import io
    import tempfile
    import urllib.request
    global PORT
    tmp = Path(tempfile.mkdtemp())
    State.cfg = {"pin": "123456", "root": str(tmp / "scans")}
    Path(State.cfg["root"]).mkdir(parents=True)
    httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    PORT = httpd.server_address[1]
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as z:
        z.writestr("Scan_Test/images/IMG_0001.jpg", b"\xff\xd8\xff\xd9")
        z.writestr("Scan_Test/transforms.json", "{}")
    base = f"http://127.0.0.1:{PORT}"
    ping = json.loads(urllib.request.urlopen(base + "/ping").read())
    assert ping["ok"] and ping["version"] == VERSION, ping
    req = urllib.request.Request(base + "/upload?name=Scan_Test.zip", data=buf.getvalue(), method="POST",
                                 headers={"X-Pin": "123456", "Content-Type": "application/zip"})
    res = json.loads(urllib.request.urlopen(req).read())
    assert res["ok"] and res["photos"] == 1, res
    bad = urllib.request.Request(base + "/upload?name=x.zip", data=b"x", method="POST", headers={"X-Pin": "000000"})
    try:
        urllib.request.urlopen(bad)
        raise AssertionError("wrong PIN was accepted")
    except urllib.error.HTTPError as e:
        assert e.code == 403
    sp = urllib.request.urlopen(urllib.request.Request(base + "/speed?n=300000", headers={"X-Pin": "123456"})).read()
    assert len(sp) == 300000, len(sp)
    sample = """
SSID 1 : RigNet
    Network type            : Infrastructure
    Authentication          : WPA2-Personal
    Encryption              : CCMP
    BSSID 1                 : aa:bb:cc:dd:ee:01
         Signal             : 86%
         Radio type         : 802.11ax
         Band               : 5 GHz
         Channel            : 36
    BSSID 2                 : aa:bb:cc:dd:ee:02
         Signal             : 40%
         Radio type         : 802.11n
         Channel            : 6
SSID 2 :
    Authentication          : Open
    BSSID 1                 : 11:22:33:44:55:66
         Signal             : 22%
         Channel            : 11
"""
    nets = parse_networks(sample)
    assert [n["signal"] for n in nets] == [86, 40, 22], nets
    assert nets[0]["band"] == "5 GHz" and nets[1]["band"] == "2.4 GHz" and nets[2]["ssid"] == "(hidden)", nets
    wn = json.loads(urllib.request.urlopen(urllib.request.Request(base + "/wifi/networks", headers={"X-Pin": "123456"})).read())
    assert wn["ok"] and isinstance(wn["networks"], list)
    dbg = urllib.request.Request(base + "/debug/stats?scan=T1", data=b'{"photos": 3, "surface": 0.5}', method="POST",
                                 headers={"X-Pin": "123456", "Content-Type": "application/json"})
    assert json.loads(urllib.request.urlopen(dbg).read())["ok"]
    assert (Path(State.cfg["root"]) / "_debug" / "T1" / "latest.json").exists()
    import qrcode, zeroconf  # noqa: F401  (bundled into the .exe)
    httpd.shutdown()
    print(f"SELFTEST OK - receiver {VERSION}")
    return 0


def main() -> int:
    if "--selftest" in sys.argv:
        return selftest()
    State.cfg = load_config()
    root = Path(State.cfg["root"])
    root.mkdir(parents=True, exist_ok=True)
    ip = lan_ip()
    try:
        httpd = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    except OSError as e:
        print(f"Port {PORT} is busy ({e}). Is the receiver already running?")
        return 1
    zc = advertise(ip)
    bar = "=" * 58
    print(bar)
    print(f"  LiDAR Scan PC {VERSION} - receiver is running, leave this window open")
    print(bar)
    print(f"  PC name : {State.name}")
    print(f"  Address : {ip}:{PORT}")
    print(f"  PIN     : {State.cfg['pin']}     (type it once on the phone)")
    print(f"  Saves to: {root}")
    print(bar)
    print("  On the iPhone: open a scan -> Send to PC -> Scan pairing code,")
    print("  and point it at the QR code (also opened as a picture).")
    print("  Phone and PC must be on the same Wi-Fi (or PC on the phone's hotspot).")
    print("  If Windows Firewall asks, tick 'Private networks' and click Allow.\n")
    show_pairing_qr(pairing_url(ip))
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        if zc:
            z, info = zc
            z.unregister_service(info)
            z.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
