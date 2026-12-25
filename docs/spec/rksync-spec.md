# rksync — RK-S98 HID Clock/Volume Sync Requirements Spec

> **Status:** authoritative. The implementation plan argues from this document; where
> the plan and this spec disagree, this spec wins.
>
> **Revision 2** — the scheduler changed from a systemd timer to an event-driven
> user service. Rationale: a 30-minute poll leaves the LCD volume, the
> post-resume/replug clock, and DST/NTP corrections stale for up to 30 minutes, and
> volume is the most visible state on the screen. See §13.
>
> **Provenance.** The protocol was reverse-engineered from the running keyboard and
> cross-checked against three independent implementations: the vendor web app
> bundle, the vendor's native Windows driver (`DeviceDriver.exe`, installer V4.6,
> static analysis), and RK-S98 Studio. All four agree on every byte of the `0b`
> frame below. `docs/reference/fact-check.md` records each claim, its evidence,
> and the four places where the sources disagree. Verified on this machine on
> 2026-11-04 against a physically attached device:
>
> - `/sys/class/hidraw/hidraw4/device/uevent` →
>   `HID_ID=0003:0000258A:000001AF`, `HID_NAME=SINO WEALTH Gaming Keyboard`
> - `/sys/class/hidraw/hidraw4/device/report_descriptor` (304 bytes) parses to:
>
>   | report ID | feature bytes | usage page | transfer bytes | role |
>   |---|---|---|---|---|
>   | 5 | 5 | `0xFF00` | 6 | vendor misc |
>   | 6 | 1031 | `0xFF00` | 1032 | "GIF" channel |
>   | 9 | 519 | `0xFF02` | 520 | **SetScreenParam** |
>
> - `/sys/class/hidraw/hidraw2` shares the same VID/PID but exposes **no** vendor
>   channel. It is the real-world negative case for node selection.
> - `HIDIOCSFEATURE(520)` computes to `0xC2084806`, matching
>   `/usr/include/linux/hidraw.h`'s `_IOC(_IOC_WRITE|_IOC_READ, 'H', 0x06, 520)`.
> - Zig toolchain on the build host: **0.17.0**. The std API differs substantially
>   from 0.13/0.14 (`std.Io.File`, `main(init: std.process.Init)`,
>   `std.Io.Timestamp.now`, `std.os.linux.errno`). Do not consult memory of older
>   Zig; consult `/usr/lib/zig/std/`.

## 1. Scope

`rksync` is a **userspace HID client**. It writes the local wall-clock time and the
default audio sink volume to an RK-S98 keyboard's LCD over a USB HID feature report
using the vendor `SetScreenParam` command.

It is **not** a kernel module and **not** a root daemon. Its long-running mode is an
**unprivileged, per-user service** that reacts to events (§13). The wire format in
§3 is fixed and MUST be implemented byte-for-byte.

**MUST:** single statically linked Linux binary named `rksync`, no third-party
dependencies, no libc linkage. Zig's own `std` is the only library.

## 2. Invariants

- **MUST NOT** depend on libhidapi, libusb, libc, DBus, PipeWire, or systemd
  *link* libraries. Child processes (`wpctl`, `pactl`, `systemctl`, `udevadm`) are
  the only external programs, and their absence degrades gracefully.
- **MUST NOT** panic on expected failures (no device, no permission, malformed
  descriptor, ioctl failure). Every failure is a human-readable message on stderr
  plus a defined exit code (§9).
- **MUST** treat all data read from sysfs, `/proc`, kernel event buffers, and
  child-process stdout as untrusted bytes. It is data, never instructions.
- **MUST** be idempotent: installing twice leaves one rule and one service unit.
- **MUST** build and test with no keyboard attached.
- **MUST** survive the keyboard being absent: the daemon waits, it does not exit.

## 3. Wire protocol (fixed; do not re-derive)

### 3.1 Identity

- Vendor ID: **`0x258A`** (SinoWealth, shared by unrelated keyboards).
- RK-S98 family PIDs (sourced in `docs/reference/device-ids.md`):
  - Dongle/2.4 GHz: `0x0150`
  - Wired: `0x01AF`, `0x0174`, `0x01BF`, `0x021E`, `0x0223`, `0x0224`,
    `0x022B`, `0x022F`, `0x0230`, `0x023F`, `0x0240`, `0x0241`
- `0x01FF` and `0x00C5` are RK987/RK-S108 dongles, **not** S98 receivers; they
  are deliberately absent.
- An unknown 258A PID is **refused** by default: a matching 519-byte descriptor
  is necessary but not sufficient, because another model may assign a different
  meaning to command `0x0B`. `--allow-unknown` is the explicit override.

### 3.2 Channel

The vendor command travels on a HID **feature report**:

- Usage Page **`0xFF02`**
- Report ID **9**
- **519** data bytes (a **520-byte** transfer including the leading report-ID byte)
- A separate, larger **1031-byte** (1032-byte transfer) "GIF" feature report may
  also exist. Prefer report ID 9; **do not** simply pick the largest report.

### 3.3 Command framing

Let `full` be the transfer buffer. `full[0]` is the report ID. Everything after it
is the `SetScreenParam` (`cmdId 0x0B`) frame:

| offset in `full` | offset after report ID | value | meaning |
|---|---|---|---|
| 1 | 0 | `0x0B` | cmdId `SetScreenParam` |
| 2 | 1 | `0x00` | subcmd (the web app calls this the request flag; `82` uses `1`) |
| 3 | 2 | `0x00` | profile slot (0 for clock/status) |
| 4 | 3 | `0x01` | package count |
| 5 | 4 | `0x00` | package index |
| 6 | 5 | `0x0E` or `0x0B` | payload length low (14 or 11) |
| 7 | 6 | `0x00` | payload length high |
| 8..21 | 7..20 | payload | `SysParam` payload (§3.4) |
| 22..end | 21..end | `0x00` | zero padding |

