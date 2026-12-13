#!/usr/bin/env python3
"""
Full Golden + Pretext + Live-Seam EnterpriseGlassesLink -> evenhub-simulator Verification Suite.

1. Compiles and runs `tests/ios/run_enterprise_live_seam.swift` against the REAL
   `EnterpriseG2SessionManager` + `EnterpriseGlassesLink` + `GlassWorkspacePresenter` +
   `G2CommandScheduler` sources to capture a 29-checkpoint wire trace.
2. Runs `tests/ios/hub_plugin_golden.mjs --verify-trace` to enforce:
   - Real `@evenrealities/pretext` parity vs Swift `G2FirmwareText` (100+ probes)
   - Zero LVGL wrap overflow / scrollbars on EVERY emitted wire command (using real pretext)
   - 1:1 Golden geometry diff against `apps/hub-plugin/src/` (Single Source of Truth)
   - Zero illegal bounding-box overlaps, zero updateImage on Home swipe, zero notification bleed,
     idempotency, scroll-clamp behavior, and overlay state restoration
3. Replays EVERY checkpoint's exact `EnterpriseGlassesLink` page + BMP4 tiles inside REAL
   `evenhub-simulator`, captures every 576x288 optical PNG, and runs non-vacuous automated
   pixel checks (LVGL scrollbar bar detector, spine integrity, Home 5-tab cursor/pane optical
   verification, and overlay dimming/underlay pixel checks).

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
      for (const img of p.imageObjects || []) {
        if (img.pngBase64) {
          const bytes = decodeB64(img.pngBase64);
          await bridge.updateImageRawData(new ImageRawDataUpdate({
            containerID: img.containerId,
            containerName: img.containerName,
            imageData: Array.from(bytes),
          }));
        }
      }
      console.log(`[seam-rendered:${idx}:${entry.name}:ok=${JSON.stringify(ok)}]`);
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

        vite_proc = subprocess.Popen(
            [str(nm_dir / ".bin/vite"), "--host", "127.0.0.1", "--port", str(PLUGIN_PORT), "--strictPort"],
            cwd=plugin_dir,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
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
            )
            wait_port(SIM_PORT, 20.0)

            for idx, entry in enumerate(sim_payload):
                name = entry["name"]
                if idx > 0:
                    http_json(f"http://127.0.0.1:{SIM_PORT}/api/input", {"action": "click"})
                marker_prefix = f"[seam-rendered:{idx}:{name}:"
                console_text = wait_console_marker(SIM_PORT, marker_prefix, timeout_s=15.0)
                ok_token = ""
                for line in reversed(console_text.splitlines()):
                    if marker_prefix in line:
                        ok_token = line.split("ok=", 1)[-1].split("]", 1)[0].strip()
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
                    save_path = out_dir / f"seam_{name}.png"
                    optical.save(save_path)
                    if copy_to_dir:
                        optical.save(copy_to_dir / f"seam_{name}.png")
                    png_map[name] = alpha
                    ent_alpha_map[name] = alpha
                    ent_optical_map[name] = optical
                    lit = count_lit(alpha, (0, 0, alpha.width, alpha.height))
                    print(f"  [SIM {idx + 1:02d}/{len(sim_payload):02d}] {name}: {optical.size} lit={lit} ok={ok_token} -> {save_path.name}", flush=True)
                else:
                    base_name = entry["baseName"]
                    hub_alpha_map[base_name] = alpha
                    hub_optical_map[base_name] = optical
                    lit = count_lit(alpha, (0, 0, alpha.width, alpha.height))
                    print(f"  [HUB {idx + 1:02d}/{len(sim_payload):02d}] {base_name}: {optical.size} lit={lit} ok={ok_token}", flush=True)
        finally:
            if sim_proc is not None:
                sim_proc.terminate()
                try:
                    sim_proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    sim_proc.kill()
            vite_proc.terminate()
            try:
                vite_proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                vite_proc.kill()

    # Stitch crisp side-by-side comparison PNGs (LEFT = apps/hub-plugin | RIGHT = Enterprise BLE)
    compare_dir = out_dir / "side_by_side"
    compare_dir.mkdir(parents=True, exist_ok=True)
    for base_name in hub_keys:
        hub_img = hub_optical_map.get(base_name)
        ent_img = ent_optical_map.get(base_name)
        if hub_img is None or ent_img is None:
            continue
        hub_a = hub_alpha_map[base_name].tobytes()
        ent_a = ent_alpha_map[base_name].tobytes()
        diff_px = sum(1 for x, y in zip(hub_a, ent_a) if abs(x - y) > 25)
        print(f"  [PARITY] {base_name}: diffPx={diff_px}", flush=True)
        w, h = hub_img.size
        header_h = 28
        gap = 8
        canvas = Image.new("RGB", (w * 2 + gap, h + header_h), (8, 12, 8))
        draw = ImageDraw.Draw(canvas)
        draw.text((8, 7), f"HUB-PLUGIN (AUTHORITATIVE) · {base_name}", fill=(120, 255, 120))
        draw.text((w + gap + 8, 7), f"ENTERPRISE BLE · {base_name} (diffPx={diff_px})", fill=(120, 255, 120))
        draw.line([(w + gap // 2, 0), (w + gap // 2, h + header_h)], fill=(60, 140, 60), width=2)
        draw.line([(0, header_h - 1), (w * 2 + gap, header_h - 1)], fill=(40, 90, 40), width=1)
        canvas.paste(hub_img, (0, header_h))
        canvas.paste(ent_img, (w + gap, header_h))
        cmp_path = compare_dir / f"compare_{base_name}.png"
        canvas.save(cmp_path)
        if copy_to_dir:
            canvas.save(copy_to_dir / f"compare_{base_name}.png")
    if hub_keys:
        print(f"  [COMPARE] Wrote {len(hub_keys)} side-by-side hub-plugin vs Enterprise PNGs -> {compare_dir}", flush=True)

    opt_failures, opt_counts = audit_optical_screenshots(render_cps, png_map)
    opt_counts["simulatorRebuildChecks"] = len(sim_payload)
    return rebuild_failures + opt_failures, opt_counts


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
        subprocess.run(
            ["xcrun", "swift", str(ROOT / "tests/ios/run_enterprise_live_seam.swift"), str(trace_path)],
            cwd=ROOT,
            env=env,
            check=True,
        )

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

    if not args.skip_sim:
        print("\n=== STEP 3: Replaying ALL Enterprise & Hub-Plugin Reference Screens in REAL evenhub-simulator ===", flush=True)
        optical_failures, optical_counts = run_simulator_replay(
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

    if golden_proc.returncode != 0 or optical_failures:
        sys.exit(1)
    print("\nALL GOLDEN + PRETEXT + LIVE-SEAM OPTICAL CHECKS PASSED!", flush=True)


if __name__ == "__main__":
    main()
