# Raw mode for virtual machines: is it possible?

2027-01-01, for issue #25. This comes from reading Apple's published sources
(DiskArbitration 535.0.10, IOStorageFamily 337.100.1, IOSCSIParallelFamily 352,
xnu), the SDK headers and the registry of a Mac with iSCSIKit 1.2.0. Nothing was
attached for it: what still needs a real disk is listed at the end.

## Answer

Yes, with a change in the driver. It is not a setting that the daemon alone can
offer safely.

| Question | Answer |
|---|---|
| Can automatic mounting be prevented before the disk exists? | Yes: `autodiskmount` = false in the registry, above the disk |
| Does it last through reconnections and a daemon that dies? | Yes: it belongs to the controller, not to a process |
| Can it be set for one LUN of the controller we have? | No: the kernel drops it |
| Can a VM open the disk without an administrator? | Not today. Yes with `owner-uid` or `owner-gid` in the same place |
| Can another program still mount it on purpose? | Yes, unless the daemon also refuses it |

## How macOS decides

- `diskarbitrationd` looks for `autodiskmount` in the disk and in everything
  above it (`DADisk.c`, `DADiskCreateFromIOMedia`). False means that it does not
  mount it by itself. It covers partitions and APFS volumes, which hang from the
  same disk. Disk images attached by macOS carry the same property.
- The kernel creates `/dev/diskN` for root, group operator, mode 0640, unless it
  finds `owner-uid`, `owner-gid` or `owner-mode` above the disk
  (`IOMediaBSDClient.cpp`).
- `UserCreateTargetForID` takes a dictionary for each target, but the kernel only
  copies a fixed list from it: Fibre Channel names, SAS address and retry count
  (`SetInitialTargetProperties`). Neither property reaches the target.
- What a driver declares in its personality does reach the controller.

## Options

1. **A second controller for raw disks (recommended).** Another personality of
   the same driver, with `autodiskmount` = false. A raw LUN is published there
   and a normal one where it is now, so there is no moment without protection.
   The daemon has to talk to two controllers, and changing mode is disconnecting
   and connecting again.
2. **Only the daemon, with a DiskArbitration mount approval callback.** No change
   in the driver, but it fails open: macOS stops waiting after 10 seconds, and
   with the daemon dead nobody refuses. It does not meet "refuse raw mode if
   mount prevention cannot be established". It is useful on top of option 1,
   against programs that mount on purpose.
3. **`/etc/fstab` with `noauto`.** Needs an administrator and the UUID of each
   volume in advance. Discarded.
4. **No disk at all: the daemon serves the LUN to the VM over NBD.** Nothing can
   be mounted and no permission is needed. Virtualization.framework (macOS 14)
   and QEMU can use it, but each VM app has to offer it. It is another feature.

A guest system with its own iSCSI initiator can already use the LUN directly,
without iSCSIKit. For data disks that is the simplest answer today.

## Access for the VM

With a disk of root, the VM app needs an administrator each time, for example
through `authopen`, which hands over an open file. With the second controller:

- `owner-uid` of the user who connects is the right scope, but it is only known
  at run time. Whether the kernel accepts it from `SetProperties` is not known.
- `owner-gid` staff with `owner-mode` 0660 can be declared in the driver, but
  then every local account can write to raw disks.

Either way any program of that user can write to the disk, not only the VM.
Nothing makes the access exclusive to one VM: iSCSIKit can refuse to disconnect
a disk in use, not choose who opens it. Sandboxed VM apps may still be unable to
open `/dev`.

## To check on a disposable LUN before writing it

1. The second controller starts together with the first, and both survive an
   update of the driver.
2. A LUN with APFS, HFS+ and FAT is never mounted: when it connects, after a
   network cut, after killing the daemon, after logging out and in, and after the
   VM closes the disk.
3. `SetProperties` with `owner-uid` changes the owner of `/dev/diskN`.
4. The APFS driver of macOS leaves an unmounted container alone. It reads it even
   if nothing is mounted; if it also keeps it open for writing, the VM gets
   "Resource busy".
5. A VM starts from it, and disconnecting meanwhile is refused.

If 2 or 4 fails, raw mode should not be offered.
