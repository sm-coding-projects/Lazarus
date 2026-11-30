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
4. **Scan engine plumbing + persistence** ✅ (see *Scan engine* below): progress, ETA, pause/resume/cancel, SQLite results,
   save/reopen.
5. **CarvingEngine (deep scan)** ✅ (see *Carving* below): built before the parsers because it works on any filesystem and
   lets the full scan → results → recover path run end to end early.
6. **Results UI + RecoveryWriter** ✅ (see *Results and recovery* below): list/tree, search, filters, Quick Look, destination checks,
   summary.
7. **FilesystemParsers (quick scan)**: exFAT and FAT12/16/32 ✅ (see *Quick scan* below). Remaining,
   each a milestone of its own:
   - **7b NTFS**: MFT records survive deletion with the in-use flag cleared. Needs an NTFS fixture
     generator, since macOS can't create NTFS.
   - **7c HFS+**: deletion removes catalog records. Recovery needs stale B-tree nodes and the journal.
   - **7d APFS**: copy-on-write metadata. Recovery needs older checkpoints and object-map history, is
     the least reliable, and on SSDs is usually defeated by TRIM.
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

## Scan engine (milestone 4)

All of this lives in `LazarusCore`. Carvers and parsers only implement `DeviceScanner` (random
access, used by quick-scan parsers) or `ChunkConsumer` (fed by `SequentialPass`, used by deep-scan
carvers).

- **`ScanSession`** runs its scanners in order and publishes `ScanProgress` about 10 times a second
  as an `AsyncStream`, keeping only the latest value. When it finishes, it records the final
  `ScanStatus` (`completed`, `cancelled`, `disconnected` or `failed`) in the result file. A saved
  scan that still says `running` means the app quit mid-scan.
- **`ScanContext`** is what scanners use:
  - `read` works around bad sectors. A failed read is retried one sector at a time; unreadable
    sectors come back as zeros and are stored as merged ranges. A long run of `EIO` errors
    triggers a device-presence check.
  - `report` buffers found items and writes them in batches of 256, or every 0.5 s.
  - `checkpoint` is where cancellation and pausing take effect.
  - `advance` updates progress.
- **`SequentialPass`** reads the device front to back in aligned 4 MiB chunks. Each chunk repeats the
  last `lookbehind` bytes of the previous one, so a signature split across a chunk boundary is still
  seen whole. Memory use is one chunk plus that lookbehind, whatever the drive size.
- **Pause** is a `PauseGate` actor. While paused, the scanning task suspends without holding a thread,
  and cancellation still wakes it. The ETA uses an `ActiveClock` that excludes paused time, plus a
  `ThroughputEstimator`: an exponentially weighted rate over 1 s windows, with no ETA for the first 2 s.
- **Results** are stored by `ResultStore` in SQLite (system `libsqlite3`, WAL mode while scanning).
  Items are indexed by category, name, modification date and size. Extents are stored as packed
  64-bit pairs. `PRAGMA application_id` (`LZRS`) and `user_version` reject foreign or newer files.
- **Saving** with `save(to:)` uses the SQLite backup API to write a self-contained `.lazarusscan`
  file with no `-wal` sidecar. Working files live in
  `~/Library/Application Support/<bundle id>/Scans/` until the user saves or discards them. Ones left
  by a crash are pruned after 7 days.
- **Re-identifying a source:** `SourceIdentity` stores the target's size and the SHA-256 of its first
  MiB, so a reopened scan can confirm the same drive is attached before recovering. BSD names aren't
  stable, so they're informational only.

## Carving (milestone 5)

`CarvingEngine` provides `SignatureCarver`, a `ChunkConsumer` for the deep scan's `SequentialPass`.

- **Aligned offsets only.** Signatures are checked every 512 bytes. Files on a filesystem start at
  cluster boundaries, which are always sector-aligned, so this loses nothing for deleted files. It
  cuts false positives and CPU use dramatically: about 5 GB/s on in-memory data, so the drive is
  always the bottleneck.
- **Per-format carvers** follow each file's own structure to its end, reading through a
  `CarveReader`. The reader is a 64 KiB page cache seeded from the current chunk, so a file
  inside one chunk costs no extra reads.

  | Format | End detection | Rejects decoys by |
  |---|---|---|
  | JPEG | Marker walk, then entropy-coded data to EOI | Requiring SOF + SOS; invalid marker bytes |
  | PNG | Chunk walk to IEND, checking every CRC | IHDR must come first with length 13 |
  | PDF | Last `%%EOF` of the incremental-update chain | Needing object syntax in the first 4 KiB |
  | ZIP / DOCX / XLSX / PPTX | Local headers → central directory → EOCD (ZIP64-aware). Entry names give the Office subtype | Checking header fields (method, name length, printable names) |
  | MP4 / MOV / HEIC / CR3 | Top-level box walk from `ftyp`. Brand gives the format | Plausible `ftyp` size and brand; known top-level box types |
  | CR2 / NEF / ARW / DNG / TIFF | IFD walk over SubIFDs, EXIF IFD, strips, tiles and thumbnail. Maximum referenced extent gives the size | Valid IFD0 and some image data |

