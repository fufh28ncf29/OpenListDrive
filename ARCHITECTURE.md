# 架构与信任边界

## 当前实现

App/Drive.swift 使用 SwiftUI 管理连接、验证、注册和刷新。每个 UUID 对应一个 NSFileProviderDomain。宿主和扩展按 UUID 从共享 Keychain 访问组读写站点配置。注册失败尝试撤销新凭据，远端已创建的空目录留待检查。

Provider/Provider.swift 在扩展进程内按域加载 Space。Enumerator 分页读取目录后交付元数据。Item 提供标识、类型、版本与操作能力。fetchContents 下载到系统提供的临时位置。写操作在单个扩展实例内互斥，忙时返回错误。扩展进程私有 JSON 文件按域原子保存路径与 UUID 映射，客户端改名沿用 UUID。远端改名、同路径替换、并行进程竞争尚未解决。

Shared/OpenList.swift 编译进两个目标。URLSession 使用临时会话，禁止重定向、Cookie 和共享凭据缓存。API 请求携带 Authorization，文件下载单独使用同源 raw_url。下载落盘，摘要以 1 MiB 分块计算。列表每页 200 条，最多 1000 页，完整列表暂存内存。

## 后续设计

用 SQLite 事务关联站点、对象、父子关系、基线版本、扫描代次和传输日志。只提交完整扫描的锚点。待上传内容先落持久化暂存区，任务从待执行进入传输、远端确认、提交或冲突。崩溃重启先核查不确定提交，禁止盲目覆盖。独立目录由 FSEvents 提示重新扫描，注册前按卷和文件标识排除域路径及嵌套任务。

OpenList Go Core 计划作为 SMAppService 管理的独立进程，默认绑定回环地址。控制通道需验证调用方。内核升级先验签、校验兼容性、备份并验证回滚。Sparkle 仅用于宿主更新。上述进程、数据库、同步引擎和自动更新尚未实现。
