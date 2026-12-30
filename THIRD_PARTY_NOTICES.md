# Third-Party Notices & Open-Source Licenses

**Corded** itself is licensed under a [Source-Available / Non-Commercial License (All Rights Reserved)](LICENSE.md).

Distributed binary releases of Corded (`Corded.app` / `Corded.dmg`) bundle or dynamically link against the third-party open-source components listed below. Corded uses **zero** third-party Swift Package Manager, CocoaPods, or Carthage dependencies; all other frameworks are standard macOS system frameworks provided by Apple.

---

## Summary of Bundled & Linked Dependencies

| Component | Version (Audited) | License | Integration Method | Bundled Location in `Corded.app` |
| :--- | :--- | :--- | :--- | :--- |
| **Android Debug Bridge (`adb`)** | `1.0.41` (`37.0.3-16887417`) | Apache-2.0 *(see note below)* | Out-of-process CLI subprocess (`Foundation.Process`) | `Contents/Resources/adb` & `Contents/PlugIns/CordedFileProvider.appex/Contents/Resources/adb` |
| **libmtp** | `1.1.23` | LGPL-2.1-or-later | Dynamically linked shared library (`@rpath/libmtp.9.dylib`) | `Contents/Frameworks/libmtp.9.dylib` |
| **libusb** | `1.0.30` | LGPL-2.1-or-later | Dynamically linked shared library (`@rpath/libusb-1.0.0.dylib`) | `Contents/Frameworks/libusb-1.0.0.dylib` |

### Build-Time Only Tools (Not Bundled in `Corded.app` or `Corded.dmg`)

| Tool | License | Purpose | Upstream |
| :--- | :--- | :--- | :--- |
| **XcodeGen** | MIT | Generates `Corded.xcodeproj` from `project.yml` | https://github.com/yonaskolb/XcodeGen |
| **create-dmg** | MIT | Builds the styled `Corded.dmg` disk image | https://github.com/create-dmg/create-dmg |

---

## Detailed Attributions & License Information

### 1. Android Debug Bridge (`adb`) — Android Platform-Tools