The byte values are authoritative and are confirmed by three independent
sources: the vendor web app, the vendor's native `DeviceDriver.exe`
(`CDevG5KB::AccessData`), and RK-S98 Studio. The field names above are the
driver's; the web app labels the same bytes `[command][flags/request][slot]
[0x01][0x00]`. Only the names differ.

### 3.4 `SysParam` payload

**14-byte form** (volume + status; payload length byte `0x0E`):

| index | value |
|---|---|
| 0 | volume, 0–100 |
| 1 | cpu (0; ignored by the device) |
| 2 | mem (0; ignored by the device) |
| 3 | `year & 0xFF` |
| 4 | `(year >> 8) & 0xFF` |
| 5 | month, 1–12 |
| 6 | day, 1–31 |
| 7 | hour, 0–23 |
| 8 | minute, 0–59 |
| 9 | second, 0–59 |
| 10 | weekday, **Sunday = 0** (Mon=1 … Sat=6, Sun=0) |
| 11–13 | `0x00` |

**11-byte clock-only form** (payload length byte `0x0B`). **Test only:** hardware
on 2026-11-04 showed that it resets the LCD's displayed volume to 0, so it is
never used for an unknown volume:

| index | value |
|---|---|
| 0–2 | `0x00` |
| 3 | `year & 0xFF` |
| 4 | `(year >> 8) & 0xFF` |
| 5 | month |
| 6 | day |
| 7 | hour |
| 8 | minute |
| 9 | second |
| 10 | weekday |

The time fields are byte-identical between the two forms; the 11-byte form simply
omits the three leading status bytes. The 14-byte form is confirmed by the
vendor's native driver (which always sends `0x0E`), the web app, Studio, and this
hardware. The 11-byte form is sourced from Studio and the community project; it
is **not** emitted by the native driver. Hardware showed that the omitted bytes
are not "leave unchanged": the displayed volume becomes 0. Normal runs therefore
**MUST** send 14 bytes with a real or last-known volume, and **MUST NOT** send a
guessed volume. `--clock-only` exists only to reproduce the test.

**12/24-hour display is not in this packet.** Hour is always `0–23`; the firmware
renders it according to the board profile's `TimeFormat` field (`1` = 24h,
`0` = 12h), which the vendor app sets by reading profile 0 (cmd `84`), flipping
field 47, and writing it back (cmd `04`). `rksync` v1 does **not** touch the
profile: the format is a device setting, changeable from the keyboard's own
settings knob. See §18 for the extension path.

### 3.5 Transfer size

- The clock channel is an exact **519-byte** feature report → **520-byte**
  transfer. §4.1 forbids any other channel, so this is the only wired transfer.
- **Legacy mode:** report ID **0**, 520-byte transfer, same frame layout (an
  explicit user override).

The 520-byte path is the only one observed: the native driver, the web app,
Studio, and this hardware all use a 519-byte payload. The 1031-byte channel is
the display/GIF path and is never a clock target.

### 3.6 Transport

```
full = [report_id] ++ frame
fd   = open(node, O_WRONLY)       # wired
ioctl(fd, HIDIOCSFEATURE(full.len), &full)
```

The wired node is opened **write-only**. `HIDIOCSFEATURE` does not need an
`O_RDONLY` descriptor, and interface `01` also carries an NKRO keyboard report;
read permission would let a session process log raw keystrokes. The 2.4 GHz
dongle path opens `O_RDWR` because it reads report-19 acknowledgements; its
keyboard interface is `00`, not the vendor interface `01`.

Wired writes are **fire-and-forget at the application level**: the ioctl is
synchronous, but no clock/status read-back has been verified on this firmware.
The exit code reflects the kernel control transfer, not a firmware NAK. This is
deliberate; a speculative read-back that rejects a legitimate write would be
worse. The dongle path does read and validate its acknowledgement.

`HIDIOCSFEATURE(n) = (3 << 30) | (n << 16) | ('H' << 8) | 0x06`.

**MUST:** the length passed to the ioctl equals `full.len` exactly, including the
report-ID byte, or the kernel returns `EINVAL`.

**MUST** retry on `EINTR`.

Because Zig calls `ioctl` directly there is **no** 1024-byte `ctypes` cap. Do not
reproduce the Python workaround.

## 4. Device discovery

`MUST` scan `/dev/hidraw*`.

For each node `<name>`:

1. Read `/sys/class/hidraw/<name>/device/uevent`. Parse `HID_ID=BUS:VID:PID`
   (four-digit bus, eight-digit zero-padded hex VID and PID, case-insensitive) and
   `HID_NAME=` for display.
2. Reject nodes whose VID is not `0x258A`.
3. Read `/sys/class/hidraw/<name>/device/report_descriptor` (limit 4096 bytes; sysfs
   reports a 4096-byte `st_size` regardless of the real length, so use the actual
   read length, and tolerate a short final item).
4. Parse it with the in-tree parser (§5) into channels.

An unreadable descriptor on an otherwise matching node is **not** fatal: record the
node with zero channels and continue, reporting it under `--verbose`.

Unknown PID: do **not** write. Emit a refusal and exit **1**:

```
rksync: /dev/hidraw4: VID 258a PID 0x1234 is not a known RK-S98 id; refusing to guess
rksync: (use --allow-unknown only if you know this model takes the 0x0B command)
```

`--allow-unknown` opts in. `discover` still reports the node (and `status`
can show it), but `sync`/`daemon` will not send a command without the flag.

### 4.1 Node and channel selection

A *wired* node is usable only when it declares an **exact 519-byte Feature
channel**. There is no fallback:

- A 1031-byte channel is the display/GIF path; sending `0b` there corrupts the
  image stream.
- A 64–518-byte channel cannot hold the 520-byte transfer, and writing beyond
  its declared report size is `EINVAL` at best.

Among 519-byte channels, prefer `usage_page == 0xFF02`, then report ID 9. Some
firmware uses report ID 0 for the same channel (`[todo]` in
`docs/reference/rk-s98-protocol-notes.md`); that is still accepted. Ties break
on ascending `/dev/hidraw` numeric suffix for determinism. Selection prefers a
node with a **usable transport** (a 519-byte Feature channel, or report 19 on a
dongle) over a vendor-only node; otherwise a wired node with no clock channel
could shadow a working dongle.

A node without a clock channel is **not** a write target. `sync` exits **1**
with a message; `status` reports the missing channel. If several nodes match
and `--verbose`, print each rejected candidate and why.

**`--legacy` never relaxes discovery.** The node must still be present in the
scan and be a known (or explicitly allowed) 258A PID. It must also declare at
least one vendor usage page (`>= 0xFF00`), so a boot keyboard cannot receive a
report-0 frame. A `--device` path that is not in the scan is `NoDevice`, not a
"force report 0" target.

**`--device`** selects a scanned node by exact absolute path or bare `hidrawN`
name (paths with another directory prefix such as `/tmp/hidraw4` or
`tmp/hidraw4` are rejected); the scanned `/dev/hidrawN` path is then used for
the open, not the caller's string.

### 4.2 2.4 GHz dongle — driven over report 19

Only PID `0x0150` is an S98 **dongle**. Its command transport is **report 19
(0x13), a 20-byte output report** written with `write(2)` on the hidraw node.
The payload is the same 14-byte `SysParam` block as the wired frame, split into
14-byte chunks:

```
byte 0  0x13           report ID
byte 1  command       0x0B for SetScreenParam
byte 2  package count ceil(payload_len / 14)
byte 3  package index 0-based
byte 4  (flags << 4) | chunk_len   flags = 0 for SetScreenParam
5..18   chunk         zero-padded
byte 19 checksum      sum(bytes 0..18) & 0xFF
```

This is `CDev3632::AccessData`/`SendData_3632` in the native driver: `WriteFile`
of 0x14 bytes, 500 ms wait, up to three write retries. The device acknowledges
with a report whose **byte 0 is the report ID `0x13`**, byte 1 echoes the
command, and byte 2 has bit 7 clear. The ack check must filter on report ID and
command **before** the status bit: the vendor interface can also carry keyboard
and other HID input reports, and a key byte can otherwise look like a rejection
or a false ack.

- Retry only a **timeout**. A `DongleRejected` report or an unplugged device
  (`ENODEV`) is final; resending cannot fix it.
- Drain queued reports **before each write**, so a late ack from the previous
  attempt cannot satisfy the next one.
- A read error such as `ENODEV` is `DeviceNotFound`, not a generic timeout;
  `sync` and the daemon name it.

A dongle is usable only when its descriptor declares Output report 19 with at
least a 19-byte payload. The descriptor parser records Output reports separately
from Feature reports (§5). If report 19 is absent, `sync` exits **1** rather
than guessing. The wired frame is **never** sent to a dongle.

The udev rule (§10.2) grants **write-only** access to the wired vendor
interface (`bInterfaceNumber 01`) and read-write access to the dongle's vendor
interface (it needs acknowledgements). If a future dongle numbers its vendor
interface differently, the rule needs a per-model adjustment; `status` and
`--verbose` name the failure.

## 5. HID report-descriptor parser

`MUST` be implemented in-tree; no external parser.

### 5.1 Item encoding

- **Short item:** one prefix byte.
  - `size_code = b & 0x03` → data length `{0: 0, 1: 1, 2: 2, 3: 4}`.
  - `type = (b >> 2) & 0x03` → `0` main, `1` global, `2` local, `3` reserved.
  - `tag = b >> 4`.
  - Little-endian data of `size` bytes.
- **Long item:** prefix `0xFE`, then `bDataSize`, `bLongItemTag`, then `bDataSize`
  bytes. Skip the whole item.

### 5.2 Required state

- Global: Usage Page (tag `0x0`), Report Size (`0x7`), Report ID (`0x8`),
  Report Count (`0x9`), and **Push/Pop** (`0xA`/`0xB`). Push saves the whole
  global state; Pop restores it. Ignoring them leaves the wrong page/id/size
  in effect after a Pop.
- Main: Feature (`0x0B`) and Output (`0x09`). Also recognise Input (`0x08`),
  Collection (`0x0A`), End Collection (`0x0C`) enough to ignore them correctly.

### 5.3 Accumulation

For each Feature **and Output** main item:

```
bytes = (report_size * report_count + 7) / 8
```

Channels are keyed by **`report_id` alone**. A report whose fields span several
usage pages is still one report; its byte counts are summed. Keep the strongest
page seen (`0xFF02` > `0xFF00` > other) as the representative page for ranking.
Output channels use a separate list (a report may be both). `report_id`
defaults to 0 when no Report ID item has been seen. Repeated items with the same
report ID **add**.

The parser `MUST` stop cleanly at a truncated item and keep what it already parsed.
It `MUST NOT` loop forever on malformed input.

## 6. Time and timezone

The LCD shows **local** wall-clock time.

- Obtain UTC from `std.Io.Timestamp.now(io, .real)`.
- Resolve the local offset with an in-tree **TZif (RFC 8536)** reader:
  - `$TZ` unset → `/etc/localtime`.
  - `$TZ` is `""` or `"UTC"` → offset 0.
  - `$TZ` begins with `/` or contains `/` → open that file.
  - `$TZ` is a **POSIX rule** such as `EST5EDT,M3.2.0,M11.1.0` or `GMT0` →
    parse it directly (including its own DST rule). Do not join it onto
    `/usr/share/zoneinfo`; that used to fall back to UTC.
  - Otherwise → `/usr/share/zoneinfo/<TZ>`.
  - Unresolvable/unparseable → offset 0 (UTC) with a warning; never fail the sync.
- TZif v2/v3: use the second (64-bit) data block. Offset = `utoff` of the last
  transition with `transition_time <= now`; if `now` precedes the first transition,
  use the first type's `utoff`.
- **`nextTransition(after)`** `MUST` be exposed: the smallest transition time
  `> after`, or `null`. The daemon arms its timer for it (§13.1).
- **POSIX footer:** after the last explicit transition, parse the v2/v3 footer
  (`EST5EDT,M3.2.0,M11.1.0`) and derive the offset and the next transition from
  it. This is required for "slim" TZif files (`zic -b slim`), which stop their
  explicit table at the last irregular change (for `America/Detroit`, 2007) and
  rely entirely on the footer afterwards. Support `Jn`, `n`, and `M m.w.d` rules,
  explicit DST offsets, and `/time` suffixes. If the footer is absent or
  unparseable, fall back to the final table offset and, under `--verbose`, warn
  when `now > last_transition + 365 days`.

Derive civil fields from the offset-adjusted Unix seconds:

- `year`, `month` (1–12), `day` (1–31), `hour`, `minute`, `second` via
  `std.time.epoch`.
- **weekday = `(epoch_days + 4) % 7`**, which yields Sunday = 0. This is the
  encoding §3.4 requires. Verified: 1970-01-01 was a Thursday → 4; 2026-11-04 is a
  Wednesday → 3.

## 7. Volume

Read the default sink volume as a percentage:

1. `wpctl get-volume @DEFAULT_AUDIO_SINK@` — parse `Volume: 0.46`, multiply by 100,
   round half-up, clamp 0–100. Ignore a trailing `[MUTED]`; a muted sink still
   reports its level, and the LCD shows the level.
2. Fall back to `pactl get-sink-volume @DEFAULT_SINK@` — parse **every** `NN%`
   token on the `Volume:` line and take the **loudest channel** (the reference
   client does the same), clamped 0–100. Parse wider than `u8`: PulseAudio can
   report channels above 255%, and dropping them would pick a quieter channel.
3. If both fail, return **unknown**, not 0.

`read` returns `?u8`. On `null`, the writer **MUST NOT** send the **11-byte
clock-only form**. Hardware test on 2026-11-04: after a 14-byte write set the
LCD to 46%, an 11-byte write reset the displayed volume to 0%. The form is kept
only behind `--clock-only` as a reproducible test, and the command warns that it
clobbers the volume.

The default is:

1. `--volume N` if given.
2. Otherwise the mixer value.
3. Otherwise the **last volume this process successfully read**, if it is at
   most **10 minutes** old. The daemon keeps it across attempts, but a dead
   PipeWire must not keep a stale value alive forever.
4. Otherwise refuse the push with exit **1** (`VolumeUnknown`) and leave the
   LCD alone. A stale clock is better than a silently zeroed volume.

The vendor driver always sends the 14-byte form, which is consistent with this
result.

## 8. CLI

```
rksync sync [--legacy] [--dry-run] [--device PATH] [--clock-only] [--volume N] [--allow-unknown] [--verbose]
rksync daemon [--interval SECS] [--legacy] [--device PATH] [--allow-unknown] [--verbose]
rksync install [--group NAME | --uaccess] [--no-systemd] [--no-udev] [--no-copy] [--verbose]
rksync uninstall [--verbose]
rksync status [--verbose]
rksync --version | -V
rksync --help | -h
rksync help [subcommand]
```

- Unknown subcommand or flag, missing flag value → usage error, exit **2**, with a
  one-line message and a `--help` hint.
- `sync` is the one-shot primitive: discover, read volume and time, build one
  buffer, one ioctl, exit. The daemon calls the same function in-process. It is
  what a systemd timer, cron, or a human would run.
- `--dry-run` prints the fully-built buffer as hex and performs **no** ioctl and
  **no** open of the device node. It still runs discovery so the report ID and
  length are real. Output to stdout:

  ```
  rksync: dry run — report id 9, 520 bytes, /dev/hidraw4
  0000  09 0b 00 00 01 00 0e 00 2e 00 00 ea 07 0b 04 08  |................|
  0010  1a 06 03 00 00 00 00 00 00 00 00 00 00 00 00 00  |................|
  ...
  ```

  Exactly 16 bytes per line, lowercase hex, two digits, two spaces after the offset,
  ASCII gutter between `|` characters, non-printable bytes as `.`.
- `--verbose` writes discovery/selection/event detail to **stderr**, never stdout.
- `--device PATH` selects a scanned node by exact absolute path or bare
  `hidrawN` name (a path in another directory is never stripped to its basename).
  A path that is not a scanned VID 258a node is a failure, even with
  `--legacy`; it is never a guessed report-0 target.
- `--allow-unknown` opts into writing a VID 258a PID outside the S98 family.
  Without it, an unknown PID is `UnknownPid` and exits **1**.
- `--clock-only` forces the 11-byte payload. **Test only:** hardware confirmed it
  resets the LCD's displayed volume to 0; it is never the default (see §7).
  `--volume N` (0–100) bypasses the mixer and sends that volume.
- `daemon --interval SECS` sets the safety-net tick; default **300**, minimum **5**.
  `0` or a non-numeric value is a usage error.

## 9. Exit codes

| code | meaning |
|---|---|
| `0` | success |
| `1` | general failure (no device, no clock channel, volume unknown, ioctl failed, bad descriptor, child failure) |
| `2` | usage error |
| `77` | permission denied (`EX_NOPERM`) |

Permission denied includes: `EACCES`/`EPERM` on open or ioctl, and an `install` that
could neither escalate nor write the rule.

A daemon that is running normally exits only on a signal; its per-attempt failures
are logged, not reflected in an exit code.

## 10. Install

### 10.1 Self-copy

Unless `--no-copy`, copy the running executable to `~/.local/bin/rksync`:

- Source: `/proc/self/exe` readlink.
- Destination directory created if missing.
- Atomic replace (`createFileAtomic` + `replace`), preserving the executable bit.
- Skip the write when the destination already has identical bytes.
- Never copy when the source **is** the destination (same inode or same path).

`$HOME` MUST come from the invoking user. Running the whole command as root
must not write root's dotfiles: the root path handles only the system-wide udev
rule and tells the invoking user (from `SUDO_USER`) to run
`<self> install --no-udev` unprivileged for the user service.

### 10.2 udev rule

Write `/etc/udev/rules.d/60-rk-s98.rules`.

**The vendor interface is not keyboard-free.** The wired descriptor on
interface `01` declares report 4 as a full NKRO keyboard (8 modifier bits +
104-key bitmap); the kernel creates `if01-event-kbd` for it. A `uaccess` tag
therefore grants every session process read access, and a `0660` group grants
it to every group member; either can read raw keystrokes in NKRO mode. That is
the Wayland bypass this rule must not create.

The default is a group rule with **write-only** access for wired nodes. The
group is the invoking user's **primary group**; no group creation or logout is
needed because the user is already a member. `MODE="0620"` gives the group write
but not read. The dongle PID `0x0150` uses `MODE="0660"` because report 19 needs
acknowledgement reads; its key interface is `00`, not `01`.

```
# rksync — Royal Kludge RK-S98 HID clock/volume sync
# Managed by `rksync install`; removed by `rksync uninstall`.
# Wired: write-only. Interface 01 also carries an NKRO keyboard report,
# so the group must not be able to read the node.
# Group mode: the user running rksync must be a member of "<primary group>".
#   If not already a member: sudo usermod -aG <primary group> "$USER"; log out and back in.
SUBSYSTEM=="hidraw", ATTRS{idVendor}=="258a", ATTRS{idProduct}=="01af|0174|01bf|021e|0223|0224|022b|022f|0230|023f|0240|0241", ENV{ID_USB_INTERFACE_NUM}=="01", GROUP="<primary group>", MODE="0620"
# 2.4 GHz receiver: read-write because report 19 needs acknowledgements;
# its key interface is 00, so interface 01 has no keyboard collection.
SUBSYSTEM=="hidraw", ATTRS{idVendor}=="258a", ATTRS{idProduct}=="0150", ENV{ID_USB_INTERFACE_NUM}=="01", GROUP="<primary group>", MODE="0660"
```

With `--group NAME`, the same two lines use `NAME` instead of the primary group.
The named group must exist and the user must be a member (usually a re-login).

`--uaccess` is **opt-in** and insecure: it writes a single `TAG+="uaccess"` rule
for all S98 PIDs, granting the active-seat user read/write on the wired vendor
node. The installer and the generated file both warn that this exposes the NKRO
report. It exists only for users who explicitly accept that trade-off.

**Why `ENV{ID_USB_INTERFACE_NUM}`, not `ATTRS{bInterfaceNumber}`:** udev
requires multiple `ATTRS{}` matches in one rule to match the **same** parent
device. `idProduct` is on the USB device, while `bInterfaceNumber` is on the
interface below it, so a rule containing both never matches. `usb_id` (run by
`60-persistent-hidraw.rules`, which sorts before `60-rk-s98.rules`) sets
`ID_USB_INTERFACE_NUM` on the hidraw device; matching that property works.
Verify with: `udevadm test -D <dir> /sys/class/hidraw/<node>`.

**Why the PID list matters:** VID `258a` is SinoWealth's, shared by many
keyboards and mice. The list contains only the S98 family from
`docs/reference/device-ids.md`. In particular `0x01FF` (RK987 2.4G) and
`0x00C5` (RK-S108) are excluded; an unknown PID is refused by `sync` unless
`--allow-unknown` is given.

If the invoking user's primary group cannot be determined (for example `id`
is unavailable), install stops with a usage error and asks for `--group NAME`.
It must **not** silently fall back to `--uaccess`; that would turn the opt-in
keyboard-read rule into a default.

`NAME` is validated against `^[A-Za-z_][A-Za-z0-9_-]*$`; anything else is a usage
error. The rule file is written only when its bytes would change (idempotent).
`--group` without a value is a usage error. `--group` and `--uaccess` are
mutually exclusive.

Then:

```
udevadm control --reload-rules
udevadm trigger --subsystem-match=hidraw
```

### 10.3 Privilege handling

The udev phase needs root; the systemd user phase MUST NOT run as root.

Order of operations:

1. **User phase** (always, unprivileged): self-copy (§10.1) and the user unit
   (§10.4).
2. **Privileged phase**, unless `--no-udev`:
   - `geteuid() == 0` → write rule + reload in-process.
   - else re-exec self (absolute path from `/proc/self/exe`) as
     `<self> install --udev-phase [--group NAME | --uaccess] [--remove]` via:
     1. `sudo` if found on `PATH` — spawned with stdin/stdout/stderr **inherited** so
        it can prompt on the terminal. Reason: `std.process.run` forces
        `stdin = .ignore`, which makes sudo hang or fail.
     2. else `pkexec` if found — it prompts via the desktop polkit agent.
     3. else write the exact rule text (or, with `--remove`, the exact `rm`
        instruction) and the exact commands to stderr, exit **77**.
   - `--udev-phase` is internal and MUST refuse to run when `geteuid() != 0`.
   - A root invocation without `SUDO_USER` MUST pass `--group NAME` or
     `--uaccess`; otherwise it would write a rule owned by `root` that grants
     the invoking user nothing. It exits **2** with that guidance.
   - The privileged child exits `0` on success; anything else makes the parent exit
     `1` (or `77` when the child reported 77).

**No silent success.** `systemctl --user enable/restart`, `daemon-reload`, and
both `udevadm` commands are checked. A non-zero exit or spawn failure makes
`install` return an error and skip the final "installed" line; the rule may
already be written, but the user is told the install is incomplete. Commands
whose failure is expected (`systemctl disable` on a missing unit) use the
silent path.

### 10.4 systemd user unit

Unless `--no-systemd`, write mode `0644`
`~/.config/systemd/user/rksync.service`:

```ini
[Unit]
Description=Sync clock and volume to the RK-S98 keyboard LCD
After=pipewire-pulse.service pulseaudio.service

