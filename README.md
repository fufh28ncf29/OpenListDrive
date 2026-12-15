# OpenList Drive for macOS

**OpenList Drive** 是一款商业级完成度的 macOS 原生云存储与同步客户端，以 **OpenList** 为底层云存储聚合引擎，采用 Swift 6、SwiftUI + AppKit、Apple File Provider Framework (`NSFileProviderReplicatedExtension`)、SQLite3 WAL、Keychain、FSEvents 与 `SMAppService` 构建。

> 核心目标：让用户在 macOS 访达（Finder）中像使用普通本地文件夹一样自然使用 OpenList 所挂载的所有云存储，而非网页封装、启停工具或 Rclone 挂载壳。

## 关键特性

- **三种工作模式**：内置 OpenList v4.2.10 本地服务端（默认仅监听 `127.0.0.1`）、多站点远程客户端、以及本地 + 多远程混合模式（按站点严格隔离凭据、缓存与元数据）。
- **macOS 访达原生集成 (`NSFileProviderReplicatedExtension`)**：独立 `.appex` 扩展，支持多域挂载、在线占位符按需下载、保留离线下载与释放空间、第三方应用直接编辑上传、Quick Look 与驱动能力动态映射。
- **高可靠数据安全同步引擎**：FSEvents 独立目录双向同步、上传后二次确认、网络错误与对象不存在严格区分、冲突副本保留、大规模删除安全保护、认证失效自动暂停、跨网盘先复制确认后删源、安全缓存清理与 File Provider 重叠同步拦截。
- **现代 macOS 原生体验**：适配 macOS 26/27 Liquid Glass 并向后兼容 macOS 14/15 材质，内置菜单栏控制中心、多站点原生文件浏览器、流式传输中心与完整 14 项系统风格设置中心。

## 快速开始

```bash
# 1. 一键构建 Release .app、.appex 与 .dmg
./scripts/build.sh

# 2. 运行全部自动化测试（含对接真实 OpenList v4.2.10 的 SDK / SyncEngine / FileProvider 端到端测试）
OPENLIST_REQUIRE_LIVE=1 swift test --disable-sandbox --enable-swift-testing --disable-xctest \
  -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
```

## 文档导航

- [架构说明](docs/ARCHITECTURE.md)
- [OpenList API 实测契约与存储驱动能力矩阵](docs/API_AND_DRIVER_MATRIX.md)
- [数据安全与一致性设计](docs/DATA_SAFETY.md)
- [开源许可证合规清单](docs/LICENSE_COMPLIANCE.md)
- [功能实现清单](docs/FEATURE_CHECKLIST.md)
- [已知限制](docs/KNOWN_LIMITATIONS.md)
- [签名、公证与发布指南](docs/SIGNING_AND_RELEASE.md)
- [用户手册与维护指南](docs/USER_GUIDE.md)
