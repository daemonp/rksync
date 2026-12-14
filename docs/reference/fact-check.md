# Fact check — RK-S98 protocol claims

Every claim is graded against evidence we can point at. The point of this file
is to catch a confident-sounding claim that contradicts a measurement.

**Sources, strongest first for wire behaviour:**

1. **`[hw]`** — this repo's keyboard: `/sys/.../report_descriptor` and the bytes
   our own implementation sends.
2. **`[driver]`** — the vendor's `DeviceDriver.exe` (V4.6), because it is the
   software the vendor ships.
3. **`[web]`** — the vendor web app bundle.
4. **`[studio]`** — RK-S98 Studio (third-party, MIT).
5. **`[community]`** — the Mac time-sync project (third-party, smallest).

A claim is only adopted when the sources agree, or when the disagreement is
recorded here. "The driver sends X" is not the same claim as "the firmware
accepts X"; they are graded separately.

| # | Claim | Evidence | Verdict |
|---|---|---|---|
| 1 | Command transport is a 520-byte feature report, report ID byte first | `[driver]` `HidD_SetFeature`, 520-byte buffer; `[hw]` report 9 / 519 payload; `[web]`/`[studio]` 520 | **Confirmed.** Our `HIDIOCSFEATURE(520)` is the same operation |
| 2 | Report ID is 9 | `[hw]` descriptor: report 9 → 519 bytes on page `0xFF02`; `[web]`/`[studio]` hardcode 9; `[community]` saw 0 | **Not universal.** The ID must stay descriptor-driven; 9 is the wired S98 default |
| 3 | Header is `[id][cmd][subcmd][slot][count][index][len LE]` | `[driver]` symbol-level; `[web]`/`[studio]` same bytes, different names; our buffer matches | **Confirmed.** Only the labels changed |
| 4 | Single-packet commands use `count=01`, `index=00` | `[driver]`; our bytes `[4]=01 [5]=00` | **Confirmed** |
| 5 | `0b` payload is 14 bytes: volume, 0, 0, year LE, month, day, hour, min, sec, weekday, 0,0,0 | `[driver]` `SysParam_Thread`; `[hw]` volume visibly applied at 65%; `[studio]`; `[web]` for the 11-byte sibling | **Confirmed byte-for-byte.** This is the strongest claim in the set |
| 6 | S98 sends volume + time and leaves CPU/memory zero | `[driver]` `SysParamMask=5`; model config table in `rk-s98-native-driver.md` | **Confirmed.** Our zeros at [1],[2] are correct for this model |
| 7 | 11-byte clock-only form is available and **safe** | `[community]`/`[studio]`; **not** in `[driver]`, which always sends `0x0E`; `[hw]` test 2026-11-04 | **Refuted on hardware.** With the LCD at 46%, an 11-byte write reset the displayed volume to 0%. It is kept only as `--clock-only` (test-only). The default reuses the last successfully read volume, or refuses to write |
| 8 | 12/24-hour display is a profile field, not a clock-packet field | `[web]` `boardProfile.TimeFormat`, field index 47 (`1`=24h, `0`=12h), applied via `getProfile(0)` + `04`; model config table in `rk-s98-native-driver.md` has no such key; `[driver]` `SysParam_Thread` has no such byte | **Confirmed: out of scope for v1.** RMW of the profile blob is the only way; the field's byte/bit offset is still unverified |
| 9 | Dongle commands use report 19, 20-byte output reports via `WriteFile`, 14-byte chunks, additive checksum, 500 ms timeout | `[driver]` `CDev3632::AccessData` / `SendData_3632`; `[web]` dongle entry: `0xFF02`/usage 2/report 19 | **Confirmed and implemented.** Exact packet: `13 cmd count index (flags<<4|len) 14 bytes sum`; checksum is the sum of bytes 0–18, **not** `0xFF - sum`. The ack echoes `cmd` in byte 1 and sets bit 7 of byte 2 on error. The driver writes 0x14 bytes with `WriteFile`, waits 500 ms, and retries up to three times; `GetData_3632` ignores reports whose byte 1 does not match. Report 6 remains the image path, not the command path |
| 10 | Transfer size is 520 for a 519-byte channel, 1032 for a ≥1000-byte channel | `[driver]` only ever uses 520 for `0b`; the ≥1000 rule came from the original brief; `[hw]` report 9 / 519 | **The 1032 branch is unused and now unreachable.** A `0b` clock only goes to an exact 519-byte channel, so the transfer is always 520. The 1031-byte channel is the display path and is never a clock target |
| 11 | GIF frame cap is 60 | `[driver]`/model config table in `rk-s98-native-driver.md` `MaxScreenFrame=60`; web UI allows 100; driver code default 64 | **60 for this model.** The model config value beats both the code default and the web UI. GIF is out of scope |
| 12 | Display chunk checksum is `0xFF - sum(data)` | `[driver]` computes `0xFF - sum`; `[web]` uses `sum & 0xff`; `KB.ini` `ScreenCRC=0` | **Unresolved.** The two forms disagree, and with `ScreenCRC=0` the driver may not enforce either. Do not implement until a hardware test distinguishes them |
| 13 | The official driver polls every 1 s and writes only on change | `[driver]`/model config table `SendSysParam=1000`, `SendOnlyDataChanged=1` | **Confirmed, and a deliberate divergence.** We push on events (≈250 ms) and on a 300 s safety tick. That is lower latency for volume and far fewer writes, but **worse** than 1 s when `pactl subscribe` is unavailable. Consider a 60 s tick in that degraded mode |
| 14 | Push time when the keyboard opens | `[driver]`/model config table `SendTimeOnOpenKB=1` | **Confirms our startup + inotify-replug push** |
| 15 | Weekday is Sunday = 0 | `[studio]` `(python_weekday+1)%7`; `[community]`; `[web]` computes the same; `[driver]` stores a weekday at [10] without stating the base | **Confirmed by three independent implementations**; our unit test pins it |
| 16 | Firmware version is `2117` | earlier notes; model config table `VerNeedToUpdate=0x2108`, `.upf` name `…V90.0f.1.00` | **Not a conflict, different fields.** The installer's version gate is not the keyboard's firmware revision. Record the actual revision with `--verbose` output if it ever matters |
| 17 | The Bluetooth HID interface exposes the same 519-byte vendor clock channel | `[hw]` paired 2026-11-04: `/dev/hidraw6`, `HID_ID=0005:046D:B35A`, `HID_NAME=RK-S98RGB`, 331-byte report descriptor | **Refuted for HID.** The descriptor has **zero Feature main items** (maximum feature size 0), so a 519-byte `0b` feature report cannot exist over BT. Its only vendor item is a 1-byte **Input** report 3 on page `0xFF00`; its only Output is report 2 (keyboard LEDs). A proprietary BLE GATT service exists, but it does not accept the `0b` frame (claim 18) |
| 18 | The vendor GATT service `f200`/`f202` accepts the dongle `0b` frame | `[hw]` BlueZ GATT on the paired node: service `0000f200`, one characteristic `0000f202` (read, write, write-without-response; MTU 23; reads nine zero bytes); writes tested 2026-11-04 | **Refuted.** A write *request* is rejected with ATT `0x13` (Value Not Allowed); write *commands* succeed at the ATT layer, but both the 20-byte frame (with `0x13`) and the 19-byte frame (without) were ignored: fake `2027-01-02 12:34:56` / 47% and `13:45:57` / 49% left the LCD at the current time and 0%. HID vendor input report 3 (`char001c`) did not notify in response. The pipe's real protocol is unknown |
| 19 | The vendor web app can configure the RK-S98 over Bluetooth | `[re]` `assets/index-Cn9uWLGV.js`, `kO.js`, `pO.js`, `p4e.js` | **Refuted for this model.** The app has a generic BLE transport (`reportId=6`, payload prefixed with `0x55`), but the RK-S98 protocol constructor (`kO.js`) sets `connectType=Pt.USB`; the USB/dongle protocols `pO.js`/`p4e.js` also have no Bluetooth path. The TFT/LCD menu is hidden for Bluetooth/Dongle. The generic BLE code is for other protocol families, not the S98 |
| 20 | Restricting the udev rule to interface `01` keeps the key interface private | `[hw]` `src/fixtures/s98-vendor.bin`, `/dev/hidraw4`, `/dev/input/by-id/...-if01-event-kbd` | **Refuted.** Interface `01` declares report 4 as a full NKRO keyboard: 8 modifier bits + a 104-key bitmap (the report-4 block at `0x52`–`0x8c` in the fixture), plus system/consumer/mouse inputs. The kernel creates `if01-event-kbd`. `uaccess` grants every session process read access; `0660` grants it to every group member. Either can read raw keystrokes. Fix: wired `MODE="0620"` (write-only; `HIDIOCSFEATURE` works on `O_WRONLY`), dongle `0660` (acks need reads; its key interface is `00`) |
| 21 | A 519-byte feature channel is enough to identify an RK-S98 | `[driver]` `Cfg.ini` `DevName*`, `[web]` device table | **Refuted.** `258a` is shared; `0x01ff` is RK987 2.4G and `0x00c5` is RK-S108, not S98. The descriptor shape does not prove that command `0x0b` has the same meaning. Writes to unknown PIDs are now opt-in (`--allow-unknown`) |
| 22 | A dongle ack can be recognised by byte 1 alone | `[driver]` `GetData_3632`; `[hw]` shared vendor interface | **Refuted.** The ack must first match report ID `0x13` and the command, then test bit 7. A keyboard report with a key bit in byte 2 otherwise looks like `DongleRejected`; a report whose byte 1 happens to equal the command looks like a success. `waitAck` now filters in that order |
| 23 | Any `poll` timeout means a push deadline expired | `[code]` daemon loop | **Refuted.** The 10 s `pactl subscribe` retry is also a poll deadline. The old code pushed on every timeout, so a missing `pactl` caused a HID write and two child spawns every 10 s instead of every 300 s. `fired` is now set only by a tick/DST/debounce/clock-jump deadline |
| 24 | The last successfully read volume may be reused indefinitely | `[code]` volume policy | **Refuted as a policy.** A dead PipeWire would keep the LCD at the last value forever with no diagnostic. The cache now expires after 10 minutes; after that `VolumeUnknown` skips the push and is rate-limited |
| 25 | A `TZ` value is always a zoneinfo path | `[code]` `clock.now` | **Refuted.** `TZ=EST5EDT,M3.2.0,M11.1.0` was joined onto `/usr/share/zoneinfo` and fell back to UTC. POSIX strings are now parsed directly, including their DST rules |

