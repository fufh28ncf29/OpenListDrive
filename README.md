# OpenListDrive

macOS 14+ 的 OpenList 原生客户端预览版。当前可输入已有服务的地址、令牌和远端目录，验证账号并显示条目数。尚未内置 OpenList 服务端。

## 下载预览版

在 [Actions](https://github.com/fufh28ncf29/OpenListDrive/actions/workflows/preview.yml) 选择成功的运行，下载下方的 Artifacts 并解压。Apple Silicon 预览包包含应用 ZIP、DMG 和 SHA256SUMS，保留 7 天。可在解压目录运行 `shasum -a 256 -c SHA256SUMS` 校验。预览版仅做临时签名，未经 Apple 公证，系统可能阻止打开。

## 构建

推送 main 或手动 Run workflow 即可在 GitHub 托管的 Mac 上检查 Xcode 工程、运行离线测试并用 Swift 编译器打包。无需上传证书或访问令牌。也可在本机安装 Command Line Tools 后依次运行 `bash Scripts/test.sh` 和 `bash Scripts/build.sh`。

预览包不包含 Finder 扩展。相关源代码保留，签名、域注册与真实服务验收进度见 [验证记录](Docs/Validation.md)。
