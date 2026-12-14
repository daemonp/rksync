# RK-S98 wired protocol notes

Notes for a Zig implementation that talks to an RK-S98 over wired USB. This is a
record of observed behaviour and reverse-engineered framing, not an official
specification. Where sources disagree, the disagreement is called out rather
than smoothed over.

## Provenance and scope

Four sources feed this document:

- **Official web app** — <https://drive.rkgaming.com/>. Primary code reference.
  Checked **2026-11-04** against `assets/index-Cn9uWLGV.js` plus the companion
  chunks (`communication-*.js`, `firmwareVersion-*.js`, …). The bundle named in
  the previous revision, `index-CTQPyNpU.js`, now returns **404**; the site is
  rebuilt and re-chunked. Record the bundle hash (or vendor a copy) whenever
  these notes are re-verified.
- **RK-S98 Studio** — <https://github.com/Leon2209/RkS98-Studio> (MIT). This is
  where the original version of these notes came from. It is a Linux
  lighting/image configurator with its own clock and volume sync, and it ships
  the protocol implementation in `src/rks98/protocol.py`, `device.py`,
  `service.py`, and `background.py`. Its goals are lighting-first, not
  sync-first; several conclusions below are inherited from it and are marked
  accordingly.
- **Community clock project** — <https://github.com/nai-tro/rk-s98-mac-time-sync>.
  Source for the 11-byte `0b` clock layout and for the 2.4 GHz dongle report
  numbers.
- **Official Windows software** — `RK_Keyboard_Software_Setup_V4.6
  20250617.exe` (74 MB, Inno Setup), extracted 2026-11-04. The relevant files
  are `app/DeviceDriver.exe` (2.23 MB, `CDevG5KB`), `app/Dev/01AF/KB.ini`,
  `app/Dev/01AF/Update.exe`, and `app/Dev/01AF/*.upf` firmware. This is the
  native reference for the wired protocol.

  Do not confuse this with `20260527170303_9427.exe`, which is a **different**
  SinoWealth/BeiYing bootloader tool: VID `0x0603`, PID `0x1020`, 2050-byte
  (`0x802`) feature reports, and 16-bit commands such as `0x5705`, `0x7706`,
  `0x5205`, `0x7206`, `0x7505`, and `0x5A05`. It is not the RK-S98 config
  driver and cannot validate the runtime protocol.

Status tags used below:

| Tag | Meaning |
| --- | --- |
| `[web]` | Confirmed in the current official web bundle |
| `[studio]` | Implemented in RK-S98 Studio (community reference), not necessarily in the web app |
| `[hw]` | Observed on a physical `258a:01af`, firmware `2117` (inherited evidence) |
| `[driver]` | Confirmed in the official Windows `DeviceDriver.exe` or `Dev/01AF/KB.ini` |
| `[community]` | Documented by another community project (see links above) |
| `[todo]` | Not verified for our Zig client; treat as a question |

The practical consequence: the web app is authoritative for public framing and
endianness, the native driver is authoritative for the exact wire form the
official software sends, Studio is authoritative for the conservative
read/write sequences and timing, and hardware evidence is the only authority
for what the panel actually displays.

## Transport and discovery

### Wired identity

| Field | Value |
| --- | --- |
| VID:PID | `258a:01af` |
| Usage page / usage | `0xFF00` / `0x0001` (vendor-defined) |
| Feature report ID | `9` |
| Feature report payload | 519 bytes (520 on the wire including the report ID) |
| Header | 7 bytes after the report ID |

`[web]` The RK-S98 wired entry is `vendorId 0x258A`, `productId 0x01AF`,
`usagePage 0xFF00`, `usage 0x0001`; its protocol class hardcodes `fg = 9` and
allocates `Uint8Array(519)` reports.

`[studio]` The reference client enumerates `hid.enumerate(0x258A, 0x01AF)`,
keeps interfaces with `usage_page >= 0xFF00`, refuses non-`hidraw` paths, and
parses the HID report descriptor to require **feature report 9 with a 519-byte
payload** (`REPORT_SIZE - 1`). The full report buffer is 520 bytes and includes
the report ID as byte 0.

`[todo]` The community clock project reports the wired interface as **report ID
0** with a 520-byte feature report, while the web app and Studio use **report
9**. This may be firmware/interface dependent. For our client, do not hardcode
a single ID: parse the descriptor, prefer a feature report whose payload is 519
bytes, and try the declared ID before falling back.

The VID/PID can be shared with other firmware. A matching descriptor is
necessary but not sufficient for behavioural compatibility.

### Report framing

All feature reports share this shape `[web] [studio]`:

