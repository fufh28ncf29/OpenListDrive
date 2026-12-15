# OpenListDrive

macOS 14+ · Apple Silicon。Actions 安装包内置 [OpenList v4.2.10](https://github.com/OpenListTeam/OpenList/tree/v4.2.10) 独立服务端，包含上游 AGPL 许可，未修改内核源码。仅供个人预览，未公证。

1. 将应用拖入「应用程序」，打开「本地服务」，点击「启动服务」。默认仅监听 127.0.0.1:5244。
2. 首次启动显示管理员账号，点击显示密码并保存。首次创建账号时自动建立应用内会话。进入「管理后台」点击「添加存储」，后续服务重启请在应用内登录。丢失密码可停机重置。
3. 「我的文件」和「管理后台」共用应用内 WebKit 会话。切换到服务面板再返回时保留当前页面。停止服务会清除会话并中断未完成的下载。Finder 可通过 ⌘K 连接复制的 WebDAV 地址，需账号具备相应权限。此方式不提供 File Provider 占位符。
4. 关闭窗口后通过菜单栏操作，退出应用会停止服务。数据在 ~/Library/Application Support/OpenListDrive/data。停机后可调整端口或备份目录，备份含凭据。运行记录仅含本次服务事件。
5. 远程连接保留为独立入口，只验证账号与目录。自动同步、登录启动和在线更新尚未开放。

## 下载预览版

在 [Actions](https://github.com/fufh28ncf29/OpenListDrive/actions/workflows/preview.yml) 选择成功的运行，下载下方的 Artifacts 并解压。Apple Silicon 预览包包含应用 ZIP、DMG 和 SHA256SUMS，保留 7 天。可在解压目录运行 `shasum -a 256 -c SHA256SUMS` 校验。预览版仅做临时签名，未经 Apple 公证，系统可能阻止打开。

## 构建

推送 main 或手动 Run workflow 即可在 GitHub 托管的 Mac 上检查 Xcode 工程、运行离线测试并用 Swift 编译器打包。无需上传证书或访问令牌。本机离线构建缺少 build/openlist 和 build/OpenList-LICENSE 时仅用于界面测试。
