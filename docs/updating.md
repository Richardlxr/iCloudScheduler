# 自动更新维护

应用使用固定版本 Sparkle 2.9.6（MIT，Package.resolved 锁定提交），原生标准更新窗口负责检查、下载、失败提示、验证、安装与重启。设置页面仅绑定 Sparkle 的持久设置，不额外轮询。默认每天检查，关闭系统画像，不允许无人确认的后台安装。

菜单栏应用通过 gentle reminders 显示新版本入口，不主动抢焦点。用户点击入口后显示更新内容与安装按钮。安装等待进行中的模型生成、日历写入及连接测试结束；不可持久化的附件、未完成编辑或不允许保留的输入会阻止重启并提示处理。更新失败由 Sparkle 显示错误，原应用及配置保留。

## 信任与签名

- `SUPublicEDKey` 是公开的 Ed25519 更新公钥；私钥在本机钥匙串的 Sparkle account `dev.icloudscheduler.updates`。不得放进仓库、release、日志或 README。请自行通过安全方式备份钥匙串凭证；丢失此密钥会使已安装版本无法验证未来更新。
- `SURequireSignedFeed` 和 `SUVerifyUpdateBeforeExtraction` 同时开启：清单也签名，包在解包前验证。SHA256SUMS 供用户核对，不替代更新签名。
- 更新源固定为 `https://github.com/Richardlxr/iCloudScheduler/releases/latest/download/appcast.xml`。发布时必须包含名为 `appcast.xml` 的签名附件，且与 DMG 同属一个 release。
- feed 只引用同仓库不可复用的版本 tag 中的 Universal DMG。发布后的包或清单不可手工修改；任何修改必须重新签名。
- ad-hoc 构建为加载官方已签名 Sparkle 框架，单独使用 `iCloudScheduler-adhoc.entitlements` 放开 Library Validation。指定 `SIGNING_IDENTITY` 时使用原权限文件、按内部工具到框架到主应用顺序签名。Sparkle 更新签名不能替代 Apple Developer ID、公证和系统权限。
- 自 0.7.0 起，公开发布的应用与 DMG 使用团队 `9S948B2LF8` 的 Developer ID Application 签名。更新时保持团队和 Bundle ID 不变。公证和票据装订需要单独核验，0.8.0 与 0.9.0 使用 Developer ID 签名，未进行 Apple 公证。

## 发布步骤

1. 提升 `Resources/Info.plist` 的展示版本和**严格递增**的 `CFBundleVersion`，创建 `docs/releases/v版本.md`。公共更新只发布稳定版本、Universal 架构。
2. `SIGNING_IDENTITY='Developer ID Application: <name> (9S948B2LF8)' ./scripts/build-app.sh release`，运行核心、原生与 workflow 检查。检查失败不发布。
3. `./scripts/package-release.sh` 先公证并装订应用，再生成 ZIP 与 DMG，随后为 DMG 签名、公证、装订，最后写 SHA256SUMS。公证被拒时脚本打印 Apple 日志并中止。装订会改变 DMG 内容，所以 Sparkle 签名必须在这一步之后。
4. `uv run --no-project --python 3.14 scripts/generate-update-feed.py` 调用 Sparkle 工具核对公钥、签名 DMG 和 `dist/appcast.xml`，随后验证两者。私钥不会导出。
5. 创建 Git tag 和**草稿** GitHub Release，一次上传 DMG、ZIP、SHA256SUMS、appcast.xml；核对附件存在且大小/哈希正确后，再公开为 latest。避免让自动更新用户看到尚未上传完的清单。
6. 使用上一版在隔离目录检查真实下载、签名、替换和重启；验证 latest/download/appcast.xml 已指向新 release。不要为测试发布虚假的超高版本或把测试 feed 放进正式包。

首次启用更新的 0.2.0 需由 0.1.x 用户手动安装一次。后续 release 必须继续上传签名 feed；临时补传会出现短暂检查失败，应优先使用草稿发布。

## 上游依据

- [Sparkle 官方接入与签名要求](https://sparkle-project.org/documentation/)
- [程序化初始化和 SwiftUI 设置](https://sparkle-project.org/documentation/programmatic-setup/)
- [更新发布与 appcast 格式](https://sparkle-project.org/documentation/publishing/)
- [后台应用的轻提示](https://sparkle-project.org/documentation/gentle-reminders/)

以上文档核对于 2026-09-12。

## 更新后权限重复请求（2026-09-15）

旧版使用 ad-hoc 签名。macOS 隐私授权和钥匙串访问依赖应用的 designated requirement；ad-hoc 默认要求绑定当前二进制，替换后可能重新请求权限。保持 Bundle ID 或 Sparkle EdDSA 签名本身不足以保留这些授权。

正式分发应持续使用同一开发团队的 Developer ID Application 签名，保持 Bundle ID `dev.icloudscheduler.app` 和钥匙串 service/account 不变，并按正式流程公证。首次从 ad-hoc 迁移到 Developer ID 时仍可能需要再授权一次，不能从应用内迁移或绕过系统授权。

```sh
SIGNING_IDENTITY='Developer ID Application: <name> (<TEAMID>)' ./scripts/build-app.sh release
./scripts/package-release.sh
```

打包脚本现在默认拒绝非 Developer ID 的分发包。本机测试仍允许 ad-hoc 构建；确实需要分发这种包时，必须显式设置 `ALLOW_ADHOC_RELEASE=1`，并接受权限可能再次提示的限制。

## Developer ID 签名与公证（2026-09-26）

一次性准备：

1. Xcode → Settings → Accounts → 团队 → Manage Certificates → `+` → Developer ID Application。私钥只在这台 Mac 的钥匙串，需自行导出 .p12 安全备份；换机器或丢失私钥时可重新签发，同一团队签发的新证书仍满足 designated requirement。
2. 在 account.apple.com 生成 App 专用密码，运行 `xcrun notarytool store-credentials iCloudScheduler-notary --apple-id <开发者 Apple ID> --team-id 9S948B2LF8`。凭证只存在钥匙串，打包脚本仅按名称引用；可用 `NOTARY_PROFILE` 换用其他名称。

designated requirement 形如 `anchor apple generic and certificate leaf[subject.OU] = "9S948B2LF8" and …`，按团队而非单张证书识别应用，因此证书续期不影响已有授权。

本机自用可以改用 Apple Development 证书固定身份，同样能避免重复授权，但不能用于分发，打包脚本会拒绝。Sparkle 允许在 EdDSA 密钥不变时更换 Apple 代码签名，因此 0.6.0（ad-hoc）可以在应用内直接更新到 0.6.1；不要同时更换 EdDSA 密钥和签名团队。

发布前对比前后两版 `codesign -d -r- <app>` 的要求，并在独立测试用户下完成真实升级，核对日历权限、钥匙串读取和登录项。不要修改 TCC 数据库、关闭系统保护或把钥匙串访问开放给所有应用。

依据：[Apple TN3127: Inside Code Signing: Requirements](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)。
