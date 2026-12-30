<div align="center">

<img src="Corded/Resources/Assets.xcassets/AppIcon.appiconset/icon_256x256.png" width="128" height="128" alt="Corded App Icon" />

# Corded

**Fast, private, wired media transfer for macOS — Android & iPhone.**

[getcorded.app](https://getcorded.app) · [GitHub](https://github.com/shuushh/corded)

<p>
  <a href="https://github.com/shuushh/corded/releases/latest/download/Corded.dmg">
    <img src="https://img.shields.io/github/v/release/shuushh/corded?label=Download&color=22C55E&style=flat-square" alt="Latest Release" />
  </a>
  <img src="https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon%20(M1%2B)-111827?style=flat-square&logo=apple&logoColor=white" alt="macOS 14+ Apple Silicon (M1+)" />
  <a href="LICENSE.md">
    <img src="https://img.shields.io/badge/License-Non--Commercial-3B82F6?style=flat-square" alt="Non-Commercial License" />
  </a>
  <a href="https://ko-fi.com/shuushh">
    <img src="https://img.shields.io/badge/Support-Ko--fi-FF5E5B?style=flat-square&logo=ko-fi&logoColor=white" alt="Support on Ko-fi" />
  </a>
</p>

<br />

<a href="https://github.com/shuushh/corded/releases/latest/download/Corded.dmg">
  <img src="https://img.shields.io/badge/Download_Corded.dmg-Latest_Release_(Apple_Silicon)-111827?style=for-the-badge&logo=apple&logoColor=white" alt="Download Corded.dmg" />
</a>

<sub>Free for personal use · Source-available · 100% offline · Zero telemetry · macOS 14 Sonoma or newer (M1+)</sub>

</div>

---

## Install

1. Download [**`Corded.dmg`**](https://github.com/shuushh/corded/releases/latest/download/Corded.dmg) (or view the [Latest Release](https://github.com/shuushh/corded/releases/latest) notes).
2. Open `Corded.dmg` and drag **Corded** into your **Applications** folder.
3. Launch **Corded** once to activate the **Finder** sidebar integration.

<details>
<summary><strong>First-time macOS Gatekeeper notice? Click here for the 5-second fix</strong></summary>

Because Corded is an independent macOS app distributed without a paid Apple Developer notarization certificate, macOS Gatekeeper may show a warning (*"Corded can't be opened"* or *"Corded is damaged"*) on first launch.

After dragging **Corded** into `/Applications`, open **Terminal** and run:

```zsh
xattr -cr /Applications/Corded.app
```

Then open **Corded** normally from `/Applications`.

> **Finder sidebar tip:** If **Corded** doesn't appear in your Finder sidebar immediately after the first launch, restart Finder's extension process:
> ```zsh
> killall CordedFileProvider 2>/dev/null || true && killall Finder
> ```

</details>

---

## Why Corded?

*QA by day, vibecoder by night.*
I built Corded because I couldn't find a simple, free, and actually reliable app to copy photos and videos from my phone to my Mac over USB — no clouds, no subscriptions, no fluff.

**Corded** is a native SwiftUI macOS utility built around one job: fast, rock-solid, strictly offline USB copying.

### Key Features

- **ADB Turbo Mode (Android):** Peak USB-C transfer speeds using a bundled `arm64` `adb` client communicating strictly over a private sandbox UNIX domain socket (zero TCP, zero network). Includes a guided 3-step setup card with automatic 1.5s authorization detection — no manual replugging required.
- **Standard MTP & iPhone USB Support:** Works out of the box with Android MTP plug-and-play fallback (`libmtp` + `libusb`) and native iPhone/iPad USB via Apple's `ImageCaptureCore` (intelligently gated on Apple USB presence so macOS `ptpcamerad` never hijacks Android MTP).
- **Live Finder Sidebar Integration (`CordedFileProvider`):** Browse your phone's real folders (`DCIM`, `Pictures`, `Movies`, `Download`) right in Finder — with on-demand Quick Look (`Spacebar`), drag-out copying (even with the app closed in ADB Turbo or standalone iPhone mode), automatic 30s cache eviction, bulk folder download protection, and one-click **Clear Finder Cache** in Settings.
- **"Copy to Mac" Safety (Read-Only on Phone):** Strict macOS App Sandbox with **no network entitlements** (`network.client` / `network.server` disabled). Writes use atomic `.corded.part` staging, non-overwriting duplicate resolution, path-traversal sanitization, and **zero auto-delete** — originals always stay safely untouched on your phone.
- **Year, Month & Day Grouping & Sorting:** Edge-to-edge timeline grid and list views with **Year & Month** (plus optional **Day** subdivision), **Year Only**, or **Flat** grouping, one-click **Select Year / Month / Day**, Finder-style sorting (Date, Name, Size, Kind), live filename search, and real-time `MB/s` throughput.

---

## Building from Source

Prebuilt third-party binaries (`adb`, `libmtp`, `libusb`) and `.dmg` installers are intentionally excluded from Git history. To compile Corded locally for personal, non-commercial use on Apple Silicon:

### Prerequisites

- macOS 14.0+ on Apple Silicon (`arm64`)
- Xcode 16+
- [Homebrew](https://brew.sh)

### 1. Install build tools & third-party libraries

```zsh
brew install xcodegen libmtp libusb create-dmg
brew install --cask android-platform-tools
```

### 2. Populate local `Vendor/` dependencies

```zsh
mkdir -p Vendor/bin Vendor/lib Vendor/include

cp "$(command -v adb)" Vendor/bin/adb
cp "$(brew --prefix libmtp)/lib/libmtp.9.dylib" Vendor/lib/
cp "$(brew --prefix libusb)/lib/libusb-1.0.0.dylib" Vendor/lib/
cp "$(brew --prefix libmtp)/include/libmtp.h" Vendor/include/
cp "$(brew --prefix libusb)/include/libusb-1.0/libusb.h" Vendor/include/
```

### 3. Generate project, build Release, and package `Corded.dmg`

```zsh
xcodegen generate

DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -project Corded.xcodeproj \
  -scheme Corded \
  -configuration Release \
  -arch arm64 \
  -derivedDataPath ./build/DerivedData \
  CONFIGURATION_BUILD_DIR="$(pwd)/build/Release" \
  CODE_SIGN_IDENTITY="-" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=NO \
  AD_HOC_CODE_SIGNING_ALLOWED=YES \
  DEVELOPMENT_TEAM="" \
  build

./scripts/package_dmg.sh
```

The packaged installer is written to `./dist/Corded.dmg`.

---

## License

Copyright © 2026 Corded. **All Rights Reserved (Source-Available / Non-Commercial).**

In plain English:

- **Free for personal use & inspection:** You are welcome to download Corded, use it freely for personal, non-commercial transfers, inspect the source code on [GitHub](https://github.com/shuushh/corded) to verify it is 100% offline and read-only, and build it locally for your own use.
- **No commercial cloning or repackaging:** You may not sell, sublicense, wrap into a paid or freemium app/service, or redistribute modified or unmodified copies for commercial purposes without prior written permission.
- **Name & icon reserved:** The **Corded** name, logo, and app icon are excluded and may not be used to brand forks or derivative works.

See [**LICENSE.md**](LICENSE.md) for the full terms.

- **Commercial licensing & inquiries:** [hello@getcorded.app](mailto:hello@getcorded.app)
- **Third-party components:** Distributed releases bundle or dynamically link against open-source third-party software (`adb` under Apache-2.0, `libmtp` and `libusb` under LGPL-2.1-or-later). Full attributions, license details, and linking notes are documented in [**THIRD_PARTY_NOTICES.md**](THIRD_PARTY_NOTICES.md).

---

## Support / Tip Jar

Corded is completely free for personal use, with zero ads, accounts, or tracking. If it saved you some time (or sanity), you're always welcome to leave a tip:

- **Ko-fi:** [ko-fi.com/shuushh](https://ko-fi.com/shuushh)
- **Revolut:** [revolut.me/shuushh](https://revolut.me/shuushh)