- **Version audited:** `1.0.41` (Platform-Tools `37.0.3-16887417`, macOS `arm64`)
- **Copyright:** Copyright © The Android Open Source Project / Google LLC
- **License:** Apache License, Version 2.0 (`Apache-2.0`)
- **Upstream Source:** https://android.googlesource.com/platform/packages/modules/adb/
- **License Text:** https://www.apache.org/licenses/LICENSE-2.0
- **Integration:** Invoked as an independent standalone executable via `Foundation.Process` over a private local UNIX domain socket (`localfilesystem:`). It is neither statically nor dynamically linked into Corded's executable binary.
- **Compliance Notes:**
  - Under Apache-2.0 §4, binary distributions bundling `adb` must include a copy of the Apache-2.0 license and any upstream `NOTICE` file provided with the `adb` build (note that AOSP `adb` statically compiles several permissive upstream components such as BoringSSL, zlib, brotli, lz4, zstd, protobuf, and abseil, whose attributions are listed in AOSP Platform-Tools `NOTICE.txt`).
  - **Prebuilt Binary Provenance Warning:** Official prebuilt binaries downloaded from Google's *Android SDK Platform-Tools* distribution are governed by the [Android SDK Terms and Conditions](https://developer.android.com/studio/terms), which restrict redistribution of Google's prebuilt binaries. To stay strictly compliant when publishing `Corded.dmg`, build `adb` directly from [AOSP source](https://android.googlesource.com/platform/packages/modules/adb/) under Apache-2.0 (or confirm redistribution permissions) and include `NOTICE.txt` and the Apache-2.0 text inside the app bundle.
  - The compiled `adb` binary (`Vendor/bin/adb`) is **excluded from Git history** via `.gitignore`.

---

### 2. libmtp

- **Version audited:** `1.1.23` (`LIBMTP_VERSION_STRING "1.1.23"`)
- **Copyright:**
  - Copyright © 2005–2013 Linus Walleij `<triad@df.lth.se>`
  - Copyright © 2005–2008 Richard A. Low `<richard@wentnet.com>`
  - Copyright © 2007 Ted Bullock `<tbullock@canada.com>`
  - Copyright © 2008 Florent Mertens `<flomertens@gmail.com>`
  - and `libmtp` contributors
- **License:** GNU Lesser General Public License, Version 2.1 or later (`LGPL-2.1-or-later`; header specifies LGPL v2 or any later version)
- **Upstream Source:** https://github.com/libmtp/libmtp (Release tag `v1.1.23`: https://github.com/libmtp/libmtp/releases/tag/v1.1.23)
- **License Text:** https://www.gnu.org/licenses/old-licenses/lgpl-2.1.html
- **Integration:** Dynamically linked as `Contents/Frameworks/libmtp.9.dylib` (`@rpath/libmtp.9.dylib`), bridged through `Corded/Bridge/MTPBridge.c`. Dynamically links against macOS system `/usr/lib/libiconv.2.dylib`, `/usr/lib/libSystem.B.dylib`, and `@loader_path/libusb-1.0.0.dylib`.

---

### 3. libusb

- **Version audited:** `1.0.30` (`LIBUSB_API_VERSION 0x0100010C`)
- **Copyright:**
  - Copyright © 2001 Johannes Erdfelt `<johannes@erdfelt.com>`
  - Copyright © 2007–2008 Daniel Drake `<dsd@gentoo.org>`
  - Copyright © 2012 Pete Batard `<pete@akeo.ie>`
  - Copyright © 2012–2023 Nathan Hjelm `<hjelmn@cs.unm.edu>`
  - Copyright © 2014–2020 Chris Dickens `<christopher.a.dickens@gmail.com>`
  - and `libusb` contributors
- **License:** GNU Lesser General Public License, Version 2.1 or later (`LGPL-2.1-or-later`)
- **Upstream Source:** https://github.com/libusb/libusb (Release tag `v1.0.30`: https://github.com/libusb/libusb/releases/tag/v1.0.30)
- **License Text:** https://www.gnu.org/licenses/old-licenses/lgpl-2.1.html
- **Integration:** Dynamically linked as `Contents/Frameworks/libusb-1.0.0.dylib` (`@rpath/libusb-1.0.0.dylib`), called directly by `Corded/Bridge/MTPBridge.c` (for read-only Apple USB presence checks) and transitively by `libmtp.9.dylib`.

---

## Dynamic vs. Static Linking & LGPL-2.1 Compliance

Understanding how Corded links against `libmtp` and `libusb` is important for license compliance:

1. **Dynamic Linking Preserves Corded's Source-Available License:**
   - Corded **dynamically links** against `libmtp.9.dylib` and `libusb-1.0.0.dylib` (stored as standalone `.dylib` files inside `Corded.app/Contents/Frameworks/`). It does **not** statically link either library into the `Corded` Mach-O binary.
   - Under **LGPL-2.1 §6**, dynamically linking allows Corded's own source code to remain under its **Source-Available / Non-Commercial License** (`LICENSE.md`), rather than requiring Corded itself to be licensed under LGPL/GPL.
   - **Never switch `libmtp` or `libusb` to static libraries (`.a`)** unless you also satisfy LGPL-2.1 §6(a) (providing object files or full source code so users can relink against modified library versions).

2. **Requirements When Distributing Prebuilt Binaries (`Corded.dmg` / GitHub Releases):**
   - **User Relinking Freedom:** Users may replace `Contents/Frameworks/libmtp.9.dylib` or `Contents/Frameworks/libusb-1.0.0.dylib` with compatible modified versions and re-sign the app locally (or rebuild Corded directly from this public repository). If macOS Hardened Runtime / notarization is enabled in the future, do not prevent users from rebuilding or replacing the LGPL dylibs.
   - **Include License Texts & Notices in the App / DMG:** Distributed binary packages (`Corded.dmg`) should ship:
     - Corded's `LICENSE.md` (All Rights Reserved — Source-Available / Non-Commercial)
     - This `THIRD_PARTY_NOTICES.md` file
     - Full copies of the **LGPL-2.1** license text (for `libmtp` and `libusb`) and the **Apache-2.0** license text + `NOTICE` (for `adb`)
     - A visible attribution notice inside the macOS **About Corded** window (for example, via a bundled `Credits.rtf` or `Credits.html` in `Contents/Resources/`).
   - **Corresponding Source Code for LGPL Binaries:** Because `Corded.dmg` redistributes compiled `libmtp.9.dylib` and `libusb-1.0.0.dylib` binaries, LGPL-2.1 §6 requires making the exact corresponding source code for those versions (`libmtp 1.1.23` and `libusb 1.0.30`) available alongside the release (for example, attaching or linking the exact matching upstream source tarballs on the GitHub Release page).

3. **Files Excluded from Public Git History:**
   - Prebuilt binaries (`Vendor/bin/adb`, `Vendor/lib/*.dylib`, `dist/*.dmg`, `build/`) are excluded via `.gitignore` and must **not** be committed to the source repository. Source contributors install these dependencies locally (see *Building from Source* in `README.md`), while end-user `.dmg` builds are published exclusively under **GitHub Releases**.
