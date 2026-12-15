# 上游调研与许可初筛

本轮按默认分支抽查。当前产物只使用系统框架和自写 Swift。未打包以下第三方实现，正式集成前需固定版本、复核文件头、传递依赖、通知与源码交付义务。

| 项目 | 参考位置与取舍 | 许可初筛 |
|---|---|---|
| [OpenList](https://github.com/OpenListTeam/OpenList) | server/router.go、handles 下 auth、fsread、fsmanage、fsup，middlewares/auth.go、internal/model/user.go 与 drivers/local/driver.go。独立进程，通过 HTTP 访问 | AGPLv3，分发前准备对应源码及修改说明，核查网络使用条款 |
| [OpenList Desktop](https://github.com/OpenListTeam/OpenList-Desktop) | README 的 Tauri 与 Rust 桌面方案，参考服务边界 | GPLv3，仅参考 |
| [OpenListApp](https://github.com/OpenListApp/OpenListApp) | 移动端项目定位，未采用移动界面 | 根许可 MIT，仍需核对依赖 |
| [OpenListLib](https://github.com/OpenListApp/OpenListLib) | 比较内嵌库与独立服务的生命周期 | AGPLv3，暂不链接 |
| [Nextcloud Apple](https://github.com/nextcloud/apple-clients) | FileProviderExtension 入口、Info.plist 与授权组，参考跨进程认证 | 根 LICENSE 和 COPYING 未取得，禁止引入直至核清 |
| [Nextcloud Desktop](https://github.com/nextcloud/desktop) | src/libsync/discovery.cpp 的大小写冲突与发现流程 | COPYING 为 GPLv2，按文件复核 |
| [rclone](https://github.com/rclone/rclone) | fs/sync/sync.go 的复制、比较与删除排序 | MIT，复用须保留通知 |
| [Syncthing](https://github.com/syncthing/syncthing) | lib/model/folder_sendrecv.go 的改名候选识别 | MPL 2.0，关注修改文件源码义务 |
| [Sparkle](https://github.com/sparkle-project/Sparkle) | README.markdown 与 LICENSE，后续用于宿主更新 | MIT 类许可，复核附带组件与通知 |

[File Provider](https://developer.apple.com/documentation/fileprovider) 负责系统文件与占位，扩展负责远端对象及内容。[Service Management](https://developer.apple.com/documentation/servicemanagement) 留给登录后台服务。接口以服务源码为准，联调需对照[部署文档](https://doc.oplist.org/)和实际版本。

交互取舍来自公开帮助页。[Dropbox](https://help.dropbox.com/sync/online-only-mac) 的在线文件按打开触发下载，[OneDrive](https://support.microsoft.com/en-us/onedrive/how-to-access-onedrive-settings) 的菜单栏设置入口和 [iCloud Drive](https://support.apple.com/en-gb/guide/mac-help/mchl1a02d711/mac) 的本地保留行为分别对应占位、控制中心与离线操作。商业产品内部同步协议未经验证。完整依赖审计与驱动实机对照仍待完成。
