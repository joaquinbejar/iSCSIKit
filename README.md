[![License](https://img.shields.io/badge/license-MIT-blue)](./LICENSE)
[![Platform](https://img.shields.io/badge/platform-macOS%2015%2B%20(Apple%20Silicon)-lightgrey)](https://developer.apple.com/documentation/driverkit)
[![Swift](https://img.shields.io/badge/Swift-6.0%2B-orange)](https://swift.org)
[![Stars](https://img.shields.io/github/stars/joaquinbejar/iSCSIKit.svg)](https://github.com/joaquinbejar/iSCSIKit/stargazers)
[![Issues](https://img.shields.io/github/issues/joaquinbejar/iSCSIKit.svg)](https://github.com/joaquinbejar/iSCSIKit/issues)
[![PRs](https://img.shields.io/github/issues-pr/joaquinbejar/iSCSIKit.svg)](https://github.com/joaquinbejar/iSCSIKit/pulls)

# iSCSIKit

Modern iSCSI initiator for Apple Silicon Macs — DriverKit-based, no kexts.

![The iSCSIKit window with three connected disks, and the speed and activity of the first one](docs/images/app.png)

The app window, shown with sample data.

## Why

macOS has never shipped a native iSCSI initiator. iSCSIKit fills that gap using Apple's
sanctioned userspace driver stack: a
[SCSIControllerDriverKit](https://developer.apple.com/documentation/scsicontrollerdriverkit)
extension presents remote LUNs as regular disks, while a userspace daemon
speaks the iSCSI protocol (RFC 7143) over TCP.

## Architecture

```
┌─────────────────────────────────────────────────────────┐
│ macOS storage stack (Disk Utility, APFS, /dev/diskN)    │
└──────────────────────────▲──────────────────────────────┘
                           │ SCSI CDBs
┌──────────────────────────┴──────────────────────────────┐
│ iSCSIKitDext — virtual HBA (SCSIControllerDriverKit)    │
│ App/Contents/Library/SystemExtensions                   │
└──────────────────────────▲──────────────────────────────┘
                           │ IOUserClient (async notify + dequeue/complete)
┌──────────────────────────┴──────────────────────────────┐
│ iscsikitd — userspace daemon, iSCSI over TCP (libiscsi) │
└──────────────────────────▲──────────────────────────────┘
                           │ TCP 3260
                    ┌──────┴──────┐
                    │ iSCSI target│  (NAS, SAN, tgt, LIO…)
                    └─────────────┘
```

The kernel builds every CDB; iSCSIKit only transports them. The dext queues
`SCSIUserParallelTask`s and notifies the daemon through an async IOUserClient
callback; the daemon dequeues each task (CDB + write payload inline), executes
it against the target with libiscsi's raw passthrough, and completes it back
(status + sense + read payload inline).

- **App/** — SwiftUI container app. Installs/activates the dext via
  `SystemExtensions.framework`.
- **Dext/** — `IOUserSCSIParallelInterfaceController` subclass plus the
  `IOUserClient` the daemon connects to.
- **Daemon/** — SwiftPM package. `iscsikitd` (CLI + pump) and `ISCSIKitCore`
  (Swift wrapper over [libiscsi](https://github.com/sahlberg/libiscsi):
  discovery, login, CHAP, raw CDB execution). Fully testable without any
  entitlement.

## Status

It connects LUNs as disks, reads and writes them, and takes them
through network outages. A target is read only until you allow writing to it.

> **Up to 0.8.0, use it read only.** If the NAS lost power, those versions could
> tell macOS that data was safe when the NAS had lost it, and damage the whole
> volume. 0.9.0 fixes it ([details](docs/VALIDATION-0.9.0.md)).

Tested on Apple Silicon with macOS 27.3.1, against an ASUSTOR NAS and, in virtual
machines, TrueNAS 25.10, Linux LIO and tgt, and FreeBSD `ctld`:

| What | Result |
|---|---|
| 15 hours of writes to five disks, with 20 outages and 7 hard resets of targets | No error in writing or in the files read back ([1.0.0](docs/VALIDATION-1.0.0.md)) |
| Cuts of one or both of two network paths, during writes | The disk goes on by the other; no file failed ([1.2.0](docs/VALIDATION-1.2.0.md)) |
| Power cuts of the target, TrueNAS and LIO, during writes | Nothing that was called safe is lost ([0.9.0](docs/VALIDATION-0.9.0.md)) |
| Outages of 1 to 17 s, and restarts of the target, during writes | No file failed ([0.8.0](docs/VALIDATION-0.8.0.md)) |
| Outages of up to 150 s, and 49 minutes of sleep | It recovers; a file being written can fail ([0.2.2](docs/VALIDATION-0.2.2.md)) |

Not tested: Synology and QNAP, a physical NAS losing power, paths over two separate networks, more than 15 hours
of continuous use, and writing on any macOS other than 27.3.1. iSCSI is not a backup: keep a copy of
what matters elsewhere.

- [x] Discovery, login, CHAP and mutual CHAP, multi-session, reconnection,
      sleep/wake, launchd login agent
- [x] App in English and Spanish that finds the targets of a NAS and their LUNs
- [x] Speed, response time and reconnections of each disk
- [x] Updates installed from the app, and a diagnostics file for problem reports
- [x] A choice of network interface, and several network paths to a disk at once
- [x] Dext ↔ daemon transport (async task notification, dequeue/complete)
      with an asynchronous pump: dozens of commands in flight per session
- [x] Developer ID signing, notarization, DMG; entitlement model documented
      in [docs/SIGNING.md](docs/SIGNING.md)
- [x] Read-only enforcement: default-deny CDB allowlist with service-action
      checks, DATA PROTECT sense for anything else
- [x] Transfers up to 1 MiB with software I/O. The older DMA path retains
      its single segment of 16 KiB.
- [ ] Endurance test of 72 hours: stopped after 15, without errors
- [ ] More NAS models, tested as products

> **Before you allow writing**
>
> - Use a LUN that no other computer uses. Each writable login sends a
>   LOGICAL UNIT RESET, which can abort their commands, and two computers writing
>   to the same volume damage it.
> - Writes need macOS 27.3 or later. On earlier versions the daemon stays read
>   only even if they are allowed, because write data was observed to arrive as
>   zeros.
> - On a Mac with an AppleRAID volume, erasing any disk with `diskutil eraseDisk`
>   can make macOS try to unmount the RAID too. Unmount the iSCSI disk first.

## Install a prebuilt app

With Homebrew:

```sh
brew install --cask joaquinbejar/tap/iscsikit
```

It also adds the `iscsikitd` command. Then open the app and continue with the
driver, as below. Or by hand:

Download the notarized DMG from the
[latest release](https://github.com/joaquinbejar/iSCSIKit/releases), drag
iSCSIKit to Applications, launch it, click "Install Driver" and approve it in
System Settings. Choose **Add Disk**, enter the address of your NAS, pick a
target and choose Connect. Disks are read only by default (see Status). `docs/SIGNING.md` explains how to verify
the signatures and entitlements of any build.

Version 1.2.0 ships driver build 48, the same as 0.3.0. Its code is that of
build 44. From 1.2.0 on, the app installs its updates. To upgrade from an
earlier version, first choose **Disconnect All** and turn off **Connect at
login** (up to 0.4.0, remove the login agent), and then replace the app.

## Performance

With 1.2.0, a Mac Studio M4 and an ASUSTOR AS6508T over 10 gigabit Ethernet,
through an APFS volume:

| Workload | Result |
|---|---:|
| Read, eight readers | 1120 MiB/s, what the network allows |
| Read, one reader | 312 MiB/s |
| Write, made safe at the end of each GiB | 308 MiB/s |
| Random 4 KiB reads, 32 at a time | 13267 IOPS |

How it was measured, and older figures: [docs/BENCHMARKS.md](docs/BENCHMARKS.md).

## Requirements

- Apple Silicon Mac, macOS 15+
- Xcode 26+, [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- An Apple Developer Program membership with the DriverKit development
  capabilities enabled on the dext's App ID (self-service under
  *Identifiers › Additional Capabilities*):
  `com.apple.developer.driverkit`,
  `com.apple.developer.driverkit.family.scsicontroller`,
  `com.apple.developer.driverkit.allow-any-userclient-access`

## Build

```sh
# Daemon (works today, no entitlements needed)
cd Daemon
swift build && swift test
.build/debug/iscsikitd discover 192.168.1.10

# App + dext (signed; set DEVELOPMENT_TEAM in project.yml to your team)
xcodegen generate
xcodebuild -project iSCSIKit.xcodeproj -scheme iSCSIKit build
```

## Usage

### Target URLs

Everything is addressed with libiscsi-native iSCSI URLs:

```
iscsi://[<user>[%<password>]@]<host>[:<port>]/<target-iqn>/<lun>
```

CHAP credentials for the initiator travel inside the URL. For **mutual CHAP**
(the target also authenticates itself to you), export the target's
credentials as environment variables — libiscsi picks them up automatically:

```sh
export LIBISCSI_CHAP_TARGET_USERNAME=mutualuser
export LIBISCSI_CHAP_TARGET_PASSWORD=mutualsecret
```

### Exploring targets (no driver needed)

```sh
# List every target a portal announces (SendTargets discovery)
iscsikitd discover 192.168.1.10
#   iqn.2004-04.com.example:target0
#     portal: 192.168.1.10:3260,1

# Log in and query one LUN: INQUIRY + READ CAPACITY(16)
iscsikitd info 'iscsi://chapuser%secret@192.168.1.10:3260/iqn.2004-04.com.example:target0/0'
#   device: EXAMPLE iSCSI Storage
#   capacity: 8589934592 blocks x 512 B = 4096.0 GiB

# Smoke-test the raw data path: READ(16) of LBA 0 through the exact
# execute() path `serve` uses
iscsikitd verify 'iscsi://chapuser%secret@192.168.1.10:3260/iqn.2004-04.com.example:target0/0'
#   READ(16) OK: 4096 bytes from LBA 0
```

### Bridging LUNs as disks (driver required)

```sh
# 1. Allow development-signed driver extensions (once)
systemextensionsctl developer on

# 2. Launch the app, click "Install Driver", approve it in
#    System Settings › General › Login Items & Extensions

# 3. Bridge one or several LUNs — each appears as a disk in Disk Utility.
#    Multi-target: pass N URLs, they become SCSI targets 0..N-1.
iscsikitd serve \
  'iscsi://chapuser%secret@192.168.1.10/iqn.2004-04.com.example:target0/0' \
  'iscsi://192.168.1.11/iqn.2004-04.com.example:target1/0'
#   target 0: EXAMPLE iSCSI Storage, iqn…target0 lun 0 @ 192.168.1.10:3260, 4096.0 GiB
#   target 0 registered: its LUN should appear as a disk
#   target 1: …

# Ctrl-C unregisters the targets and logs out cleanly.
```

When a session is lost the daemon logs in again and, before anything newer,
repeats two things in their original order:

- Writes that the target had answered and that no `SYNCHRONIZE CACHE` had covered
  yet. If the target restarted, it may have lost them, and it would still answer
  that everything is safe. The daemon keeps them in memory, 128 MiB per LUN plus
  what is on its way; past 64 MiB it asks for a flush itself.
- Reads, writes, `UNMAP` and `SYNCHRONIZE CACHE` that had no answer, once and
  within their deadline. Anything else is reported to macOS as failed.

If the target refuses a write that has to be repeated, the next
`SYNCHRONIZE CACHE` fails, so that the application knows. The copy is in the
memory of the daemon: it does not cover the target losing power when the Mac
loses it too, or while the daemon is not running. Waking from sleep also starts a new session.

After a long outage macOS can give up on a disk that works again: its volumes are
gone. The daemon then connects it again by itself. This does not happen
if you unmount them.

macOS does not repeat a `SYNCHRONIZE CACHE` that runs out of time: the application
gets an error. When the target takes too long, the daemon answers TASK SET FULL,
which macOS does repeat, about three times.

### Managing targets from the app

The app persists a target list and supervises the daemon for you:

1. **Add Disk** lists the targets of the NAS at the address you enter and
   the LUNs of the one you pick. It asks for a user and password (CHAP) only
   if the target does. You can also enter a full `iscsi://` address. A disk
   starts read only; turn on **Allow writing** in its details if no other
   computer uses that LUN.
2. **Connect** and **Disconnect** act on one target; the others go on. The
   app starts the daemon when it is needed and shows the state of each
   target. Select a disk and choose **Show Details** to see its activity and
   address, allow writing or remove it. Disconnecting unmounts its volumes first; if one is still busy
   after a few attempts, the target stays connected and the app says why. A target that cannot be
   reached is tried again by itself.
3. **Connect at login** registers the bundled daemon as a launchd agent
   (`SMAppService`): sessions survive quitting the app and reconnect at
   login. The agent runs `iscsikitd serve --config`, reading the same target
   list the app writes to
   `~/Library/Application Support/iSCSIKit/targets.json`, and logs to
   `/tmp/iscsikitd.log`. Turning it on or off disconnects the disks first. If
   one stays busy nothing changes: close its files and try again.
4. The driver, the logs and the path of a development daemon are in
   **Settings**. The driver can be replaced or removed only with every target
   disconnected and **Connect at login** off.
5. A target you disconnect stays disconnected at the next login. The others
   connect again.
6. Once a day the app asks GitHub for the latest version, and tells you if there
   is a newer one. You can turn this off in **Settings**. **Install** downloads
   it, checks that it has our signature and Apple's notarization, disconnects the
   disks, replaces the app and opens it again, with the disks that were
   connected. If a disk is in use, nothing changes.
7. **Save Diagnostics** in **Settings** writes a text file with the versions, the
   state of the targets and the logs. It holds the names and addresses of your
   targets, so read it before you make it public. It holds no passwords.
8. **Network**, in the details of a disk, chooses the interface of this Mac to
   reach the NAS by, and adds up to three more paths: another address of the NAS,
   another interface, or both. See below.

The app keeps CHAP passwords in the login Keychain, where only the app and
its daemon can read them. Passwords saved by versions before 0.3.0 are moved
there the first time you open the app; entries you wrote by hand in
`targets.json` stay as they are and keep working. Earlier versions of the
daemon cannot read the Keychain: after a downgrade, add those targets again.

`disks.json`, in the same folder, records which disk was first seen at each
LUN address and, since 1.1.0, its size. If the LUN there is later replaced or
resized, it is served read only until you choose **Accept This Disk** in its
details, which show the size before and now. `connections.json`
records which targets to connect at login and their place in the driver.

### Several network paths

With more than one path, the daemon keeps a session open by each one and sends
each command by the least busy. When a path fails, the disk goes on by the
others, and the path is tried again by itself. What was on its way is sent
again, after the target has confirmed that nothing of it is left to run.

- Every address has to be of the same target and LUN. The daemon checks it.
- The addresses have to belong to the same portal group of the target. Only then
  can one path end what another one left on its way.
- The target has to accept several sessions at once from the same computer.
  Most do. If it does not, the extra paths appear as not working.
- An interface that you choose is the only one used for that path. If it is not
  available, the path does not work.

By hand, in `targets.json`: `"interface": "en0"` for the address in `url`, and
`"paths": [{"address": "192.168.2.10:3260", "interface": "en1"}]` for the others.

### From a terminal

The daemon can be asked for the same from a terminal, through a socket in that folder that
only your user can open:

```sh
iscsikitd status            # --json adds totals since each disk was connected
iscsikitd connect iqn.2004-04.com.example:target0/0     # or --all
iscsikitd disconnect iqn.2004-04.com.example:target0/0
iscsikitd stop
```

## Project Layout

```
project.yml                 XcodeGen spec (app + dext targets, signing)
App/                        SwiftUI container app (dext activation UI)
Dext/                       DriverKit extension (.iig interfaces + C++)
Daemon/                     SwiftPM package
  Sources/CLibISCSI/          libiscsi 1.20.3 with four changes (LGPL)
  Sources/CISCSIKitShared/    wire protocol shared with the dext
  Sources/ISCSIKitCore/       Swift iSCSI session wrapper
  Sources/iscsikitd/          CLI daemon + IOKit client + session pump
  Tests/                      unit tests
```

## Contribution and Contact

We welcome contributions to this project! If you would like to contribute,
please follow these steps:

1. Fork the repository.
2. Create a new branch for your feature or bug fix.
3. Make your changes and ensure that the project still builds and all tests pass.
4. Commit your changes and push your branch to your forked repository.
5. Submit a pull request to the main repository.

If you have any questions, issues, or would like to provide feedback, please
feel free to contact the project maintainer:

### **Contact Information**
- **Author**: Joaquín Béjar García
- **Email**: jb@taunais.com
- **Telegram**: [@joaquin_bejar](https://t.me/joaquin_bejar)
- **Repository**: <https://github.com/joaquinbejar/iSCSIKit>

We appreciate your interest and look forward to your contributions!

**License**: MIT. The daemon includes libiscsi, under the LGPL 2.1 or later
(`Daemon/Sources/CLibISCSI`).

<!-- related-projects:start -->
## Related projects

No other repositories by the same author depend on this project, and it depends on none of them. See all repositories at <https://github.com/joaquinbejar?tab=repositories>.

<!-- related-projects:end -->