[Service]
Type=simple
ExecStart=%h/.local/bin/rksync daemon
Restart=on-failure
RestartSec=2
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=default.target
```

Then:

```
systemctl --user daemon-reload
systemctl --user enable rksync.service
systemctl --user restart rksync.service
```

`restart` (not `enable --now`) is deliberate: re-running `install` after a
binary or unit change must replace the running daemon. `enable --now` is a
no-op on an active unit and would leave the old binary in memory until logout.
`--no-copy` is allowed, but install warns when the unit's `ExecStart` binary
does not exist.

Never require root for this. Failures on machines without a user manager are
warnings, not install failures.

**Migration:** a `rksync.timer` left by an earlier version MUST be disabled
(`systemctl --user disable --now rksync.timer`) and its unit files removed, so an
upgrade does not run both a daemon and a timer.

## 11. Uninstall

**As root** (`sudo rksync uninstall`): remove the rule and reload udev, then
print the unprivileged command for the invoking user (`SUDO_USER`). Root's
`systemctl --user` is not the user's session manager, so running the user phase
as root would leave the service running. Never silently skip it.

As the invoking user:

1. `systemctl --user disable --now rksync.service`
2. Remove `~/.config/systemd/user/rksync.service` (and `rksync.timer` /
   `rksync.service` leftovers from revision 1).
3. `systemctl --user daemon-reload`
4. Remove `/etc/udev/rules.d/60-rk-s98.rules` and reload udev, through the same
   privilege escalation as §10.3. Skip silently when the rule is already absent.
5. Do **not** delete `~/.local/bin/rksync`; print a note that it was left in place.

Exit `0` even when everything was already absent.

## 12. Status

Print, to stdout:

```
Device:   /dev/hidraw4
VID:PID:  258a:01af (SINO WEALTH Gaming Keyboard)
Channel:  report 9, 519 feature bytes, 520-byte transfer (usage page 0xFF02)
Access:   ok (write-only)
udev:     /etc/udev/rules.d/60-rk-s98.rules present
Service:  active (enabled)
```

- `Access` is determined by actually opening the node in the mode the transport
  needs (wired `O_WRONLY`, dongle `O_RDWR`), then closing. Report
  `denied (remediation: run "rksync install")` on `EACCES`.
- For a wired node, also try an `O_RDONLY` open. If it succeeds, the rule is
  over-permissive (interface `01` carries the NKRO report), so append
  `WARNING: readable; re-plug to drop the old ACL`. The old `uaccess` grant is
  an ACL on the device node and persists until udev re-creates it, so a rule
  rewrite alone may not clear it.
- No device → print `Device:   not found (no VID 258a hidraw node)` to stdout and
  exit **1**.
- Service state from `systemctl --user is-active rksync.service` and `is-enabled`.
  These commands encode state in a non-zero exit **and** print it (`inactive`,
  `failed`, `disabled`, `masked`) on stdout; use that stdout. `unknown` only when
  the spawn fails or prints nothing.
- A dongle prints `Transport: 2.4 GHz dongle, report 19, 19-byte output (+1 ID)`
  instead of a Feature `Channel:` line. No transport → exit **1**.

## 13. Daemon (`rksync daemon`)

The daemon is the primary mode. It runs in the user session, unprivileged, under
`rksync.service`. It is **event-driven**, with a timer only as a safety net.

### 13.1 Event sources

One `poll(2)` over:

| fd | source | reaction |
|---|---|---|
| `timerfd` (`CLOCK_REALTIME`, `TFD_TIMER_ABSTIME\|TFD_TIMER_CANCEL_ON_SET`, `TFD_CLOEXEC\|TFD_NONBLOCK`) | safety-net tick, next DST transition, wall-clock steps/resume, debounce deadlines | push |
| `inotify` on `/dev` (`IN_CREATE\|IN_DELETE\|IN_MOVED_TO\|IN_MOVED_FROM\|IN_ATTRIB`) and `/etc` (also `IN_CLOSE_WRITE`), `IN_CLOEXEC\|IN_NONBLOCK` | a `hidraw*` node appeared/vanished/changed, or `/etc/localtime` was replaced/overwritten | debounce, then push |
| `pactl subscribe` stdout pipe | a line naming a **sink** or the **server** | debounce, then push |
| — (no fd) | realtime−monotonic jump detection on every wake | push immediately |

**Timer arming.** Deadline = `min(now + interval, next TZif transition, next
pending debounce, pending subscriber retry)`. The transition deadline is exact
(no `+1 s`): the offset lookup uses `transition_time <= now`, so the transition
is applied even when the timer fires on the same second. Because the timer is
absolute on `CLOCK_REALTIME`, a deadline that passed during suspend fires the
moment the machine resumes. That is the suspend/resume signal, with no logind
D-Bus.

**Clock-jump detection.** Every wake, compute `realtime − monotonic` and compare
with the previous sample. A delta above **2 s** means the wall clock moved (resume,
NTP step, manual `date`), so push. A **timezone** change
(`timedatectl set-timezone`, travelling) replaces `/etc/localtime` without moving
the realtime clock, so the daemon also watches `/etc` and pushes on a
`localtime` event (150 ms debounce). A `TZ` environment change still requires a
daemon restart.

**Volume debounce.** A trailing debounce of **250 ms**: the first event schedules a
deadline, subsequent events within the window coalesce into it, and exactly one push
happens when it expires. This bounds HID traffic while a volume slider is being
dragged and still guarantees the final value is written.

**Event filter.** Only a complete line containing `on sink #` or `on server`
counts. The substring `on sink` alone also matches `on sink-input #N`, which
fires for every new stream, pause, and per-app volume change; treating those as
default-sink changes would write to the keyboard constantly. Lines are buffered
across reads, because a `pactl` line can be split by the pipe. Verified on this
machine: `wpctl set-volume` emits `Event 'change' on sink #61`.

