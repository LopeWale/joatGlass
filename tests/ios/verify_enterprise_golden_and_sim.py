#!/usr/bin/env python3
"""
Full Golden + Pretext + Live-Seam EnterpriseGlassesLink -> evenhub-simulator Verification Suite.

1. Compiles and runs `tests/ios/run_enterprise_live_seam.swift` against the REAL
   `EnterpriseG2SessionManager` + `EnterpriseGlassesLink` + `GlassWorkspacePresenter` +
   `G2CommandScheduler` sources to capture a mocked command trace.
2. Runs `tests/ios/hub_plugin_golden.mjs --verify-trace` to enforce:
   - Real `@evenrealities/pretext` parity vs Swift `G2FirmwareText` (100+ probes)
   - Zero LVGL wrap overflow / scrollbars on EVERY emitted wire command (using real pretext)
   - Layout regression comparisons using legacy screen fixtures
   - Zero illegal bounding-box overlaps, zero updateImage on Home swipe, zero notification bleed,
     idempotency, scroll-clamp behavior, and overlay state restoration
3. Replays each rendered checkpoint's `EnterpriseGlassesLink` page + BMP4 tiles inside REAL
   `evenhub-simulator`, captures every 576x288 optical PNG, and runs non-vacuous automated
   pixel checks (LVGL scrollbar bar detector, spine integrity, Home 5-tab cursor/pane optical
   verification, and overlay dimming/underlay pixel checks). This is a visual proxy only.
   It cannot validate native SDK behavior, radio timing or actual lens output.

Usage:
  NO_PROXY="127.0.0.1,localhost" no_proxy="127.0.0.1,localhost" \
    /Users/joatakinwale/Developer/joatGlass/.venv/bin/python3 \
    tests/ios/verify_enterprise_golden_and_sim.py [--out-dir <dir>] [--skip-sim]
"""

from __future__ import annotations

import argparse
import base64
import io
import json
import os
import signal
from pathlib import Path
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time
import urllib.request

from PIL import Image, ImageDraw

ROOT = Path(__file__).resolve().parents[2]
SIM_BIN = Path("/Users/joatakinwale/.local/bin/evenhub-simulator")
SIM_PORT = 9997
PLUGIN_PORT = 5297


# The next direction moved from the third direction row to under the map, and the map moved up.
REDESIGNED_AREAS = {
    "11_navigation_active": ((288, 36, 576, 250), (80, 93, 284, 124)),
    "12_notif_over_navigation": ((288, 36, 576, 250), (80, 93, 284, 124)),
    # Agent Terminal shows each status once; the transcript rows still match.
    "27c_terminal_compact_ready": ((0, 0, 576, 61), (0, 256, 576, 288)),
    "27_terminal_working": ((0, 0, 576, 61), (0, 125, 576, 288)),
    "28_terminal_approval": ((0, 0, 576, 149), (0, 256, 576, 288)),
    "28b_terminal_inline_prompt": ((0, 0, 576, 149), (0, 256, 576, 288)),
}


