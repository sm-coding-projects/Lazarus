# Lazarus — Architecture

## Process model

```
┌──────────────────────────── Lazarus.app (unprivileged, not sandboxed) ───────────────────────────┐
│  SwiftUI UI ── ScanCoordinator ── FilesystemParsers / CarvingEngine ── RecoveryWriter            │
│        │               │  reads via BlockDevice (read-only fd)                                    │
│        │               ▼                                                                          │
│   DiskAccess (DiskArbitration + IOKit enumeration, BlockDevice, imaging)                          │
└────────┬──────────────────────────────────────────────────────────────────────────────────────────┘
         │ NSXPCConnection (Mach service, code-signing requirement enforced on both ends)
┌────────▼──────────── LazarusHelper (root launch daemon, registered with SMAppService.daemon) ─────┐
│  validates request → open("/dev/rdiskN", O_RDONLY) → returns the FileHandle over XPC              │
└───────────────────────────────────────────────────────────────────────────────────────────────────┘
```

**The helper should do as little as possible.** It checks that the caller is Lazarus, signed by the same
Team ID (`NSXPCConnection.setCodeSigningRequirement`). It checks that the request names a real disk
node from DiskArbitration. It opens the raw device with `O_RDONLY` and sends the file descriptor back.
It never parses disk contents. All parsing of untrusted on-disk structures runs in the unprivileged
app, so a parser bug cannot turn into root code execution. Because the descriptor is read-only at
the kernel level, the app has no way to write to the source drive.

Files inside the bundle:
- `Contents/MacOS/LazarusHelper`
- `Contents/Library/LaunchDaemons/<bundle-id>.helper.plist` (`BundleProgram`, `MachServices`)

## Modules

| Module | Kind | Responsibility |
|---|---|---|
| **App** | Xcode app target | SwiftUI screens, onboarding (helper approval and Full Disk Access), scan coordination, Quick Look, Sparkle |
| **LazarusHelper** | Xcode tool target | Privileged daemon: XPC listener, open device read-only, hand off the fd |
| **DiskAccess** | SPM library | Drive enumeration with live updates (DiskArbitration + IOKit), TRIM and medium detection, `BlockDevice` protocol (aligned, chunked `pread`), raw-device and image-file backends, disconnect detection (`ENXIO`/`EIO` → `.deviceGone`), drive imaging with bad-sector skipping |
| **FilesystemParsers** | SPM library | One parser per filesystem, sharing a `FilesystemParser` protocol: `probe`, `enumerateDeleted() -> AsyncThrowingStream<RecoverableItem>`. Order: exFAT → FAT32 → APFS → HFS+ → NTFS |
| **CarvingEngine** | SPM library | Signature-based carving: streaming scanner with a sliding overlap window, plus per-format validators and end finders (JPEG markers, PNG IEND, ISO-BMFF box walk for MP4/MOV/HEIC/CR3, PDF `%%EOF`, ZIP EOCD with OOXML detection, TIFF IFD walk for CR2/NEF/ARW/DNG) |
| **RecoveryWriter** | SPM library | Writes extents to the destination. Refuses any destination on the same physical disk as the source (resolved through the DiskAccess tree). Collects per-file success and failure |
| **LazarusCore** | SPM library (shared) | Result models, scan session persistence (`.lazarusscan` = SQLite through the system `libsqlite3`, so there is no extra dependency), XPC protocol definition |

## Key design decisions

- **Bounded memory.** Every reader streams fixed 4 MiB chunks, aligned to the device block size.
  Results go into SQLite as they are found instead of being held in RAM, which matters because a
  4 TB deep scan can produce millions of hits. The UI pages through results with SQL queries.
- **Progress.** The scanner reports `(bytesScanned, totalBytes, itemsFound)` about 10 times a second.
  ETA is an exponentially smoothed throughput estimate. Pause is an actor-guarded gate the read loop
  awaits between chunks. Cancel uses structured-concurrency task cancellation.
- **Disconnection.** DiskArbitration "disappeared" events and `ENXIO`/`EIO` from reads both end the
  scan cleanly. Partial results are kept and can be saved.