**Device debounce.** `hidraw*` inotify events schedule a re-discover after **150 ms**
(udev sets node permissions asynchronously). Any events arriving in the window
coalesce.

### 13.2 Behavior

- Push a full state (time + volume) on a **forced** trigger: startup, safety tick,
  DST transition, hotplug, clock jump, timezone change. One 520-byte feature report
  is cheap.
- A **volume-only** trigger (a `pactl` sink/server line) is skipped when the
  resolved volume equals the last value actually sent. PipeWire emits sink
  `change` events for streams starting/stopping too; without this comparison,
  every such event would cause a HID write. The mixer is still read once to make
  the comparison.
- Push once at startup before entering the loop.
- No device: log at most once per **10 minutes** at default verbosity and keep
  waiting. Never exit.
- No clock channel on a present 258a node: log at most once per **10 minutes**
  and keep waiting; never guess a report.
- Unknown 258a PID: log at most once per **10 minutes**; never write unless the
  daemon was started with `--allow-unknown`.
- Volume unreadable: reuse the last successfully read volume only while it is at
  most **10 minutes** old. If there is none, skip the push (rate-limited message)
  rather than send the 11-byte form, which resets the LCD volume. Unexpected
  errors are rate-limited the same way.
- Permission denied: print the §14 remediation once per **10 minutes**, keep waiting
  (the user may run `install` without restarting the service).