- **Confidence.**
  - `high`: the structure validates end to end.
  - `medium`: CRC errors, or a JPEG whose compressed data contains low-entropy 4 KiB blocks (text,
    padding or zeros), which usually means it was fragmented.
  - `low`: the end is missing (truncated or overwritten).

  After a `high` result the carver skips to the end of that file, so embedded previews and
  thumbnails aren't reported as separate files.
- **Limits.** Carving assumes a file is stored contiguously. Fragmented files can't be reassembled
  without filesystem metadata; that's what quick scan is for. Carved files get generated names
  (`JPEG 000001.jpg`) and no folder. EXIF capture dates fill in the date, so date filters still
  work on carved photos.
- **Tests.** These run against the generated images:
  - `carve.img` (at 64 KiB and 4 MiB chunk sizes): every complete sample comes back byte for
    byte, truncated ones are `low`, decoys are rejected, and nothing else is reported.
  - The filesystem images: every contiguously stored deleted file is found at its measured offset
    with matching SHA-256, and the forced-fragmented photo is never reported as intact.

## Results and recovery (milestone 6)

- **Results screen** (`App/Results`):
  - A folder tree on the left: All Files, Found by Deep Scan, and original folders, with counts that
    include subfolders. A table on the right.
  - The table supports multi-select and has columns for name, kind, size, date, original location and
    condition.
  - Filters: search over name and path, type (multi-select), date (presets or a custom range) and
    minimum condition.
  - Every filter and sort runs in SQLite. The table shows at most 10,000 rows, and "Recover N Matching…"
    covers *all* matches through keyset paging, so a million-item scan stays responsive.
- **Quick Look** (space bar, double-click, or the context menu): the item is extracted to
  `$TMPDIR/LazarusPreview` on the startup disk, never to the source, and shown with
  `quickLookPreview`. Previews are capped at 512 MB and deleted when the results close.
- **`RecoveryWriter`** writes items from the read-only device to the destination:
  - original folders are kept; carved files go in `Deep Scan/<Category>/`;
  - every path component is sanitised (no `..`, `/`, `:` or control characters; at most 255 bytes);
  - files are created with `O_EXCL | O_NOFOLLOW`, with " (2)"-style suffixes, so nothing is
    overwritten and planted symlinks are not followed;
  - bad sectors are zero-filled and counted per file, and dates are restored;
  - a disconnect, a full destination or cancellation stops cleanly: the partial file is removed and
    the rest are counted as skipped.
- **Destination check** (`DestinationValidator`): resolves `statfs` → BSD device → IOKit physical
  root, and refuses a destination on the source's physical disk. This also covers another partition
  of the same drive and APFS volumes in a container on it. It also checks for a folder, that it's
  writable, and that there's enough free space.
- **Reopened scans:** to preview or recover, Lazarus looks for the source among attached drives and
  volumes of the recorded size and compares the first-MiB fingerprint. If a drive of the right size
  matches only on size (for example, a volume was mounted since and its superblock changed), the user
  is asked before using it.

## Quick scan (milestone 7)

`FilesystemParsers` provides `QuickScanner`, a `DeviceScanner` that reads metadata only, so it takes
seconds.

- **Volumes:** if a filesystem starts at offset 0 (a volume, or an unpartitioned disk), that's the
  only volume. Otherwise it reads the GPT (512- or 4096-byte sectors) or the MBR, including
  extended/EBR chains. Each volume is identified from its boot sector or superblock. Unsupported ones
  (NTFS, HFS+, APFS for now) are skipped, and deep scan still covers them.
- **FAT12/16/32:**
  - Deleted entries keep their name (first byte replaced by 0xE5), size, timestamps and first cluster.
  - Long names are rebuilt from the deleted LFN entries. Because the short name's first byte is lost,
    the checksum stored in the LFN entries is tried against all 256 possible first bytes to tie the
    long name to its entry.
  - Plain 8.3 names with no LFN lose their first character permanently (`_MG_0002.JPG`), as in every
    FAT undelete tool.
  - Deleted folders are walked, and their files keep their path.
- **exFAT:**
  - A deleted entry set (0x05/0x40/0x41) keeps the full UTF-16 name, size, timestamps (10 ms
    resolution, with UTC offset), first cluster and the NoFatChain contiguity flag.
  - The allocation bitmap says which clusters are free. A surviving FAT chain is used for fragmented
    files when it's intact.
- **Locating data** (`ClusterRecovery`):
  - All clusters after the first still free → contiguous, `high`.
  - Otherwise, rebuilt from free clusters in order, skipping ones now in use → `medium`. This is how
    FAT allocators fill fragmented free space, and it reassembled the test's fragmented photo exactly
    on both filesystems.
  - First cluster in use again → `low`, overwritten.
- **Overlaps** (`OverlapResolver`): a cluster freed, reused by a second file, and freed again looks
  free, but two deleted entries now claim it. The later-written file owns the data and the earlier is
  marked `low` with a note. A timestamp tie (FAT's 2 s resolution) marks both `medium`.
- **Tests,** on the generated images:
  - Every deleted file comes back with its name and folder, exact size, a date, and byte-identical
    contents. That holds on unpartitioned exFAT and FAT32 and on GPT- and MBR-partitioned volumes.
  - Live files aren't reported, and HFS+/APFS volumes are skipped cleanly.
  - Running quick scan then recovery reproduces the original tree.
