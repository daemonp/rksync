# rksync

`rksync` pushes the local wall-clock time and the default audio-sink volume to
the LCD on a Royal Kludge RK-S98 keyboard.

It is a single statically linked Linux binary built with Zig's standard library
only: no libc, libhidapi, libusb, D-Bus or systemd *link* libraries. It talks to
the keyboard over the vendor `SetScreenParam` command: a 520-byte HID feature
report on the wired interface, or 20-byte report-19 output reports on a 2.4 GHz
dongle.

## What it does

- Reads UTC from `CLOCK_REALTIME` and resolves the local offset with an in-tree
  TZif reader (`$TZ`, `/etc/localtime`, `/usr/share/zoneinfo/...`).
- Reads the default sink volume with `wpctl` (PipeWire), falling back to
  `pactl` (PulseAudio).
- Sends one feature report: report id 9, usage page `0xFF02`, a 519-byte
  payload in a 520-byte transfer. It requires a 519-byte clock channel; it will
  not fall back to the 1031-byte image channel or to a smaller report.
- On a 2.4 GHz dongle, uses the separate report-19 transport (20-byte output
  reports, 14-byte chunks, additive checksum, acknowledged). The wired frame is
  never written to a dongle.
- When the volume cannot be determined it reuses the last volume it read; if it
  has never read one, it refuses to write rather than guessing. The 11-byte
  clock-only form is **not** a fallback: hardware showed it resets the LCD's
  displayed volume to 0.

## Build

Requires **Zig 0.17** (0.17.0 / 0.17.1+, using the Zig 0.17 `std.Io` and
`std.process.Init` APIs). Build a single static binary:

```sh
zig build -Doptimize=ReleaseSafe
```

The binary is written to `zig-out/bin/rksync`; `ldd zig-out/bin/rksync` reports
`not a dynamic executable`. Run the test suite (no keyboard or root required):

```sh
zig build test
```

To install the freshly built binary, run `./zig-out/bin/rksync install` (the
same command works from an unpacked release tarball).

## Install

```sh
rksync install
```

This does two things:

1. Copies the binary to `~/.local/bin/rksync`, writes
   `~/.config/systemd/user/rksync.service`, then enables and starts it. Any
   `rksync.timer` left by an older revision is disabled and removed, so a timer
   and the daemon never run together.
2. Through `sudo`/`pkexec` (prompting once), writes
   `/etc/udev/rules.d/60-rk-s98.rules` and reloads udev. The default rule uses
   your **primary group** with write-only access (`MODE="0620"`) for wired
   keyboards, and read-write (`MODE="0660"`) for the 2.4 GHz receiver:

   ```
   # wired
   SUBSYSTEM=="hidraw", ATTRS{idVendor}=="258a", ATTRS{idProduct}=="01af|0174|…", ENV{ID_USB_INTERFACE_NUM}=="01", GROUP="<your primary group>", MODE="0620"
   # 2.4 GHz receiver
   SUBSYSTEM=="hidraw", ATTRS{idVendor}=="258a", ATTRS{idProduct}=="0150", ENV{ID_USB_INTERFACE_NUM}=="01", GROUP="<your primary group>", MODE="0660"
   ```

   **Why write-only:** the wired vendor interface `01` is not keyboard-free.
   Its descriptor declares report 4 as a full NKRO keyboard (8 modifier bits +
   104 keys), and the kernel creates `if01-event-kbd`. A `uaccess` rule grants
   every session process read access; a `0660` group grants it to every group
   member. Either would let those processes read raw keystrokes, bypassing
   Wayland's input isolation. `rksync` only needs
   `HIDIOCSFEATURE`, which works on an `O_WRONLY` descriptor. The dongle's
   vendor interface has no keyboard report and needs reads for its
   acknowledgements, so it is `0660`.

   `--group NAME` uses an existing group instead of your primary group (you
   may need to log out and back in). If the installer cannot determine your
   primary group, it stops and asks for `--group NAME`; it does **not** fall
   back to `--uaccess`. `--uaccess` is opt-in and **not** recommended: it grants
   the active session read access to the NKRO report. The installer and the
   generated file both warn about this.

   On distributions where users share a primary group such as `users`, every
   member of that group can send feature reports to the keyboard (for example
   lighting or profile writes). They still cannot read keys. Use `--group`
   with a private group if write access needs to be restricted too.

   The PID list is the S98 family only (see
   `docs/reference/device-ids.md`); unrelated 258a keyboards and the RK987
   `0x01ff` / RK-S108 `0x00c5` dongles are excluded. (`ENV{ID_USB_INTERFACE_NUM}`
   is used instead of `ATTRS{bInterfaceNumber}` because udev requires multiple
   `ATTRS` matches to be on the same parent device; the PID is on the USB
   device and the interface number is one level below.) Re-plug the keyboard
   afterwards.

   Re-running `rksync install` restarts the service, so an upgraded binary takes
   effect immediately.

After that no root is needed: the service runs in your user session and the
group rule gives it write access (and read access for the dongle).

## Commands

```sh
rksync status            # device, channel, access, udev rule, service state
rksync sync              # one-shot update
rksync sync --dry-run    # print the report as hex, send nothing
rksync sync --clock-only --volume 37 --dry-run   # 11-byte form
rksync sync --allow-unknown   # write a 258a PID outside the S98 family
rksync daemon            # event-driven updates (what the service runs)
rksync install           # udev rule + user service
rksync install --uaccess # old behaviour; grants read access to the NKRO report
rksync uninstall         # remove both; leaves ~/.local/bin/rksync
rksync --help
```