```
offset  size  field
0       1     report ID (0x09)
1       1     command
2       1     flags / request value
3       1     profile slot (0-2) for lighting; 0 for clock/version
4       1     package count (0x01 for a single-packet command)
5       1     package index (0x00 for a single-packet command)
6       2     payload length, little-endian
8       N     payload (N <= 512)
8+N     ...   zero padding to 520 bytes
```

`[driver]` `CDevG5KB::AccessData` builds exactly this frame: it memsets 520
bytes, writes the report ID, command, sub-command, slot, package count/index,
and length, copies up to 512 payload bytes at offset 8, then calls
`HidD_SetFeature(hDev, buffer, 520)`. For a single-packet command the
count/index bytes are `01 00`.

Notes:

- The web app's `setReport` arrays start at the 7-byte header and **exclude**
  the report ID (length 519). hidapi/Studio buffers are 520 bytes and
  **include** the ID at byte 0. Be explicit about which convention the Zig
  layer uses.
- Writes must be complete: a write command requires exactly `length` payload
  bytes. Reads may return a short-but-complete response.
- Profile reads commonly return **136 bytes** (`1 + 7 + 128`) rather than a
  padded 520. `[web] [studio]`
- `[studio]` `send_feature_report(buf)` then sleep ~50 ms, then
  `get_feature_report(9, 520)`. The web app waits for the feature response
  directly. Both work; Studio's delay is a conservative choice.
- `[web]` The web app's RK-S98 profile parser slices the response blindly. The
  strict header/status/length validation described below is Studio's
  (recommended) behaviour, not the web app's.

### Response validation

Recommended checks `[studio]`:

- **Error reply** (for example a rejected `8a` read):
  `data[0] == 9`, `data[1] == command & 0x7f`, `data[2] != 0`,
  `data[6:8] == 00 00`. The low direction bit is stripped, so a rejected `8a`
  comes back with command byte `0a` and a non-zero status — e.g.
  `09 0a 06 00 ...`.
- **Success (lighting reads)**:
  `data[0] == 9`, `data[1] == command` (full value, e.g. `8a`),
  `data[2] == 0`, `data[3] == slot`, `data[4:6] == 01 00`,
  `data[6:8] == length` (LE), and `len(data) >= 8 + length`.
- **Success (version query)**: byte 2 is the request flag `1`, not a profile,
  so do not apply the lighting profile check to `82`.
- Payload starts at byte 8.

Do not classify errors by transfer size alone: stale trailing bytes are
possible, and a captured rejection was only 101 bytes. Stop on malformed
responses; do not guess an alternate command.

### Wireless / 2.4 GHz (community, unverified for us)

`[community]` The clock project lists a dongle path that the web app also
models:

| Path | VID:PID | Usage | Transport |
| --- | --- | --- | --- |
| 2.4 GHz dongle | `258a:0150` | `0xFF02` / `0x0002` | Report 19 (20-byte output incl. checksum). Report 6 is the 1032-byte image feature, not a command path |
| Wired USB | `258a:01af` / `0174` | `0xFF02` / `0x0002` | Report 9 (519-byte feature, 520-byte transfer). Report 0 is the legacy/test form |

`[web]` The web bundle's RK-S98 dongle entry uses `productId 0x0150`,
`usagePage 0xFF02`, `usage 2`, and report ID `19` with 19-byte packets and a
CRC. `[studio]` Studio deliberately supports **wired only**.

`[driver]` The native driver contains a second transport,
`CDev3632::AccessData`: report ID `0x13` (19), a **20-byte output report**
written with `WriteFile`, 14-byte data chunks, and an additive checksum in the
last byte. `SendData_3632` waits 500 ms. This is the 2.4 GHz/dongle path and
is completely separate from the 520-byte `CDevG5KB` feature-report path.

`[implemented]` `rksync` drives the dongle over report 19 (`src/dongle.zig`).
The wired and dongle paths do **not** share a report builder: the wired path
sends a 520-byte feature report; the dongle path sends 20-byte output reports
with the packet layout confirmed from the driver (see
`rk-s98-native-driver.md`).

`[driver]` `GetData_3632` filters on the command before the status. `rksync`
does the same and additionally requires report ID `0x13`: a keyboard report
with a key bit in byte 2 cannot become `DongleRejected`, and a report whose
byte 1 happens to equal the command cannot become a false ack. It drains stale
reports before each write and retries only a timeout (not a rejection or an
unplug).

### Interface 01 is not keyboard-free

`[hw]` The wired vendor descriptor (`src/fixtures/s98-vendor.bin`, 304 bytes)
declares report 4 (block `0x52`–`0x8c`) as a full NKRO keyboard: 8 modifier bits
plus a 104-key bitmap, with system/consumer/mouse reports alongside it. The
kernel creates `if01-event-kbd` for the same interface. Therefore a udev rule
that grants `uaccess` or group read/write to interface `01` also lets a session
process read raw keystrokes in NKRO mode, bypassing Wayland's input isolation.

