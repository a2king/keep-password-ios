# Keep Password iOS

SwiftUI 密码保险库，最低支持 iOS 26.0。开发进度和跨端约束见 [PLAN.md](./PLAN.md)。

## 构建与集中验收

用 Xcode 27 打开 `KeepPassword.xcodeproj`，选择 `KeepPassword` scheme。界面可以在 iPhone 模拟器验证。验证相机、设备认证和系统填充时，为主 App 与扩展选择同一个 Apple Developer Team，并确认该 Team 可为 App Group `group.com.keeppassword.app`、共享钥匙串组和 AutoFill 权限签名。保险库内容可以用合成测试账号和独立测试桶验证。

| 验收项 | 操作和预期 |
| --- | --- |
| 本地保险库 | 新建保险库并保存 `.kpkey`。新建登录，添加两个账号和敏感字段，保存后锁定、重新打开。检查密码默认隐藏，复制后过期，最近查看在重启后仍可见。尝试错误短密钥，再用 `.kpkey` 重设。 |
| 条目与搜索 | 通过空间、类型、标签和收藏过滤，切换跨空间搜索。检查详情里多账号布局，验证新增、排序、撤销修改、删除及 SSH 密钥引用。 |
| 云同步 | 在电脑和 iPhone 使用合成保险库。用网站测试账号及邮件验证码绑定，两端各新增、编辑和删除，再双向同步。用错误 `.kpkey` 检查暂停写入，正确文件恢复后逐条处理冲突并核对双方字段。 |
| 系统填充 | 解锁后在主 App「首页 → 设置」打开 Face ID / Touch ID 解锁开关，再到系统「设置 → 通用 → 自动填充与密码」开启 Keep Password。用 Safari 的合成登录页测试候选、扩展内认证、搜索手选、保存网站关联。设置中的诊断可确认主 App 和扩展访问同一容器。 |
| 验证码与工具 | 从底部「验证码」标签分别用 Base32、`otpauth://` 和相机录入合成验证码，检查独立条目、随账号保存、倒计时及复制。检查生成器三个模式和安全检查，联网泄露检查使用合成密码手动触发。 |
| 备份与 CSV | 导出加密备份，验证错误密钥被拒绝、正确密钥可恢复、还原前保留本机加密回退备份。CSV 测试列映射、预览、撤销本次导入和短密钥验证后导出。 |
| 对象存储 | 在「设置 → 加密备份和 CSV → 对象存储备份」填测试桶配置。测试连接、手动上传、前台保存后上传、历史列表和选择版本还原。分别测试 `.kpkey` 和独立备份口令。 |
| 设备配对 | 在部署了配对路由的测试服务上，分别走 6 位确认码和 `kppair1:` 扫码批准。核对取消、过期、拒绝和成功后清理。 |
| 隐私与外观 | 在 iOS 27 与最低支持版本检查浅色、深色、辅助字号、VoiceOver 和系统搜索键盘。打开编辑、详情或设置后切出 App，确认切换器遮挡和后台锁定生效。 |

## 使用免费的 Personal Team 安装到 iPhone

1. 打开 `KeepPassword.xcodeproj`，在 **TARGETS → KeepPasswordPersonal → Signing & Capabilities** 勾选 **Automatically manage signing**，选择自己的 **Personal Team**。
2. Xcode 顶部选 **KeepPasswordPersonal** scheme 和你的 iPhone，按 **⌘R**。真机仍需 iOS 26.0 或更新版本，并开启开发者模式。
3. 如果 Xcode 提示测试版 Bundle ID 已被占用，只改 `KeepPasswordPersonal` 的 Bundle Identifier，例如在 `work.keeppassword.ios.personal` 后加你的唯一后缀。

手机上的 **Keep Password 测试版** 使用独立的本机加密密码箱，支持建库、设备认证、条目、验证码、云同步和备份。Safari 等 App 的系统自动填充需选择完整版 `KeepPassword`，并用支持 App Groups 和 AutoFill 的团队签名。两个版本之间可用云恢复或加密备份与 `.kpkey` 迁移。Apple 的免费签名描述文件会在 7 天后过期，届时可从 Xcode 重新运行。

## 首次启动

- 「从 Keep Password 云存储恢复」打开官网登录页。返回 App 后用网站账号和邮件验证码验证当前设备，再用已同步 PC 批准配对或选择原来的 `.kpkey`。通过认证的密文解开后，设置这台设备的短密钥。
- 「从 S3 存储恢复」填写存储桶连接信息，选择备份版本和密钥来源。可以填写桶中单独保存的 `.kpkey` 对象路径、选取本地密钥文件，或输入独立备份口令。先下载并验证备份，再设置本机短密钥。
- 「创建空密码箱」直接设置并确认短密钥。至少 4 位，创建后可将新生成的恢复密钥保存到「文件」。

## 本机测试

```sh
swift test --package-path KeepPasswordCore
```

共享包测试覆盖 Argon2id、AES-GCM、`.kpkey`、保险库读写、旧格式密码包裹层、TOTP、同步冲突与密钥不符、配对信封、CSV 和 AWS 签名。iOS App 单独在 Xcode 中构建。

## 跨端对照

- 桌面 1.0.1 从 `29607f9` 核对。iOS 保存独立的数据密钥和本机短密钥保护层。跨端导出与同步使用桌面可读取的 `keep-password-backup` v3 密文信封。iOS 也读取有匹配密钥的 v2/v3 保险库，以及有主密码保护层的 v2 保险库。
- Sync 根据服务端 1.0.1 的 `8c3f609` 实现。设备配对客户端按桌面契约实现。当前服务端主线及公开部署的配对路由缺失，真实配对联调需要相应服务端实现。用构建设置 `KEEP_PASSWORD_SYNC_URL` 可指定 HTTPS 测试服务。
- 对象存储支持 AWS S3、OSS、COS 和自定义 S3 的签名请求。无口令快照使用可移植 v3 密文信封。独立口令采用版本化的 iOS 密钥包裹格式，等待桌面 1.0.2 格式定版后对齐。
- App 与扩展各自在进程内解锁。用户显式启用设备解锁后，二者可在各自交互中通过系统用户认证读取共享钥匙串的数据密钥。扩展只读保险库，手动网站关联通过 App Group 交给主 App 写入，避免并发覆盖。
