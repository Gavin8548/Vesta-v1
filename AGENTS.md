# Vesta-v1 项目开发规则与架构约束

## 1. 仓库与目录结构
- **Git 仓库**：`Gavin8548/Vesta-v1`（主分支 `main`）。
- **根目录**：Vesta macOS SwiftUI 客户端源码（`Untitled Project.xcodeproj`）。
- **`website/`**：官网静态页面、Netlify 配置（`netlify.toml`）与 Node/Express 会员及设备后端（`website/membership/`）。

## 2. 线上服务与网络地址约束
- **线上会员与设备服务基准地址**：统一使用 `https://vesta-v1.onrender.com`（见 `DeviceBinding.swift`、`LicenseManager.swift`、`MembershipCenter.swift`）。
- **禁止硬编码本地地址**：Mac 客户端 Swift 代码与网页前端代码禁止写入 `http://127.0.0.1` 或 `http://localhost` 硬编码；仅本地测试脚本（如 `website/membership/simulate.js`）允许通过环境变量 `MEMBERSHIP_BASE_URL` 覆盖本地调试地址。
- **服务端监听**：`website/membership/server.js` 需保持适配 Render 线上托管环境，避免限制仅监听回环地址。

## 3. 登录、鉴权与机器码绑定（Mac 客户端 + 后端）
- **纯邮箱验证码登录**：Mac 客户端（`SupabaseManager.swift`）与官网登录页（`website/login.html`）统一采用 Supabase 邮箱 6 位 OTP 验证码（`signInWithOTP` / `verifyOTP`）登录，不擅自改回或新增密码、手机号等登录方式。
- **会话存储策略**：Mac 客户端的 Supabase Auth 会话保存在 `UserDefaults`（`UserDefaultsAuthStorage`），不要改用 GoTrue 默认 Keychain 存储，以免每次本地编译重签名后频繁弹出系统钥匙串授权弹窗。
- **单设备机器码绑定**：
  - 机器指纹由 `IOPlatformUUID` 与 `IOPlatformSerialNumber` 计算 SHA-256 摘要（`DeviceFingerprint`），UI 仅展示格式化短机器码。
  - 登录与会员状态同步必须执行账号与当前 Mac 的机器码校验（`/api/membership/device`、`/api/membership/bind-device`、`/api/membership/unbind-device`）；遇到已绑定其他设备（`409` / `other_machine`）或本地已绑定其他邮箱（`.otherEmail`）时必须阻断并提示解绑，不得绕过校验。

## 4. 数据库与支付架构（Supabase + Stripe）
- **后端技术栈**：数据库与用户鉴权使用 Supabase，支付使用 Stripe（Payment Link + Webhook 处理 `checkout.session.completed` 与 `charge.refunded`）。
- **严格校验会员状态**：`MembershipCenter` 启动时不得以本地缓存直接认定为已开通会员；`LicenseManager` 打开 Stripe Payment Link 浏览器页面不代表已完成付款，必须以服务端 / Supabase 远端状态为准。
- **密钥与环境隔离**：严禁将 `.env`（如 `website/membership/.env`）或 Supabase `service_role` key、Stripe 私钥、Webhook Secret、Admin Secret 提交到仓库或硬编码进客户端 / 前端文件。

## 5. 编码与协作偏好
- **接口与路由一致性**：调整会员、通知或设备接口时，同步核对 `website/membership/server.js`、`website/netlify.toml` 及客户端调用方（`DeviceBinding.swift`、`MembershipCenter.swift`、`LicenseManager.swift`）。
- **多语言与文案**：面向用户的提示语需走项目本地化体系（`L10n` / `LanguageManager.swift` / `VestaLocalization.swift`），避免遗漏多语言键值或破坏既有中文注释。
- **变更验证**：修改 `website/membership/` 逻辑后，可使用 `website/` 目录下的 `npm run start:memory` 配合 `npm run simulate` 验证闭环；修改 Swift 客户端后，确保不引入本地回环硬编码并核对对应项目构建。
