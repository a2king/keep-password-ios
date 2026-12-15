# Keep Password iOS — 计划书

> 技术栈：**Swift + SwiftUI**  
> UI 基线：**iOS 27 原生 Liquid Glass**，产品导航与条目操作参考 1Password 的 iPhone 版。\
> 对齐产品：iOS Password AutoFill / Credential Provider（类 1Password）+ 与 PC 同一保险库/同步协议  
> 构建：**必须 Mac 或云 Mac**；本仓可在 Windows 上先写 PLAN/文档，正式工程建议在 Mac 用 Xcode 创建

对照基线（2026-11-30）：桌面 `main` 为 `29607f9`（1.0.1，合入 `4b30d7d`，含配对客户端），同步服务为 `8c3f609`（1.0.1）。桌面 1.0.2 的对象存储格式仍待定版，跨端对象备份验收据此保留。协议仓 `63b8fe4` 仍未提供正式黄金向量和 OpenAPI。

iOS 集中验收步骤见 [README.md](./README.md)。本地 XCTest 与真机、实服、桌面互通分别记录。

## 1.0.0 候选版

- iOS 已接入锁屏底图、A–Z 拼音索引、首页快捷入口、验证码搜索与相册扫码、设置分组、备份预览、最近删除及同步重试。
- 完整版新增系统验证码填充。个人团队版可覆盖安装验证主 App。完整版的签名、Safari 与第三方 App 填充单列真机验收。
- 桌面 `0bb8a67` 已定义对象备份 `.kpb` 格式。iOS 新写入该格式并读取已有 iOS 备份。服务端 `7c8dca6` 已包含配对路由。真实同步账号、PC 客户端和对象存储桶上的往返验收见 README。
- Passkey、密码历史跨端字段及独立多保险库仍需协议和产品设计。Apple Watch、小组件、加密附件和密码分享为后续迭代。

---

## 1. 目标

| 优先级 | 目标 |
|--------|------|
| P0 | 本地建库与解锁、登录条目、系统自动填充、锁定态认证、云同步与 PC 互认、用 `.kpkey` 恢复 |
| P1 | 确认码设备配对、TOTP、生成器、本地安全审计、加密文件备份与还原 |
| P2 | 运维类条目完整编辑、扫码批准配对、设备管理、CSV 导入导出、对象存储备份 |

**不做（首期）：** Safari Web Extension（系统 AutoFill 优先）、桌面辅助功能那套路。

---

## 2. 建议工程结构（Xcode）

```text
keep-password-ios/
  README.md
  PLAN.md
  KeepPassword/                 # 主 App Target（SwiftUI）
    App/
    Features/
      Unlock/
      Home/
      Items/
      Search/
      Tools/
      Settings/
      Sync/
    DesignSystem/
  KeepPasswordAutoFill/         # Credential Provider Extension Target
    CredentialProviderViewController.swift
    ...
  KeepPasswordCore/             # 可选 Swift Package：Vault + Crypto + Sync API
    Sources/
      Vault/
      Crypto/
      Sync/
      Models/
  KeepPassword.xcodeproj / .xcworkspace
  Tests/
    VectorTests/                # 消费 keep-password-spec/vectors
```

**重要：** AutoFill 跑在 **Extension 进程**，与主 App 隔离。敏感逻辑需：

- App Group 共享容器存放保险库密文，Keychain Access Group 管理扩展确需访问的凭据。
- Extension 内能解锁或唤起主 App 认证（产品设计二选一，推荐：Extension 内 Biometrics + 短时解锁缓存）

---

## 3. 技术选型

| 领域 | 选型 | 备注 |
|------|------|------|
| UI | SwiftUI + Apple 原生 Liquid Glass | 用 Xcode 27 和 iOS 27 SDK 构建，以 iOS 27 为视觉验收基线。最低版本暂定 iOS 26.0，建工程时按目标机型确认 |
| 并发 | Swift Concurrency（async/await） | |
| 网络 | URLSession + Codable | 以桌面 Sync 客户端和服务端 1.0.1 契约核对字段，待 OpenAPI 补齐后纳入契约测试 |
| 本地 | 加密 vault 文件放 App Group 容器 | 共享可移植的密文格式；在 iOS 上重新建立本机解锁凭据 |
| 安全 | Keychain + LocalAuthentication | Face ID / 设备密码 |
| 填充 | AutoFill Credential Provider Extension | `AuthenticationServices` |
| 关联域名 | Associated Domains（若做官网 Universal Link） | 条目匹配主要靠 URL / 用户确认 |
| 测试 | XCTest + 向量文件 | CI 用 `macos-latest` |