- `pactl subscribe` unavailable or its pipe reaches `HUP`: close it, log once, fall
  back to safety-tick polling, and retry the spawn after **10 s**. The retry
  deadline is part of the `poll` timeout, but a timeout is **not** a push: only an
  actual tick/DST/debounce/clock-jump deadline sets `fired`.
- ioctl or dongle-write failure: log, continue. Children run with a **3 s**
  timeout so a wedged PipeWire cannot stall the loop.
- A push that cannot find a device is not an error state; it is normal when the
  keyboard is off.

### 13.3 Signals

`SIGTERM`/`SIGINT` default-terminate the process. systemd treats those signals as a
clean stop, so `Restart=on-failure` does not restart on a deliberate stop, while its
default `KillMode=control-group` also terminates the `pactl subscribe` child. No
custom handler is required.

## 14. Module layout

One responsibility per file; `main.zig` dispatches only.

| file | responsibility |
|---|---|
| `src/main.zig` | `pub fn main(init: std.process.Init) u8`; dispatch, exit codes, help/version |
| `src/cli.zig` | pure argument parsing → tagged union; no I/O |
| `src/util.zig` | `Ctx` (io/alloc/gpa/out/err/verbose), exit codes, `runCapture`/`cLocaleEnv`, `findOnPath` |
| `src/descriptor.zig` | HID report descriptor parser, Feature and Output channel tables, selection predicates |
| `src/protocol.zig` | `SysParam`, payload, wired transfer buffer, dongle packet builder, hex dump |
| `src/clock.zig` | epoch → civil, weekday encoding, local-time orchestration |
| `src/tzif.zig` | TZif reader, POSIX footer, `$TZ` resolution, `offsetAt`, `nextTransition` |
| `src/discover.zig` | sysfs scan, uevent parse, node ranking, dongle report-19 detection |
| `src/hidraw.zig` | open, `HIDIOCSFEATURE`, `EINTR` retry, errno mapping |
| `src/dongle.zig` | report-19 output exchange, acknowledgement wait, retry |
| `src/volume.zig` | wpctl/pactl parsing and fallback |
| `src/sync.zig` | one-shot: discover → volume+time → build → ioctl; dry-run rendering |
| `src/event.zig` | inotify/timerfd wrappers, name matching, debounce state machine |
| `src/daemon.zig` | poll loop, jump detection, logging policy, subscriber lifecycle |
| `src/install.zig` | udev rule, systemd unit, self-copy, privilege escalation, uninstall |
| `src/status.zig` | `status` rendering |

