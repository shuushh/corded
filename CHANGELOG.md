# Changelog

All notable changes to **Corded** are documented here.

## [1.01] — 2026-12-30

### Added
- **Finder Cache Auto-Eviction (`NSFileProviderManager.evictItem`):** Materialized phone files in the Finder sidebar now use lazy content policy (`downloadLazilyAndEvictOnRemoteUpdate`) and automatically evict 30 seconds after viewing/copying (with a rolling soft cap of 6 items / 200 MB).
- **Bulk Folder Download & Large-File Protection:** Disables Finder's contextual *"Download Now"* action on phone folders and blocks accidental bulk folder downloads (e.g. 120+ GB `Camera` folders) or single files over 500 MB from filling Finder's hidden cache.
- **One-Click "Clear Finder Cache" in Settings:** Displays live cached Finder storage size and item count, with a button to reclaim cached disk space immediately.
- **In-App Versioning:** Displays clean app version (`v1.01`) in Settings, the Menu Bar companion, and macOS About Corded.
- **Docked Bottom Footer Bar:** Replaced the floating action pill with a full-width docked macOS footer bar for destination folder selection, selection counts, live copy progress, and primary **Copy to Mac** actions without covering media cards.

### Fixed
- **Top Bar Double-Click Zoom/Fill:** Double-clicking anywhere on the top title bar or empty header strip now smoothly fills the screen (and restores on a second double-click), respecting macOS `AppleActionOnDoubleClick` settings.
- **Standalone Finder Sidebar (App Closed):** Added cold-start USB handshake retries to `CordedFileProvider`'s bundled `adb` client and a host liveness heartbeat so ADB Turbo phones work in Finder even when `Corded.app` is closed.
- **Unlocked Copied Files:** Files dragged out of the Corded Finder sidebar into `~/Downloads` or Desktop no longer carry the macOS Locked (`uchg`) flag when moving them to Trash.
- **Removed Legacy Hard-Link Mirror:** Stopped hard-linking copied files into `.corded_bridge/CopiedMirror` so deleting copied files on Mac always frees disk space immediately.

## [1.0] — 2026-12-29

### Added
- Initial standalone Apple Silicon (`arm64`) release of **Corded** (`Corded.dmg`).
- Dual Android **ADB Turbo** + plug-and-play **MTP** fallback (`libmtp`/`libusb`) and native **iPhone USB** (`ImageCaptureCore`).
- Native macOS Finder File Provider sidebar integration with on-demand Quick Look and drag-out copying.
- Responsive timeline UI with **Year & Month**, **Year Only**, and **Flat** grouping, macOS Finder-style sorting, live search, and floating **Copy to Mac** action pill.
- Strictly offline App Sandbox (zero network entitlements), atomic `.corded.part` transfers, non-overwriting collision policy, and read-only safety on connected phones.