## Conflicts, and how they were resolved

**Dongle transport.** The community notes said "report 6 (1032-byte feature) +
report 19 (20-byte output with CRC)". The vendor driver and the vendor web app
both describe a report-19 *output* path for commands. Resolution: report 19 is
the command transport; report 6 is not proven to carry commands and is likely
the image path. `rksync` implements the report-19 path (`src/dongle.zig`) and
never sends a wired frame to a dongle. The dongle path was exercised on
2026-11-04 on `258a:0150` / `/dev/hidraw4` (interface `01`): `sync --volume 42`
completed in about 30 ms and the LCD updated; the ack bit-7 rule comes from the
driver plus that test. The receiver's report descriptor has not yet been
captured, so whether interface `01` also declares a keyboard collection is
still open.

**Frame cap.** Code default 64, web UI 100, model config 60. Resolution: the
per-model config wins for the S98. Out of scope here.

**Checksum.** `0xFF - sum` vs `sum & 0xff`. Resolution: leave unresolved; the
model config disables checksum enforcement, so there is nothing to test against
until a GIF write is attempted with verification on. Out of scope here.

**11-byte form.** Only the two third-party clients use it. Resolution after the
2026-11-04 hardware test: it is **not** a "leave the volume alone" form; it
zeroes the LCD's displayed volume. It is kept only behind `--clock-only` for
reproduction, and normal runs send 14 bytes with a real or last-known volume
(or skip the push).