`[implemented]` The wired rule is `MODE="0620"` (group write-only);
`HIDIOCSFEATURE` works on an `O_WRONLY` fd. The dongle rule is `MODE="0660"`
because report 19 needs ack reads; its key interface is `00`, not `01`.
`--uaccess` is opt-in and warned.

### Bluetooth (HID transport not usable)

`[hw]` Paired on 2026-11-04 as `/dev/hidraw6`:
`HID_ID=0005:046D:B35A`, `HID_NAME=RK-S98RGB`,
`HID_UNIQ=ff:1d:00:31:32:05`. The report descriptor is 331 bytes and contains
**no Feature main items at all**. Its reports are:

- keyboard input 1/2 (report 2 also has the 5-bit LED output),
- vendor **input** report 3, page `0xFF00`, 1 byte,
- consumer/system input 4/5,
- consumer + vendor input 6,
- mouse input 7.

There is no 519-byte feature report and no report-19 output, so the `0b`
command cannot be sent over this HID interface.

A separate vendor GATT service does exist: service `0000f200`, with one
characteristic `0000f202` (read, write, write-without-response; MTU 23). It
reads nine zero bytes. A write *request* is rejected with ATT `0x13` (Value Not
Allowed); write *commands* are accepted, but neither the 20-byte dongle frame
(with `0x13`) nor the 19-byte form (without) changed the LCD. A fake
`2027-01-02 12:34:56` / 47% and `13:45:57` / 49% left the LCD at the current
time and 0%; the HID vendor input report 3 did not notify in response. The
pipe's real protocol is unknown (possibly OTA/configuration). `rksync` ignores
bus `0005` nodes; this is a protocol limitation, not a missing udev rule.

The vendor web app does contain a generic BLE transport: `setDataBluetooth`
uses report ID 6 and prefixes the payload with `0x55`. It is **not used for the
RK-S98**: the S98 protocol (`kO.js`) hardcodes `connectType = Pt.USB`, and the
USB/dongle protocols (`pO.js`, `p4e.js`) have no Bluetooth branch. The app also
hides the TFT/LCD menu when the connection type is Bluetooth or dongle. The
generic BLE code belongs to other protocol families, not this keyboard.

### Per-model configuration (`Dev/01AF/KB.ini`)

`[driver]` The S98 entry is `app/Dev/01AF/KB.ini`. Fields relevant to this
project:

| Key | Value | Meaning |
| --- | --- | --- |
| `Psd` | `6,0,0,0,0,23` | Six-byte identity compared against the keyboard and screen interfaces |
| `VerNeedToUpdate` | `0x2108` | Firmware version used by the update check |
| `NoUpdate` | `1` | This package offers no firmware update |
| `SendSysParam` | `1000` | Status/volume timer, milliseconds |
| `SysParamMask` | `5` | Volume (bit 2) + time (bit 0); CPU/memory off |
| `SendTimeOnOpenKB` | `1` | Send a time packet on connect |
| `ShowScreen` / `RGBScreen` | `1` / `1` | TFT present and RGB |
| `MaxScreenFrame` | `60` | S98 frame cap |
| `DataUnitSize` | `512` | Display chunk size |
| `siScreen` | `320,172` | Display geometry |
| `DrawFrameTime` | `180` | Display timing |
| `LightUI` / `LightHW` | `0,4,8,12,16,20` | Six brightness steps |
| `DefBri` | `5` | Default step index → 20 |
| `DefLedIndex` | `10` | Default effect index |
| `LedOpt1..20` | see file | Per-effect UI capabilities |

The matching firmware is
`KB_762_1_v258A_p01AF_F90_8818_V90.0f.1.00.upf`.

## Commands

| Command | Purpose | Payload | Source |
| --- | --- | --- | --- |
| `82` | Read firmware version (`getPassword`) | 10 | `[web] [studio]` |
| `84` | Read profile | 128 | `[web] [studio]` |
| `04` | Write profile | 128 | `[web] [studio]` |
| `8a` | Read effect colour table | 420 | `[web] [studio]` |
| `0a` | Write effect colour table | 420 | `[web] [studio]` |
| `0b` | Clock / screen status | 11, 14, or 25 | `[community] [studio] [driver] [hw]` |
| `0d` | Display transfer control | 5 | `[web] [studio]` |
| `0c` | Display frame chunk | up to 512 | `[web] [studio]` |

The web app exposes `84/04/8a/0a` for lighting and `0d/0c` for the display.
It does **not** implement `0b`; the clock/volume commands come from Studio, the
community clock project, and the native driver (`CDevG5KB::SetScreenParam`).

## Lighting and colours

### Profile slots

