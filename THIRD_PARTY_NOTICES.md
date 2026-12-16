# Third-Party Open Source Notices & Trademark Disclaimer

OpenList Drive's own macOS Swift source code, UI, sync engine, scripts, and
generated app icon (`scripts/generate_icon.swift`) are original works licensed
under the MIT License (see `LICENSE`).

This repository contains **zero third-party Swift package dependencies** and
**zero copied proprietary code or visual assets**.

---

## 1. OpenList Core (Bundled Standalone Executable in Release Artifacts)

- **Component**: OpenList (`OpenListTeam/OpenList`) v4.2.10 (`darwin/arm64`, `windows/amd64`, `windows/arm64`)
- **License**: GNU Affero General Public License v3.0 (AGPL-3.0)
- **Official Repository & Source Code**: https://github.com/OpenListTeam/OpenList
- **Official Release**: https://github.com/OpenListTeam/OpenList/releases/tag/v4.2.10
- **Verified Archive SHA-256 Digests**:
  - `openlist-darwin-arm64.tar.gz`: `160f22aba518107bc4523c4b1a27afb6af3b00aed9870ea37505ebca2d4b8ccc`
  - `openlist-windows-amd64.zip`: `e5317fb186a541558421ffebd4b0b9579d0292f9e884025f0b85994bbf6c7c81`
  - `openlist-windows-arm64.zip`: `90a695c3e0b2d18bcae14beeda0828980d75419f7b0d2c0d89d03b5f8e1831e1`
- **Integration Boundary**:
  - The OpenList binary is **not** committed into this Git repository; it is
    downloaded unmodified during release/CI packaging.
  - At runtime, OpenList runs strictly as an isolated standalone child process
    (`Contents/Resources/Binaries/openlist` on macOS, `openlist.exe` on Windows)
    communicating with OpenList Drive exclusively over its public localhost HTTP
    REST / WebDAV APIs. No OpenList source code is compiled or linked into the
    Swift or .NET application binaries.
  - In accordance with GNU AGPL-3.0, unmodified source code for OpenList is
    publicly available at https://github.com/OpenListTeam/OpenList. Full text
    of the GNU AGPL-3.0 license: https://www.gnu.org/licenses/agpl-3.0.txt

---

## 2. Windows Edition NuGet & Optional System Dependencies

- **Microsoft.WindowsAppSDK** (WinUI 3) & **Microsoft.Windows.SDK.BuildTools**: MIT / Microsoft Windows App SDK License — https://github.com/microsoft/WindowsAppSDK
- **Microsoft.Data.Sqlite** (SQLitePCLRaw + SQLite3): MIT / Apache-2.0 / Public Domain — https://github.com/dotnet/efcore
- **System.Security.Cryptography.ProtectedData** (Windows DPAPI): MIT — https://github.com/dotnet/runtime
- **QRCoder** (QR code PNG generation): MIT — https://github.com/codebude/QRCoder
- **xUnit.net** (test runner, test projects only): Apache-2.0 — https://github.com/xunit/xunit
- **WinFsp & `winfsp.net`** (Managed `.NET` host binding + optional external WinFsp runtime dynamically loaded when installed via official Microsoft-signed installer): GPLv3 with FLOSS Exception / Commercial — https://winfsp.dev/ . OpenList Drive does **not** bundle or modify WinFsp kernel driver binaries in this repository.

---

## 3. System Libraries & Operating System Frameworks

- **SQLite3** (`libsqlite3`, macOS system library): Public Domain — https://www.sqlite.org/copyright.html
- **Apple macOS Frameworks** (`SwiftUI`, `AppKit`, `AVFoundation`, `AVKit`,
  `QuickLookUI`, `CryptoKit`, `CoreServices`, `UniformTypeIdentifiers`,
  `ImageIO`): Provided by macOS / Apple SDK. File and folder icons are rendered
  at runtime through macOS system APIs (`NSWorkspace.shared.icon(for:)` and SF Symbols).

---

## 3. Trademark & Non-Affiliation Disclaimer

OpenList Drive is an independent, community-developed macOS client. It is not
officially affiliated with, endorsed by, or sponsored by OpenListTeam, Apple Inc.,
Dropbox, Microsoft, or any cloud storage provider mentioned in documentation or
driver lists. All product names, logos, and brands are property of their
respective owners.