## Gaps in the evidence

- The 27 MB REA evidence and 39 MB Ghidra snapshot are **not** in git. Claims 1,
  3, 5, 9, 11, 12, 13, 14 rest on the decompiled excerpts quoted in
  `rk-s98-native-driver.md`. If those excerpts are challenged, the raw artifacts
  must be regenerated from installer V4.6.
- No claim here is firmware-side. Every "the device does X" statement ultimately
  rests on `[hw]` or on the vendor's own client, not on disassembling firmware.
- The BLE GATT service was enumerated (`f200`/`f202`) and the `0b` frame was
  tested: it is accepted by the ATT layer but ignored by the keyboard. The
  service's actual protocol (possibly OTA or configuration) is unknown; do not
  assume it speaks `0b`.
- The 12/24-hour profile field offset is still unknown. Turning it into code
  requires reading profile 0 twice (before/after toggling on the device) and
  diffing; do not infer the bit position from the field index.

## What this changed in the spec

1. §3.3 header labels now use the driver's names (`subcmd`, `slot`, `pkgCount`,
   `pkgIndex`). Bytes unchanged.
2. §4.2 dongle description corrected to report 19 output reports; the report-6
   command claim is removed, and the report-19 path is now implemented.
3. §4.1 requires an exact 519-byte clock channel; the 1032-byte/GIF fallback is
   removed. §3.5's 1032 branch is now unreachable for `0b`.
4. §3.4 and §7 mark the 11-byte form as unverified, with a hardware test path.
5. §6 implements the POSIX TZif footer (slim files), replacing the old
   "not after 2037" limitation.
6. §10.2 restricts the udev rule to the vendor interface, and §10.4 restarts the
   unit on reinstall.
7. Provenance now names the native driver as a source.
8. §10.2 uses write-only access for the wired vendor interface after report 4
   was confirmed to be an NKRO keyboard; `--uaccess` is opt-in and warned.
9. §3.1/§4.1 refuse unknown 258a PIDs by default; `--allow-unknown` is the
   override. The RK987/RK-S108 dongle PIDs are removed from detection.
10. §4.2 filters dongle acks on report ID + command, retries only timeouts, and
    drains stale reports. §13.2 stops treating a subscriber retry as a push and
    skips volume-only events when the value is unchanged.
11. §7 expires the volume cache after 10 minutes and parses pactl channels above
    255%. §6 parses POSIX `TZ` strings instead of falling back to UTC.
12. §5 accumulates per report ID (not per page) and implements Push/Pop; the
    parser is total, so the dead `MalformedDescriptor` branch is gone.

No wire byte in the `0b` path changed. The driver analysis **validated** the
packet we had already implemented; it did not overturn it.