密码学：

- 优先 **Swift 实现 + spec 向量**（CryptoKit 仅覆盖部分；Argon2 需用成熟 Swift/C 库或链接 Rust）  
- 或 **Rust → XCFramework** 与 Android 共用核心（中长期更稳）

### 3.1 原生视觉与组件

以 iOS 27 的系统界面为准。Liquid Glass 从 iOS 26 开始提供，先用 SwiftUI 标准容器和控件获得系统材质与滚动过渡。玻璃主要用于导航栏、底部标签栏和工具栏。列表、详情和表单使用随浅色／深色外观变化的系统背景与分组表面，让账号、网址和验证码保持清晰。[Apple 采用 Liquid Glass 指南](https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass) · [Apple 材质规范](https://developer.apple.com/design/human-interface-guidelines/materials)

| 场景 | SwiftUI 实现 |
|------|--------------|
| 底部标签、页面导航 | `TabView`、`NavigationStack`、`.toolbar`，保留系统材质与滚动边缘效果 |
| 全局搜索 | `Tab(role: .search)` 与 `.searchable`，使用系统搜索入口和键盘过渡 |
| 列表、设置、编辑 | 分组 `List` / `Form`，用 `.sheet` 承载新建、编辑等独立任务 |
| 少量自定义悬浮操作 | 优先系统 `.glass` / `.glassProminent` 按钮样式；确需自定义时使用 `glassEffect(_:in:)`，相邻且需要联动的玻璃元素放入 `GlassEffectContainer` |

Keep Password 使用自己的品牌色、标识、图标和文案。先延续桌面端的语义色和条目类型识别，导航及通用操作使用 SF Symbols，字体使用系统字型与 Dynamic Type。`DesignSystem` 维护语义色、条目图标、行样式、敏感字段行及空状态。按 iOS 26 API 实现共用界面，确需 iOS 27 专属 API 时做可用性判断并保留同等功能的系统控件路径。[Apple 自定义 Liquid Glass 指南](https://developer.apple.com/documentation/swiftui/applying-liquid-glass-to-custom-views) · [Apple 搜索标签 API](https://developer.apple.com/documentation/swiftui/tabrole/search)

### 3.2 iPhone 信息架构与页面

参考 1Password 的首页快捷访问、条目分类与筛选、全局搜索及分组凭据详情。Keep Password 以现有的「空间」组织条目，细分登录、服务器、数据库等类型，安全审计按自己的规则和功能阶段呈现。[1Password iOS 使用指南](https://support.1password.com/getting-started-ios/) · [1Password 搜索指南](https://support.1password.com/ios-search/)

| 页面 | 布局与主要操作 |
|------|----------------|
| 首页（P0） | 底部「首页」标签。先显示收藏和最近使用条目，顶部工具栏提供设置与当前空间入口。最近使用记录保存在本机。 |
| 条目（P0） | 底部「条目」标签。按空间切换，支持类型、收藏及标签筛选。列表行显示类型图标、名称和必要的账号或主机摘要。新建放在顶部工具栏。 |
| 验证码（P1） | 底部独立标签，位于「条目」之后。展示当前验证码和倒计时，支持添加独立验证码、扫码和查看关联条目。 |
| 搜索（P0） | 底部独立系统搜索入口。默认搜索当前空间，可切到全部空间。结果显示条目类型和所在空间，点按进入与列表共用的详情页。 |
| 详情与编辑（P0） | 从列表推入详情，顶部显示类型、名称、空间及收藏操作。按账号和字段分组，密码默认遮盖，提供逐字段显示与复制；多账号用同样的分组结构。编辑表单提供保存、取消和未保存确认，删除使用系统确认对话框。 |
| 解锁与 AutoFill（P0） | 首次启动提供 Keep Password 云恢复、S3 恢复和创建空密码箱三个入口。恢复校验通过后设置本机短密钥，最少 4 位。已有密码箱优先显示解锁操作。扩展保留紧凑的候选列表、搜索与锁定态认证，候选行复用主 App 的类型图标和字段层级。 |
| 设置与工具 | 设置用分组表单组织自动填充、锁定、同步和恢复（P0）。P1 在首页提供「工具」入口，下设生成器和「安全检查」，检查结果可点入相关条目。 |

### 3.3 可读性与敏感状态

- 支持 Dynamic Type、VoiceOver、浅色与深色外观、增强对比度、降低透明度和减少动态效果。较大字号下允许字段标签与操作换行。复制、显示与隐藏等图标按钮提供独立的无障碍名称。
- 锁定、退到后台或离开详情时收起已显示的敏感值。主 App 的切换器快照及扩展认证前的候选列表只显示允许公开的界面或必要元数据。复制后的反馈只显示操作结果。
- 页面至少覆盖加载、空库、搜索无结果、同步暂停和恢复失败等状态，并在可恢复时提供对应的操作入口。

---

## 4. 模块计划

### 4.1 KeepPasswordCore（Swift Package）

- [ ] 以桌面 v3 本地密钥模式作为新建基线，保留条目 ID、多账号及顺序、标签与空间、条目时间戳和删除记录。v2 主密码保护层纳入读取与迁移验证；v1 先在桌面升级再迁入。
- [ ] 对齐 AES-256-GCM、Argon2id 和 `.kpkey` / `KP2-` 的格式及密钥编号。v3 日常用本机短密钥，恢复时使用独立数据密钥；v2 主密码仅在兼容路径中使用。
- [ ] 实现同步请求验证码、设备绑定、状态、密文 GET/PUT、原子提交和解绑。用户以网站邮箱、网站密码及设备绑定邮件验证码完成绑定。网站密码用于服务端认证，同步上传密文及密钥编号和版本信息，沿用 1.0.1 契约。
- [ ] 保留服务端与本地的版本检查及换钥暂停流程。密钥不符或下载解密失败时保留本地数据，暂停写入并提示恢复密钥。普通上传版本冲突先重新拉取、合并并重试一次；恢复云端密钥时，内容冲突由用户逐条选择本机或云端，默认选较新版本。
- [ ] 复用设备配对契约。iOS 可作为新设备发起，也可作为已绑定设备批准或拒绝。确认码流程双方核对 6 位码，服务端中转临时公钥和加密信封；处理过期、取消及完成清理。
- [ ] Domain 匹配工具（规则与桌面 / spec 一致）  
- [ ] 向量测试 Target  

### 4.2 主 App（SwiftUI）

- [ ] 首次使用支持新建、用已有 `.kpkey` 建库，后续补充从另一台设备配对建库。新建后引导保存 `.kpkey`，设置中经认证后可重新导出。日常解锁支持短密钥和 Face ID / Touch ID。
- [ ] 登录条目支持多账号、自定义字段、收藏、空间和彩色标签。列表可按类型、收藏、空间、标签筛选，并按名称、标签、账号、备注、网址、主机和节点搜索。敏感字段默认隐藏，支持逐字段复制；编辑支持保存、撤销和离开时的未保存提示。
- [ ] 首期可同步并保留服务器、数据库、SSH 密钥、API 凭据和集群服务的全部字段；运维条目后续开放完整编辑与复制，包括 SSH 密钥引用、集群节点和账号排序（桌面 1.0.2 工作区）。
- [ ] 工具：独立或随登录账号保存的 TOTP（Base32、`otpauth://`、当前码与倒计时），随机字符、单词、PIN 生成器，以及空密码、弱密码、重复密码检查。联网泄露检查列入后续范围，由用户手动触发。
- [ ] 迁移：通过系统文件选择器导入或导出加密备份，使用对应 `.kpkey` 验证还原；CSV 支持列映射、预览、撤销导入，明文导出先验证当前保险库密钥。
- [ ] 设置：同步状态及恢复入口、自动填充引导、锁定时间。设备管理从查看和解绑当前设备开始。
- [ ] 首次启动：引导开启「密码」自动填充来源为 Keep Password  

### 4.3 AutoFill Extension（对齐 1Password）

系统负责检测密码框；Extension **提供候选凭证**。

- [ ] 实现 `ASCredentialProviderViewController`（或当前 SDK 推荐的 Credential Provider API）  
- [ ] 根据 `serviceIdentifier`（域名）匹配 Login  
- [ ] 无匹配：展示搜索列表，用户选择后填充；可选「以后自动提供」写入关联  
- [ ] 保险库锁定：展示解锁 UI（Face ID），成功后再返回密码  
- [ ] 与主 App 共享 App Group 数据  
- [ ] 以单个登录账号为候选单位，新增、编辑、删除或同步后更新候选索引；锁定时可显示必要的候选元数据，经认证后交付用户名和密码。

说明（来自 1Password 公开行为）：许多 App 依赖 **Associated Domains**；若第三方 App 未配置，只能靠用户手动选条目。产品文案需预期这一点。

### 4.4 安全

- [ ] Keychain Access Group + App Group  
- [ ] 进入后台后遮挡敏感界面，按配置的宽限时间锁定。敏感字段复制后按超时清理，保留用户之后复制的内容。
- [ ] 屏幕录制/切换应用时隐藏敏感内容  
- [ ] Extension 与 App 的解锁状态同步策略写清（避免一边解锁一边认为锁定）

### 4.5 对象存储备份（P2，桌面 1.0.2 工作区）

- [ ] 对齐桌面快照格式和提供商配置（S3、OSS、COS、自定义 S3）。支持测试连接、手动备份、保存后自动备份、列出历史版本以及选择版本恢复。移动端先定义前台保存后的执行和失败重试行为。
- [ ] 支持仅备份数据（恢复时提供对应 `.kpkey`），或用独立备份口令包裹数据密钥。连接凭据存入 Keychain。恢复前验证完整性，覆盖现有库前保留本地加密回退备份。

---

## 5. 实施分期

### I0 — 文档与仓库就绪（可在 Windows 完成）

- [x] 核对协议仓、桌面 1.0.1 和服务端 1.0.1 的当前实现，记录正式规范缺口。
- [ ] 使用协议仓与桌面生成的正式合成向量完成跨端验收。
- [ ] 申请 Apple Developer、确定 Bundle ID / App Group ID 命名：`com.keeppassword.*`  

### I1 — Mac 上建工程

- [x] 创建多 Target 工程：App + AutoFill Extension + 本地 SPM，最低部署版本设为 iOS 26.0。
- [x] 实现 App Group 读写诊断及共享包的文件测试。
- [x] 用合成条目实现首页、条目、搜索、详情、解锁及设置的 SwiftUI 导航原型。
- [x] 用 Xcode 27.2 构建 iOS 设备版和模拟器版，确认主 App 包含 AutoFill Extension。
- [x] 在 iOS 27.2 的 iPhone 18 Pro 模拟器安装并启动，确认示例保险库首页正常显示。
- [ ] 在签名后的设备上跑通 App Group 读写诊断。
- [ ] 在 iOS 27 和最低支持版本检查系统材质、搜索键盘和详情分组，再接入保险库。

### I2 — Vault + 解锁

- [x] 实现加密建库、短密钥、系统设备认证入口、`.kpkey` 导入与重设、真实条目编辑与保存。
- [x] 本地向量测试验证 Argon2id、AES-GCM、v2 主密码保护层、v3 加密备份、账号顺序和运维字段往返。
- [x] iOS 27.2 模拟器的隔离 UI 测试通过建库、添加登录账号、重启后解锁、读回账号和默认隐藏密码。
- [ ] 用桌面生成的 v2/v3 样例及签名真机完成最终验收。

### I3 — Sync

- [x] 实现邮箱验证码绑定、密文上下传、`.kpkey` 恢复、逐条选冲突和当前设备解绑。模拟服务测试覆盖原子建立、版本重试和错钥暂停。
- [ ] 使用测试账号完成 PC ↔ iOS 双向联调；Android 在接入同一契约后加入。

### I4 — AutoFill P0

- [x] 实现扩展候选、按账号更新系统索引、设备认证、搜索选择和网站关联。
- [ ] 真机系统设置中可选 Keep Password。
- [ ] Safari / 支持 AutoFill 的 App 可填充  
- [ ] 锁定态 Face ID 后再填  

### I5 — P1

- [x] 实现配对客户端、TOTP、生成器、关联管理、本地安全审计、加密备份与还原，验证码采用独立底部标签。
- [ ] 部署设备配对接口后联调确认码配对。

### I6 — P2

- [x] 实现相机扫描 TOTP 和 `kppair1:`、当前设备管理、运维条目编辑、CSV 迁移、手动泄露检查、对象存储备份与恢复。
- [ ] 在真机验收扫码，在支持配对的服务上验收过期与批准流程。
- [ ] 用真实测试桶验证各提供商，在桌面 1.0.2 格式定版后完成对象存储跨端备份与恢复。

---

## 6. 依赖顺序

```text
Mac + Xcode
    → I1 工程
spec S0/S1 + 桌面合成向量
    → I2 Vault
服务端 1.0.1 同步契约 + 测试环境
    → I3 Sync → I5 配对
Apple 账号 + 描述文件
    → I4 AutoFill（真机强烈建议，模拟器能力有限）
```

**阻塞点：**

1. `keep-password-spec/vectors` 当前只有占位说明。I0 优先补齐桌面生成的合成向量，再开展跨端格式验收。
2. 真机端需要签名与配对；服务端配对路由和桌面对象存储格式仍待可用
3. App Group / Keychain 权限配错 → 填充进程读不到库  

---

## 7. 对标 1Password 的检查清单

- [ ] 设置 → 密码 → 自动填充 → 允许 Keep Password  
- [ ] Safari 密码框上方出现建议  
- [ ] 多条目时进入完整列表选择  
- [ ] 锁定时先认证再填充  
- [ ] 用户可手动选条目并「更新登录」类关联（命名按你们产品文案）  
- [ ] 不依赖私有 API  

与桌面差异（预期）：

- iOS **无**全局辅助功能扫第三方 App 控件树；填充完全走系统  
- 运维条目首期以复制为主，不强求自动填 SSH  

---

## 8. 验收（P0）

- [ ] PC ↔ iOS 双向同步可解密，登录多账号、收藏、标签、空间、运维字段和删除记录往返后保持完整。
- [ ] 新设备用正确 `.kpkey` 恢复同步，错误密钥或换钥时暂停上传；普通并发写入可重新拉取合并，恢复密钥时可逐条解决内容冲突。
- [ ] Safari 可填充用户名密码  
- [ ] Face ID 解锁主 App 与填充扩展  
- [ ] Extension 在锁定时不会直接泄露明文  
- [ ] spec 向量在 `macos-latest` CI 通过  
- [ ] iOS 27 真机上验证系统标签栏、工具栏、搜索展开和键盘过渡，滚动时标题与操作可辨识；在最低支持版本跑通首页 → 搜索 → 详情 → 复制／编辑。
- [ ] 核对浅色与深色外观、最大辅助字号、VoiceOver、降低透明度、增强对比度、减少动态效果。验证小屏上的登录多账号详情和 AutoFill 候选列表可操作，切入后台时应用切换器看不到敏感值。

---

## 9. 风险

| 风险 | 缓解 |
|------|------|
| 仅 Windows 无法编 iOS | 尽早准备 Mac/云 Mac；I0 先把 Core 接口设计清楚 |
| Extension 内存与时间限制 | 解密与 Argon2 做性能预算；避免主线程重计算 |
| Associated Domains 缺失导致匹配差 | UX：强搜索 + 一键关联；文档说明限制 |
| CryptoKit 无 Argon2 | 选型第三方或 Rust XCFramework，写入 Core 决策记录 |
| 审核 | 自动填充与钥匙串用途说明；隐私政策链接官网 |
| 桌面文档与代码有版本差 | 新建及迁移行为查 `VaultStore` 和首次解锁入口，绑定及换钥查 `SyncApiClient` 和服务端同步契约；对象存储以定版样例验收 |

---

## 10. Bundle / 能力规划（创建工程时填写）

| 项 | 建议值（可改） |
|----|----------------|
| App Bundle ID | `com.keeppassword.app` |
| AutoFill Extension | `com.keeppassword.app.autofill` |
| App Group | `group.com.keeppassword.app` |
| 构建及视觉基线 | Xcode 27 + iOS 27 SDK，以 iOS 27 真机为主 |
| 最低 iOS | 暂定 26.0，建立工程时按目标机型确认 |

---

## 11. 参考

- Apple：AutoFill Credential Provider / AuthenticationServices  
- Apple：[Xcode 27 发行说明](https://developer.apple.com/documentation/xcode-release-notes/xcode-27-release-notes) · [iOS 27 SDK 发行说明](https://developer.apple.com/documentation/ios-ipados-release-notes/ios-ipados-27-release-notes)
- 桌面：[功能说明](../keep-password/README.md)、[1.0.1 变更日志](../keep-password/docs/changelog/v1.0.1.md)、[设备配对](../keep-password/docs/device-pairing.md)、[保险库格式实现](../keep-password/src/KeepPassword.Core/Vault/VaultStore.cs)、[对象存储备份实现](../keep-password/src/KeepPassword.Core/Sync/ObjectBackup.cs)
- 协议：[向量计划](../keep-password-spec/vectors/README.md)、[服务端同步契约](../keep-password-server/README.md)
- Android 对照实现：`keep-password-android`（协议行为应一致，UI 可不一致）