def decode_bmp4_to_png_b64(bmp4_b64: str) -> str:
    raw = base64.b64decode(bmp4_b64)
    if len(raw) <= 118 or raw[0:2] != b"BM":
        raise ValueError(f"Invalid BMP4 payload (len={len(raw)})")
    width = struct.unpack_from("<i", raw, 18)[0]
    height = struct.unpack_from("<i", raw, 22)[0]
    abs_h = abs(height)
    top_down = height < 0
    row_stride = ((width + 1) // 2 + 3) & ~3
    rgba = bytearray(width * abs_h * 4)
    for y in range(abs_h):
        file_row = y if top_down else (abs_h - 1 - y)
        row_off = 118 + file_row * row_stride
        for x in range(width):
            b = raw[row_off + (x >> 1)]
            lvl = (b >> 4) & 0x0F if (x & 1) == 0 else (b & 0x0F)
            v = lvl * 17
            idx = (y * width + x) * 4
            rgba[idx] = 0
            rgba[idx + 1] = v
            rgba[idx + 2] = lvl * 8
            rgba[idx + 3] = 255
    img = Image.frombytes("RGBA", (width, abs_h), bytes(rgba))
    buf = io.BytesIO()
    img.save(buf, format="PNG")
    return base64.b64encode(buf.getvalue()).decode("ascii")


INDEX_HTML = """<!doctype html>
<html>
  <head><meta charset="utf-8" /><title>Enterprise Live-Seam Simulator Replay</title></head>
  <body><div id="status">Booting live-seam replay...</div><script type="module" src="/src/main.ts"></script></body>
</html>
"""

MAIN_TS = """import {
  waitForEvenAppBridge,
  CreateStartUpPageContainer,
  RebuildPageContainer,
  TextContainerProperty,
  ListContainerProperty,
  ListItemContainerProperty,
  ImageContainerProperty,
  ImageRawDataUpdate,
  MenuContainerProperty,
  MenuItemProperty,
} from '@evenrealities/even_hub_sdk';

function toTextContainers(arr: any[]) {
  return (arr || []).map((t) => new TextContainerProperty({
    containerID: t.containerId,
    containerName: t.containerName,
    xPosition: t.xPosition,
    yPosition: t.yPosition,
    width: t.width,
    height: t.height,
    borderWidth: t.borderWidth ?? 0,
    borderColor: t.borderColor ?? 0,
    borderRadius: t.borderRadius ?? 0,
    paddingLength: t.paddingLength ?? 0,
    content: t.content ?? '',
    isEventCapture: t.isEventCapture ? 1 : 0,
    ...(t.textColor !== undefined ? { textColor: t.textColor } : {}),
    ...(t.zOrderIndex !== undefined ? { zOrderIndex: t.zOrderIndex } : {}),
  }));
}

function toListContainers(arr: any[]) {
  return (arr || []).map((l) => {
    const names = l.itemContainer?.itemNames ?? [];
    return new ListContainerProperty({
      containerID: l.containerId,
      containerName: l.containerName,
      xPosition: l.xPosition,
      yPosition: l.yPosition,
      width: l.width,
      height: l.height,
      borderWidth: l.borderWidth ?? 0,
      borderColor: l.borderColor ?? 0,
      borderRadius: l.borderRadius ?? 0,
      paddingLength: l.paddingLength ?? 0,
      isEventCapture: l.isEventCapture ? 1 : 0,
      ...(l.zOrderIndex !== undefined ? { zOrderIndex: l.zOrderIndex } : {}),
      itemContainer: new ListItemContainerProperty({
        itemCount: names.length,
        itemName: names,
        itemWidth: l.itemContainer?.itemWidth ?? 0,
        isItemSelectBorderEn: l.itemContainer?.isItemSelectBorderEnabled ? 1 : 0,
      }),
    });
  });
}

function toImageContainers(arr: any[]) {
  return (arr || []).map((i) => new ImageContainerProperty({
    containerID: i.containerId,
    containerName: i.containerName,
    xPosition: i.xPosition,
    yPosition: i.yPosition,
    width: i.width,
    height: i.height,
    ...(i.zOrderIndex !== undefined ? { zOrderIndex: i.zOrderIndex } : {}),
  }));
}

function decodeB64(b64: string): Uint8Array {
  const bin = atob(b64);
  const bytes = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
  return bytes;
}

async function boot() {
  const res = await fetch('/checkpoints.json');
  const checkpoints = await res.json();
  const bridge = await waitForEvenAppBridge();
  let created = false;
  let currentIdx = -1;
  let busy = false;

  async function renderCheckpoint(idx: number) {
    if (busy || idx < 0 || idx >= checkpoints.length) return;
    busy = true;
    try {
      currentIdx = idx;
      const entry = checkpoints[idx];
      const p = entry.page;
      const textObject = toTextContainers(p.textObjects);
      const listObject = toListContainers(p.listObjects);
      const imageObject = toImageContainers(p.imageObjects);
      const rawMenuItems = p.menu?.items ?? [];
      const menuObject = rawMenuItems.length > 0
        ? new MenuContainerProperty({
            menuItems: rawMenuItems.map((m: any) => new MenuItemProperty({
              itemID: m.itemId,
              itemName: m.itemName,
            })),
          })
        : undefined;
      const total = textObject.length + listObject.length + imageObject.length;
      const tStart = performance.now();
      let ok: any;
      if (!created) {
        ok = await bridge.createStartUpPageContainer(new CreateStartUpPageContainer({
          containerTotalNum: total, textObject, listObject, imageObject,
          ...(menuObject ? { menuObject } : {}),
        }));
        created = true;
      } else {
        ok = await bridge.rebuildPageContainer(new RebuildPageContainer({
          containerTotalNum: total, textObject, listObject, imageObject,
          ...(menuObject ? { menuObject } : {}),
        }));
      }
      const tPage = performance.now();
      let imgCount = 0;
      for (const img of p.imageObjects || []) {
        if (img.pngBase64) {
          imgCount += 1;
          const bytes = decodeB64(img.pngBase64);
          await bridge.updateImageRawData(new ImageRawDataUpdate({
            containerID: img.containerId,
            containerName: img.containerName,
            imageData: Array.from(bytes),
          }));
        }
      }
      const tEnd = performance.now();
      const pageMs = Math.round((tPage - tStart) * 10) / 10;
      const imgMs = Math.round((tEnd - tPage) * 10) / 10;
      const totalMs = Math.round((tEnd - tStart) * 10) / 10;
      console.log(`[seam-rendered:${idx}:${entry.name}:ok=${JSON.stringify(ok)}:pageMs=${pageMs}:imgMs=${imgMs}:totalMs=${totalMs}:imgs=${imgCount}]`);
    } finally {
      busy = false;
    }
  }

  bridge.onEvenHubEvent((_ev) => {
    void renderCheckpoint(currentIdx + 1);
  });

  await renderCheckpoint(0);
}

void boot();
"""


def stop_process_group(proc: subprocess.Popen) -> None:
    """Stop a child started with start_new_session=True, including what it spawned.

    `evenhub-simulator` is a wrapper: ending only the wrapper left its native window
    holding SIM_PORT, so the next run photographed the previous run's window.
    """
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(proc.pid, sig)
        except ProcessLookupError:
            break
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            continue
        time.sleep(0.5)


def require_free_port(port: int) -> None:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        if s.connect_ex(("127.0.0.1", port)) == 0:
            raise RuntimeError(f"Port {port} is already in use; stop the old test simulator first")


def wait_port(port: int, timeout_s: float = 20.0) -> None:
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            if s.connect_ex(("127.0.0.1", port)) == 0:
                return
        time.sleep(0.1)
    raise RuntimeError(f"Port {port} did not open in time")


def http_json(url: str, body: dict | None = None) -> dict:
    data = json.dumps(body).encode("utf-8") if body is not None else None
    headers = {"Content-Type": "application/json"} if data is not None else {}
    req = urllib.request.Request(url, data=data, headers=headers, method="POST" if data else "GET")
    with urllib.request.urlopen(req, timeout=5.0) as resp:
        return json.loads(resp.read().decode("utf-8"))


def wait_console_marker(port: int, marker: str, timeout_s: float = 15.0) -> str:
    deadline = time.monotonic() + timeout_s
    last = ""
    while time.monotonic() < deadline:
        try:
            last = urllib.request.urlopen(
                f"http://127.0.0.1:{port}/api/console", timeout=3.0
            ).read().decode("utf-8", errors="replace")
            if marker in last:
                return last
        except Exception:
            pass
        time.sleep(0.15)
    raise RuntimeError(f"Timed out waiting for simulator console marker '{marker}'. Tail: {last[-400:]}")


def fetch_glasses_screenshot(port: int, timeout_s: float = 15.0) -> bytes:
    deadline = time.monotonic() + timeout_s
    last_err: Exception | None = None
    while time.monotonic() < deadline:
        try:
            return urllib.request.urlopen(
                f"http://127.0.0.1:{port}/api/screenshot/glasses", timeout=3.0
            ).read()
        except Exception as exc:
            last_err = exc
            time.sleep(0.2)
    raise RuntimeError(f"Failed /api/screenshot/glasses: {last_err}")


def count_lit(alpha_img: Image.Image, box: tuple[int, int, int, int], thresh: int = 20) -> int:
    x0, y0, x1, y1 = box
    x0 = max(0, min(alpha_img.width, x0))
    y0 = max(0, min(alpha_img.height, y0))
    x1 = max(x0, min(alpha_img.width, x1))
    y1 = max(y0, min(alpha_img.height, y1))
    if x1 <= x0 or y1 <= y0:
        return 0
    crop = alpha_img.crop((x0, y0, x1, y1))
    return sum(1 for v in crop.getdata() if v > thresh)


def detect_lvgl_scrollbar(alpha_img: Image.Image, container: dict) -> tuple[bool, str]:
    """
    Detect an LVGL vertical scrollbar inside the right inner margin of a non-scrolling text container.
    LVGL draws a narrow (2-5px wide) solid vertical bar on the right edge (within 6px of right inner border)
    when text wraps past container height.
    """
    x = int(container.get("xPosition", 0))
    y = int(container.get("yPosition", 0))
    w = int(container.get("width", 0))
    h = int(container.get("height", 0))
    bw = int(container.get("borderWidth", 0))
    if w < 24 or h < 24:
        return False, ""

    # Search inner right strip (excluding outer border itself)
    right_inner = x + w - bw - 1
    y_start = max(0, y + bw + 3)
    y_end = min(alpha_img.height, y + h - bw - 3)
    if y_end - y_start < 16:
        return False, ""

    px = alpha_img.load()
    # Scan columns 1..6 px inside right edge for a vertical continuous run >= max(16, int(0.45 * inner_h))
    min_run = max(16, int((y_end - y_start) * 0.45))
    for dx in range(1, 7):
        col_x = right_inner - dx
        if col_x < x + bw + 2 or col_x >= alpha_img.width:
            continue
        run = 0
        max_run = 0
        for yy in range(y_start, y_end):
            # Scrollbar thumb is lit while a pixel 5px left of it is empty (distinguishes from full-width horizontal lines or text)
            if px[col_x, yy] > 40:
                run += 1
                if run > max_run:
                    max_run = run
            else:
                run = 0
        if max_run >= min_run:
            # Verify it is narrow (not a wide filled block) by checking col_x - 6 is mostly dark along that span
            left_check_x = max(x + bw + 1, col_x - 6)
            left_lit = sum(1 for yy in range(y_start, y_end) if px[left_check_x, yy] > 40)
            if left_lit < max_run * 0.5:
                return True, f"vertical lit run={max_run}px at x={col_x} (left_lit={left_lit})"
    return False, ""


def audit_optical_screenshots(checkpoints: list[dict], png_map: dict[str, Image.Image]) -> tuple[list[str], dict[str, int]]:
    failures: list[str] = []
    counts = {
        "opticalScreensChecked": 0,
        "spinePixelChecks": 0,
        "liveHeaderPixelChecks": 0,
        "scrollbarPixelChecks": 0,
        "overlayPixelChecks": 0,
        "homeOpticalChecks": 0,
    }

    home_pane_crops: dict[str, bytes] = {}
    home_tab_rows = {
        "01_home_notifications": 0,
        "02_home_reminders": 1,
        "03_home_news": 2,
        "04_home_pomodoro": 3,
        "05_home_quicknotes": 4,
    }

    for cp in checkpoints:
        name = cp["name"]
        alpha = png_map.get(name)
        if alpha is None:
            continue
        counts["opticalScreensChecked"] += 1
        page = cp["page"]
        texts = page.get("textObjects", [])
        images = page.get("imageObjects", [])

        # 1. Spine header presence in y: 0..24 on both left & right halves
        has_hdr = any(im.get("containerName") == "hdr-left" for im in images)
        if has_hdr:
            counts["spinePixelChecks"] += 1
            lit_l = count_lit(alpha, (0, 0, 288, 24))
            lit_r = count_lit(alpha, (288, 0, 576, 24))
            if lit_l < 40 or lit_r < 15:
                failures.append(f"[OPTICAL:{name}] Header spine blank/missing: left={lit_l}px, right={lit_r}px")
            # Test each distinct native header region. A lit clock alone could mask
            # a missing title, and activity text could mask a missing mic icon.
            fields = {t.get("containerName"): t for t in texts}
            if name in home_tab_rows or "hdr-clock" in fields:
                counts["liveHeaderPixelChecks"] += 1
                if not {"hdr-clock", "hdr-activity"}.issubset(fields):
                    failures.append(f"[OPTICAL:{name}] Incomplete live header")
                for label, bounds in [
                    ("clock", (24, 0, 88, 27)),
                    ("title", (88, 0, 288, 24)),
                    ("mic", (480, 0, 504, 24)),
                ]:
                    if count_lit(alpha, bounds) == 0:
                        failures.append(f"[OPTICAL:{name}] Missing {label} in live header")
                activity = fields.get("hdr-activity", {}).get("content", "").strip()
                if activity and not count_lit(alpha, (296, 0, 476, 27)):
                    failures.append(f"[OPTICAL:{name}] Activity text missing")

        # 2. LVGL scrollbar bar detector on every non-scrolling text container
        has_nav_pod = any(t.get("containerName") == "nav-pod" for t in texts)
        has_confirm_ctx = any(t.get("containerName") == "context" for t in texts)
        for t in texts:
            cname = t.get("containerName", "")
            if cname in ("rule", "note-frame", "conversation", "tk-frame", "tp-frame", "nav-pod", "terminal-card"):
                continue
            if cname == "main" and not has_nav_pod and not has_confirm_ctx:
                continue  # reader/QuickNotes main may legitimately scroll
            counts["scrollbarPixelChecks"] += 1
            found, detail = detect_lvgl_scrollbar(alpha, t)
            if found:
                failures.append(f"[OPTICAL:{name}] LVGL SCROLLBAR DETECTED in '{cname}': {detail}")

        # 3. Home 5-tab optical cursor row & right-pane distinctness
        if name in home_tab_rows:
            row = home_tab_rows[name]
            counts["homeOpticalChecks"] += 1
            # Verify '>' cursor sits in the exact 27px row inside tab-cursor (x: 0..18, y: 118 + row*27)
            row_counts = []
            for r in range(5):
                ry0 = 118 + r * 27
                row_counts.append(count_lit(alpha, (0, ry0, 18, ry0 + 27)))
            best_row = max(range(5), key=lambda r: row_counts[r])
            if best_row != row or row_counts[row] < 10:
                failures.append(f"[OPTICAL:{name}] tab-cursor expected row {row}, lit per row={row_counts}")
            home_pane_crops[name] = alpha.crop((158, 31, 576, 251)).tobytes()

        # 4. Overlay isolation & underlay presence
        note_frame = next((t for t in texts if t.get("containerName") == "note-frame"), None)
        if note_frame is not None:
            counts["overlayPixelChecks"] += 1
            card_top = int(note_frame["yPosition"])
            card_bot = card_top + int(note_frame["height"])
            interior_lit = count_lit(alpha, (52, card_top + 6, 524, card_bot - 6))
            under_lit = count_lit(alpha, (0, card_bot + 6, 576, 288))
            if interior_lit < 100:
                failures.append(f"[OPTICAL:{name}] NotificationCard interior nearly blank ({interior_lit}px)")
            if under_lit < 30:
                failures.append(f"[OPTICAL:{name}] NotificationCard missing dimmed underlay below y={card_bot + 6} ({under_lit}px)")

        conv_frame = next((t for t in texts if t.get("containerName") == "conversation"), None)
        if conv_frame is not None:
            counts["overlayPixelChecks"] += 1
            card_top = int(conv_frame["yPosition"])
            card_bot = card_top + int(conv_frame["height"])
            interior_lit = count_lit(alpha, (48, card_top + 6, 524, card_bot - 6))
            above_lit = count_lit(alpha, (0, 26, 576, max(27, card_top - 6)))
            if interior_lit < 80:
                failures.append(f"[OPTICAL:{name}] AssistantConversation interior nearly blank ({interior_lit}px)")
            if card_top > 60 and above_lit < 30:
                failures.append(f"[OPTICAL:{name}] AssistantConversation missing cut underlay above y={card_top - 6} ({above_lit}px)")

    # Pairwise distinctness of all 5 Home tabs' rendered right panes
    tab_names = list(home_pane_crops.keys())
    for i in range(len(tab_names)):
        for j in range(i + 1, len(tab_names)):
            counts["homeOpticalChecks"] += 1
            a_bytes = home_pane_crops[tab_names[i]]
            b_bytes = home_pane_crops[tab_names[j]]
            diff_px = sum(1 for x, y in zip(a_bytes, b_bytes) if abs(x - y) > 25)
            if diff_px < 100:
                failures.append(
                    f"[OPTICAL:HOME] Right pane of '{tab_names[i]}' and '{tab_names[j]}' are nearly identical ({diff_px} differing px)"
                )

    return failures, counts


def run_simulator_replay(
    trace: dict,
    out_dir: Path,
    hub_pages: dict | None = None,
    copy_to_dir: Path | None = None,
) -> tuple[list[str], dict[str, int]]:
    # Render EVERY visually distinct checkpoint (skip pure idempotency duplicate no-op)
    render_cps = [cp for cp in trace["checkpoints"] if cp["name"] != "06_home_idempotency"]
    # Decode BMP4 base64 tiles into PNG base64 for evenhub-simulator
    sim_payload = []
    for cp in render_cps:
        page_copy = json.loads(json.dumps(cp["page"]))
        for img_obj in page_copy.get("imageObjects", []):
            bmp_b64 = img_obj.pop("bmp4Base64", None)
            if bmp_b64:
                img_obj["pngBase64"] = decode_bmp4_to_png_b64(bmp_b64)
        sim_payload.append({"name": cp["name"], "kind": "enterprise", "page": page_copy})

    # Append canonical apps/hub-plugin reference pages for side-by-side optical rendering!
    hub_keys: list[str] = []
    for name, ref_page in (hub_pages or {}).items():
        page_copy = json.loads(json.dumps(ref_page))
        for img_obj in page_copy.get("imageObjects", []):
            bmp_b64 = img_obj.pop("bmp4Base64", None)
            if bmp_b64:
                img_obj["pngBase64"] = decode_bmp4_to_png_b64(bmp_b64)
        hub_keys.append(name)
        sim_payload.append({"name": f"hubref_{name}", "baseName": name, "kind": "hubref", "page": page_copy})

    out_dir.mkdir(parents=True, exist_ok=True)
    if copy_to_dir:
        copy_to_dir.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory(prefix="joat_live_seam_sim_") as tmp:
        tmp_path = Path(tmp)
        plugin_dir = tmp_path / "plugin"
        (plugin_dir / "src").mkdir(parents=True)
        (plugin_dir / "public").mkdir(parents=True)
        (plugin_dir / "public/checkpoints.json").write_text(json.dumps(sim_payload), encoding="utf-8")
        (plugin_dir / "index.html").write_text(INDEX_HTML, encoding="utf-8")
        (plugin_dir / "src/main.ts").write_text(MAIN_TS, encoding="utf-8")
        (plugin_dir / "tsconfig.json").write_text(
            json.dumps({"compilerOptions": {"target": "ES2020", "module": "ESNext", "moduleResolution": "bundler"}}),
            encoding="utf-8",
        )
        shutil.copy2(ROOT / "apps/hub-plugin/app.json", plugin_dir / "app.json")
        shutil.copy2(ROOT / "apps/hub-plugin/package.json", plugin_dir / "package.json")
        (plugin_dir / "vite.config.ts").write_text(
            "export default { server: { fs: { strict: false } }, resolve: { preserveSymlinks: true } };\n",
            encoding="utf-8",
        )
        nm_dir = ROOT / "apps/hub-plugin/node_modules"
        if not (nm_dir / ".bin/vite").exists():
            nm_dir = ROOT.parent / "apps/hub-plugin/node_modules"
        os.symlink(nm_dir, plugin_dir / "node_modules", target_is_directory=True)

        require_free_port(PLUGIN_PORT)
        require_free_port(SIM_PORT)
        vite_proc = subprocess.Popen(
            [str(nm_dir / ".bin/vite"), "--host", "127.0.0.1", "--port", str(PLUGIN_PORT), "--strictPort"],
            cwd=plugin_dir,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            start_new_session=True,
        )
        sim_proc = None
        png_map: dict[str, Image.Image] = {}
        ent_optical_map: dict[str, Image.Image] = {}
        hub_optical_map: dict[str, Image.Image] = {}
        ent_alpha_map: dict[str, Image.Image] = {}
        hub_alpha_map: dict[str, Image.Image] = {}
        rebuild_failures: list[str] = []
        try:
            wait_port(PLUGIN_PORT, 20.0)
            sim_proc = subprocess.Popen(
                [str(SIM_BIN), "--no-aid", "--automation-port", str(SIM_PORT), f"http://127.0.0.1:{PLUGIN_PORT}/"],
                cwd=plugin_dir,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                start_new_session=True,
            )
            wait_port(SIM_PORT, 20.0)

            sim_timings: dict[str, dict] = {}
            for idx, entry in enumerate(sim_payload):
                name = entry["name"]
                t_trigger = time.monotonic()
                if idx > 0:
                    http_json(f"http://127.0.0.1:{SIM_PORT}/api/input", {"action": "click"})
                marker_prefix = f"[seam-rendered:{idx}:{name}:"
                console_text = wait_console_marker(SIM_PORT, marker_prefix, timeout_s=35.0 if idx == 0 else 15.0)
                host_wait_ms = round((time.monotonic() - t_trigger) * 1000.0, 1)
                ok_token = ""
                sim_page_ms = 0.0
                sim_img_ms = 0.0
                sim_total_ms = 0.0
                for line in reversed(console_text.splitlines()):
                    if marker_prefix in line:
                        tail = line.split(marker_prefix, 1)[-1].split("]", 1)[0]
                        fields = {}
                        for part in tail.split(":"):
                            if "=" in part:
                                k, v = part.split("=", 1)
                                fields[k.strip()] = v.strip()
                        ok_token = fields.get("ok", "")
                        sim_page_ms = float(fields.get("pageMs", 0.0))
                        sim_img_ms = float(fields.get("imgMs", 0.0))
                        sim_total_ms = float(fields.get("totalMs", 0.0))
                        break
                if ok_token not in ("0", "true"):
                    rebuild_failures.append(f"[SIM:{name}] page rebuild rejected by evenhub-simulator (ok={ok_token})")
                time.sleep(0.25)

                raw_png = fetch_glasses_screenshot(SIM_PORT, timeout_s=15.0)
                rgba_img = Image.open(io.BytesIO(raw_png)).convert("RGBA")
                alpha = rgba_img.getchannel("A")
                zeros = Image.new("L", rgba_img.size, 0)
                optical = Image.merge("RGB", (zeros, alpha, zeros))

                if entry["kind"] == "enterprise":
                    sim_timings[name] = {
                        "simPageMs": sim_page_ms,
                        "simImgMs": sim_img_ms,
                        "simTotalMs": sim_total_ms,
                        "hostWaitMs": host_wait_ms,
                    }
                    save_path = out_dir / f"seam_{name}.png"
                    optical.save(save_path)
                    if copy_to_dir:
                        optical.save(copy_to_dir / f"seam_{name}.png")
                    png_map[name] = alpha
                    ent_alpha_map[name] = alpha
                    ent_optical_map[name] = optical
                    lit = count_lit(alpha, (0, 0, alpha.width, alpha.height))
                    print(f"  [SIM {idx + 1:02d}/{len(sim_payload):02d}] {name}: sim={sim_total_ms:.1f}ms (page={sim_page_ms:.1f} img={sim_img_ms:.1f}) lit={lit} ok={ok_token} -> {save_path.name}", flush=True)
                else:
                    base_name = entry["baseName"]
                    hub_alpha_map[base_name] = alpha
                    hub_optical_map[base_name] = optical
                    lit = count_lit(alpha, (0, 0, alpha.width, alpha.height))
                    print(f"  [HUB {idx + 1:02d}/{len(sim_payload):02d}] {base_name}: sim={sim_total_ms:.1f}ms lit={lit} ok={ok_token}", flush=True)
        finally:
            if sim_proc is not None:
                stop_process_group(sim_proc)
            stop_process_group(vite_proc)

    # Stitch crisp side-by-side comparison PNGs (LEFT = apps/hub-plugin | RIGHT = Enterprise BLE)
    compare_dir = out_dir / "side_by_side"
    compare_dir.mkdir(parents=True, exist_ok=True)
    for base_name in hub_keys:
        hub_img = hub_optical_map.get(base_name)
        ent_img = ent_optical_map.get(base_name)
        if hub_img is None or ent_img is None:
            continue
        hub_alpha, ent_alpha = hub_alpha_map[base_name].copy(), ent_alpha_map[base_name].copy()
        # Areas redesigned on purpose: their position and text are checked in hub_plugin_golden.mjs.
        for box in REDESIGNED_AREAS.get(base_name, ()):
            hub_alpha.paste(0, box)
            ent_alpha.paste(0, box)
        hub_a = hub_alpha.tobytes()
        ent_a = ent_alpha.tobytes()
        diff_px = sum(1 for x, y in zip(hub_a, ent_a) if abs(x - y) > 25)
        print(f"  [PARITY] {base_name}: diffPx={diff_px}", flush=True)
        w, h = hub_img.size
        header_h = 28
        gap = 8
        canvas = Image.new("RGB", (w * 2 + gap, h + header_h), (8, 12, 8))
        draw = ImageDraw.Draw(canvas)
        draw.text((8, 7), f"LAYOUT REFERENCE · {base_name}", fill=(120, 255, 120))
        draw.text((w + gap + 8, 7), f"ENTERPRISE BLE · {base_name} (diffPx={diff_px})", fill=(120, 255, 120))
        draw.line([(w + gap // 2, 0), (w + gap // 2, h + header_h)], fill=(60, 140, 60), width=2)
        draw.line([(0, header_h - 1), (w * 2 + gap, header_h - 1)], fill=(40, 90, 40), width=1)
        canvas.paste(hub_img, (0, header_h))
        canvas.paste(ent_img, (w + gap, header_h))
        cmp_path = compare_dir / f"compare_{base_name}.png"
        canvas.save(cmp_path)
        if copy_to_dir:
            canvas.save(copy_to_dir / f"compare_{base_name}.png")
        if diff_px > 64:
            rebuild_failures.append(
                f"Side-by-side optical drift vs layout reference on '{base_name}': diffPx={diff_px} (> 64 px limit)"
            )
    if hub_keys:
        print(f"  [COMPARE] Wrote {len(hub_keys)} side-by-side hub-plugin vs Enterprise PNGs -> {compare_dir}", flush=True)

    opt_failures, opt_counts = audit_optical_screenshots(render_cps, png_map)
    opt_counts["simulatorRebuildChecks"] = len(sim_payload)
    opt_counts["sideBySideParityChecks"] = len(hub_keys)
    return rebuild_failures + opt_failures, opt_counts, sim_timings


def print_and_save_timing_report(trace: dict, sim_timings: dict[str, dict], out_path: Path) -> list[str]:
    print("\n=== REAL PROCESS + SIMULATOR vs SDK BLE TIMING REPORT (EvenDevicesSDK 0.1.0-beta.17) ===", flush=True)
    print("  SDK wire basis: G2BusinessWire.swift:37-65 (singleATT=182B @ MTU185 -> 174B/pkt, serial .withResponse),", flush=True)
    print("  G2EvenHubCommands.swift:217 (4096B image chunks), EvenDevicesG2SDK.swift:268 (3000ms chunk timeout),", flush=True)
    print("  G2EvenHubSession.swift:316,338-371 (single-flight lock + 5000ms native heartbeat insertion).", flush=True)
    hdr = (
        f"  {'Checkpoint':<34} {'CPUms':>6} {'Simms':>6} {'Cmds(R/T/I)':>11} {'ImgKB':>6} "
        f"{'ATT247':>6} {'Txt(I/A)ms':>11} {'Full247(I/A)ms':>15} {'Full185(I/A)ms':>15} {'MaxChkA':>7}"
    )
    print(hdr, flush=True)
    print("  " + "-" * (len(hdr) - 2), flush=True)
    rows = []
    timing_failures: list[str] = []
    # Checkpoints that intentionally perform two distinct setup steps (e.g. mount terminal + open inline prompt).
    multi_step_allowlist = {"28b_terminal_inline_prompt"}
    large_graphic_surfaces = {
        "07_notif_browse_1_of_3": 4200,
        "08_notif_browse_2_of_2": 4200,
        "09_reminders_split": 7400,
        "10_notif_over_reminders": 4200,
        "11_navigation_active": 7400,
        "12_notif_over_navigation": 4500,
        "28b_terminal_inline_prompt": 3600,
    }
    home_overview_surfaces = {
        "01_home_notifications", "02_home_reminders", "03_home_news",
        "04_home_pomodoro", "05_home_quicknotes",
        "17_home_restored_after_joat", "29_clean_final_home",
    }
    for cp in trace.get("checkpoints", []):
        name = cp["name"]
        t = cp.get("timing", {})
        st = sim_timings.get(name, {})
        cpu_ms = float(t.get("mainThreadCpuMs", 0.0))
        sim_ms = float(st.get("simTotalMs", 0.0))
        r_c = int(cp.get("deltaRebuildCommands", 0))
        t_c = int(cp.get("deltaTextCommands", 0))
        i_c = int(cp.get("deltaImageCommands", 0))
        wire_img_b = int(t.get("wireImageBytes", 0))
        img_kb = float(wire_img_b) / 1024.0
        att247 = int(t.get("attPacketsMtu247", 0))
        txt_i = int(t.get("bleTimeToTextIdle185Ms", 0))
        txt_a = int(t.get("bleTimeToTextAudio185Ms", 0))
        full247_i = int(t.get("bleTotalIdle247Ms", 0))
        full247_a = int(t.get("bleTotalAudio247Ms", 0))
        full_i = int(t.get("bleTotalIdle185Ms", 0))
        full_a = int(t.get("bleTotalAudio185Ms", 0))
        max_chk = int(t.get("maxImageChunkAudio185Ms", 0))
        lag_limit_247 = 4200 if name in home_overview_surfaces else large_graphic_surfaces.get(name, 3000)
        warn = " !>3s" if max_chk >= 3000 else (" !LAG" if full247_a >= lag_limit_247 else "")
        if r_c > 1 and name not in multi_step_allowlist:
            warn += " !2xREB"
            timing_failures.append(f"[{name}] emitted {r_c} rebuildPage/createPage commands for a single transition (expected <= 1)")
        if max_chk >= 3000:
            timing_failures.append(f"[{name}] max image chunk {max_chk}ms >= 3000ms EvenDevicesSDK chunk timeout")
        if full247_a >= lag_limit_247:
            timing_failures.append(f"[{name}] iOS MTU247 BLE airtime {full247_a}ms >= {lag_limit_247}ms (!LAG threshold)")
        if name in home_overview_surfaces:
            if wire_img_b > 15600:
                timing_failures.append(f"[{name}] Overview wireImageBytes {wire_img_b}B > 15600B budget (home-top must stay 0-byte firmware font!)")
            if full247_i >= 2600 or full247_a >= 4200:
                timing_failures.append(f"[{name}] Overview MTU247 BLE airtime idle={full247_i}ms audio={full247_a}ms exceeds <2600ms/<4200ms budget")
        print(
            f"  {name:<34} {cpu_ms:6.2f} {sim_ms:6.1f} {f'{r_c}/{t_c}/{i_c}':>11} {img_kb:6.1f} "
            f"{att247:6d} {f'{txt_i}/{txt_a}':>11} {f'{full247_i}/{full247_a}':>15} {f'{full_i}/{full_a}':>15} {max_chk:7d}{warn}",
            flush=True,
        )
        rows.append({"checkpoint": name, "timing": t, "simulator": st})
    out_path.write_text(json.dumps({"checkpoints": rows}, indent=2), encoding="utf-8")
    print(f"  Timing profile saved -> {out_path}", flush=True)
    return timing_failures


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--out-dir", type=Path, default=Path("/tmp/joat_enterprise_seam_verify"))
    parser.add_argument("--copy-artifacts", type=Path, default=None)
    parser.add_argument("--reuse-trace", type=Path, default=None)
    parser.add_argument("--skip-sim", action="store_true")
    args = parser.parse_args()

    args.out_dir.mkdir(parents=True, exist_ok=True)
    trace_path = args.reuse_trace if args.reuse_trace else (args.out_dir / "enterprise_live_seam_trace.json")
    golden_report_path = args.out_dir / "golden_audit_report.json"
    hub_pages_path = args.out_dir / "hub_plugin_reference_pages.json"

    env = os.environ.copy()
    env["DEVELOPER_DIR"] = "/Applications/Xcode.app/Contents/Developer"
    env["NO_PROXY"] = "127.0.0.1,localhost"
    env["no_proxy"] = "127.0.0.1,localhost"

    if args.reuse_trace is None:
        print("=== STEP 1: Running REAL EnterpriseGlassesLink Live-Seam Harness ===", flush=True)
        seam_proc = subprocess.run(
            ["xcrun", "swift", str(ROOT / "tests/ios/run_enterprise_live_seam.swift"), str(trace_path)],
            cwd=ROOT,
            env=env,
            capture_output=True,
            text=True,
        )
        if seam_proc.returncode != 0:
            sys.stderr.write(seam_proc.stdout[-4000:])
            sys.stderr.write(seam_proc.stderr[-4000:])
            sys.exit(seam_proc.returncode)
        print(f"  Live-seam trace captured cleanly -> {trace_path}", flush=True)

    print("\n=== STEP 2: Running Hub-Plugin Golden Contract + Real @evenrealities/pretext Audit ===", flush=True)
    golden_proc = subprocess.run(
        [
            "node",
            str(ROOT / "tests/ios/hub_plugin_golden.mjs"),
            "--verify-trace", str(trace_path),
            "--emit-hub-pages", str(hub_pages_path),
            "--out-report", str(golden_report_path),
        ],
        cwd=ROOT,
        env=env,
    )

    trace = json.loads(trace_path.read_text(encoding="utf-8"))
    hub_pages = json.loads(hub_pages_path.read_text(encoding="utf-8")) if hub_pages_path.exists() else {}
    optical_failures: list[str] = []
    optical_counts: dict[str, int] = {}
    sim_timings: dict[str, dict] = {}

    if not args.skip_sim:
        print("\n=== STEP 3: Replaying ALL Enterprise & Hub-Plugin Reference Screens in REAL evenhub-simulator ===", flush=True)
        optical_failures, optical_counts, sim_timings = run_simulator_replay(
            trace, args.out_dir / "screenshots", hub_pages=hub_pages, copy_to_dir=args.copy_artifacts
        )
        total_opt = sum(optical_counts.values())
        print(f"\nOPTICAL SIMULATOR AUDIT: {total_opt} pixel checks executed, {len(optical_failures)} failures", flush=True)
        for k, v in optical_counts.items():
            print(f"  - {k}: {v}")
        if optical_failures:
            print("\nOPTICAL FAILURES DETECTED:", file=sys.stderr)
            for f in optical_failures:
                print(f"  [OPTICAL FAIL] {f}", file=sys.stderr)

    timing_failures = print_and_save_timing_report(trace, sim_timings, args.out_dir / "timing_profile.json")
    if timing_failures:
        print("\nBLE TIMING / REBUILD BUDGET FAILURES DETECTED:", file=sys.stderr)
        for tf in timing_failures:
            print(f"  [TIMING FAIL] {tf}", file=sys.stderr)

    if golden_proc.returncode != 0 or optical_failures or timing_failures:
        sys.exit(1)
    print("\nALL GOLDEN + PRETEXT + LIVE-SEAM OPTICAL + BLE TIMING HARD GATES PASSED!", flush=True)


if __name__ == "__main__":
    main()
