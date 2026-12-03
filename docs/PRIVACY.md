# Privacy

ShakeBoard is a local-first macOS app. It has no accounts, analytics, telemetry, advertising, or crash-reporting SDKs.

## Data stored on this Mac

ShakeBoard stores its working data under `~/Library/Application Support/ShakeBoard`:

- `shelf.json` contains plain file bookmarks for files placed on the shelf.
- `Shelf/` contains copies ShakeBoard owns, such as files received through the Share Extension.
- `Clips/` contains clipboard-history records and their local representations.
- `pinboards.json` contains pinboard names, colors, order, and the clips on each board.
- `clip-pins.json` is an older pin list that can remain after upgrading from Perch.
- `stacks.json` contains paste-stack names, order, and clip references.
- Recognized text is stored in `Clips/<id>/ocr.txt` sidecars for copied images and in `shelf-ocr.json` for shelf
  images. Apple's Vision framework produces this text on-device. These owner-only files are kept while **Recognize
  text in images** is on (Settings, on by default) and are deleted when it is turned off.
- `mcp/audit.jsonl` is an owner-only (`0600`) MCP request log. It records time, verified client, tool, outcome, and
  counts, but never clipboard contents, search queries, or clip identifiers.

Preferences are stored in the standard macOS preferences domain for `com.thisradlife.shakeboard`, including shortcuts,
retention limits, ignored apps, and privacy settings.

## Clipboard capture

ShakeBoard polls the local pasteboard only while it is running. It skips:

- concealed, transient, auto-generated, and ShakeBoard-authored pasteboard types;
- copies made while Secure Input is active;
- copies from known password managers; and
- copies from apps added to the **Never save copies from** list.

You can pause clipboard history and configure count- and age-based retention in Settings. Clearing history removes
stored clips that are not still needed by a pin or paste stack. Shelf files and owned Share Extension copies are
managed separately.

When ShakeBoard cannot save copies because pasteboard access is denied, Secure Input stays on, the clipboard keeps changing, or an image is too large, Settings shows a notice and the strip's gear lights without showing what was copied.

## Previews

Space previews of copied text, code, HTML, RTF, and link cards are drawn by ShakeBoard, so copied text and rich text never reach Quick Look. RTF previews keep their formatting but never load remote resources or attachments. Copied images reach Quick Look only after ShakeBoard verifies an ordinary raster image; otherwise it shows "Preview unavailable."

Finder files and files you place on the Shelf use Quick Look like Finder. On macOS 27.3, previewing `.html`, `.svg`, `.webarchive`, and `.webloc` files could load remote content; `.txt`, `.md`, `.rtf`, `.eml`, `.xml`, `.csv`, `.json`, and `.url` did not. ShakeBoard-owned Share Extension copies in `Shelf/` use its own viewer for remote-capable types, and their Shelf cards use generic Finder icons without invoking the system thumbnailer. Bookmarked originals and every other owned file keep system Quick Look thumbnails; earlier testing observed no thumbnail request.

## Recovery and lock files

`~/Library/Application Support/ShakeBoard/recovery-hold.json` is owner-only and records the names of set-aside recovery files, plus marker version and creation time. It contains no clipboard content and is removed when you choose Resume Normal Retention.

`~/Library/Application Support/ShakeBoard.lock` is an owner-only sibling of the data folder and records a process ID and app path for diagnosis. It contains no clipboard content. The file may remain, but its system lock is released automatically when ShakeBoard exits. Dev data folders use `.shakeboard.lock` inside that folder instead.

## MCP bridge

AI access is off by default. When enabled, the bundled `shakeboard-mcp` helper communicates with the running app over a
local, owner-only Unix socket; it does not open a network port. Each verified client requires consent. Returned text
is filtered by best-effort redaction, and requests are audit-logged without content. Shelf file contents are never
served, and shelf names are excluded unless explicitly enabled.

If ShakeBoard cannot write the request log, Settings > Privacy & AI shows a warning and requests are still answered.

## Network access

Update checks are ShakeBoard's only network access. Automatic checks are off by default. The next time Settings opens,
ShakeBoard asks once at the top of Settings > General whether to turn them on. Choosing **Not Now** keeps them off, and
the **Automatically check for updates** toggle remains available in the Updates section. ShakeBoard suppresses
Sparkle's separate permission window so an opt-in question cannot be missed behind another app. You can always run a
manual check from Settings > General.

An update check makes a standard HTTPS request to
`https://thisradlife.github.io/shakeboard/appcast.xml`. If an update is accepted, Sparkle downloads the signed DMG over
HTTPS from the ShakeBoard GitHub release. The DMG's EdDSA signature from the appcast is verified before the update is
installed.
System profiling is disabled: ShakeBoard does not send hardware, operating-system, language, or other profile fields.
Beyond the ordinary HTTP request metadata, the request includes only a User-Agent identifying ShakeBoard and its
version. There are no accounts, analytics identifiers, clipboard contents, file names, or other app data in the
request.

No other networking may be added without updating this policy. Any future backup or sync design remains separate and
would need to be opt-in and end-to-end encrypted so the service cannot read stored content.

## Delete your data

Quit ShakeBoard, then remove:

- `~/Library/Application Support/ShakeBoard`
- `~/Library/Containers/com.thisradlife.shakeboard.share` (Share Extension data, including any interrupted handoffs)

Remove preferences with:

```bash
defaults delete com.thisradlife.shakeboard
```

You can also remove ShakeBoard from Login Items and revoke its Accessibility permission in System Settings. Empty Trash to
complete deletion of the files.
