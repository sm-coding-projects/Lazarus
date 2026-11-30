# Lazarus

Lazarus is a native macOS app for Apple Silicon that recovers deleted files from external drives.

> **Status: early development.** Drive selection, the privileged disk access helper and the scan engine (progress, pause/resume, save/reopen) work. File carving and filesystem parsing are next. Scanning, recovery and releases are in
> progress. See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the design and the build order.

## Requirements

- macOS 14 Sonoma or later, Apple Silicon
- Xcode 16 or later, to build

## Building

```sh
git clone https://github.com/sm-coding-projects/Lazarus.git
cd Lazarus

# Generate the sample disk images the tests use (about 30 s, no root needed)
scripts/make-test-images.sh

# Run the unit tests for the core modules
swift test --package-path Packages/LazarusKit

# Build the app
xcodebuild -project Lazarus.xcodeproj -scheme Lazarus -configuration Debug build
```

Or open `Lazarus.xcodeproj` in Xcode and press Run.

### Bundle identifier and signing

Local builds are ad-hoc signed, so they run without an Apple Developer account. To use your own
bundle identifier (`com.<yourname>.lazarus`) and team, create `Config/Local.xcconfig`. Git ignores
this file.

```
LAZARUS_BUNDLE_ID_PREFIX = com.yourname
DEVELOPMENT_TEAM = ABCDE12345
CODE_SIGN_IDENTITY = Developer ID Application
```

## The disk access helper

Reading a raw drive needs root. Lazarus keeps the app itself unprivileged and installs a small
launch daemon, `LazarusHelper`, through `SMAppService`:

1. On first launch Lazarus asks to install the helper.
2. macOS then asks you to turn it on in **System Settings › General › Login Items & Extensions ›
   Allow in the Background**.
3. The helper only opens drives **read-only** and hands the open device to the app. It never parses
   disk data, never writes, and refuses to open the disk your Mac started up from.

To remove it, choose **Lazarus › Uninstall Disk Access Helper**, then delete the app.

Debug builds enable **Deep Scan**, which currently runs a read-only pass over the whole drive
through the scan engine (the file carvers arrive in the next milestone). Use it to try progress,
pause/resume, stopping, disconnecting a drive mid-scan, and **Save Scan…** / **File › Open Scan…**.
Saved scans are `.lazarusscan` files (SQLite).

Debug builds also show a **Test Read** button on the drive screen. It reads the first sector through the
helper, so you can check the whole path.

## Test images

`scripts/make-test-images.sh` builds small disk images into `TestImages/generated/` (git-ignored).
It uses only stock macOS tools: `hdiutil`, `newfs_*` and `diskutil`.

| Image | Contents |
|---|---|
| `exfat.img`, `fat32.img`, `hfsplus.img`, `apfs.img` | Unpartitioned filesystem with photos, documents, videos and RAW files written and then deleted. Includes a deleted folder, a long Unicode file name, and a deleted file that is fragmented on every filesystem |
| `gpt.img` | GPT with exFAT and HFS+ partitions |
| `mbr.img` | MBR with one FAT32 partition, like an SD card |
| `carve.img` | No filesystem: samples at known offsets between noise, plus truncated files and decoy headers, for the carving engine |

`manifest.json` records every file: its path, whether it was deleted, its SHA-256, and where its data
actually ended up on disk. The tests use this as ground truth.

JPEG, PNG, HEIC, PDF and video samples come from the system encoders. The RAW samples (CR2, CR3, NEF,
ARW, DNG) are synthetic: structurally valid but hand-assembled, because real camera files can't be
redistributed. macOS can't create NTFS, so there's no generated NTFS image.

Tests that need the images are skipped when they haven't been generated. Set `LAZARUS_TEST_IMAGES`
to use a different folder.

## Project layout

| Path | Contents |
|---|---|
| `App/` | SwiftUI app target |
| `LazarusHelper/` | Privileged launch daemon (XPC service) |
| `Packages/LazarusKit/` | Core modules as a local Swift package: `DiskAccess` and `LazarusCore` (XPC protocol, code-signing requirements) now, with `FilesystemParsers`, `CarvingEngine`, and `RecoveryWriter` to come |
| `Config/` | Shared build settings |
| `scripts/` | Test image generator and build helpers |
| `docs/` | Architecture notes |

## License

MIT. See [LICENSE](LICENSE).
