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

<sub>Free &amp; open source · 100% offline · Zero telemetry · macOS 14 Sonoma or newer (M1–M4)</sub>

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