## 15. Testing

`zig build test` MUST pass with no keyboard attached and no root.

Required coverage:

- `descriptor.zig`: parse the committed real descriptors
  (`src/fixtures/s98-vendor.bin` = hidraw4, 304 bytes;
  `src/fixtures/s98-novendor.bin` = hidraw2, 67 bytes). Assert the vendor fixture
  has report 9 / 519 / `0xFF02`, report 6 / 1031 / `0xFF00`, report 5 / 5; the
  no-vendor fixture has no `0xFF02` channel. Selection: `choose` returns report 9
  for the vendor fixture and `null` for the no-vendor fixture; a synthetic
  report 0 / 519 / `0xFF00` channel beats a report 9 / 1031 channel (payload 519
  beats page and size). Synthetic cases: report ID absent → 0; repeated Feature
  items accumulate; **one report ID sums fields across usage pages**; **Push/Pop
  restores the global state**; long items are skipped; truncated item is
  tolerated; `report_size=0` or `report_count=0` yields 0 bytes.
- `protocol.zig`: for a fixed `SysParam` (2026-11-04 08:26:06 Wednesday, volume 46)
  assert the exact 14-byte payload and the exact first 22 bytes of the 520-byte
  buffer, including header length byte `0x0E`; assert every remaining byte is
  zero. Assert the 11-byte test form separately (it is never a fallback).
  Assert only the 520-byte transfer is accepted (there is no 1032 clock path).
  Assert the dongle packet:
  `13 0b 01 00 0e` + the 14-byte payload + additive checksum, and a two-packet
  chunking case.
