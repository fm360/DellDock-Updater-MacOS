# DellDock-Updater-MacOS

A native macOS firmware updater for Dell K2 docks (WD25TB5, WD25TB4, WD25, SD25 family).
It flashes every component of the dock without Windows, fwupd or root privileges.

## Install

Download `Dell-Firmware-Update-Utility-<version>-universal.zip` from the Releases page,
unzip it and move **Dell Firmware Update Utility.app** to Applications. It runs on Apple
silicon and Intel Macs with macOS 15 or later.

The app is not notarized. The first time you open it, macOS blocks it: open
System Settings → Privacy & Security and click **Open Anyway**, or run
`xattr -dr com.apple.quarantine "/Applications/Dell Firmware Update Utility.app"`.

## Command-line usage

```sh
swift build -c release
.build/release/delldock status          # components and versions
.build/release/delldock check           # compare with the newest firmware on LVFS
.build/release/delldock update          # flash what is out of date
.build/release/delldock install-agent   # daily check with a notification
```

`check` and `update` accept `--cab FILE` to use a downloaded cabinet instead of LVFS.
By default the dock stages the new firmware and activates it when you unplug its
Type-C cable from the Mac (keep the dock's power adapter connected) and wait for the
power LED to blink three times. `update --now` activates immediately instead.

## How it works

| Component | Transport | Same as |
|---|---|---|
| EC, PD, retimer, LAN, WT PD | EC HID bridge (413c:b06e), 192-byte chunked pages | `K2FwUpdater64W.exe` `/d=0,5,6,7`; fwupd `dell-kestrel` |
| USB hubs (RTS5480/5485) | Dell HID interfaces 413c:b0a1/b0a2/b0a3 | fwupd `dell-kestrel` rtshub |
| MST hub (Synaptics VMM9) | HID RC protocol on 413c:b0a5 | `K2FwUpdater64W.exe` `/d=2`; fwupd `synaptics-vmm9` |
| Thunderbolt 5 (Barlow Ridge) | Intel USB4 hub mailbox on 8087:5787 | fwupd `intel-usb4` |
| RMM (SD25 only) | HID 413c:b0a4, same chunked protocol | `K2FwUpdater64W.exe` `/d=9` |

The session follows Dell's Windows updater: check that no update is pending, take
ownership of the dock (`0x10cc`, or `0xffff` on old EC firmware), register the
activate-on-unplug flow, flash in the cabinet's priority order, then release the dock
(`0xc001`/`0x0000`). The protocol was confirmed by disassembling Dell's
`DellDockFirmwarePackage_*.exe` (its native orchestrator and `K2FwUpdater64W.exe`) and
cross-checked against fwupd's Dell-maintained plugins.

Firmware comes from LVFS cabinets, where Dell publishes the same images. Every payload
must match its metainfo SHA-256 and carry a PKCS#7 signature that chains to the LVFS CA
(embedded from fwupd's `data/pki/LVFS-CA.pem`); downgrades need `--force`.

## Field notes

On 2026-12-09 `update --now` took a WD25TB5 from package 01.01.15.01 to 01.01.17.01:
EC, retimer, Thunderbolt 5 and MST were flashed. Two things went wrong on that first run,
and both are fixed:

- Authenticating the Thunderbolt image re-enumerates the dock, which left a stale EC handle,
  so the final release failed. The release now reopens the EC first.
- The dock restarts as soon as it receives the release, before acknowledging it. A retry
  loop counted that as a failure and resent the release on every reconnect, which kept
  restarting the dock. The release is now sent exactly once.

The default unplug-to-activate path, the hub/PD/LAN writers and the RMM path have not
flashed hardware yet.

## macOS app

`App/DellDockUpdater.xcodeproj` builds **Dell Firmware Update Utility.app**, a SwiftUI
version of Dell's Windows GUI (`DellFlashUi.exe`) that links `DockKit` from this package.
It uses that utility's icon and dock picture, extracted from Dell's package.

![Dell Firmware Update Utility in dark mode](Docs/screenshot-dark.png)

- On launch it reads the dock and fetches the newest LVFS cabinet, then lists each payload
  with its Current Version, New Version and Progress Details.
- **Update** flashes everything newer; per-component progress shows below the table.
- The gear opens Command Line Settings: `/uod` activates on cable unplug instead of right
  away (the Windows default), and `/f` forces reinstalls or downgrades.
- Quitting and closing the window are blocked while firmware is written, and the Mac is kept
  awake. A log goes to `~/Library/Logs/DellFirmwareUpdateUtility.log`.

Open the project in Xcode and press ⌘R. To build the universal (Apple silicon and Intel)
release app from the command line:

```sh
xcodebuild -project App/DellDockUpdater.xcodeproj -scheme DellFirmwareUpdate \
  -configuration Release -destination 'generic/platform=macOS' build
```
The app is signed to run locally and is not sandboxed, because it needs IOKit HID/USB access.


## Disclaimer

This is an independent project, not affiliated with or endorsed by Dell. Dell names, the
utility icon and the dock picture belong to Dell Inc. Flashing firmware carries risk; use
it at your own risk.
