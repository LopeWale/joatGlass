#!/usr/bin/env python3
"""Checks what JOAT's Enterprise pages send to the glasses, with a simulated SDK.

Runs `tests/ios/run_enterprise_live_seam.swift`, which drives JOAT's real Enterprise session,
glasses link and page code through its list of screens, then fails when a screen change replaces
the page more than once or would take longer over Bluetooth than its budget. The times are
calculated from Even's Enterprise SDK packet sizes. They are not measured on real glasses.

Usage: python3 tests/ios/verify_enterprise_page_traffic.py [--out-dir <dir>]
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def print_and_save_timing_report(trace: dict, out_path: Path) -> list[str]:
    print("\n=== PAGE TRAFFIC AND BLUETOOTH TIMING (EvenDevicesSDK 0.1.0-beta.17) ===", flush=True)
    print("  SDK wire basis: G2BusinessWire.swift:37-65 (singleATT=182B @ MTU185 -> 174B/pkt, serial .withResponse),", flush=True)
    print("  G2EvenHubCommands.swift:217 (4096B image chunks), EvenDevicesG2SDK.swift:268 (3000ms chunk timeout),", flush=True)
    print("  G2EvenHubSession.swift:316,338-371 (single-flight lock + 5000ms native heartbeat insertion).", flush=True)
    hdr = (
        f"  {'Checkpoint':<34} {'CPUms':>6} {'Cmds(R/T/I)':>11} {'ImgKB':>6} "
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
        "08_notif_browse_2_of_3": 4200,
        "09_reminders_split": 7400,
        "10_notif_over_reminders": 4200,
        "11_navigation_active": 7400,
        "12_notif_over_navigation": 4500,
        "28b_terminal_inline_prompt": 3600,
    }
    home_overview_surfaces = {
        "01_home_notifications", "02_home_mail", "03_home_slack",
        "04_home_mail_back", "05_home_messages_back",
        "17_home_restored_after_joat", "29_clean_final_home",
    }
    for cp in trace.get("checkpoints", []):
        name = cp["name"]
        t = cp.get("timing", {})
        cpu_ms = float(t.get("mainThreadCpuMs", 0.0))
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
            f"  {name:<34} {cpu_ms:6.2f} {f'{r_c}/{t_c}/{i_c}':>11} {img_kb:6.1f} "
            f"{att247:6d} {f'{txt_i}/{txt_a}':>11} {f'{full247_i}/{full247_a}':>15} {f'{full_i}/{full_a}':>15} {max_chk:7d}{warn}",
            flush=True,
        )
        rows.append({"checkpoint": name, "timing": t})
    out_path.write_text(json.dumps({"checkpoints": rows}, indent=2), encoding="utf-8")
    print(f"  Timing profile saved -> {out_path}", flush=True)
    return timing_failures


def notification_failures(trace: dict) -> list[str]:
    """A screenshot of an unchanged overview is not a successful card transition."""
    frames = {cp["name"]: cp for cp in trace["checkpoints"]}
    failures = []
    for name, expected in (("07_notif_browse_1_of_3", "Gate changed"),
                           ("07b_notif_edit", "Boarding now at C22."),
                           ("08_notif_browse_2_of_3", "Quarterly design review"),
                           ("10_notif_over_reminders", "table near the window"),
                           ("12_notif_over_navigation", "Design review starts")):
        frame = frames.get(name, {})
        body = next((t["content"] for t in frame.get("page", {}).get("textObjects", [])
                     if t["containerName"] == "note-body"), "")
        if expected not in " ".join(body.split()):
            failures.append(f"{name} did not display the expected notification card")
        if not sum(frame.get(k, 0) for k in ("deltaTextCommands", "deltaRebuildCommands")):
            failures.append(f"{name} did not send any card text or page change")
    for name, field, expected in (
        ("22_quicknotes_ai_cue_popup", "note-body", "Ask Sarah"),
        ("22a_cue_during_transcript", "note-body", "Ask Sarah"),
        ("22b_quicknotes_restored", "main", "Updated transcript"),
    ):
        texts = frames.get(name, {}).get("page", {}).get("textObjects", [])
        if not any(t["containerName"] == field and expected in t["content"] for t in texts):
            failures.append(f"{name} missing {expected}")
    return failures


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--out-dir", type=Path, default=Path("/tmp/joat_enterprise_page_traffic"))
    args = parser.parse_args()
    args.out_dir.mkdir(parents=True, exist_ok=True)
    trace_path = args.out_dir / "enterprise_live_seam_trace.json"
    trace_path.unlink(missing_ok=True)

    env = os.environ.copy()
    env["DEVELOPER_DIR"] = "/Applications/Xcode.app/Contents/Developer"
    env["NO_PROXY"] = env["no_proxy"] = "127.0.0.1,localhost"
    seam = subprocess.run(
        ["xcrun", "swift", str(ROOT / "tests/ios/run_enterprise_live_seam.swift"), str(trace_path)],
        cwd=ROOT, env=env, capture_output=True, text=True,
    )
    if seam.returncode != 0:
        sys.stderr.write(seam.stdout[-4000:] + seam.stderr[-4000:])
        sys.exit(seam.returncode)

    trace = json.loads(trace_path.read_text(encoding="utf-8"))
    if not trace.get("checkpoints"):
        sys.exit("The run recorded no screens.")
    failures = print_and_save_timing_report(trace, args.out_dir / "timing_profile.json")
    failures.extend(notification_failures(trace))
    for failure in failures:
        print(f"  [PAGE FAIL] {failure}", file=sys.stderr)
    if failures:
        sys.exit(1)
    print(f"\nPAGE TRAFFIC CHECK PASSED: {len(trace['checkpoints'])} screens")


if __name__ == "__main__":
    main()
