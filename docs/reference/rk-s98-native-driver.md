# Native driver analysis — RK-S98 (`258a:01af`)

**Subject:** `app/DeviceDriver.exe`, 2.23 MB, shipped inside
`RK_Keyboard_Software_Setup_V4.6.exe` and extracted with innoextract.
**Method:** static analysis with REA (Ghidra); 107 evidence records, 27 MB JSON
and a 39 MB snapshot, not committed (kept in the extracted V4.6 installer
workspace).
**Status:** a *behavioural* reference for what the official Windows software
sends. It is not firmware documentation and it cannot prove what the keyboard
accepts from a different host.

## What the driver does

### Transport

`CDevG5KB::AccessData` builds a **520-byte** buffer and calls `HidD_SetFeature`.
Byte 0 is the report ID; the remaining 519 bytes are the frame. This matches the
descriptor measured on this machine (report 9, 519-byte payload) and the
`HIDIOCSFEATURE(520)` transfer in the spec.

The driver does not hardcode report 9 in the code path described; the ID is part
of the buffer. Our client therefore still chooses the ID from the descriptor
(§4.1 of the spec), which is the stronger source for *this* unit.

### Frame header

`[reportID][cmd][subcmd][slot][pkgCount][pkgIndex][len LE][payload…]`

For single-packet commands `pkgCount=0x01`, `pkgIndex=0x00`. This is byte-for-byte
what the web app calls `[reportID][command][flags/request][profile slot][0x01]
[0x00][length]`. The two descriptions agree; only the names differ. The driver's
names are used in the spec from revision 3 onward.

### `SetScreenParam` (`cmd 0x0b`)

`SysParam_Thread` builds the payload exactly as the spec does:

```c
buf[0] = 0;                      // volume
memset(&buf[1], 0, 0x27);        // everything else starts zero
if (mask & 4) buf[0] = volume;
if (mask & 2) { buf[1] = cpu; buf[2] = memory; }
if (mask & 1) {                  // year..weekday at [3..10]
    buf[3] = year & 0xff; buf[4] = year >> 8;
    buf[5] = month; buf[6] = day; buf[7] = hour;
    buf[8] = minute; buf[9] = second; buf[10] = weekday;
}
SetScreenParam(buf, 0x0E);       // 14-byte payload
```

Mask bits: **1 = time, 2 = CPU/memory, 4 = volume**. The S98's `KB.ini` sets
`SysParamMask=5`, i.e. volume + time, CPU/memory zero. Our 14-byte form is
therefore the same frame the vendor driver sends for this model.

The driver always uses the 14-byte form. It never emits the 11-byte clock-only
form that Studio and the community project use; see `fact-check.md` §7.

### Display (out of scope for `rksync`)

`CDevG5KB::AccessData_Page` confirms the `0c` header. `SetGIFParam` builds the
`0d` control packet:

- byte 8 = `mode << 6 | gifIndex`
- bytes 9–10 = 16-bit frame count, LE
- bytes 11–12 = delay, LE
- 25 ms control delay

### Dongle (implemented in `src/dongle.zig`)

`CDev3632::AccessData` is a separate transport: **report `0x13` (19)**,
**20-byte output report via `WriteFile`**, 14-byte chunks, additive checksum,
500 ms timeout. This is the command path for the 2.4 GHz dongle.

The exact 20-byte packet, from `FUN_0040d7e0`:

```
[0x13][cmd][pkgCount][pkgIndex][(flags<<4)|chunkLen][chunk…][sum]
```

`SetScreenParam` (`FUN_0040de90`) calls it with `cmd=0x0b`, `flags=0`,
`len=payload_len`; the payload is the same 14-byte `SysParam` block as the wired
frame. `SendData_3632` (`FUN_0040e0f0`) writes 0x14 bytes, waits 500 ms, and
retries the write up to three times. `GetData_3632` (`FUN_0040d370`) reads
0x14 bytes and requires `byte[1] == cmd`, rejecting `byte[0] == 0xFF` and
`byte[2] & 0x80`. The checksum is the byte sum of `[0..18]`, stored at byte 19.
`rksync` implements this path and never sends a wired frame to a dongle. The
spec's §4.2 has been corrected to describe report 19 rather than claiming report
6 carries commands.

## What the model config says

The relevant `[OPT]` keys from `app/Dev/01AF/KB.ini`, summarized in the model
config table below:

| key | value | meaning |
|---|---|---|
| `SysParamMask` | `5` | volume + time; no CPU/memory |
| `SendSysParam` | `1000` | the official driver's poll interval, ms |
| `SendOnlyDataChanged` | `1` | do not write when the state is unchanged |
| `SendTimeOnOpenKB` | `1` | push time when the keyboard opens |
| `MaxScreenFrame` | `60` | GIF frame cap for **this model** |
| `DataUnitSize` | `512` | display chunk size |
| `siScreen` | `320,172` | panel resolution |
| `DefBri` / `LightUI` | `5` / `0,4,8,12,16,20` | six brightness steps, default 20 |
| `KbImgUse` | `0x0174` | this model reuses the 0174 image/layout assets |
| `VerNeedToUpdate` | `0x2108` | version gate for the updater |

There is no `TimeFormat` key. The 12/24-hour setting is therefore **not** a
KB.ini value; the web app stores it in board-profile field 47 (see
`fact-check.md` §8).

## Quality caveats

- Symbol names (`CDevG5KB`, `SysParam_Thread`) come from the binary's symbols /
  RTTI where present and are otherwise inferred. Treat the *bytes* as evidence,
  not the names.
- The driver is 32-bit Windows software; calling conventions and structure
  padding do not affect the wire frame, but decompiler output can mislabel a
  field. Every claim above was checked against at least one independent source
  (web bundle, Studio, or this machine's descriptor) before being adopted.
- The analysis is of **V4.6** of the installer. Vendor software changes; record
  the version with any future claim.
- Static analysis cannot show *firmware* behaviour. "The driver sends X" and
  "the keyboard accepts X" are different claims; `fact-check.md` keeps them
  separate.