`sync` is safe for cron or a systemd timer. `status` opens the hidraw node in
the mode the transport needs (write-only for wired, read-write for the dongle)
to prove access actually works, closes it immediately, and prints the udev rule
path plus the `systemctl --user` state. For a wired node it also checks whether
the node is readable and warns `WARNING: readable; re-plug to drop the old ACL`
(the old `uaccess` grant is an ACL that survives a rule rewrite until re-plug).
It exits 1 when no keyboard is present.

## Why a daemon instead of a timer

An event-driven daemon updates the LCD within a second of a volume change, and
immediately when the keyboard is plugged in. A timer would either poll often
(waking the CPU for nothing) or lag behind. The daemon `poll(2)`s four sources:

- **`timerfd` on `CLOCK_REALTIME`**, armed absolutely for
  `min(now + interval, next DST transition)`. A deadline that passed during
  suspend fires immediately on resume, so resume is handled with no logind
  D-Bus.
- **`inotify` on `/dev` and `/etc`** for `hidraw*` create/delete/attribute
  events (150 ms debounce), and for `/etc/localtime` replacement, which is how a
  timezone change is noticed without waiting for the 300 s tick.
- **`pactl subscribe` stdout** (250 ms debounce), filtered to complete lines
  about `on sink #` or `on server`. `sink-input` events (a new stream, a pause,
  per-app volume) are ignored; treating them as default-sink changes would write
  to the keyboard constantly. `wpctl` has no equivalent subscription, so volume
  is read through `wpctl` and events come from `pactl`. If `pactl` is missing
  the daemon falls back to the safety tick and retries the subscriber after 10 s.
- **A realtime − monotonic step above 2 s** on every wake, which catches
  suspend/resume, NTP steps and manual `date` changes and pushes immediately.

The periodic tick remains only as a safety net (default 300 s). Every failure —
no keyboard, a root-only node, a dead `pactl` — is a steady state the daemon
waits out rather than exits on.

## The clock-only form (test only)

Hardware test, 2026-11-04: with the LCD showing 46%, a 14-byte write set it to
46%, then an 11-byte `--clock-only` write reset the displayed volume to **0%**.
So the 11-byte form is not a safe "leave the volume alone" fallback. It remains
available for reproduction:

```sh
rksync sync --clock-only --volume 46
```

Normal runs never use it. If the mixer cannot be read, `rksync` reuses the last
volume it successfully read (in the daemon); with no such value it skips the
push and exits 1. A stale clock is better than a zeroed volume.

## Caveats

- **12/24-hour display is a device setting.** The hour is always sent as
  `0-23`; the firmware renders it using the board profile's `TimeFormat` field,
  which `rksync` does not modify. Change it from the keyboard's own settings.
- **Missing POSIX footer.** A fat TZif (common on many distributions) is used up
  to its final table entry; a slim TZif is extended from its POSIX footer, so the old
  post-2037 limitation no longer applies. If a file has neither, the final offset
  is reused and `--verbose` warns once the table is more than a year stale.
- **The 2.4 GHz dongle is supported** when its descriptor declares Output report
  19 (19-byte payload). `rksync` uses the report-19 transport and never sends a
  wired frame to a dongle. Acks are filtered on report ID `0x13` and the command
  before the status bit, so a keyboard report cannot be mistaken for one; only
  timeouts are retried. The udev rule assumes the vendor interface is
  `bInterfaceNumber 01`, as on the wired S98; `status` names a descriptor
  without report 19.
- **Unknown 258a PIDs are refused by default.** `258a` is SinoWealth's shared
  vendor ID; a matching 519-byte descriptor does not prove that command `0x0b`
  means the same thing. Use `--allow-unknown` only after checking a new model.
- **The wired exit code reflects the kernel transfer, not a firmware NAK.**
  The 519-byte `HIDIOCSFEATURE` ioctl is synchronous, but no clock/status
  readback has been verified on this firmware; the vendor Studio's readback is
  for other commands. A firmware rejection that still completes the control
  transfer cannot be detected.
- **Bluetooth is not supported.** The paired BT HID descriptor (`RK-S98RGB`,
  331 bytes) declares no Feature reports, so the 519-byte `0b` frame cannot be
  sent over it; its only vendor item is a 1-byte Input report. The separate
  vendor GATT service `f200`/`f202` accepts writes but ignores both the 20-byte
  and 19-byte dongle frames; its real protocol is unknown. Use the cable or the
  2.4 GHz dongle.
- The imaging/lighting commands are not implemented; only clock and volume.
- A volume push can overlap a multi-packet image upload by Studio or the vendor
  web app. There is no shared lock; a single `0b` report is atomic, but a
  mid-upload interleave may confuse that upload.

## Uninstall

```sh
rksync uninstall
```

Stops and removes the user service, removes the udev rule through the same
`sudo`/`pkexec` prompt, and reloads udev. `~/.local/bin/rksync` is deliberately
left in place. If you run `sudo rksync uninstall`, it removes the system-wide
rule and tells you to run the command again **without** sudo, because root's
`systemctl --user` is not your session manager.

## Protocol provenance

The wire format, descriptor parsing and dongle notes were reverse-engineered
from the vendor web app and Windows driver. Evidence, confidence tags and
cross-checks live in `docs/reference/`; the behavioural contract is in
`docs/spec/rksync-spec.md`.
