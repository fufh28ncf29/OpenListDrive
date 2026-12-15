# 构建、验证和发布记录

环境为 macOS 27.2.1 arm64、Swift 6.4.2、Command Line Tools。未发现完整 Xcode、Go、OpenList 可执行文件或有效签名身份。127.0.0.1:5244 拒绝连接，命令行无法解析 GitHub 下载域名。已通过授权 GitHub 接口查看上游源码。

| 检查 | 本轮结果 |
|---|---|
| bash Scripts/test.sh | 路径及地址限制、索引重载、改名与撤销映射、SHA-256 已通过。测试索引使用临时目录 |
| bash Scripts/build.sh | swiftc 编译并链接 arm64 宿主及扩展。临时目录内 codesign 深度严格检查和 hdiutil verify 通过 |
| Xcode 工程 | plutil 语法检查通过。xcodebuild 因缺少完整 Xcode 退出 |
| 启动 | 受限命令行在 AppKit 注册时退出。访达启动 ZIP 解压版成功，看到原生表单。随后修正预览版启动时多余的域查询，重新编译打包 |
| Finder、真实服务 | 跳过。无测试实例、有效签名和可注册域。无 Finder 实测截图、真实吞吐或同步成功记录 |

## 使用

在仓库根目录执行 bash Scripts/build.sh。默认预览产物在 build 下。当前工作区会附加 FinderInfo 属性，导致散装应用严格签名复查失败。优先解压 OpenListDrive-Preview.zip 至本地非云目录。预览版提供连接验证，禁用 Finder 注册。DMG 仅验证映像校验和，尚未完成安装回归。

开发签名需完整 Xcode。在两个目标选择同一团队，配置可注册的宿主和扩展 Bundle ID、共同的 App Group 和 Keychain Sharing。同步修改 Info.plist 中的标识、DriveGroup、NSExtensionFileProviderDocumentGroup、两个 entitlements 和工程设置。验证 AppIdentifierPrefix 展开值及描述文件匹配。配置签名后执行 TEAM_ID=团队编号 bash Scripts/build.sh。检查签名和扩展注册，再从应用注册测试域。

## 实例验收

1. 使用空白 Local 测试存储，记录内核版本、驱动、权限与服务地址类型。在本机安全注入 DRIVE_URL、DRIVE_TOKEN 和 DRIVE_ROOT，运行 bash Scripts/test.sh。默认只读取账号及目录。不要提交环境文件。
2. 仅对可丢弃测试存储设置 DRIVE_WRITE=1。探针新建 UUID 子目录，写入含中文和特殊字符的文件，回读并核对摘要，修改、改名、删除该测试文件。保留目录用于审计。任何异常都应检查远端残留。
3. 在签名应用添加只读域，核查 Finder 位置、分页、占位与首次打开产生的流量。注册写入测试域，退出宿主，拖入测试文件，检查服务端摘要、文本编辑保存、改名、删除、断网及令牌失效。保存脱敏截图和失败步骤。
4. 测试远端并发修改、同名冲突、断线后重启和大文件内存。任何不可解释的内容变化阻止扩大写入范围。

## 发布

分发前使用 Developer ID Application 从内到外签名，启用 Hardened Runtime，核查授权及嵌套签名。提交最终 DMG 至 notarytool，成功后 staple、validate 并在干净 Mac 验证 Gatekeeper、安装、扩展和升级。预览包未公证。正式证书、更新密钥、版本源与回滚演练均待配置。

## 独立预览构建

默认构建仅编译宿主，使用 PREVIEW 条件隐藏注册及写入选项，不打包 appex。历史双目标结果仅对应旧版本。GitHub Actions 在 macos-15 环境用 xcodebuild -list 检查工程，随后运行离线测试及临时签名构建。每次结果以 Actions 记录为准，不代表真实服务器或 Finder 验收通过。

## 本地服务
Actions 校验 OpenList v4.2.10 的官方 darwin-arm64 归档摘要，临时签名后用成品中的内核运行 SMOKE。仅在临时目录验证 API、端口冲突、管理员登录和重启，结果以该提交的 Actions 记录为准。未使用个人存储。

v4.2.10 空库启动后尚未创建管理员，admin random 只适用于重置。先读 /api/public/init_status，再按需调用 /api/public/init/setup。已有账号跳过初始化。

## 0.2.0 原生管理
SwiftUI 直接请求 OpenList 4.2.10。CI 使用临时 Local 存储创建与读回、文件枚举、存储编辑与启停、站点标题修改、普通账号创建、元信息保存、重新登录，并检测 WebKit 依赖。具体结果见对应 Actions。尚未验证真实云盘和所有交互。
## 0.3.0
本机通过离线测试与 DMG 校验。Actions 在临时 Local 挂载中检查挂载映射、中文子目录创建和回读、进入、路径栏、搜索及前进后退。测试调用与按钮相同的导航逻辑，不模拟鼠标。未改动已有挂载。

## 0.4.0 原生媒体
按 OpenList 4.2.10 的 fsread.go、router.go、down.go 核对列表、签名和本机代理。离线测试与应用编译分别执行。Actions 的 MediaProbe 在临时 Local 目录生成 PNG 与 H.264 MP4，检查图片解码、目录子项数和封面、播放时钟、显式下载及 SHA-256，结果以对应运行记录为准。未使用真实网盘账号，未实测 Finder 或不同视频封装。
