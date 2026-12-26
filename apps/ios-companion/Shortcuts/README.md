# Messages shortcuts for JOAT Brain

With the iPhone paired to your Mac (JOAT Brain › Agents › **Pair Mac**), Messages on the glasses uses **no Shortcuts**: texts arrive from the Mac's Messages app over Tailscale, and the reply you confirm on the glasses is sent by the Mac from your own number. iOS itself gives apps no way to read Messages or to send a text without a tap, so the Mac does both.

- **Optional, on the Mac:** *Mark Message Read from JOAT* clears the unread badge after you read a text on the glasses. Without it everything else still works.
- **Legacy, on the iPhone:** *Show Texts on Glasses* and *Send Message from JOAT Brain* are from before the Mac link. Show Texts can still bring texts in when no Mac is linked, and is ignored once one is. Sending through Shortcuts is currently refused when no Mac is linked ("Connect your Mac over Tailscale to send texts from the glasses.").

| File | When it runs | What it does |
|---|---|---|
| `Show Texts on Glasses.shortcut` (legacy, iPhone; built via `make_shortcuts.py`) | A text arrives (any text with a space in it) | Three actions: Find Conversations (the newest), JOAT Brain's Show Text on Glasses (the sender, the text, the group's name), Mark as Unread. JOAT Brain finds the sender's name in Contacts, shows a group text as "Group (Person)", and keeps spam from unsaved numbers off the glasses. |
| `Send Message from JOAT Brain.shortcut` (legacy, iPhone; built via `make_shortcuts.py`) | JOAT Brain posts "JOAT • text to send" (it currently never does: the Mac sends, or the send is refused) | Sends the text you confirmed on the glasses, to the group when you replied in a group, then tells the glasses it was sent. |
| `Mark Message Read from JOAT.shortcut` (optional, Mac; built via `make_shortcuts.py`) | Invoked silently by `JOAT.app` `/messages/v1/read` when you read or dismiss a text on the glasses | Uses Apple's native Messages `MarkConversationAsUnreadIntent` (`unreadState = false`, `OpenWhenRun = false`) to clear the unread badge in `Messages.app` on your Mac Mini and sync read status to your iPhone over iCloud Messages without opening windows or stealing focus. |

Since iOS 27 a shortcut carries its automation, so adding one adds its automation too.

## Install the legacy iPhone automations (not needed with a paired Mac)

1. Install JOAT Brain from TestFlight and open it once.
2. JOAT Brain › Messages › **Add “Show Texts on Glasses” to Shortcuts**. Shortcuts opens; tap **Add Shortcut**.
3. The same for **Add “Send Message from JOAT Brain” to Shortcuts**.
4. For each of the two, in Shortcuts: tap it, tap **Edit**, then the Info button (ⓘ), tap **Privacy**, and turn on **Allow Running When Locked** (Apple's guide: [Add automations](https://support.apple.com/guide/shortcuts/add-automations-apdfbdbd7123/ios)).
5. If Shortcuts asks to allow an action (Messages, JOAT Brain), choose **Always Allow**.
6. If you had the older **Show Messages on Glasses with Contact Names**, delete it, or texts come through it as well.
7. Test: ask someone to text you. The text shows on the glasses and in JOAT Brain › Messages › Recent. Replying from the glasses needs a paired Mac.

Sign the two shortcuts with your own Apple Developer Team ID (`YOURTEAMID`) and bundle identifier (`com.joat.brain` or your custom bundle ID); see [Your own build](#your-own-build).

## Limits

- Legacy automations only: the text trigger needs a filter, and "contains a space" is the catch-all. One-word texts ("ok") and emoji-only texts don't reach the glasses.
- Nothing is sent without your tap on the glasses.

## Your own build

Your JOAT Brain is signed by your Apple team, with your own bundle ID, so the shortcuts have to point at it. On the Mac you build with, signed in to iCloud:

```sh
cd apps/ios-companion/Shortcuts
python3 make_shortcuts.py --team YOURTEAMID --bundle com.you.joatbrain
```

This rewrites the unsigned shortcuts in `source/` for your app, signs them with Apple's `shortcuts sign --mode anyone`, and replaces the two `.shortcut` files here. AirDrop them to your iPhone (or open them in Files) and tap Add Shortcut, then do steps 4 to 6 above. The signature names no person (an Apple-issued certificate), so the files are safe to share. To give your own build's Messages page one-tap buttons, open each file in Shortcuts on your Mac, then Share › Copy iCloud Link, and put the links in `MessagesView.showLink` and `sendLink` (`AppScreens.swift`).