- **Image first.** `DiskImager` copies the device to a file on another disk. It reads small blocks
  around bad sectors, then retries them. A map of bad ranges is saved next to the image. The image is
  then scanned through `ImageFileBlockDevice`, the same `BlockDevice` protocol.
- **Same-drive protection.** Every destination path resolves to `statfs → BSD name → physical root`.
  Both the image destination and the recovery destination are blocked if they share the source's
  physical root.
- **TRIM.** The `IOStorageFeatures["Unmap"]` and `Device Characteristics["Medium Type"]` values from
  IOKit drive a warning on the drive screen.
- **Updates.** Sparkle 2 (SPM) with EdDSA signing. The appcast is published as a release asset and
  read from `…/releases/latest/download/appcast.xml`.

## Build order

1. **Skeleton + drive selection** ✅: Xcode project, LazarusKit package, DiskAccess
   enumeration, live drive list, TRIM warning, tests.
2. **Privileged helper + XPC + onboarding** ✅ (see *Helper details* below): SMAppService registration and approval flow, Full Disk
   Access detection and instructions, read-only fd hand-off, `BlockDevice`.
3. **Sample-image script + test harness** ✅: `scripts/make-test-images.sh` uses
   `hdiutil`/`newfs_*` to build small exFAT/FAT32/HFS+/APFS images with files created and then
   deleted, plus synthetic carving corpora. (The script is `scripts/make-test-images.sh`; it drives a
   Swift generator that shares its manifest types with `LazarusTestSupport`.)
4. **Scan engine plumbing + persistence**: progress, ETA, pause/resume/cancel, SQLite results,
   save/reopen.
5. **CarvingEngine (deep scan)**: built before the parsers because it works on any filesystem and
   lets the full scan → results → recover path run end to end early.
6. **Results UI + RecoveryWriter**: list/tree, search, filters, Quick Look, destination checks,
   summary.
7. **FilesystemParsers (quick scan)**: exFAT → FAT32 → APFS → HFS+ → NTFS.
8. **Image-first mode.**
9. **Icon, HIG polish, accessibility.**
10. **Distribution**: `scripts/build-dmg.sh`, GitHub Actions release workflow, Sparkle appcast,
    README with the secrets guide.

## Helper details (milestone 2)

- **Naming.** The launchd label, Mach service and helper bundle ID are all `<app bundle id>.helper`.
  Both processes derive this from their own bundle ID, so changing `LAZARUS_BUNDLE_ID_PREFIX` can't
  leave them out of step. The launchd plist is generated at build time by
  `scripts/generate-launchd-plist.sh`.
- **Peer verification.** Both sides call `NSXPCConnection.setCodeSigningRequirement`. With a Team ID
  the requirement is `anchor apple generic and identifier "<id>" and certificate leaf[subject.OU] = "<team>"`.
  Ad-hoc builds fall back to matching the identifier only, and only in Debug. A Release helper with
  no Team ID refuses to start.
- **Policy** (`DeviceAccessPolicy`, checked on every request):
  - the name must be `disk<N>(s<M>)*`;
  - the device must exist in IOKit;
  - the device's physical root must not be the boot disk;
  - the device is opened as `/dev/r…` with `O_RDONLY | O_CLOEXEC`.
- **Lifecycle.** The helper exits after 120 s with no clients, and launchd relaunches it on demand.
  If the app sees a helper build number that doesn't match its own, it calls `shutdown()`, so launchd
  starts the updated binary from the bundle.
- **Disconnection.** `FileBlockDevice` maps `ENXIO`/`ENODEV`/`EBADF` to `.deviceGone`. `EIO` stays
  `.ioError(offset:)`, because it can mean a bad sector or a drive that was just removed. The scan
  engine (milestone 4) checks `DriveWatcher` to tell the two apart.
- **Full Disk Access.** Detected by trying to open `~/Library/Application Support/com.apple.TCC/TCC.db`.
  It's presented as *recommended*, not required: reading raw devices goes through the root helper and
  doesn't depend on the app's TCC grants. FDA helps with reading disk images and writing recovered
  files to protected folders. That still needs checking on macOS 14, 15 and 26 before 1.0.
