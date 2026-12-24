# PadSlice changes

PadSlice is a modified version of [Polyform Slicer](https://github.com/jassimalmaadadi-dotcom/PolyformSlicer), based on its Apple 1.1.5 (124.81) source (originally 1.1.4, 124.79). As the GNU AGPL v3 (section 5a) requires, this file lists what was changed and when. All changes are under the same AGPL v3 terms as the original. In the source, changed code is marked `LOCAL (PadSlice)`. The full history is in this repository's commits.

Focus: changes here are heavily focused on the Bambu Lab P1S and P2S with the AMS 2 Pro and the standard AMS. They were tested on those printers on the local network; other printers and AMS units (H2D, H2C, X1, A1, AMS Lite, AMS HT) are not tested.

## 15 December 2026

- Renamed the iPad/iPhone app to PadSlice with its own icon and a green accent color, only so this build can be told apart from the official Polyform Slicer app when both are installed on the same iPad and iPhone. It is not meant to rebrand or replace Polyform Slicer. Licenses, notices and credits are unchanged; About says "Based on Polyform Slicer". The bundle identifier, targets and module names are unchanged.
- P1S local printing: fixed file upload (passive-mode fallback and the data connection's TLS close).
- P1S: Stop is available as soon as a local print starts.
- P1P/P1S: live camera (the printer's LAN JPEG stream).
- P1P/P1S: flow dynamics calibration hidden (not supported there).
- Saved printers can be renamed. Printers found on the network show their model, including unnamed ones.
- iPhone: add and switch printers from the Printer tab.
- AMS filament matching for the P2S and P1S on the local network.
- Diagnostic logging for printer identity and AMS matching.
- Local build, dependency prefetch and signing scripts (`local/`); build accepts newer iOS 27.x SDKs.

## 16 December 2026

### Printing from printer storage (Files)
- Print stored files on the P1S and P2S, not only the H2C, with a nozzle size check first.
- P1S: reprinting works (its file server needs "/name" instead of "./name").
- Review print keeps a current printer report, so it no longer blocks with "Waiting for a current printer report".
- A started print is recognized when the printer reports `plate_N.gcode` and the task name, so it no longer blocks new prints for 25 minutes.
- Apple Pencil Pro: squeeze opens a ring of the Prepare tools under the Pencil tip; squeeze and double-tap follow the iPad's Apple Pencil settings (switch to previous tool, switch to eraser in Paint).
- Paint: optional Pencil pressure brush size (a quarter of the brush size when light, the full size when firm, in 6 steps).
- The Show project panel and Narrow project panel buttons no longer go blank (they named SF Symbols that do not exist).
- Icon-only controls show their name while Apple Pencil hovers over them (iPadOS tooltips appear only for a trackpad or mouse); disabled ones show the name and why they are disabled.
- Each printer has its own print-from-storage record, so a print still starting on one printer no longer blocks Files printing on another.
- Review print has print options: bed leveling and flow dynamics calibration (Auto, On, Off; flow hidden on the P1P/P1S) and timelapse, remembered per printer model.
- The Printer screen shows an "I checked the printer" bar that clears any print record still blocking new prints (records only; nothing is resent).

### Skip objects
- Skip objects during a print, by name, with the plate picture, for prints PadSlice started.
- "Read parts from the printer" reads the object list from the printer's copy of the file for prints started elsewhere.
- Objects chosen before printing are saved per printer, so a restart before the skip is sent doesn't lose them (only while that printer is still busy).
- Objects can be chosen on Review print before printing. PadSlice skips them as soon as the print starts, and once more at layer 2 if the printer hasn't confirmed.

### P1-series and other local printers
- The P1S sends only changes between full reports, so its small updates now keep the status, the print identity, nozzle and AMS readings current ("Status out of date" no longer gets stuck).
- AMS changes are merged into the last full report by AMS unit and tray, as Bambu Studio does, instead of discarding the AMS until the next full report. A unit plugged in or removed still waits for a full report. Sending a print still needs its own fresh full report.
- After returning to the app, a reconnect asks for a full report after 60 s instead of 5 minutes.
- A stable connection ID per install, so reconnects don't use up the printer's two connection slots.

### Prepare
- "Sync with printer" is always shown. It asks the printer for a current report and applies its printer, nozzles, AMS filaments and colors to the project.

### Filament screen
- Single-nozzle printers on the older report format (P1P/P1S, X1, A1) read `ams.tray_now`, so the loaded slot is shown and Unload works.
- Single-nozzle printers say "the nozzle" and "the hotend" instead of "right".
- The flow dynamics (K value) history request includes the nozzle diameter, which the printers require.

### Diagnostics
- Settings → Diagnostics: a show-details switch and an in-app log, covering storage transfers, skip objects, AMS updates, loaded filament and refused commands. Passwords are never logged.

### Polyform Slicer 1.1.5
- Merged Polyform Slicer 1.1.5 (124.81, tag `v1.1.5-beta.12481`). PadSlice's changes were kept; three files were combined by hand: the runtime link checks (any iOS 27.x SDK), the filament slot "printing" badge (single-nozzle wording), and Files printing (per-printer prints with 1.1.5's usage details).
- Print sheet: a print's start is confirmed when the printer reports the 3MF's plate file under the print's name (a quick start could be missed and stay "not confirmed"). Each print records its printer, so a print still starting or needing a check blocks only that printer.
- iPad: the arrow next to Device lists the printers to switch between, Add printer, and Printer connection, like the iPhone.
- Print sheet "Send file only": a transfer still uploading or needing a check blocks only its own printer (one upload at a time overall).
- iPad, Apple Pencil Pro: hover over Prepare with a part selected and roll the barrel to spin it around Z (snaps near 15°, applies after a pause). Settings › Apple Pencil › Rotate with barrel roll turns it off.
- Files: plate previews of stored files are saved on the device when a file is opened, so they still show after the app restarts (keyed to printer, path, size and date; newest 300 files).
- Files: "Load previews" downloads each file without a preview one at a time, saves its picture and deletes the copy (Stop button; yields to a tapped file, prints and transfers). Settings › Files › Load previews automatically, off by default.
- Files: "Keep on this device" on a file's details keeps that file so it opens without downloading again, even after a restart (marked in the list; Settings › Files › Remove all). Before Print, files of 5 MB or less still receive the full safety check: the file is downloaded again and its SHA-256 must match the reviewed copy. Files over 5 MB are still checked against a fresh listing (the name, size and date must match the reviewed copy); only the second download and SHA-256 comparison are skipped. Rationale: file transfers to and from the P1S's storage are exceptionally slow over the local network, a limitation of the printer itself that is equally evident in Bambu Studio on a computer. Keeping reviewed files on the device and confining the pre-print check for larger files to the directory listing spare repeated transfers of the same file. The P2S transfers files without difficulty, but the same behavior applies to every printer for consistency, since it has proven reliable in testing.
- Printer tab: "I checked the printer" asks for confirmation before clearing, since it clears PadSlice's waiting-print records for every printer.
- Prepare: a "Sync with printer" tap is no longer lost when the project is busy (slicing, a settings change still applying). It waits up to 60 s and then switches the printer, and a refusal is shown under the button. Every step after the tap is logged under `printerSync.apply`.
- Prepare: when "Sync with printer" switches to a printer that can't use some of the project's filaments, it asks before replacing them, listing each replacement. The replacement follows Bambu Studio's rule for a printer change: the same filament made for the new printer first, then the same material type, the printer's default filament and a system preset. Exact twins of Bambu presets (e.g. "@BBL P1S" to "@BBL P2S") are swapped without asking; saved custom presets are always listed and never changed themselves. The automatic sync still never replaces a filament on its own.
- Notifications: printer notices, failed prints and cancellations are written out in words and name the printer, instead of showing a bare code. The P2S's notices are looked up by the model the printer reports, and the P1S's list of notices is bundled (`Studio/Resources/PadSliceHMS/hms_en_01P.json`, the English list Bambu Studio downloads from Bambu, version 202611081719). A code with no text says so and points to the printer's screen. A cancelled print is reported as cancelled on every printer with a notice list.
- Prepare: "Clone…" (canvas long-press menu, object list menu) asks how many copies to make, or fills the plate with as many as fit, like Bambu Studio's Clone. The object bar's Clone button and ⌘D still make one copy. In the canvas long-press menu, Clone… and Delete are now first.
- Prepare: the "Simplified 3D view" note sits above the object bar, so it no longer covers the bar's Delete and "…" buttons when the sidebar is open.
- Printing: a print to an idle P1S is no longer refused with "The printer connection changed" when the printer was only quiet. On a direct connection an idle P1S can send nothing for over 30 s, which marks the same connection stale; when the upload ends in that gap, the app now asks for a report and waits up to 10 s for it before deciding. If the printer stays silent, the message says so and that the file is on the printer. Both steps are logged under `lanPrint`.
- Prepare: a "Sync with printer" tap no longer stops on "Your custom printer preset was kept" when the project uses a saved printer preset made for another printer model (e.g. a saved P1S preset while syncing with a P2S). It asks first ("Switch this project to the P2S?"), naming the saved preset and listing any filament replacements, then switches to the connected printer's Bambu preset and replaces the filaments it can't use. Syncing with the printer the saved preset was made for still keeps it, the automatic sync never leaves a saved preset on its own, and saved presets themselves are never changed. Logged under `printerSync.apply`.
- Diagnostics: printer file transfers (upload, list, download, picture read, delete) log each step with timings: connecting, secured, each command, bytes sent, and the step and server reply when one fails (passwords masked). A transfer still running when the app goes to the background gets the time iOS allows to finish and is then closed cleanly, so the printer isn't left holding a half-open connection.
- Printer lights: printers with one chamber light (the P2S) no longer show "Request needs attention… did not find the valid led chamber_light2". The second-light command is still sent for printers that have one; a refusal of it alone is logged and ignored.
- iPhone: Settings › Slicing › "Slicer on iPhone" (off by default) runs the iPad's Prepare, Preview and Device screens on the iPhone, held sideways. It applies the next time the app opens. If a launch in slicer mode doesn't last 15 seconds, the next launch goes back to the printer app and turns the setting off, and Settings says so. Logged under `phoneSlicer`.
- Printing: a plate whose preview was too large to keep in memory can be printed again. The preview's chunk files were written inside the plate's slice folder, and the slicer then refused that folder with "Unexpected retained slice artifact type"; they now go next to it (still cleared at every launch).
- Filament: the external spool on single-nozzle printers (P1, X1, A1, P2S, H2S, A2L) is called "External spool" and loads into "the nozzle", instead of "Left spool" into "the right nozzle". A loaded external spool is recognized, so it can be unloaded, and the load command names the spool the way Bambu Studio does for the printer's firmware (254 or 255). On older report formats a slot loaded from an AMS HT is recognized too. Loading was tested on a P1S; the other models follow Bambu Studio's rules and are untested. The spool ID and firmware flags are logged under `filament.loaded`.
- Diagnostics: opening the import file picker and what it returned are logged under `import`.
- Print sheet: a finished "Send file only" transfer ("File saved") is shown until the sheet closes or a print starts, instead of on every later print to that printer. Transfers that are running, failed or need checking still show.