`[web]` The slot is masked with `3 & slot` in the header (so 0-3 are
representable). `[studio]` Studio restricts the slot to **0, 1, 2** and calls
them profiles 1-3. `[hw]` All three slots were read successfully. The desktop
UIs use slot **0** and expose no profile selector; the RK-S98 lighting
component fixes its profile index at `0`.

Treat 0-2 as valid and 3 as unverified.

### Profile layout (128 bytes)

`[web] [studio]` Relevant fields:

| Byte | Field | Notes |
| --- | --- | --- |
| 5 | `LedParameterType` | `0` = per-effect parameters; `1` = global parameters |
| 6 | `LedBrightness` | Used when byte 5 is `1` |
| 7 | `LedSpeed` | Used when byte 5 is `1` |
| 8 | `LedColor` | Used when byte 5 is `1` |
| 9 | `LedModeSelection` | `1` selects SelfDefine / per-key lighting |
| 10 | `LedMode` | Effect ID (see below) |
| 56.. | Per-effect parameters | Only when byte 5 is `0` |

Per-effect parameters (`LedParameterType == 0`) are two bytes each, starting at
byte 56 `[web] [studio]`:

```
byte 0: brightness (0-20; factory uses 20)
byte 1: high nibble = speed (0-4)
        low nibble  = colour/palette value
```

Effect `e` is at `56 + e * 2`. The web app supports entries for effects
`0..17` (`sPe = 56`, `aPe = 17`). The Off slot may contain `FF FF` sentinels
rather than real parameters `[studio]`.

Global parameters (`LedParameterType == 1`) are at bytes 6, 7, 8:
brightness, speed, colour. The web UI branches on this; Studio decodes both.
Support both if the firmware is not known to be type 0.

### Effect IDs

`[web] [studio]`:

| ID | Effect | ID | Effect |
| --- | --- | --- | --- |
| 0 | Off | 9 | Fading trail |
| 1 | Static | 10 | Snake |
| 2 | Breathing | 11 | Neon stream |
| 3 | Rainbow | 12 | Reactive |
| 4 | Flash away | 13 | Sine wave |
| 5 | Raindrops | 14 | Side scan |
| 6 | Rainbow wheel | 15 | Windmill |
| 7 | Ripple | 16 | Waterfall |
| 8 | Twinkling stars | 17 | Blossoming |

The web enum additionally defines `SelfDefine = 18` (per-key lighting) and
`Music = 19`. The previous revision's "17 effects plus Off" is accurate for the
built-in effects but omits these two modes.

### Brightness and speed

`[web]` The current RK-S98 lighting slider is `min: 1, max: 20`; the UI writes
`brightness - 1`, so the stored range the slider can produce is **0-19**.
`[studio]` Studio validates **0-20** and speed **0-4**.
`[web]` The bundle's default profile also stores effect 11 as active, brightness
19 for Static (effect 1), brightness 20 for effects 2-17, and `FF FF` in the Off
slot. `[hw]` The factory readback agrees that brightness 20 is present.

So 20 is real even though the web UI cannot select it. Accept 0-20. Speed 0-4;
the web slider produces 1-4.

`[driver]` The native S98 `KB.ini` exposes six brightness steps:
`LightUI=0,4,8,12,16,20` and `LightHW=0,4,8,12,16,20`, with `DefBri=5`
(→ 20). This confirms 20 as a real level and explains why the web slider and
the native UI differ: the native UI steps through six calibrated values, not a
continuous 0-19 range.

### Colour / palette nibble — unresolved

`[studio]` Studio maps the low nibble as:

```
0 Red   1 Green   2 Blue   3 Yellow   4 Pink   5 Cyan   6 White   7 Multicolor
```

`[web]` The web app does **not** implement that table. It writes only two
values, treating the nibble as a boolean:

```js
setLedParam(effect, { brightness, speed, color: mixing ? 7 : 0 })
mixing = color > 0
```

The only explicit palette table in the current bundle is a different code path
and is **1-based**:

```
1 Red   2 Green   3 Blue   4 Yellow   5 Cyan   6 Pink   7 White
```

Those two orderings are not compatible: Studio has Pink at 4 and Cyan at 5;
the web table has Cyan at 5 and Pink at 6. Also, if 0 meant "Red", the web
app's custom-colour path (which sets `LedColor = 0` and supplies RGB elsewhere)
would not work.

`[todo]` Do not ship the 0-based palette as fact. For the Zig client, treat the
nibble as:

