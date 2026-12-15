# Third-Party Open Source Notices & Trademark Disclaimer

OpenList Drive's own macOS Swift source code, UI, sync engine, scripts, and
generated app icon (`scripts/generate_icon.swift`) are original works licensed
under the MIT License (see `LICENSE`).

This repository contains **zero third-party Swift package dependencies** and
**zero copied proprietary code or visual assets**.

---

## 1. OpenList Core (Bundled Standalone Executable in Release Artifacts)

- **Component**: OpenList (`OpenListTeam/OpenList`) v4.2.10 (`darwin/arm64`)
- **License**: GNU Affero General Public License v3.0 (AGPL-3.0)
- **Official Repository & Source Code**: https://github.com/OpenListTeam/OpenList
- **Official Release**: https://github.com/OpenListTeam/OpenList/releases/tag/v4.2.10
- **Verified Archive SHA-256** (`openlist-darwin-arm64.tar.gz`):
  `160f22aba518107bc4523c4b1a27afb6af3b00aed9870ea37505ebca2d4b8ccc`
- **Integration Boundary**:
  - The OpenList binary is **not** committed into this Git repository; it is
    downloaded unmodified during release/CI packaging.
  - At runtime, OpenList runs strictly as an isolated standalone child process
    (`Contents/Resources/Binaries/openlist`) communicating with OpenList Drive
    exclusively over its public localhost HTTP REST / WebDAV APIs. No OpenList
    source code is compiled or linked into the Swift application binary.
  - In accordance with GNU AGPL-3.0, unmodified source code for OpenList is
    publicly available at https://github.com/OpenListTeam/OpenList. Full text
    of the GNU AGPL-3.0 license: https://www.gnu.org/licenses/agpl-3.0.txt

---

## 2. System Libraries & Operating System Frameworks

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
