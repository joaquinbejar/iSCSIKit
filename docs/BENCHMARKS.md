# Benchmarks

## Version 1.2.0 over 10 gigabit Ethernet

31 December 2026: Mac Studio M4, macOS 27.3.1, driver 48, and the disposable LUN
(16 GiB) of an ASUSTOR AS6508T. The Mac had other work, with a load of 7 to 10 on
16 cores. Each figure is the median of three runs through an APFS volume, without
the cache of macOS. The NAS can have served reads from its own cache.

| Workload | One path | Two paths, same cable |
|---|---:|---:|
| Write 1 MiB, sequential, with `F_FULLFSYNC` at the end of 1 GiB | 308 MiB/s | 352 MiB/s |
| Read 1 MiB, sequential, one reader | 312 MiB/s | 317 MiB/s |
| Read 1 MiB, sequential, eight readers | 1120 MiB/s | 1108 MiB/s |
| Read 4 KiB, random, one reader | 1725 IOPS | 1690 IOPS |
| Read 4 KiB, random, 32 readers | 13267 IOPS | 12274 IOPS |

Eight readers fill the network. A second path over the same cable adds no speed,
and costs little. Paths over different networks were not measured.

Without the driver, one read at a time (`iscsikitd bench`, best of two runs):

| I/O size | MiB/s | Average |
|---:|---:|---:|
| 16 KiB | 49.7 | 0.31 ms |
| 64 KiB | 130.0 | 0.48 ms |
| 256 KiB | 310.3 | 0.81 ms |
| 1 MiB | 500.3 | 2.00 ms |

## Transfer size in build 44

On macOS 27.3.1 the software controller advertised 256 segments and a
1 MiB maximum request. During an APFS workload of eight 8 MiB files, the
trace included 64 successful 1 MiB writes and 64 successful 1 MiB reads.
The [test target](VALIDATION-44.md) used memory on the same machine.
Use the numbers below only for the older gigabit setup.

## Historical setup

Sequential throughput of the ASUSTOR AS6508T LUN (4 TB, mutual CHAP) over
gigabit Ethernet, Apple Silicon, macOS 26.6. Two layers are measured
separately so the cost of each is visible:

- **Transport** — `iscsikitd bench`, libiscsi talking straight to the target,
  no driver in the path. This is the ceiling the network and NAS allow.
- **Full stack** — `dd` against the block device the driver presents
  (`/dev/rdiskN`), i.e. kernel → dext → daemon → libiscsi → NAS.

Transport runs use queue depth 1 and 256 MiB per I/O size. Full-stack runs
include both a single reader and eight concurrent readers, as shown below.

## Transport (libiscsi direct, no dext)

| I/O size | Read MiB/s | Write MiB/s | Read avg | Write avg |
|---------:|-----------:|------------:|---------:|----------:|
| 16 KiB   | 15.6       | 12.3        | 1.00 ms  | 1.27 ms   |
| 64 KiB   | 28.8       | 26.7        | 2.17 ms  | 2.34 ms   |
| 256 KiB  | 61.3       | 49.6        | 4.08 ms  | 5.04 ms   |
| 1 MiB    | 83.5       | 46.5        | 11.98 ms | 21.52 ms  |

Reads reach ~83–89 MiB/s at 1 MiB I/O, the expected gigabit ceiling at queue
depth 1. Writes track reads up to 256 KiB; the 1 MiB write figure varies with
the NAS commit cadence. After each write batch the tool reads back every
region it wrote and compares it to the pattern, aborting on any mismatch.

## Full stack (dext block device, `dd if=/dev/rdiskN`)

| Daemon pump | Workload | Throughput | Tasks/s | Tasks in flight |
|---|---|---:|---:|---:|
| serial, sync libiscsi (build 22) | one `dd`, any `bs` | ~2.1 MB/s | ~130 | 1 |
| async event loop (build 28) | one `dd bs=1m` | 9.65 MB/s | ~590 | 1 |
| async event loop (build 29) | 8 parallel `dd bs=1m`, 128 MiB each | **47.3 MB/s** aggregate | up to 4245 | 8 |

Measured live with `iostat` and with the pump's own counters (printed every
5 s to `~/Library/Logs/iSCSIKit/daemon.log`): dequeue + complete cost
0.05–0.2 ms per task, zero transport errors during the parallel run.

No full-stack write throughput is validated here. On Apple Silicon macOS 26,
the measured `diskutil eraseDisk` writes arrived zero-filled, while one raw
write delivered nonzero payload
([WRITE-PATH-INVESTIGATION.md](WRITE-PATH-INVESTIGATION.md)). The daemon
rejects writes by default; the local diagnostic `allowWrites` setting
explicitly bypasses that policy.

## Reading the numbers

**The controller configuration matters.** With multiple segments in builds
25 and 26, requests larger than one page failed with EIO before reaching
the dext. Subsequent builds advertised one segment of 16 KiB. Build 44
retains that limit on the legacy path. The larger limit applies only
after the controller successfully enables software I/O.

**Queue depth in the earlier builds.** The serial pump waited
for each command (~1.7 ms round trip including two IOKit calls), which capped
everything at ~130 tasks/s. The async pump keeps as many commands outstanding
as the kernel hands it: one `dd` on the raw device is inherently queue depth 1
(the block layer's breaker issues the 16 KiB pieces of each `read()` one
after another), which gives 9.65 MB/s; eight concurrent readers reach 8 in
flight and 47 MB/s, over half the transport ceiling, with the per-task IPC
now at 0.05 ms. Filesystem reads with read-ahead and multiple processes
behave like the second case, not the first.

Direct transport writes succeeded and verified. The failing macOS 26 formatting writes
already contain zeros when inspected in the dext, before the daemon or
iSCSI transport sees them. The raw-versus-formatting difference narrows the
investigation to how the storage stack supplies outbound data to the dext;
the exact kernel cause is still unconfirmed.

## Reproducing

Transport (needs Local Network permission for the launching terminal; the
first run prompts):

```sh
cd Daemon && swift build -c release
LIBISCSI_CHAP_TARGET_USERNAME=<user> LIBISCSI_CHAP_TARGET_PASSWORD=<pass> \
  .build/release/iscsikitd bench 'iscsi://<user>%<pass>@<host>:3260/<iqn>/<lun>' --mib 256
# add --write --lba <START> to also measure writes into an unused region
```

Full stack (LUN presented as a disk by the app), read only:

```sh
for p in 16k:131072 64k:32768 256k:8192 1m:2048; do
  bs=${p%%:*}; cnt=${p##*:}; printf '%-5s ' "$bs"
  sudo dd if=/dev/rdiskN of=/dev/null bs=$bs count=$cnt 2>&1 | tail -1
done
```
