<div align="center">

<img src="Corded/Resources/Assets.xcassets/AppIcon.appiconset/icon_256x256.png" width="128" height="128" alt="Corded App Icon" />

# Corded

**Fast, private, wired media transfer for macOS — Android & iPhone.**

[getcorded.app](https://getcorded.app)

<p>
  <a href="[https://github.com/shuushh/corded/releases/latest](https://github.com/shuushh/corded/releases/latest)">
    <img src="[https://img.shields.io/github/v/release/shuushh/corded?label=Download&color=22C55E&style=flat-square](https://img.shields.io/github/v/release/shuushh/corded?label=Download&color=22C55E&style=flat-square)" alt="Latest Release" />
  </a>
  <img src="[https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon%20(M1%E2%80%93M4)-111827?style=flat-square&logo=apple&logoColor=white](https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon%20(M1%E2%80%93M4)-111827?style=flat-square&logo=apple&logoColor=white)" alt="macOS 14+ Apple Silicon (M1–M4)" />
  <a href="LICENSE">
    <img src="[https://img.shields.io/badge/License-MIT-3B82F6?style=flat-square](https://img.shields.io/badge/License-MIT-3B82F6?style=flat-square)" alt="MIT License" />
  </a>
  <a href="[https://ko-fi.com/shuushh](https://ko-fi.com/shuushh)">
    <img src="[https://img.shields.io/badge/Support-Ko--fi-FF5E5B?style=flat-square&logo=ko-fi&logoColor=white](https://img.shields.io/badge/Support-Ko--fi-FF5E5B?style=flat-square&logo=ko-fi&logoColor=white)" alt="Support on Ko-fi" />
  </a>
</p>

<br />

<a href="[https://github.com/shuushh/corded/releases/latest](https://github.com/shuushh/corded/releases/latest)">
  <img src="[https://img.shields.io/badge/%E2%AC%87%EF%B8%8F%20Download%20Corded.dmg-Latest%20Release%20(Apple%20Silicon)-111827?style=for-the-badge](https://img.shields.io/badge/%E2%AC%87%EF%B8%8F%20Download%20Corded.dmg-Latest%20Release%20(Apple%20Silicon)-111827?style=for-the-badge)" alt="Download Corded.dmg" />
</a>

<sub>Free &amp; open source · 100% offline · Zero telemetry · macOS 14 Sonoma or newer (M1+) </sub>

</div>

---

## Install

1. Download **`Corded.dmg`** from the [**Latest Release**](https://github.com/shuushh/corded/releases/latest).
2. Open `Corded.dmg` and drag **Corded** into your **Applications** folder.
3. Launch **Corded** once to activate the **Finder** sidebar integration.

<details>
<summary><strong>First-time macOS Gatekeeper notice? Click here for the 5-second fix</strong></summary>

Because Corded is an independent, open-source macOS app distributed without a paid Apple Developer notarization certificate, macOS Gatekeeper may show a warning (*"Corded can't be opened"* or *"Corded is damaged"*) on first launch.

After dragging **Corded** into `/Applications`, open **Terminal** and run:

```zsh
xattr -cr /Applications/Corded.app
```

Then open **Corded** normally.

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

- **ADB Turbo Mode (Android):** Peak USB-C transfer speeds using a bundled `arm64` `adb` client communicating strictly over a private sandbox UNIX domain socket (zero TCP, zero network). Includes a guided 3-step setup card with automatic 1.5s authorization detection—no manual replugging required.
- **Standard MTP & iPhone USB Support:** Works out of the box with Android MTP plug-and-play fallback (`libmtp` + `libusb`) and native iPhone/iPad USB via Apple's `ImageCaptureCore` (intelligently gated on Apple USB presence so macOS `ptpcamerad` never hijacks Android MTP).
- **Live Finder Sidebar Integration:** A native macOS File Provider extension (`Corded`) exposes your phone's real folders (`DCIM`, `Pictures`, `Movies`, `Download`) right in Finder—with on-demand Quick Look (`Spacebar`) and drag-out copying.
- **"Copy to Mac" Safety (Read-Only on Phone):** Strict macOS App Sandbox with **no network entitlements** (`network.client` / `network.server` disabled). Writes use atomic `.corded.part` staging, non-overwriting duplicate resolution, path-traversal sanitization, and **zero auto-delete**—originals always stay safely untouched on your phone.
- **Year + Month Grouping & Sorting:** Edge-to-edge timeline grid and list views with **Year & Month**, **Year Only**, or **Flat** grouping, one-click **Select Month** / **Select Year**, macOS Finder-style sorting (Date, Name, Size, Kind), live filename search, and a floating glass **Copy to Mac** action pill with real-time `MB/s` throughput.

---

## Building from Source

Prebuilt third-party binaries (`adb`, `libmtp`, `libusb`) and `.dmg` installers are intentionally excluded from Git history. To compile Corded locally on Apple Silicon:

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

## Third-Party Licenses

Corded's source code is licensed under the [**MIT License**](LICENSE).

Distributed releases bundle or dynamically link against open-source third-party software (`adb`, `libmtp`, and `libusb`). Full license details, copyright attributions, dynamic vs. static linking notes, and upstream source links are documented in [**THIRD_PARTY_NOTICES.md**](THIRD_PARTY_NOTICES.md).

---

## Support Corded

Corded is 100% free, open source, and built with zero ads or tracking. If it saved you some time (or sanity), you can always buy me a coffee:

- **Ko-fi:** [ko-fi.com/shuushh](https://ko-fi.com/shuushh)
- **Revolut:** [revolut.me/aalvydas](https://revolut.me/aalvydas)