- `0` — custom / table colour (the web app's interpretation),
- `7` — full-colour / multicolour,
- `1..6` — possible built-in palette indices, mapping unresolved.

Verify with a controlled sweep on firmware `2117` before encoding a palette.

### Effect colour table (420 bytes)

`[web] [studio]`:

- 420 bytes = **20 slots × 21 bytes**. `[driver]` The S98 `KB.ini` has
  `LedOpt1..20`, confirming 20 effect slots.
- Each slot begins with an RGB triple at offset `effect * 21`; the remaining
  18 bytes are unused/unknown.
- Static is effect 1, so its triple is at **offset 21**.
- The web bundle's size constant is written as `3 * 7 * 20`, which is
  arithmetically 420 but misleading; the accessor is `index * 21` with 20
  entries.
- `0x8a` reads the table; `0x0a` writes the full table.

`[hw]` Lighting writes to the default effect and a custom Static
`RGB(0,132,255)` were confirmed by eye. This is not hardware readback of the
table.

### Built-in-colour effects

`[studio]` Rainbow (3), Windmill (15), and Waterfall (16) use their own colours.
Studio refuses a custom colour for these and preserves the low nibble already
stored in the profile when applying other changes.

`[driver]` The S98 `KB.ini` `LedOpt1..20` lines mark effects 3, 15, 16, and
**17** with `random=0, colornum=0`, which suggests Blossoming (17) also uses
built-in colours. Treat 17 as a candidate for the fixed-colour set and verify
it on hardware before encoding the restriction.

`[web]` No equivalent per-effect special case is visible in the RK-S98 lighting
component; it writes the selected effect's colour unconditionally. `[hw]` The
"retains its stored colour byte" behaviour is therefore a hardware/Studio
observation, not a web-app rule.

### Custom colour write sequence

`[studio]` Ordered, conservative sequence:

1. Read profile (`84`) and try the colour table (`8a`).
2. If the table is readable, use it; otherwise fall back to the locally saved
   420-byte table, or a default table that cycles the seven standard colours
   across the 20 slots.
3. Set the selected effect's first triple to the desired RGB.
4. Set `palette_index = 0` (custom), update the profile's effect parameter and
   `LedModeSelection = 0`, `LedMode = effect`.
5. Write the full table (`0a`), wait ~100-200 ms.
6. If the table was readable, read it back (`8a`) and compare.
7. Write the profile (`04`), wait ~100-200 ms.
8. Read the profile back (`84`) and compare.

`[hw] [web]` Custom-colour traffic from the official colour wheel confirms that
a full `0a` write is followed by a profile write. The web component's colour
picker writes the table on `onPicked`; profile writes happen when the effect,
brightness, or speed changes. Do not assume every table write is immediately
followed by a profile write in all flows — but the safe sequence above is
table first, then profile.

Local history `[studio]`:

- Updated only after a successful transfer and profile verification.
- Per local profile, not per physical keyboard.
- Built-in palette changes do not write the table.
- Read/refresh operations never send local colours.
- Palette index 0 cannot distinguish "Red" from "custom RGB"; outside changes
  can make a saved custom preference stale.
- No safe partial-table update or alternative read is verified.

A custom-colour write replaces the whole table and can overwrite colours set by
other software. Do not run two configurators at once.

### Rejected `8a` reads

`[hw] [studio]` The development firmware rejects `8a` through both hidapi and
the official page's WebHID. The rejection is an error reply such as
`09 0a 06 00 ... 00 00`: the command byte has its direction bit stripped, the
status is 6, the profile/count is not echoed, and stale trailing bytes can
occur (a 101-byte response was captured). Studio treats
`command == 0x8a && status == 6` as "table readback unavailable" and switches
to write-only custom colour using local history. No alternate read command is
guessed.

## Firmware version

`[web] [studio]` The wired `getPassword` query is exactly:

```text
09 82 01 00 01 00 0a 00
```

That is report 9, command `82`, request flag `1`, slot/byte3 `0`, byte4 `01`,
byte5 `00`, length `10` LE.

`[web] [studio]` Response bytes **16 and 17** are the firmware version, two hex
bytes: `21 17` displays as `2117`. Studio rejects `00 00` and `FF FF` as "no
version reported". The `firmwareVersion` chunk also accepts a `V` prefix when
parsing (`V2117`).

`[web]` The web app formats the two bytes with
`toString(16).padStart(2, "0")`.

`[driver]` The native driver also compares a six-byte identity, `Psd`
(`6,0,0,0,0,23` for the S98), against both the keyboard and screen interfaces
and logs `Screen psd unmatch` on a mismatch. How this maps onto the `82`
response's `pwd` bytes is not fully decoded; do not assume it is the same
value.

`[studio]` Failure is non-fatal: the client logs it and leaves the version
unknown. The cached version is forgotten when the keyboard is unplugged, so a
firmware update is picked up on reconnect. `[web]` The web app calls the same
query from its wired initialisation path; it does not expose a separate retry.
This query is read-only and does not flash firmware.

`[driver]` The package ships a separate per-model updater at
`app/Dev/01AF/Update.exe` with
`KB_762_1_v258A_p01AF_F90_8818_V90.0f.1.00.upf`. The `82` query belongs to the
config driver, not that updater. Do not invoke the updater from the Zig sync
client.

## Clock and screen status

### 11-byte clock packet

`[community] [studio] [hw]` Command `0b` with an 11-byte payload:

```
09 0b 00 00 01 00 0b 00
00 00 00 YL YH MM DD hh mm ss ww
```

| Payload offset | Field |
| --- | --- |
| 0-2 | Three zero bytes |
| 3-4 | Year, little-endian |
| 5 | Month (1-12) |
| 6 | Day (1-31) |
| 7 | Hour (0-23) |
| 8 | Minute (0-59) |
| 9 | Second (0-59) |
| 10 | Sunday-based weekday (0 = Sunday, 6 = Saturday) |

This matches the community clock project exactly. Studio computes the weekday
as `(python_weekday + 1) % 7` (Python Monday = 0), which yields Sunday = 0.

The community project reports wired **report ID 0**; Studio and the web app use
report 9. Validate the report ID by descriptor.

No automatic clock readback has been verified.

### 14-byte volume / status packet

`[studio] [hw]` Command `0b` also accepts a 14-byte payload. For report 9 and
profile 0:

```text
09 0b 00 00 01 00 0e 00
VV 00 00 YL YH MM DD hh mm ss ww 00 00 00
```

| Payload offset | Field |
| --- | --- |
| 0 | Volume percentage, 0-100 (`0x25` = 37%) |
| 1-2 | CPU load and memory load when `SysParamMask` bit 1 is set; zero with the S98's mask `5` `[driver]` |
| 3-4 | Year, little-endian |
| 5 | Month |
| 6 | Day |
| 7 | Hour |
| 8 | Minute |
| 9 | Second |
| 10 | Sunday-based weekday |
| 11-13 | Zero |

Studio builds this as `(volume, 0, 0) + clock_payload[3:11] + (0, 0, 0)`, so the
time fields are identical to the 11-byte form.

`[driver]` The native `SysParam_Thread` confirms this layout byte-for-byte:

```c
uStack_34 = 0;                      // volume slot
memset(&uStack_33, 0, 0x27);        // CPU, memory, time, tail
if (mask & 4) uStack_34 = volume;   // [0] volume
if (mask & 2) { uStack_33 = cpu; uStack_32 = memory; }  // [1], [2]
if (mask & 1) { /* year/month/day/hour/min/sec/weekday at [3..10] */ }
SetScreenParam(&uStack_34, 0x0E);   // 14 bytes
```

The mask bits are **1 = time, 2 = CPU/memory, 4 = volume**. The RK-S98
`KB.ini` sets `SysParamMask=5`, so it sends volume and time and leaves CPU and
memory at zero. `SendSysParam=1000` is the timer interval in milliseconds;
`SendTimeOnOpenKB=1` sends a time packet when the keyboard is opened.

`[driver]` On connect, the driver also builds a **25-byte** time-only packet
(time at `[3..10]`, zeros elsewhere) and calls `SetScreenParam(buffer, 25)`.
The 14-byte form above is the periodic volume/time update. Both are sent by
the driver; only the 14-byte form has been hardware-tested.

`[hw]` On firmware `2117`, one packet at 65% visibly set the indicator to 65%;
profile 0 readback was unchanged and desktop volume stayed at 65%. Other
values, mute, persistence, and the clock's physical result for this form are
untested.

`[studio]` The legacy 11-byte clock sends zero in the volume byte. Manual "Sync
clock" uses the 14-byte form when a desktop volume is available, otherwise the
11-byte form.

`[hw]` **2026-11-04:** the 11-byte form **does** reset the displayed volume to
0%. Set the LCD to 46% with the 14-byte form, then send the 11-byte form: the
readout becomes 0%. `rksync` therefore uses it only behind `--clock-only` and
never as an "unknown volume" fallback.

No volume-only short packet, "preserve clock" sentinel, separate mute encoding,
or status readback has been verified.

### Volume-sync behaviour in the reference client

`[studio]` Useful as a model for the Zig service:

- Enabled by default (`volumeSync/enabled = true`).
- While open: connection triggers an initial volume query, and
  PulseAudio/PipeWire events (`pactl subscribe`) trigger updates.
- Volume is read with `pactl --format=json get-sink-volume @DEFAULT_SINK@`,
  using the loudest channel, rounded and clamped to 0-100. Query timeout 3 s.
- Lighting discovery/refresh is read-only; the separate volume operation
  writes status, not lighting configuration.
- Updates wait for other USB work and coalesce to the latest value.
- Transfer failures are reported without automatic retries.
- Optional default-off background service (systemd user unit) continues after
  the app closes and at graphical login.
- A process lease (`flock` under `XDG_RUNTIME_DIR`) pauses service USB access
  for the whole foreground session.
- The service asks for fresh audio state after handoff or keyboard
  reconnection.
- Its 5-second timer checks discovery/ownership; it does **not** poll volume.
  Volume changes still come from `pactl subscribe`.
- Transfer errors stop the service; `Restart=no`, no automatic restart.

## Display images

`[web] [studio]`:

- Resolution 320 × 172, **big-endian RGB565**.
- Frame size `320 * 172 * 2 = 110,080` bytes.
- Chunk size 512 bytes, so `ceil(110080 / 512) = 215` chunks per frame.
- Web app allows up to 100 frames. `[driver]` The S98 `KB.ini` sets
  `MaxScreenFrame=60` (code default 64), so use **60** for the S98 unless
  hardware proves otherwise.
- Still images and GIFs are supported by the reference client; GIF playback has
  not been physically confirmed.

### Sequence

1. **Start** — `0d` control packet:
   ```text
   09 0d 00 00 01 00 05 00
   MM CL CH DL DH
   ```
   - Byte 8: `mode << 6`, with the GIF index in the low six bits.
   - Bytes 9-10: frame count, 16-bit little-endian.
   - Bytes 11-12: delay, little-endian.
   - Payload length is 5.
   - Wire delay = requested delay − 25 ms when the request is ≥ 25 ms.
2. Wait for the start acknowledgement.
3. **Chunks** — `0c`:
   ```text
   09 0c 00 FI CI SS LL LH
   <up to 512 data bytes>
   ```
   - `FI` frame index, `CI` chunk index, `SS` checksum, `LL LH` chunk length
     little-endian.
   - **Checksum differs by source.** `[web]` uses `sum(data) & 0xff`.
     `[driver]` `CDevG5KB::AccessData_Page` uses `~sum(data) & 0xff`
     (one's complement: `0xFF - sum`). The S98 `KB.ini` leaves
     `ScreenCRC=0`, so the driver skips checksum verification. The web form
     was hardware-acked; the native form is what the official driver sends.
     Test both before fixing one in the Zig client.
   - Each chunk must be acknowledged before the next is sent.
4. **Finish** — `0d` mode 0. **Abort** — `0d` mode 2.

### Acknowledgements, retries, timeouts

`[hw] [web]` Input acknowledgements start with `09 0a 06 01` followed by a
counter (the counter is not read by either implementation). Status other than 1
is a NAK.

`[studio]` The reference client uses:

- `ACK_TIMEOUT_S = 3.0`
- `ACK_RETRIES = 3`
- Resend the current packet on a NAK, up to 3 retries.
- On timeout, fail immediately (do not retry).
- Cancellation and transfer errors attempt a mode-2 abort.
- An abort does **not** restore the previous image.

`[web]` The web app resends the current packet on a non-1 status but has **no
3-retry cap**; its wired worker uses a 180 ms window and a 1 s heartbeat, not a
3 s TFT timeout. The 3 s / 3 retry numbers are Studio's, and are the safer
choice for the Zig client.

### Final chunk length — known divergence

`[web]` The web tool computes the final chunk length as
`frame_size % 512`, which for 110,080 bytes is **0** (the last chunk is exactly
full). `[studio]` Studio slices the frame and therefore sends **512** for the
last full chunk; the development keyboard acknowledged the complete-length
transfer.

This is a real behavioural difference worth testing in the Zig client. Sending
512 is the documented-working path; do not "fix" it to 0 without hardware
evidence.

### Cleanup and timing

- Before starting, Studio drains up to 64 stale input reports with a 1 ms read.
- After finish it waits up to 0.5 s for an acknowledgement.
- Upload speed measured around **13 seconds per frame** `[hw]`.
- `[studio]` hidraw treats `read(..., timeout_ms=0)` as "wait forever"; always
  poll with `>= 1 ms`.

## Implementation checklist for the Zig client

1. **Open by descriptor, not by assumption.** Enumerate `0x258A:0x01AF`,
   require usage page `>= 0xFF00`, parse the report descriptor, and require a
   feature report with a 519-byte payload. Prefer report 9; fall back to the
   declared ID (the community clock project saw report 0).
2. **Choose one buffer convention.** Either a 520-byte buffer with the report
   ID at byte 0 (hidapi/Studio) or a 519-byte payload with the ID passed
   separately (WebHID). Document it; off-by-one errors here are easy.
3. **Frame builder.**
   - Byte 0 = report ID.
   - Byte 1 = command.
   - Byte 2 = flags/request (`1` for version, else `0`).
   - Byte 3 = profile slot.
   - Byte 4 = `1`, byte 5 = `0`.
   - Bytes 6-7 = payload length, little-endian.
   - Bytes 8.. = payload, then zero padding to 520.
4. **Validate responses.** Check command, status, slot, `01 00`, and length.
   Treat `data[1] == cmd & 0x7f && data[2] != 0 && data[6:8] == 00 00` as an
   error reply. Allow profile responses as short as 136 bytes.
5. **Endianness.** Length LE, year LE, display delay LE. RGB565 is **big-endian**
   on the wire (the web conversion does `>> 8` then `& 0xff`; Studio swaps on
   little-endian hosts).
6. **Timing.** ~50 ms between feature send and receive. ~100-200 ms after a
   colour-table or profile write before readback. 3 s ack timeout, 3 retries
   for display chunks.
7. **Input reports.** Use a positive timeout (>= 1 ms). Drain stale reports
   before a display transfer.
8. **Safety.** Verify reads after writes where the firmware allows it. There is
   no automatic rollback, and a partial write may be harmless or not — you
   cannot tell from a checksum. Do not run two configurators against the same
   keyboard.

## Open questions for the Zig project

- [ ] Which report ID does the target unit actually declare — 9, 0, or both on
      different interfaces?
- [ ] Does the Zig client need the 2.4 GHz dongle path? If so, port the
      report 6/19 framing from the community clock project.
- [ ] Resolve the palette nibble: is `0` custom/table colour or Red? Are `1..6`
      really palette indices, and in which order (Pink/Cyan conflict)?
- [ ] Confirm the final display chunk length: 512 (Studio, hardware-acked) vs
      `% 512 == 0` (web tool).
- [ ] Confirm the ack counter semantics and whether it must match anything.
- [ ] Confirm whether the 14-byte `0b` packet persists across power cycles and
      what a zero volume byte does.
- [ ] Is there any clock or status readback? None is verified.
- [ ] Is profile slot 3 real? Studio allows 0-2; the web mask allows 0-3.
- [ ] Do effects 18 (SelfDefine) and 19 (Music) appear in the profile's
      per-effect block, or only in per-key/other structures?
- [ ] What is the 18-byte remainder of each 21-byte colour slot used for?
- [ ] Does the firmware ever report `LedParameterType == 1` (global params)?
      If so, the parameter offset is 6-8, not 56.
- [ ] Confirm the display chunk checksum: `~sum(data)` (native driver) vs
      `sum(data)` (web app). `ScreenCRC=0` skips the native check, so both may
      work; test with `ScreenCRC=1` if the firmware exposes it.
- [ ] Confirm the S98 frame cap: 60 (`KB.ini`) vs 100 (web UI).
- [ ] Is Blossoming (17) fixed-colour like Rainbow/Windmill/Waterfall?
- [ ] Confirm the 25-byte connect-time status packet vs the 14-byte periodic
      packet; both are sent by the native driver.

## Hardware evidence

Inherited from RK-S98 Studio, on one wired `258a:01af`, firmware `2117`:

- All three profile slots were read successfully.
- Brightness was reduced by one step, verified, and restored.
- All 17 built-in effects plus Off were written and verified; visible changes
  were user-confirmed. Original profile bytes were restored.
- Static Red, Green, and Blue were identified and user-confirmed.
- Static custom `RGB(0,132,255)` was visibly confirmed; saved local history
  restored the app's selected colour afterward. This is not hardware readback.
- Clock sync visibly updated the local date/time.
- A single 14-byte `0b` volume/time packet set the indicator to 65%,
  user-confirmed on firmware `2117`; profile 0 readback remained unchanged.
- Firmware `2117` matched RK's web tool.
- A still-image transfer completed with all 215 chunks acknowledged.
  GIF playback has not been physically verified.

Not individually hardware-tested: writes to other profile slots, every speed
setting, custom RGB on every effect, other firmware revisions, the 2.4 GHz
dongle, and Bluetooth. Profile verification cannot prove a partly failed write
was harmless. There is no automatic rollback.

## Revision history

- **2026-11-04 (driver pass)** — Extracted the official Windows package
  (`RK_Keyboard_Software_Setup_V4.6`), analyzed `app/DeviceDriver.exe`
  (`CDevG5KB`) and `app/Dev/01AF/KB.ini`, and validated the 520-byte feature
  frame, the 14-byte volume/time packet and its mask, the `0x0c`/`0x0d`
  display layout, and the S98 frame limit. Added the `CDev3632` dongle
  transport, the `~sum` display-checksum caveat, and the six-step brightness
  table. Also documented that the `20260527170303_9427.exe` bootloader tool is
  not the RK-S98 config driver.
- **2026-11-04** — Rewritten against the live web app
  (`index-Cn9uWLGV.js`); the previously cited `index-CTQPyNpU.js` is 404.
  Corrected the palette claim, separated web-app from reference-client
  behaviour, added the `LedParameterType` variants, added the 2.4 GHz
  community data, and marked open questions for the Zig client.
- Previous revision — adopted from RK-S98 Studio's `docs/protocol.md`.