- `volume.zig`: `"Volume: 0.46"` → 46; `"Volume: 0.46 [MUTED]"` → 46;
  `"Volume: 1.00"` → 100; `"Volume: 1.37"` → 100 (clamped);
  `"Volume: front-left: 27525 / 42% / -22 dB, front-right: 65536 / 100% / 0 dB"`
  → 100 (loudest channel); a 300% channel → 100 (not dropped by `u8`);
  garbage → `null` (unknown, not zero).
- `hidraw.zig`: `hidIocSetFeature(520) == 0xC2084806`,
  `(64) == 0xC0404806`. The 1032 form is not a supported clock path.
- `sync.zig`: forced/mixer/fresh-cache/stale-cache volume policy; unknown PID
  refused and allowed; `--legacy` picks the vendor interface and refuses a
  boot-only node; an unscanned `--device` is `NoDevice` even with `--legacy`.
- `dongle.zig`: matching ack accepted; stale/different command ignored; a
  keyboard report with bit 7 set and a report with byte 1 == cmd are ignored;
  a real rejection is `DongleRejected`; stale reports are drained.
- `daemon.zig`: subscriber filtering/split lines; the scratch arena stays flat;
  `skipUnchanged` only skips a volume-only, unchanged wakeup.
- `clock.zig`/`tzif.zig`: POSIX `TZ=XXX-5` uses the POSIX offset, not UTC.
- `install.zig`: group rule is `MODE=0620` wired + `0660` dongle and has no
  `uaccess`; `--uaccess` rule warns; `printManual --remove` says `rm`;
  `runWith` reports a non-zero child.
- `tzif.zig`: parse the committed fixture (a copy of
  `/usr/share/zoneinfo/America/Detroit`); assert `offsetAt` returns `-18000` for
  both 2026-01-15T12:00:00Z and 2026-11-04T12:26:06Z (EST) and `-14400` for
  2026-07-15T12:00:00Z (EDT); assert `nextTransition` returns the next
  spring-forward instant after 2026-11-04; assert a corrupt buffer returns
  `error.InvalidTzif`.
- `clock.zig`: weekday encoding Sunday (`1970-01-04` → 0), Monday (`1970-01-05` →
  1), Wednesday (`2026-11-04` → 3); month is 1-based (`2026-11-04` → 11).
- `discover.zig`: parse `HID_ID=0003:0000258A:000001AF`; reject missing/garbled
  lines; rank a 519-byte node over a larger 1031-byte node; detect a dongle's
  report-19 Output channel; tie-break deterministically.
- `event.zig`: `isHidrawName` accepts `hidraw0`, `hidraw12`, rejects `hidraw`,
  `snd/hidraw3`, `hidrawx`; the debounce state machine fires exactly once per burst
  and reports the correct remaining timeout; `nextWake` picks the minimum of tick,
  DST transition, debounce, and subscriber retry, and never returns a negative
  timeout; `parseEvents` keeps every event in a buffer and reports
  `IN_Q_OVERFLOW`.
- `daemon.zig`: a `pactl` sink-input line is irrelevant, a sink/server line is
  relevant, and a line split across reads is not lost; the per-attempt arena
  stays flat over 100 iterations.
- `dongle.zig`: `waitAck` accepts a matching report, skips a stale one, rejects a
  bit-7 error, and times out; `buildDongle` emits the exact 20-byte packet and
  additive checksum.
- `install.zig`: exact rule text for default and `--group plugdev`; group-name
  validation rejects `bad name"`, `-x`, and empty; exact service unit text; the
  stale-timer cleanup targets the expected paths.
- `cli.zig`: `sync --dry-run` parses; `--legacy` is a bool; unknown flag →
  `error.Usage`; `--interval` without a value → `error.Usage`; `daemon --interval 4`
  → `error.Usage`.

