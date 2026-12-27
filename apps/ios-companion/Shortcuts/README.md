# The Messages shortcut for JOAT Brain

Messages on the glasses needs the iPhone paired to your Mac (JOAT Brain › Agents › **Pair Mac**). Texts arrive from the Mac's Messages app over Tailscale, and the reply you confirm on the glasses is sent by the Mac from your own number. Neither uses Shortcuts.

There is one shortcut, optional and on the Mac: **Mark Message Read from JOAT** clears the unread badge after you read a text on the glasses. Everything else works without it.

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
