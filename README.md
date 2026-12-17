# OpenList Drive (macOS & Windows 原生云存储客户端)

**OpenList Drive** 是一款商业级完成度的跨平台原生云存储与同步客户端（支持 **macOS** 与 **Windows 10/11**），以 **OpenList** 为底层云存储聚合引擎，让用户在 Finder 和 Windows 资源管理器中像使用普通本地文件夹一样自然使用所有挂载云存储。

## 关键特性

- **[媒体中心使用与恢复指南](docs/CINEMA.md)**。个人视频优先使用同目录 NFO 和封面，缺失时通过 FFprobe 和 FFmpeg 生成，可自动写回原目录。电影与剧集可选 TMDB 匹配。媒体库使用 mpv 和 uosc 播放，支持续播。

- **三种工作模式**：内置 OpenList v4.2.10 本地服务端（默认仅监听 `127.0.0.1`）、多站点远程客户端（NAS/VPS/Docker/WebDAV）、以及混合模式（按站点严格隔离凭据、缓存与元数据）。
- **macOS 原生版 (`Sources/`)**：Swift 6 + SwiftUI + AppKit、Liquid Glass 材质、FSEvents 双向同步、SQLite WAL 本地目录索引、智能 `.nfo`/`-poster`/`-thumb` 媒体配对与图片画廊 `←`/`→` 翻页。
- **Windows 原生版 (`windows/`)**：.NET 8 + WinUI 3 (Windows 11 Mica) + Win32 系统托盘，完整继承 macOS 全部能力并解锁 Windows 专属系统集成：
  - **Windows Cloud Files API (`cldapi.dll`)**：资源管理器侧边栏云盘、在线占位符按需下载、始终保留离线、释放空间与编辑自动回传（免付费证书即可使用）。
  - **独立虚拟磁盘盘符（`O:` / `P:` / `Q:` / `R:` / `X:`）**：动态调用官方已签名 **WinFsp**，支持 1MB 分块 Range 视频拖动读缓存与只读挂载。
  - **Windows 安全文件分享中心**：严格区分本机/局域网/公网/网盘直链，独立 Token 隔离网关真实校验密码、有效期、次数与撤销，并生成二维码。
  - **资源管理器右键菜单**：HKCU 级联菜单 + `<5ms` 命名管道 IPC（不阻塞 Explorer）。
- **高可靠数据安全同步引擎**：上传确认、冲突副本保留、大规模异常删除拦截、未上传文件防误清理、跨网盘先校验复制再删源与三套机制严格互斥。

## 快速开始

### macOS 构建与测试

```bash
./scripts/build.sh
```

### Windows 一键构建、实测与打包（Windows 10/11 + .NET 8 SDK）

```powershell
.\scripts\build-windows.ps1
```

产出物位于 `dist\win-x64\`：`OpenListDrive-1.0.0-win-x64-Setup.exe`、`OpenListDrive-1.0.0-win-x64-Portable.zip` 与 `SHA256SUMS.txt`。

## 文档导航

### macOS 文档
- [架构说明](docs/ARCHITECTURE.md)
- [OpenList API 实测契约与存储驱动能力矩阵](docs/API_AND_DRIVER_MATRIX.md)
- [数据安全与一致性设计](docs/DATA_SAFETY.md)
- [开源许可证合规清单](docs/LICENSE_COMPLIANCE.md)
- [功能实现清单](docs/FEATURE_CHECKLIST.md)
- [已知限制](docs/KNOWN_LIMITATIONS.md)
- [签名、公证与发布指南](docs/SIGNING_AND_RELEASE.md)
- [用户手册与维护指南](docs/USER_GUIDE.md)

### Windows 文档
- [跨平台代码复用与适配对照表](docs/windows/CODE_REUSE_MATRIX.md)
- [macOS 与 Windows 功能对照表](docs/windows/FEATURE_PARITY_MATRIX.md)
- [Windows 原生版架构说明](docs/windows/ARCHITECTURE_WINDOWS.md)
- [签名、权限与系统限制专项说明](docs/windows/SIGNING_AND_PERMISSIONS.md)
- [Windows 安装、使用与维护指南](docs/windows/USER_AND_MAINTENANCE_GUIDE.md)
- [Windows 实际测试报告](docs/windows/TEST_REPORT_WINDOWS.md)