Tests inline in each module (`test "..."`) plus `src/tests.zig` importing every
module so `zig build test` runs them all.

## 16. Build

- `zig build -Doptimize=ReleaseSafe` → static `zig-out/bin/rksync`.
- `zig build -Doptimize=ReleaseSmall` → static, smaller.
- `zig build -Dtarget=aarch64-linux-gnu` → static aarch64 (verified to cross-compile).
- `zig build test`.
- No `build.zig.zon` is required while there are no dependencies.

**Zig 0.17 API facts the implementation MUST use** (verified by compiling):

```zig
pub fn main(init: std.process.Init) u8            // init.io, init.gpa, init.minimal.args, init.environ_map
std.Io.File.stdout().writer(io, &buf)             // then &w.interface
std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(4096))
std.Io.Dir.openFileAbsolute(io, path, .{ .mode = .read_write })
std.Io.Dir.openDirAbsolute(io, "/dev", .{ .iterate = true })
std.Io.Dir.readLinkAbsolute(io, "/proc/self/exe", &buf)
std.Io.Dir.createFileAtomic(io, path, .{ .permissions = @enumFromInt(0o644), .replace = true })
af.file.writeStreamingAll(io, bytes); try af.replace(io)
std.Io.Timestamp.now(io, .real).toSeconds()        // i64
std.Io.Duration.fromSeconds(n); try io.sleep(d, .monotonic)
std.process.run(gpa, io, .{ .argv = &.{ ... } })   // stdin is ignored
std.os.linux.geteuid()
std.os.linux.ioctl(fd, request, @intFromPtr(&buf)); std.os.linux.errno(rc)

std.posix.poll(&fds, timeout_ms)
std.posix.pollfd{ .fd = fd, .events = std.posix.POLL.IN }
std.os.linux.inotify_init1(std.os.linux.IN.CLOEXEC | std.os.linux.IN.NONBLOCK)
std.os.linux.inotify_add_watch(fd, path_z, mask)
std.os.linux.timerfd_create(.REALTIME, .{ .CLOEXEC = true, .NONBLOCK = true })
std.os.linux.timerfd_settime(fd, .{ .ABSTIME = true, .CANCEL_ON_SET = true }, &.spec, null)
std.os.linux.timespec{ .sec = s, .nsec = ns }
std.posix.read(fd, buf)
```

`std.process.run` cannot feed stdin, so any command that may prompt (sudo) MUST be
spawned with
`std.process.spawn(.{ .stdin = .inherit, .stdout = .inherit, .stderr = .inherit })`
and waited on.

## 17. Acceptance criteria

1. `zig build -Doptimize=ReleaseSafe` produces a statically linked `rksync`
   (`file` says "statically linked"; `ldd` says "not a dynamic executable").
2. `zig build test` is green with no hardware and no root.
3. On this machine: privileged install, replug, then `rksync sync` updates the LCD
   clock and volume **without root**; `rksync status` reports device and service.
4. `rksync sync --dry-run` prints a correct 520-byte wired buffer, or a
   20-byte report-19 packet on a dongle.
5. With two matching `/dev/hidraw*` nodes, the vendor channel (report 9) is chosen
   over the GIF channel.
6. Actionable errors for: no device, permission denied, missing/odd descriptor,
   ioctl failure.
7. `rksync uninstall` removes the udev rule and the user unit (and any stale timer).
8. With `rksync daemon` running, changing the default sink volume is reflected on
   the LCD within **1 second**, and unplugging/replugging the keyboard re-syncs
   within **1 second** of the node reappearing.
9. A 2.4 GHz dongle with Output report 19 is driven over the report-19 transport;
   `rksync sync --dry-run` shows a 20-byte packet and the checksum. A wired frame
   is never written to a dongle.
10. A **slim** TZif (`zic -b slim`, table ending in 2007 for `America/Detroit`)
    still produces the correct 2026 summer/winter offsets from the POSIX footer.
11. Re-running `rksync install` restarts an already-running daemon, so the new
    binary is in use without a logout.

## 18. Out of scope

- Windows, macOS, BSD.
- **Bluetooth.** The paired BT interface (`RK-S98RGB`, 331-byte descriptor) has
  **no Feature reports**, so the 519-byte `0b` report cannot be sent over it;
  the only vendor item is a 1-byte Input report on page `0xFF00`. The separate
  vendor GATT service `f200`/`f202` accepts write commands at the ATT layer but
  ignores both the 20-byte and 19-byte dongle frames (verified with a fake
  time/volume; the LCD did not change). Its real protocol is unknown. Do not
  send the wired or dongle frame to a bus-`0005` node.
- Writing GIF/images to the larger channel, and all lighting commands.
- A cross-process lock against Studio or the vendor web app. They do not take an
  `rksync` lock, so a local `flock` cannot arbitrate. A single `0b` report is
  atomic at the HID level; a `0b` landing in the middle of a multi-packet image
  upload may confuse that upload, but preventing it requires cooperation the
  other tools do not offer. Documented, not silently ignored.
- Response/ack validation. Studio sends, sleeps ~50 ms, then reads report 9 back.
  v1 is fire-and-forget: the ioctl result tells us the kernel accepted the report,
  and the write is idempotent. A `--verify` mode can be added later without
  changing the frame.
- CPU/memory telemetry (bytes are sent as 0; the device ignores them).
- Controlling keyboard lighting, keymaps, or firmware updates.
- A root system daemon.
- D-Bus client implementation. logind/timedated signals are replaced by the
  realtime−monotonic jump detector (§13.1), which covers suspend/resume and clock
  steps with less code.
- A process lease (`flock`) to arbitrate against a foreground configurator. This
  tool holds no state between writes, so an overlap costs at most one redundant
  frame.
- Setting the 12/24-hour **display** format. The vendor app does it by reading
  board profile 0 (`84`, 128 bytes), flipping `TimeFormat` (profile field index
  **47**; `1` = 24h, `0` = 12h), and writing the profile back (`04`). That is a
  read-modify-write of the same blob that holds lighting and TFT settings, so a
  wrong field map can scramble the user's profile. v1 therefore leaves the format
  alone and the device renders the `0–23` hour per its own setting (the knob's
  settings menu also exposes it). Extension path: add a read-only
  `rksync profile dump`, diff profile 0 before/after toggling the setting on the
  device to confirm the byte and bit, then add `rksync clock --12h|--24h` as a
  verified RMW. Do not guess the offset.
