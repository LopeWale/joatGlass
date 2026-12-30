#!/usr/bin/env python3
"""Sign either the Mac read receipt or the independent iPhone message alert.

Uses Apple's shortcuts sign on macOS. By default sign source/*.plist here.
The iPhone option signs just the alert preset into the app's Generated folder.

    python3 make_shortcuts.py
    python3 make_shortcuts.py --iphone-alerts  # needs JOAT_TEAM_ID
"""
import argparse
import os
import plistlib
import re
import subprocess
import tempfile
import uuid
from pathlib import Path

HERE = Path(__file__).resolve().parent


def iphone_alerts(team):
    if not re.fullmatch(r"[A-Z0-9]{10}", team):
        raise SystemExit("Set JOAT_TEAM_ID to the Apple developer team signing JOAT Brain")
    # The iPhone's Message automation supplies an actual Message. Never search
    # for a 'latest' thread, change read state or impose a text match here.
    def input_property(name):
        return {
            "WFSerializationType": "WFTextTokenString",
            "Value": {"string": "\ufffc", "attachmentsByRange": {"{0, 1}": {
                "Type": "ExtensionInput", "Aggrandizements": [
                    {"Type": "WFPropertyVariableAggrandizement", "PropertyName": name}
                ]
            }}}
        }

    return {
        "WFWorkflowClientVersion": "5037.111",
        "WFWorkflowMinimumClientVersion": 5023,
        "WFWorkflowMinimumClientVersionString": "5023",
        "WFWorkflowHasShortcutInputVariables": True,
        "WFWorkflowTypes": [],
        "WFWorkflowInputContentItemClasses": [],
        "WFWorkflowOutputContentItemClasses": [],
        "WFWorkflowIcon": {"WFWorkflowIconGlyphNumber": 59403, "WFWorkflowIconStartColor": 4292093695},
        "WFWorkflowActions": [{
            "WFWorkflowActionIdentifier": "com.joat.brain.ShowTextIntent",
            "WFWorkflowActionParameters": {
                "UUID": str(uuid.uuid4()).upper(),
                "AppIntentDescriptor": {"AppIntentIdentifier": "ShowTextIntent",
                                        "BundleIdentifier": "com.joat.brain",
                                        "Name": "JOAT Brain", "TeamIdentifier": team},
                "from": input_property("Sender"), "message": input_property("Content"),
            },
        }],
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--iphone-alerts", action="store_true")
    if parser.parse_args().iphone_alerts:
        workflows = {"JOAT iPhone Alerts.shortcut": iphone_alerts(os.environ.get("JOAT_TEAM_ID", ""))}
        out = HERE.parent / "Generated"
        out.mkdir(exist_ok=True)
    else:
        out = HERE
        workflows = {path.with_suffix(".shortcut").name: plistlib.loads(path.read_bytes())
                     for path in sorted((HERE / "source").glob("*.plist"))}
        if not workflows:
            raise SystemExit("no shortcuts in source/")
    with tempfile.TemporaryDirectory() as tmp:
        for name, workflow in workflows.items():
            unsigned = Path(tmp) / name
            unsigned.write_bytes(plistlib.dumps(workflow, fmt=plistlib.FMT_BINARY))
            subprocess.run(["shortcuts", "sign", "--mode", "anyone", "--input", str(unsigned),
                            "--output", str(out / name)], check=True)
            print(f"signed {name}")


if __name__ == "__main__":
    main()
