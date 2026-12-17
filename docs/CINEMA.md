# 媒体中心使用与维护

## 连接与入库

1. 在「全部文件」中连接内置或远程 OpenList，右键一个影视目录，选择「添加到媒体库…」。也可以在侧边栏「媒体中心 → 管理媒体库」中输入站点路径。独立 WebDAV 站点暂不能直接建库。
2. 检查站点名和路径。建议先选一部剧或一个电影目录验证命名规则。加入父目录后无需重复添加子目录。
3. 可选填自己的 TMDB API Key 或 API Read Access Token。只有填写后才会向 TMDB 发送匹配查询，图片从 TMDB 图片服务获取。密钥仅保留在当前页面，退出页面后如需在线匹配请重新填写。文件旁已有 NFO 和图片时可离线识别元数据，扫描目录仍需连接 OpenList。
4. 点「添加并扫描」。暂停在当前处理批次结束时生效。离开页面后，可在「管理媒体库」中继续。网络错误时保留已入库条目。完成后可重新扫描目录树，未变化的条目复用已有信息。

## 看电影和追剧

- 文件名可以使用 `电影名 (2024).mkv`、`剧名.S01E03.mp4` 或 `剧名/Season 02/03.mkv`。同目录支持同名 NFO、`-poster.jpg`、`-thumb.jpg`、`poster.jpg`、同名前缀的 SRT、ASS、SSA、VTT 等字幕。
- 同一类型按 TMDB ID 聚合，缺少 ID 时按规范化标题和年份聚合。点击剧集或多版本海报查看分集、来源、大小与路径。多版本仅表示候选来源，不代表内容重复。缺集提示只检查已有季内从第 1 集到当前最大集号之间的空位。
- 从详情页输入片名或数字 TMDB ID 更正单个版本。手动纠正会锁定。收藏和进度按实际文件独立记录，避免把不同剪辑版本的播放时间混在一起。
- 点击「播放 / 续播」在独立 mpv 窗口播放，空格暂停，J 切换字幕，# 切换音轨，Q 退出。已看完的影片再次播放时从头开始。播放时保持应用运行。
- 播放链接由本机回环代理临时生成。对有明确年份或 TMDB ID 的多版本条目，若选中来源在起播前不可读，依次检查同一条目同一集的其他版本。播放中的过期直链由当前来源重取，避免在一次播放中拼接不同编码的文件。

## 写入与恢复

- 扫描、查看、收藏和移除媒体库只修改本机数据。移除会清除该目录的本地观看记录和收藏，已缓存的图片可能保留。
- 在单个文件版本卡片上勾选后，打开「整理」。每次最多选择同一页的 60 个文件。可以分别预览并执行标准化改名、新建 NFO 或写入已有 JPEG 海报。建议先改名再生成附属文件。
- 变更会检查来源大小、修改时间、目录写权限、应用只读保护和目标名称。存在配套字幕或图片等文件时保留原名。云端操作不具备跨请求的原子性，期间请避免其他客户端同时改动同一目录。遇到错误会停止后续操作，已经写入的项目不会自动回滚。完成后重新扫描。
- 文件夹同步传播云端删除时，原本地文件会移入应用数据目录的 `Recovered/<任务 ID>/<唯一编号>/`。需要恢复时，先暂停相应同步任务再复制文件。恢复目录不会自动清理，请定期核对空间。此功能仅用于本地文件夹同步，不涵盖直接删除网盘文件、虚拟磁盘或系统占位符。
- 数据目录为 Windows 的 `%LOCALAPPDATA%\OpenListDrive` 或 macOS 的 `~/Library/Application Support/OpenListDrive`。媒体索引位于 `Cinema/catalog.sqlite`，包含路径和观看记录。请勿公开上传该数据库。

## 实现与验证

SwiftUI 和 WinUI 3 通过标准输入将请求发送给应用内附带的 Node.js 进程。媒体引擎使用 node:sqlite。mpv 为独立进程，未在主程序中链接 libmpv。打包时要求 Python 3.10+、tar、curl 和访问 Node.js 发行站与 GitHub Releases 的网络。macOS 播放器取自 macOS 15 ARM 构建，建议 macOS 15 或更新系统。

本地使用 Node 24 运行 `node --test shared/cinema/cinema.test.mjs`。完整安装包通过仓库原有的两份 GitHub Actions 工作流生成。macOS ARM64 和 Windows x64 还会在打包阶段尝试启动临时 OpenList Local 存储，扫描合成媒体样本，调用随包 mpv 无界面播放，验证进度回传与 NFO 写入。Windows ARM64 走交叉编译。实际网盘、TMDB 账号、硬件解码、HDR 和音轨输出需要单独做设备测试。

[OpenList Scraper](https://github.com/LandonLi/openlist_scraper/tree/v1.4.3) 的默认文件名规则保留原始 MIT 声明。同步恢复策略参考 [Syncthing 文件版本管理](https://docs.syncthing.net/users/versioning.html) 和 [Nextcloud 冲突副本](https://docs.nextcloud.com/server/stable/user_manual/en/desktop/conflicts.html)，沿用本项目原生同步引擎。第三方组件来源见 [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md)。

This product uses the TMDB API but is not endorsed or certified by TMDB.
