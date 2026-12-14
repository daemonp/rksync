# RK-S98 device IDs

`258a` is SinoWealth's shared USB vendor ID. It is used by hundreds of
unrelated keyboards, so a VID match is not an identity. The PIDs below are the
RK-S98 family only.

## Sources

- `[driver]`: the official V4.6 installer's `app/Cfg.ini`, `PID=` list and
  `DevNameN=<pid>,<name>` entries. Extracted from
  `RK_Keyboard_Software_Setup_V4.6.exe` in the extracted V4.6 installer
  workspace (not committed; the installer ships the same file).
- `[web]`: the official web app's device table
  (`assets/index-Cn9uWLGV.js`, `vendorId:9610,productId:...`).
- `[hw]`: measured on the development RK-S98 (`258a:01af`, firmware 2117,
  interface `01`, report 9 / 519 / page `0xFF02`).

## Table

| PID | Direction | Name | Evidence |
| --- | --- | --- | --- |
| `0x0150` | 2.4 GHz receiver | `RK-S98` / `rk s98 24G` | `[web]` productId 336; `[driver]` dongle transport; `[hw]` report 19 acked |
| `0x01af` | wired | `RK-S98RGB-New` | `[driver]` `DevName129`; `[web]` productId 431; `[hw]` |
| `0x0174` | wired | `RK S98RGB` | `[driver]` `DevName119`; `[web]` (S98 family) |
| `0x01bf` | wired | `RK-S98RGB ISO Return Keyboard` | `[driver]` `DevName138` |
| `0x021e` | wired | `RK-S98 POR` | `[web]` productId 542 |
| `0x0223` | wired | `RK-S98 TH Keyboard` | `[driver]` `DevName184`; `[web]` productId 547 |
| `0x0224` | wired | `RK-S98 DE Keyboard` | `[driver]` `DevName179`; `[web]` productId 548 |
| `0x022b` | wired | `RK-S98 ES Keyboard` | `[driver]` `DevName187`; `[web]` productId 555 |
| `0x022f` | wired | `RK-S98 Keyboard` | `[driver]` `DevName186`; `[web]` productId 559 |
| `0x0230` | wired | `RK-S98 RU Keyboard` | `[driver]` `DevName185`; `[web]` productId 560 |
| `0x023f` | wired | `RK-S98 Keyboard` | `[driver]` `DevName190`; `[web]` productId 575 |
| `0x0240` | wired | `RK-S98 Keyboard` | `[driver]` `DevName191`; `[web]` productId 576 |
| `0x0241` | wired | `RK-S98 FR Keyboard` | `[driver]` `DevName192`; `[web]` productId 577 |

## Deliberately excluded

| PID | What it is | Why excluded |
| --- | --- | --- |
| `0x01ff` | `RK987RGB 2.4G N Keyboard` | `[driver]` `DevName88`; not an S98 receiver. It was previously misclassified as a dongle |
| `0x00c5` | `RK-S108RGB` | `[driver]` `DevName122`; not an S98 |
| other PIDs in `Cfg.ini` | hundreds of RK models | The driver's `PID=` list is a global model list, not an S98 list. Only the `DevName` entries in the table above identify an S98 |

## Policy

- `discover.known_pids` and the udev rule use exactly this table.
- An unknown `258a` PID is refused by `sync`/`daemon`; `--allow-unknown` is the
  explicit override. A matching 519-byte descriptor is necessary but not
  sufficient, because command `0x0b` is vendor-defined.
- To add a new model, add it here with a source, then update
  `discover.wired_pids`/`dongle_pids`; the udev rule is generated from those
  arrays.
