# The Messages shortcut for JOAT Brain

## iPhone notification cards

The Message automation sends the incoming sender and content directly to JOAT Brain on the phone. It needs a build with **Show Text on Glasses**. In Notifications → Sources → Messages, expand the setup instructions. Choose a Sender trigger to include one-word and emoji replies from those people. A Message Contains trigger with a space misses both. Turning off JOAT filtering only affects messages iOS hands to JOAT.

To prepare the optional single-action preset, set JOAT_TEAM_ID to the team signing the iPhone app and run `python3 make_shortcuts.py --iphone-alerts` before XcodeGen. Open `../Generated/JOAT iPhone Alerts.shortcut` on the phone and pass the incoming Message as shortcut input. Enable the automation on the iPhone. Use one delivery action per trigger to avoid duplicates.

## Mac conversations and read receipts

The Mac handles reading conversations and sending confirmed replies over Tailscale. The optional Mac shortcut **Mark Message Read from JOAT** clears the unread badge after you read a text on the glasses. Everything else works without it.

`JOAT.app` runs it silently when you read or dismiss a text on the glasses. It uses Apple's own Messages action (`MarkConversationAsUnreadIntent`, `unreadState = false`, `OpenWhenRun = false`), so no window opens, and the read status syncs to your iPhone over iCloud Messages.

## Install

Open `Mark Message Read from JOAT.shortcut` on the Mac and click **Add Shortcut**. If Shortcuts asks to allow the Messages action, choose **Always Allow**.

## Sign it again

After changing `source/Mark Message Read from JOAT.plist`, on a Mac signed in to iCloud:

```sh
cd apps/ios-companion/Shortcuts
python3 make_shortcuts.py
```

This signs it with Apple's `shortcuts sign --mode anyone` and replaces the `.shortcut` file here. The signature names no person (an Apple-issued certificate), so the file is safe to share.
