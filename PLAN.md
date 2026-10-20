# Keep Password iOS — 计划书

> 技术栈：**Swift + SwiftUI**  
> 对齐产品：iOS Password AutoFill / Credential Provider（类 1Password）+ 与 PC 同一保险库/同步协议  
> 构建：**必须 Mac 或云 Mac**；本仓可在 Windows 上先写 PLAN/文档，正式工程建议在 Mac 用 Xcode 创建

---

## 1. 目标

| 优先级 | 目标 |
|--------|------|
| P0 | 解锁、登录条目、系统自动填充、云同步与 PC 互认 |
| P1 | Face ID / Touch ID、锁定态填充认证、TOTP、生成器 |
| P2 | 运维类条目完整编辑、扫码、设备与绑定密钥管理 |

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
      Items/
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

- App Group 共享钥匙串 / 共享容器中的保险库文件  
- Extension 内能解锁或唤起主 App 认证（产品设计二选一，推荐：Extension 内 Biometrics + 短时解锁缓存）

---

## 3. 技术选型

| 领域 | 选型 | 备注 |
|------|------|------|
| UI | SwiftUI | iOS 16+ 建议（按你最低机型再定） |
| 并发 | Swift Concurrency（async/await） | |
| 网络 | URLSession；Codable 对齐 OpenAPI | |
| 本地 | 加密 vault 文件放 App Group 容器 | 与 PC blob 一致 |
| 安全 | Keychain + LocalAuthentication | Face ID / 设备密码 |
| 填充 | AutoFill Credential Provider Extension | `AuthenticationServices` |
| 关联域名 | Associated Domains（若做官网 Universal Link） | 条目匹配主要靠 URL / 用户确认 |
| 测试 | XCTest + 向量文件 | CI 用 `macos-latest` |

密码学：

- 优先 **Swift 实现 + spec 向量**（CryptoKit 仅覆盖部分；Argon2 需用成熟 Swift/C 库或链接 Rust）  
- 或 **Rust → XCFramework** 与 Android 共用核心（中长期更稳）

---

## 4. 模块计划

### 4.1 KeepPasswordCore（Swift Package）

- [ ] Envelope / Payload 解析，version 2/3  
- [ ] 解锁：短密钥、主密码（若有）、加密密钥文件  
- [ ] Sync API 客户端（login、bind、vault GET/PUT、wrapped-key）  
- [ ] Domain 匹配工具（规则与桌面 / spec 一致）  
- [ ] 向量测试 Target  

### 4.2 主 App（SwiftUI）

- [ ] 解锁流 + Face ID  
- [ ] 条目列表 / 登录详情 / 编辑  
- [ ] 设置：同步、自动填充引导（跳转系统设置说明）、锁定时间  
- [ ] 首次启动：引导开启「密码」自动填充来源为 Keep Password  

### 4.3 AutoFill Extension（对齐 1Password）

系统负责检测密码框；Extension **提供候选凭证**。

- [ ] 实现 `ASCredentialProviderViewController`（或当前 SDK 推荐的 Credential Provider API）  
- [ ] 根据 `serviceIdentifier`（域名）匹配 Login  
- [ ] 无匹配：展示搜索列表，用户选择后填充；可选「以后自动提供」写入关联  
- [ ] 保险库锁定：展示解锁 UI（Face ID），成功后再返回密码  
- [ ] 与主 App 共享 App Group 数据  

说明（来自 1Password 公开行为）：许多 App 依赖 **Associated Domains**；若第三方 App 未配置，只能靠用户手动选条目。产品文案需预期这一点。

### 4.4 安全

- [ ] Keychain Access Group + App Group  
- [ ] 后台进入后台即锁定（可配置宽限秒数）  
- [ ] 屏幕录制/切换应用时隐藏敏感内容  
- [ ] Extension 与 App 的解锁状态同步策略写清（避免一边解锁一边认为锁定）

---

## 5. 实施分期

### I0 — 文档与仓库就绪（可在 Windows 完成）

- [ ] 本 PLAN 定稿；等 `keep-password-spec` S0  
- [ ] 申请 Apple Developer、确定 Bundle ID / App Group ID 命名：`com.keeppassword.*`  

### I1 — Mac 上建工程

- [ ] Xcode 多 Target：App + AutoFill Extension + 本地 SPM  
- [ ] 跑通 Hello + App Group 读写测试文件  

### I2 — Vault + 解锁

- [ ] 向量测试绿  
- [ ] 打开样例/同步下来的 vault，列表展示 Login  

### I3 — Sync

- [ ] 登录、绑定、上下传；与 Android/PC 三角互认  

### I4 — AutoFill P0

- [ ] 系统设置中可选 Keep Password  
- [ ] Safari / 支持 AutoFill 的 App 可填充  
- [ ] 锁定态 Face ID 后再填  

### I5 — P1

- [ ] TOTP、生成器、关联管理、Watchtower 精简  

---

## 6. 依赖顺序

```text
spec S0/S1
    → I1 工程 + I2 Vault
server + OpenAPI
    → I3 Sync
Apple 账号 + 描述文件
    → I4 AutoFill（真机强烈建议，模拟器能力有限）
```

**阻塞点：**

1. spec 向量未出 → 不写死加密  
2. 无 Mac → 无法验证 Extension  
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

- [ ] PC ↔ iOS 同步同一 Login 可解密  
- [ ] Safari 可填充用户名密码  
- [ ] Face ID 解锁主 App 与填充扩展  
- [ ] Extension 在锁定时不会直接泄露明文  
- [ ] spec 向量在 `macos-latest` CI 通过  

---

## 9. 风险

| 风险 | 缓解 |
|------|------|
| 仅 Windows 无法编 iOS | 尽早准备 Mac/云 Mac；I0 先把 Core 接口设计清楚 |
| Extension 内存与时间限制 | 解密与 Argon2 做性能预算；避免主线程重计算 |
| Associated Domains 缺失导致匹配差 | UX：强搜索 + 一键关联；文档说明限制 |
| CryptoKit 无 Argon2 | 选型第三方或 Rust XCFramework，写入 Core 决策记录 |
| 审核 | 自动填充与钥匙串用途说明；隐私政策链接官网 |

---

## 10. Bundle / 能力规划（创建工程时填写）

| 项 | 建议值（可改） |
|----|----------------|
| App Bundle ID | `com.keeppassword.app` |
| AutoFill Extension | `com.keeppassword.app.autofill` |
| App Group | `group.com.keeppassword.app` |
| 最低 iOS | 16.0（待定） |

---

## 11. 参考

- Apple：AutoFill Credential Provider / AuthenticationServices  
- 桌面同步与格式：`keep-password` Core + `keep-password-spec`  
- 服务端：`keep-password-server`  
- Android 对照实现：`keep-password-android`（协议行为应一致，UI 可不一致）
