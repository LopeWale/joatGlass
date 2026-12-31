"""Run the iPhone Swift harness and Even's LVGL simulator in lockstep.
The test adapter transfers native page snapshots and touch events, not BLE packets.
"""
import argparse
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import threading
import time
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from io import BytesIO
import socket
import urllib.request
from PIL import Image, ImageChops
from verify_notification_display import CARDS, CURSOR, check_image, prepare, stage_adapter

HERE = Path(__file__).resolve().parent
ACTIONS = {"scrollUp": "up", "scrollDown": "down", "click": "click", "doubleClick": "double_click",
           "longPress": "long_press", "longPressRelease": "long_press_release", "menuItemClick": "context_menu"}


class FrameServer(SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        if not self.path.startswith("/frame?index="):
            return super().do_GET()
        with self.server.changed:
            ready = self.server.changed.wait_for(
                lambda: self.path == "/frame?index=" + str(self.server.index), timeout=1)
            payload = self.server.payload if ready else b""
        self.send_response(200 if ready else 204)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        if payload:
            self.wfile.write(payload)


class Display:
    def __init__(self, web):
        self.web = web
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        self.api = "http://127.0.0.1:%d/api/" % port
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        self.process = subprocess.Popen([
            "evenhub-simulator", "--no-aid", "--automation-port", str(port),
            "http://127.0.0.1:%d/?paired" % web.server_port
        ], cwd=web.root, start_new_session=True)
        self.last = None
        self.log_id = 0

    def request(self, path, data=None):
        req = urllib.request.Request(self.api + path, data=data, headers={"Content-Type": "application/json"})
        with self.opener.open(req, timeout=3) as r:
            return r.read()

    def wait_for(self, prefix, timeout):
        end = time.monotonic()+timeout
        while time.monotonic() < end:
            if self.process.poll() is not None:
                raise RuntimeError("Even simulator exited")
            try:
                records = json.loads(self.request("console?since_id=%d" % self.log_id))
            except OSError:
                time.sleep(.1)
                continue
            if isinstance(records, dict):
                records = records.get("entries", records.get("logs", []))
            for line in records:
                self.log_id = max(self.log_id, line["id"])
                msg = line["message"]
                if "joat-error" in msg or "[uncaught]" in msg:
                    raise RuntimeError(msg)
                if msg.startswith(prefix):
                    return msg[len(prefix):]
            time.sleep(.025)
        raise TimeoutError("No Even callback for " + prefix)

    def paint(self, page, force):
        if not force and page == self.last:
            return
        self.last = page
        payload = json.dumps(prepare(json.loads(json.dumps(page)))).encode()
        with self.web.changed:
            self.web.index += 1
            self.web.payload = payload
            self.web.changed.notify_all()
        self.wait_for("joat-painted-%d-done" % self.web.index, 20)
        time.sleep(.13)

    def gesture(self, requested, target=None):
        def send(action):
            self.request("input", json.dumps({"action": action}).encode())

        if requested == "menuItemClick":
            before = self.screenshot()
            send(ACTIONS[requested])
            deadline = time.monotonic() + 3
            while not ImageChops.difference(before, self.screenshot()).getbbox():
                if time.monotonic() >= deadline:
                    raise TimeoutError("Context menu never appeared")
                time.sleep(.05)
            # The Home menu opens on Messages. Select it and check the returned ID.
            time.sleep(.25)
            send("click")
        else:
            if requested == "click" and target is not None:
                for _ in range(target):
                    send("down")
                    time.sleep(.2)
            send(ACTIONS[requested])
        result = self.wait_for("joat-input-%d-" % (self.web.index+1), 4)
        expected = requested if target is None else f"{requested}:{target}"
        observed = result.partition(":")[0] if target is None else result
        if observed != expected:
            raise ValueError(f"Requested {expected}, simulator returned {result}")
        if requested == "menuItemClick":
            time.sleep(.35)
        return result

    def screenshot(self):
        mask = Image.open(BytesIO(self.request("screenshot/glasses"))).convert("RGBA").getchannel("A")
        if mask.size != (576, 288) or not mask.getbbox():
            raise ValueError("Unexpected or empty Even framebuffer")
        return mask

    def close(self):
        for sig in (signal.SIGTERM, signal.SIGKILL):
            try:
                os.killpg(self.process.pid, sig)
                self.process.wait(timeout=4)
            except ProcessLookupError:
                break
            except subprocess.TimeoutExpired:
                continue
            time.sleep(.4)


# Key text and optical target for each screen, in native journey order.
EXPECTED = {
    "01_home_notifications": ("pane-l", "> Messages"),
    "02_home_mail": ("pane-l", "> Mail"),
    "03_home_slack": ("pane-l", "> Slack"),
    "04_home_mail_back": ("pane-l", "> Mail"),
    "05_home_messages_back": ("pane-l", "> Messages"),
    "06_home_idempotency": ("pane-l", "> Messages"),
    "07_notif_browse_1_of_3": ("note-body", "Gate changed"),
    "07b_notif_edit": ("note-body", "Boarding now at C22."),
    "08_notif_browse_2_of_3": ("note-body", "Quarterly design review"),
    "09a_reminders_list_no_card": ("list", "Architecture Review"),
    "09b_reminders_detail": ("main", "Architecture Review"),
    "09c_reminders_productivity_due": ("main", "DUE NOW"),
    "09_reminders_split": ("list", "Call Alex"),
    "09d_reminders_productivity_saved": ("main", "SAVED", "espresso beans"),
    "10_notif_over_reminders": ("note-body", "table near the window"),
    "11a_nav_saved_places": ("list", "Corner Bakery"),
    "11b_nav_destination": ("main", "CONFIRM DESTINATION"),
    "11c_nav_repair": ("main", "▶ 2301"),
    "11c2_nav_repair_cursor_moved": ("main", "▶ W Chicago"),
    "11d_nav_mode": ("main", "▶ Walk"),
    "11e_nav_preview": ("main", "WALK · ROUTE PREVIEW"),
    "11_navigation_active": ("main", "W Fullerton"),
    "12_notif_over_navigation": ("note-body", "Design review starts"),
    "11g_nav_off_route": ("main", "OFF ROUTE"),
    "11h_nav_arrived": ("main", "ARRIVED"),
    "13_joat_thinking_over_home": ("conversation", "● ○"),
    "13b_joat_thinking_tick": ("conversation", "○ ●"),
    "13c_joat_thinking_return": ("conversation", "● ○"),
    "14_joat_reply_over_home": ("conversation", "C22"),
    "14b_new_question": ("conversation", "Which seat?", "12A"),
    "14c_previous_answer": ("conversation", "gate change?", "C22"),
    "14d_latest_answer": ("conversation", "Which seat?", "12A"),
    "15_joat_long_scroll_up": ("conversation", "Summarize", "Quarterly"),
    "16_joat_long_scroll_down_1": ("conversation", "exact times", "Quarterly"),
    "17_home_restored_after_joat": ("pane-l", "> Slack"),
    "17b_assistant_overlay_answer": ("main", "Weather"),
    "18a_messages_list": ("list", "New message"),
    "18a2_messages_send_new_stage1": ("conversation", "Who should I text"),
    "18a3_messages_send_new_partial": ("conversation", "+15550104242"),
    "18a4_messages_send_new_body_stage1": ("conversation", "What should I say"),
    "18a5_messages_send_new_sent_receipt": ("main", "Sent to +15550104242"),
    "18b_messages_reader": ("main", "Alex Rivera"),
    "19_messages_stage1_prompt": ("conversation", "What should I say"),
    "19b_messages_stage1_partial": ("conversation", "Running 5"),
    "19c_messages_stage1_reopened_after_cancel": ("conversation", "What should I say"),
    "20_messages_stage2_review": ("conversation", "Running 5", "tap: confirm"),
    "21_messages_restored_after_confirm": ("main", "You: Running 5"),
    "18c_mail_setup": ("main", "Connect Gmail"),
    "21b_news_article": ("main", "Wearable optics"),
    "21c_quicknotes_list": ("list", "Architecture sync"),
    "21d_quicknotes_prep_picker": ("list", "Q4 Board Prep"),
    "21e_quicknotes_saved_note": ("main", "Architecture sync"),
    "22a_quicknotes_live": ("main", "Enterprise SDK"),
    "22_quicknotes_ai_cue_popup": ("note-body", "Ask Sarah"),
    "22a_cue_during_transcript": ("note-body", "Ask Sarah"),
    "22b_quicknotes_restored": ("main", "Updated transcript"),
    "22c_quicknotes_finish": ("list", "Save", "Discard", "Cancel"),
    "23_timekeeping_pomodoro": ("tk-clock", "18:00"),
    "24_timekeeping_timer": ("tk-clock", "03:20"),
    "25_timekeeping_stopwatch": ("tk-clock", "01:14"),
    "26_confirmation_generic": ("main", "CONFIRM ACTION"),
    "26b_confirmation_terminal_input": ("main", "CHECK WHAT WAS HEARD"),
    "27a_terminal_fleet_picker": ("tp-1", "MAC FLEET"),
    "27b_terminal_session_picker": ("tp-1", "CLAUDE"),
    "27c_terminal_compact_ready": ("terminal-pod-1", "READY"),
    "27_terminal_working": ("terminal-pod-1", "WORKING"),
    "28_terminal_approval": ("terminal-pod-1", "APPROVE TOOL"),
    "28b_terminal_inline_prompt": ("terminal-pod-1", "LISTENING"),
    "29_clean_final_home": ("pane-l", "Messages"),
}


def content_box(name, page):
    field, *expected = EXPECTED[name]
    boxes = {t["containerName"]: t for t in page["textObjects"] + page["listObjects"]}
    if field not in boxes:
        raise ValueError(f"{name}: missing {field}")
    box = boxes[field]
    content = box.get("content", " ".join(box.get("itemContainer", {}).get("itemNames", [])))
    if not all(part in " ".join(content.split()) for part in expected):
        raise ValueError(f"{name}: expected {expected} in {field}")
    if name.startswith("13") and "Thinking" in content:
        raise ValueError("Text label added to thinking indicator")
    if name.startswith("14") and ("●" in content or "○" in content or ("12A" in content and "C22" in content)):
        raise ValueError(f"{name}: stale indicator or answer")
    if name == "19c_messages_stage1_reopened_after_cancel" and "Running 5" in content:
        raise ValueError("Cancelled reply survived re-opening")
    if name == "29_clean_final_home" and set(boxes).intersection(("note-body", "conversation", "terminal-foot")):
        raise ValueError("Overlay left on home")
    return box


def interior(mask, box):
    x, y, w, h = [box[k] for k in ("xPosition", "yPosition", "width", "height")]
    if x < 0 or y < 0 or x+w > mask.width or y+h > mask.height:
        raise ValueError(f"Offscreen {box['containerName']}")
    return mask.crop((x+4, y+4, x+w-4, y+h-4))


def check_frame(name, page, mask, previous):
    focus = interior(mask, content_box(name, page))
    if sum(focus.histogram()[20:]) < 40:
        raise ValueError(f"{name}: content area is blank")
    if name.startswith("13"):
        # Inspect the actual rendered fill in both circles. A blinking cursor
        # elsewhere in the card cannot satisfy the animation assertion.
        left, right = [sum(focus.crop((x, 36, x+18, 57)).histogram()[20:]) for x in (6, 31)]
        filled, hollow = (right, left) if name.startswith("13b") else (left, right)
        if hollow < 10 or filled < hollow * 2:
            raise ValueError(f"{name}: wrong dot brightness {left}, {right}")
    if name in CURSOR or name in CARDS:
        body = check_image(name, page, mask)
        if body is not None:
            focus = body
    if name in ("11_navigation_active", "09_reminders_split"):
        images = {tile["containerName"]: tile for tile in page["imageObjects"]}
        for key in (("nav-map", "nav-turn") if name.startswith("11") else ("rem-card",)):
            tile = images[key]
            if not tile.get("bmp4Base64") or sum(interior(mask, tile).histogram()[20:]) < 40:
                raise ValueError(f"{name}: missing image {key}")
    if name in (*CARDS[1:3], "13b_joat_thinking_tick", "13c_joat_thinking_return", "11c2_nav_repair_cursor_moved", "14_joat_reply_over_home",
                "14c_previous_answer", "14d_latest_answer", "16_joat_long_scroll_down_1", "19b_messages_stage1_partial",
                "19c_messages_stage1_reopened_after_cancel", "27_terminal_working", "28_terminal_approval"):
        if previous.size == focus.size and not ImageChops.difference(previous, focus).getbbox():
            raise ValueError(f"{name}: expected the rendered content to change")
    return focus


def run_pair(folder, out):
    root = stage_adapter(folder)
    web = ThreadingHTTPServer(("127.0.0.1", 0), partial(FrameServer, directory=str(root)))
    web.changed = threading.Condition()
    web.index = -1
    web.root = root
    threading.Thread(target=web.serve_forever, daemon=True).start()
    display = None
    ios = subprocess.Popen([sys.executable, str(HERE/"verify_enterprise_page_traffic.py"), "--out-dir", str(out)],
                           env=dict(os.environ, JOAT_EVEN_PAIR_DIR=str(folder)), start_new_session=True)
    seq, previous, events, names = 0, None, [], []
    deadline = time.monotonic()+420
    try:
        while ios.poll() is None:
            path = folder / f"{seq+1}.request"
            if not path.exists():
                if time.monotonic() > deadline:
                    raise TimeoutError("Native harness stopped responding")
                time.sleep(.015 if seq else .2)
                continue
            seq += 1
            data = json.loads(path.read_bytes())
            if display is None:
                display = Display(web)
            label = data.get("checkpoint")
            if label:
                print(f"Even display {label}", flush=True)
                display.paint(data["page"], True)
                mask = display.screenshot()
                black = Image.new("L", mask.size)
                Image.merge("RGB", (black, mask, black)).save(out/"screens"/(label+".png"))
                previous = check_frame(label, data["page"], mask, previous)
                names.append(label)
                reply = "painted"
            elif "gesture" in data:
                display.paint(data["page"], "target" in data)
                reply = display.gesture(data["gesture"], data.get("target"))
                print("Even → iPhone", reply, flush=True)
                events.append({"after": names[-1], "callback": reply.partition(":")[0], "result": reply})
            else:
                raise ValueError("Expected a native frame or simulator gesture")
            tmp = folder/"reply.tmp"
            tmp.write_text(reply)
            tmp.replace(folder/f"{seq}.reply")
            deadline = time.monotonic()+60
        if ios.returncode:
            raise RuntimeError(f"Native harness exited {ios.returncode}")
        trace = json.loads((out/"enterprise_live_seam_trace.json").read_bytes())
        if names != list(EXPECTED) or names != [c["name"] for c in trace["checkpoints"]] or len(set(names)) != len(names):
            raise ValueError("Native and rendered checkpoint sequences diverged")
        actions = [e["payload"] for e in trace["uplinks"] if e["kind"] == "terminal.action"
                   and e["payload"].get("action") in ("approve_terminal", "deny_terminal")]
        if len(actions) != 1 or any(actions[0].get(k) != v for k, v in {
            "action": "approve_terminal", "approvalId": "test-approval",
            "laneKey": "claude", "openingSelectionId": "test-selection"
        }.items()):
            raise ValueError("Terminal tap did not resolve exactly the displayed test approval")
        finish = [e["payload"] for e in trace["uplinks"] if e["kind"] == "navigation.action"
                  and e["payload"].get("action") == "finish"]
        if len(finish) != 1 or finish[0].get("sessionId") != "nav-seam-1" or finish[0].get("generation") != 7:
            raise ValueError("Arrival tap did not end exactly the displayed route")
        (out/"input-events.json").write_text(json.dumps(events, indent=2))
        speech = [e["payload"].get("event", {}).get("selectedName") for e in trace["uplinks"]
                  if e["kind"] == "input"]
        if [x for x in speech if x in ("ptt_start", "ptt_end", "ptt_cancel")] != ["ptt_start", "ptt_end"]:
            raise ValueError("Hold did not start and finish exactly one speech turn")
        if not set(ACTIONS).issubset(e.get("callback") for e in events):
            raise ValueError("Missing gesture coverage")
        print(f"PAIRED DISPLAY PASSED: {len(names)} screens, {len(events)} simulator callbacks")
    finally:
        if ios.poll() is None:
            try:
                os.killpg(ios.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            ios.wait(timeout=5)
        if display:
            display.close()
        web.shutdown()
        web.server_close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out-dir", required=True, type=Path)
    out = parser.parse_args().out_dir.resolve()
    (out/"screens").mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory() as tmp:
        run_pair(Path(tmp), out)
