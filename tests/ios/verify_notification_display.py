"""Render synthetic native JOAT notification checkpoints in Even's display simulator.

Run after verify_enterprise_page_traffic.py. Pass the resulting JSON trace and
optionally the path to @evenrealities/even_hub_sdk 0.0.16 dist/index.js.
Otherwise the SDK is staged from the local npm cache with install scripts disabled. Requires Pillow
and evenhub-simulator on PATH. No plugin or simulator code ships in JOAT.
"""
import argparse
import base64
import io
import hashlib
import json
import os
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import tempfile
import threading
import time
import urllib.request

from PIL import Image, ImageChops
from verify_enterprise_page_traffic import notification_failures

HERE = Path(__file__).resolve().parent
CURSOR = {"01_home_notifications": 0, "02_home_mail": 1, "03_home_slack": 2,
          "04_home_mail_back": 1, "05_home_messages_back": 0}
CARDS = ["07_notif_browse_1_of_3", "07b_notif_edit", "08_notif_browse_2_of_3",
         "10_notif_over_reminders", "12_notif_over_navigation",
         "22_quicknotes_ai_cue_popup", "22a_cue_during_transcript"]


def prepare(page):
    for tile in page["imageObjects"]:
        raw = tile.pop("bmp4Base64", None)
        if raw:
            buf = io.BytesIO()
            with Image.open(io.BytesIO(base64.b64decode(raw))) as bmp:
                bmp.convert("RGB").save(buf, "PNG")
            tile["png"] = base64.b64encode(buf.getvalue()).decode()
    return page


def check_image(name, page, mask):
    if mask.size != (576, 288):
        raise ValueError(f"{name}: unexpected display size {mask.size}")
    home = name in CURSOR
    key = "pane-l" if home else "note-body"
    field = next(t for t in page["textObjects"] if t["containerName"] == key)
    x, y = field["xPosition"], field["yPosition"]
    if home:
        # The marker is drawn before the indented app names, one 27px line per row.
        rows = [i for i in range(3) if mask.crop((x, y+27*i, x+12, y+27*(i+1))).getbbox()]
        if rows != [CURSOR[name]]:
            raise ValueError(f"{name}: cursor on {rows}, expected row {CURSOR[name]}")
    else:
        body = mask.crop((x+6, y+34, x+field["width"]-6, y+field["height"]-6))
        if sum(body.histogram()[20:]) < 80:
            raise ValueError(f"{name}: empty card body")
        return body


def replay(root, frames, out):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    api = f"http://127.0.0.1:{port}/api/"
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

    def request(path, data=None):
        req = urllib.request.Request(api + path, data=data, headers={"Content-Type": "application/json"})
        with opener.open(req, timeout=3) as r:
            return r.read()

    handler = partial(SimpleHTTPRequestHandler, directory=str(root))
    with ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        cmd = ["evenhub-simulator", "--no-aid", "--automation-port", str(port),
               f"http://127.0.0.1:{server.server_port}/"]
        sim = subprocess.Popen(cmd, cwd=root, start_new_session=True)
        try:
            previous = None
            for i, (name, page) in enumerate(frames.items()):
                if i:
                    request("input", b'{"action":"click"}')
                deadline = time.monotonic() + 30
                while time.monotonic() < deadline:
                    if sim.poll() is not None:
                        raise RuntimeError("Even simulator exited before rendering " + name)
                    try:
                        logs = request("console")
                        if f"joat-painted-{i}-done".encode() in logs:
                            break
                    except OSError:
                        pass
                    time.sleep(.15)
                else:
                    raise TimeoutError("No render confirmation for " + name)
                time.sleep(.3)
                mask = Image.open(io.BytesIO(request("screenshot/glasses"))).convert("RGBA").getchannel("A")
                blank = Image.new("L", mask.size)
                Image.merge("RGB", (blank, mask, blank)).save(out / (name + ".png"))
                body = check_image(name, page, mask)
                if name in CARDS[:3]:
                    if previous is not None and not ImageChops.difference(previous, body).getbbox():
                        raise ValueError(f"{name}: the rendered notification body stayed unchanged")
                    previous = body
                print("Rendered", name, flush=True)
        finally:
            server.shutdown()
            for sig in (signal.SIGTERM, signal.SIGKILL):
                try:
                    os.killpg(sim.pid, sig)
                    sim.wait(timeout=4)
                except ProcessLookupError:
                    break
                except subprocess.TimeoutExpired:
                    continue
                time.sleep(.4)


def stage_adapter(root, sdk=None):
    if not sdk:
        # Keep npm files outside the localhost document root.
        deps = root / "deps"
        deps.mkdir()
        (deps / "package.json").write_text('{"private":true}')
        subprocess.run(["npm", "install", "--offline", "--ignore-scripts", "--no-audit", "--no-fund",
                        "https://registry.npmjs.org/@evenrealities/even_hub_sdk/-/even_hub_sdk-0.0.16.tgz"],
                       cwd=deps, check=True)
        sdk = deps / "node_modules/@evenrealities/even_hub_sdk/dist/index.js"
    if hashlib.sha256(sdk.read_bytes()).hexdigest() != "cbad997cff08c45ccbbd3a209ade4893ac974ac686939beab05885ad3bee2d40":
        raise ValueError("Expected the tested Even Hub SDK 0.0.16 browser module")
    root = root / "web"
    root.mkdir()
    shutil.copyfile(sdk, root / "sdk.js")
    shutil.copyfile(HERE / "notification_replay.js", root / "replay.js")
    (root / "index.html").write_text('<script type="module" src="./replay.js"></script>')
    return root


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("trace", type=Path)
    parser.add_argument("sdk", type=Path, nargs="?")
    args = parser.parse_args()
    trace = json.loads(args.trace.read_text())
    errors = notification_failures(trace)
    if errors:
        raise SystemExit("\n".join(errors))
    pages = {c["name"]: c["page"] for c in trace["checkpoints"]}
    frames = {name: prepare(pages[name]) for name in [*CURSOR, *CARDS]}
    out = args.trace.parent / "notification-screens"
    out.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        root = stage_adapter(root, args.sdk)
        (root / "pages.json").write_text(json.dumps(list(frames.values())))
        replay(root, frames, out)


if __name__ == "__main__":
    main()
