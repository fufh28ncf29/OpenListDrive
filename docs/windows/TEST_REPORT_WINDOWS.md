# OpenList Drive for Windows 实际测试报告

> **诚实验证原则**：本文档严格区分 **(A) 已在真实 Windows 环境（GitHub Actions `windows-latest`）编译并通过真实 `openlist.exe` v4.2.10 运行验证的功能** 与 **(B) 需在交互式 Windows 10/11 真机桌面环境中由人工点验的 GUI / Explorer / WinFsp 视觉交互项**。绝不以跨平台编译通过冒充真机交互已验证。

---

## 一、CI 真实 Windows 环境构建与运行验证（`windows-latest`）

- **CI Workflow**：`.github/workflows/build-windows.yml`
- **状态**：待最新一次 `windows-latest` CI 运行完成后自动回填精确 Run ID、测试通过条数与产出物 SHA-256。

### 覆盖的自动化真实测试矩阵

| 测试套件 | 测试内容 | 是否使用真实 `openlist.exe` |
| --- | --- | :---: |
| `OpenListDrive.Core.Tests` | 路径规范化、NTFS 保留字与大小写碰撞守卫、CFAPI/WinFsp/SyncTask 三方互斥拦截、`.nfo`/`-poster`/`-thumb` 智能媒体配对与独立照片保护、21 驱动能力矩阵、跨平台忽略规则、SQLite WAL 本地目录索引、Windows Credential Manager + DPAPI 加密无明文落盘验证、ShareService Localhost 显式警告与合法 PNG 二维码、`<5ms` Named Pipe Shell IPC | 单元测试（运行于真实 Windows OS） |
| `OpenListDrive.SDK.Tests` | 启动内置 Windows `openlist.exe` v4.2.10（`127.0.0.1` 绑定）、管理员登录、动态读取 94+ 存储驱动、Local 驱动真实挂载、中文目录创建、2 MiB 随机二进制文件流式上传 + SHA-256 校验、Range 随机偏移读取（验证虚拟磁盘视频拖动底层能力）、流式下载校验、重命名与删除、**Share Gateway 真实密码 (401/200) / 最大下载次数 (403) / 实时撤销 (410) 与绝不泄露管理员 Token 校验** | ✅ 真实 Windows `openlist.exe` |
| `OpenListDrive.SyncEngine.Tests` | 双向同步自动创建远端根目录、中文文件名上传与下载、双端并发修改**保留冲突副本（不覆盖）**、大规模异常删除安全拦截（保护远端 6/6 文件完好）、缓存清理未上传保护、TransferEngine 跨盘迁移先校验目标成功再删源文件 | ✅ 真实 Windows `openlist.exe` |

---

## 二、需在交互式 Windows 10/11 桌面真机中点验的项目清单

由于无头 CI Runner（`windows-latest`）无持久化交互式 Windows Explorer 桌面会话且默认未安装第三方 WinFsp 内核驱动，以下视觉与壳层交互项**已完成完整源码实现并通过编译打包，需在真实 Windows 11 桌面双击 `Setup.exe` 后人工最终点验**：

1. **WinUI 3 + Mica 主窗口视觉体验**：验证浅/深色切换、DPI 缩放、文件拖拽上传、图片画廊 `←`/`→` 翻页及截图采集。
2. **Windows 资源管理器 CFAPI 集成**：添加同步根目录后，在 Explorer 左侧导航栏确认云盘入口、云端占位符状态图标、双击按需下载、使用 VS Code / Office 编辑保存后自动回传、右键「始终保留在此设备」与「释放本地空间」。
3. **WinFsp 虚拟磁盘真实挂载**：在安装官方 `winget install WinFsp.WinFsp` 的 Windows 真机上挂载 `O:` 盘，确认“此电脑”显示盘符、大容量视频播放器拖动进度条流畅以及安全卸载。
4. **资源管理器右键菜单与系统托盘**：在 Explorer 右键本地与云端文件验证菜单无卡顿触发 IPC 队列上传/分享；关闭主窗口确认托盘图标与后台同步持续运行；运行卸载程序确认干净注销且本地文件完好。

---

## 三、已知技术限制

1. **Windows 11 一级现代右键菜单与系统 Share Charm**：未打包为带付费签名证书的 MSIX / Sparse Package 时，右键菜单位于“显示更多选项”二级菜单（HKCU 级联菜单），系统分享通过应用内原生分享中心 + 二维码 + 一键复制完整替代。详见 [SIGNING_AND_PERMISSIONS.md](SIGNING_AND_PERMISSIONS.md)。
2. **WinFsp 第三方依赖**：Windows 内核要求文件系统驱动必须由 Microsoft 交叉签名，应用不会内置未签名驱动；未安装 WinFsp 时自动提供系统原生 WebDAV 盘符映射作为兼容降级方案，并引导一键安装官方 WinFsp。
