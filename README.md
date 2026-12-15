# 7ZIP4MAC

A native macOS graphical interface for [7-Zip](https://www.7-zip.org/), built to
feel like a first-party Apple application. 7ZIP4MAC is a frontend only: it drives
the official, unmodified `7zz` engine, which is bundled inside the application
(plus a small fallback for damaged multi-part RAR sets — see below).

> Status: **v1.7.42**

![7ZIP4MAC screenshot](docs/screenshot.png)

## Features

- **Open and browse** almost anything 7-Zip supports (7z, zip, tar, gz, bz2, xz,
  rar, iso, cab, cpio, arj, lzh, wim, rpm, deb, chm, split archives such as
  `name.7z.001`, and more) with hierarchical
  folder navigation, sortable columns, and real per-file-type icons.
- **Extract** the whole archive or a selection, with live progress
  (percent/speed/ETA), cancellation, and a configurable policy for files that
  already exist at the destination (Overwrite / Skip / Rename Extracted File —
  Settings ▸ General). Extracted files keep macOS's "downloaded from the
  internet" marker when the archive has it, so Gatekeeper still checks them.
- **Create archives** (7z / ZIP / TAR) with a chosen compression level, optional
  password + filename encryption, split volumes, and built-in or custom
  compression profiles.
- **Edit archives in place** — Add, Rename, Move, Copy and Delete entries inside
  an already-created archive, without a full re-compress.
- **Remove macOS junk** — Tools ▸ Remove macOS Junk Files… deletes the clutter
  macOS adds to ZIPs it creates (`__MACOSX/`, `._*`, `.DS_Store` and a few other
  metadata items) from a `.zip`, `.7z` or `.tar` in one step, after a
  confirmation that says how many files it will remove. To just see them, turn on
  Settings ▸ General ▸ Browsing ▸ Show hidden items.
- **Password-protected archives**: the password is asked for and kept only in
  memory for that session (never written to disk), with a button to show or hide
  what is typed; the prompt caps out at 3 attempts before resetting the window.
- **Drag an entry out to Finder** — with a progress panel showing percentage,
  speed and time remaining for both the extraction and the move into place — or
  preview it (or several selected entries, with arrow-through navigation) in
  place with **Quick Look** (Space bar).
- **Test** an archive's integrity (with live progress and cancellation), run a
  **compression benchmark**, and browse recently opened archives.
- File-type associations (Settings ▸ File Types) to make 7ZIP4MAC the default
  handler for the formats it supports — including an "Associate Recommended
  Files…" button that does the common ones in one action (after a warning:
  macOS confirms each format individually).
- AppleScript and Shortcuts/Siri automation (both off by default — enable in
  Settings ▸ Automation).

> **Note:** after associating a format (or uninstalling), Finder's icon for
> already-existing files of that type can take a while to refresh — that's
> Finder's own icon cache, not a broken association. Relaunching Finder
> (⌥-right-click its Dock icon ▸ Relaunch, or `killall Finder` in Terminal)
> usually fixes it; if it doesn't, restarting the Mac reliably clears it.
>
> **Note:** dragging out several selected entries at once delivers all of
> them to Finder as loose files, same as dragging a single one.
> Double-clicking an entry that's already part of a larger selection isn't a
> supported gesture — click it alone first, then double-click normally.

## The 7-Zip engine

The official `7zz` binary (universal, x86_64 + arm64) is bundled verbatim at
`Contents/Resources/Engine/7zz`. It is never modified. Its license is included
alongside it (`App/Resources/Engine/License.txt`). All compression, extraction,
encryption and archive reading is performed by this engine; the application only
provides the interface.

### Fallback for damaged multi-part RAR sets

7-Zip refuses an entire `name.partNN.rar` set when one volume is 0 bytes, and
stops listing at the first missing volume. Only for such damaged sets (never for
healthy archives), the app uses `lsar` and `unar` from
[The Unarchiver](https://github.com/MacPaw/XADMaster), bundled at
`Contents/Resources/Engine/` (Apple Silicon only) with one small patch that lets
a password be given on standard input rather than the command line (source and
build script in [`ThirdParty/unar/`](ThirdParty/unar)). They read every volume's
headers independently, so everything outside the damaged volumes can still be
listed and extracted; files that live in a bad volume are reported as damaged.

## Building

Requirements: macOS 26+, Xcode 26+, [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
# Run the core package tests
cd SevenZipKit && swift test

# Generate the project, build, sign (ad-hoc) and install the app
Scripts/build.sh
```

The app is installed to `/Applications/7ZIP4MAC.app`.

> Note: on a development machine the app is signed ad-hoc (`-`). A Developer ID
> signature is needed to distribute it without a Gatekeeper prompt on other
> machines.

## Quick Look preview (optional, for local builds only)

The public releases of 7ZIP4MAC do not include Quick Look — only the main application.

If you compile 7ZIP4MAC yourself and want to enable Quick Look for `.7z`, `.zip`, and other archive formats in Finder (press Space on any archive file), you can:

1. **Add your Apple ID to Xcode** (free account, no cost): Xcode ▸ Settings ▸ Accounts ▸ click `+` ▸ sign in with your Apple ID.
2. **Modify the build script**: edit `Scripts/build.sh` and replace `--sign -` with `--sign <your-team-id>`. You can find your Personal Team ID in Xcode ▸ Settings ▸ Accounts ▸ your Apple ID ▸ Manage Certificates (it's a 10-character string like `ABC123DEF4`).
3. **Rebuild**: run `Scripts/build.sh` again. The Quick Look extension will now be bundled and signed with your identity.

The extension will work on your own Mac. If you want to distribute a build with Quick Look to others, you will need a [paid Apple Developer Program membership](https://developer.apple.com/programs/) ($99/year) to obtain a Developer ID certificate for notarization.

## Toolbar customization

Right-click (or ⌘-drag) the toolbar to reorder items or show/hide them —
your layout is remembered across launches. This is implemented with a
hand-built `NSToolbar` bridged into the SwiftUI view, not SwiftUI's own
`.toolbar(id:)` API: that API restores a saved layout in a way that isn't
safe when more than one window shares the same toolbar identifier on macOS
26.6.2, and crashes the moment a second window opens.

## Roadmap

Not currently planned, but kept in mind for a future version:

- **Auto-update**, so the app can check for and install new versions itself.
- **Spotlight indexing** of archive contents, so Spotlight can find files
  *inside* an archive, not just the archive itself.
- **A Finder right-click menu** ("Compress with 7ZIP4MAC" / "Extract").

## License

Application code: [GNU GPL v3.0](LICENSE) © 2026 Jensy Leonardo Martínez Cruz.
Bundled 7-Zip engine: GNU LGPL (with the unRAR restriction on commercial use of
the unRAR code), by Igor Pavlov — see `App/Resources/Engine/License.txt`.
Bundled `lsar`/`unar` fallback (modified build): GNU LGPL 2.1 or later, by Dag Ågren
and MacPaw — see `App/Resources/Engine/unar-LICENSE-LGPL-2.1.txt`, `unar-README.txt`
and `ThirdParty/unar/README.txt`.

This program is free software: you can redistribute it and/or modify it under the
terms of the **GNU General Public License, version 3**. It is distributed in the
hope that it will be useful, but **WITHOUT ANY WARRANTY**. See the [LICENSE](LICENSE)
file for the full text.
