# Reference material — RK-S98

Everything here is reverse-engineering evidence, not product documentation. It
is kept in-tree so protocol claims can be traced to a source instead of memory.

| file | what it is | provenance |
|---|---|---|
| `rk-s98-protocol-notes.md` | Synthesised protocol notes: transport, framing, commands, clock/volume packets, dongle, display, open questions | Web app bundle (`assets/index-Cn9uWLGV.js`), RK-S98 Studio, community clock project, and this repo's hardware |
| `rk-s98-native-driver.md` | What the Windows driver binary does, claim by claim, including the summarized per-model config table | `app/DeviceDriver.exe` (2.23 MB) and `app/Dev/01AF/KB.ini`, static analysis with REA/Ghidra |
| `fact-check.md` | Every claim cross-checked against independent evidence, with conflicts called out | All of the above |

## Not in git

The raw analysis artifacts are large and regenerable. They are not committed
and were left in the extracted V4.6 installer workspace:

- `rea_device_driver_evidence.json` — 27 MB, 107 evidence records
- `rea_device_driver_snapshot` — 39 MB Ghidra snapshot
- `rk_v46/` — the extracted installer (`app/DeviceDriver.exe`,
  `app/Dev/01AF/KB.ini`, `Update.exe`, the `.upf` firmware)
- `RK_Keyboard_Software_Setup_V4.6.exe` — 74 MB installer

Do not commit them. If they are needed again, re-download the installer from the
vendor and re-extract; the installer is versioned (`V4.6`), so record that
version whenever a claim is re-verified.

## How to read the confidence tags

`rk-s98-protocol-notes.md` tags each claim with its source:
`[web]`, `[studio]`, `[community]`, `[driver]`, `[hw]` (this repo's hardware),
or `[todo]`. A claim with only one tag is weaker than one with three, and a
`[driver]` claim about what the *vendor sends* is not automatically a claim
about what the *firmware accepts*. `fact-check.md` resolves the cases where
those differ.
