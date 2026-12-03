//
//  LicenseManager.swift
//
//  试用天数在本机计算。在线激活会先联系购买页，再把密钥保存在这台 Mac。
//  购买页没有订单回传接口，因此不会把一次网络访问说成商店已确认付款。
//

import Combine
import Supabase
import SwiftUI

@MainActor
final class LicenseManager: ObservableObject {
    static let shared = LicenseManager()

    /// 购买页。在线商店尚未接入订单回传。
    static var purchaseURL: URL {
        if let url = URL(string: "https://gumroad.com") {
            return url
        }
        return URL(fileURLWithPath: "/")
    }

    /// 真实的 Stripe Payment Link。打不开时仍回退到购买页。打开浏览器不代表商店已确认付款。
    static let stripePaymentURL = "https://buy.stripe.com/7sY7sL14b4RDfI6gKAbV604"

    static var checkoutURL: URL {
        let isPlaceholder = stripePaymentURL.contains("your_payment_link_here")
        if !isPlaceholder, let stripe = URL(string: stripePaymentURL) {
            return stripe
        }
        return purchaseURL
    }

    @Published private(set) var isActivated = false
    @Published private(set) var trialDaysRemaining: Int
    @Published private(set) var statusMessageKey: L10nKey?
    @Published private(set) var isActivating = false

    private var record: LicenseRecord
    private var didPrepare = false

    /// 仅认服务端已确认的永久会员，不再把本地 license.json 激活标志或未登录本地试用视为 PRO 放行。
    var hasProAccess: Bool {
        #if DEBUG
        if VestaDevelopmentAccess.enabled {
            return true
        }
        #endif
        return MembershipCenter.shared.hasRemoteStatus && MembershipCenter.shared.isLifetimeVip
    }

    /// 本地 14 天试用状态（与服务端 PRO 会员严格分离，起始时间双写 Keychain 防删文件重置）。
    var isInTrial: Bool {
        record.isTrialActive
    }

    var hasSavedKey: Bool {
        false
    }

    private var openCheckoutAfterLogin = false

    func armCheckoutAfterLogin() {
        openCheckoutAfterLogin = true
    }

    func takePendingCheckout() -> Bool {
        let pending = openCheckoutAfterLogin
        openCheckoutAfterLogin = false
        return pending
    }

    /// 已登录才带上账号编号和邮箱。优先打开本地 `/checkout`，由它读取 `.env` 里的 Payment Link。本地服务没开时，直接打开同一条 Payment Link。打开浏览器不表示 Stripe 已确认付款。
    func openLifetimeCheckout() async -> Bool {
        let session: Supabase.Session
        do {
            session = try await SupabaseManager.shared.client.auth.session
        } catch {
            return false
        }
        let email = session.user.email ?? SupabaseManager.shared.currentUserEmail ?? ""
        guard !email.isEmpty, email.contains("@") else {
            statusMessageKey = .checkoutNeedsAccount
            return false
        }
        let userId = session.user.id.uuidString.lowercased()
        statusMessageKey = nil
        UserDefaults.standard.set(userId, forKey: Self.pendingUserKey)
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.pendingStartedKey)
        if await Self.localCheckoutIsReachable(), let checkout = Self.localCheckoutURL(userId: userId, email: email) {
            NSWorkspace.shared.open(checkout)
            return true
        }
        guard let stripe = Self.lifetimeCheckoutURL(userId: session.user.id, email: email) else {
            return false
        }
        NSWorkspace.shared.open(stripe)
        return true
    }

    static let pendingUserKey = "Vesta.pendingPayment.userId"
    static let pendingStartedKey = "Vesta.pendingPayment.startedAt"

    static func localCheckoutURL(userId: String, email: String) -> URL? {
        guard var components = URLComponents(string: "https://vesta-v1.onrender.com/checkout") else { return nil }
        components.queryItems = [
            URLQueryItem(name: "client_reference_id", value: userId),
            URLQueryItem(name: "prefilled_email", value: email)
        ]
        return components.url
    }

    static func localCheckoutIsReachable() async -> Bool {
        do {
            let response = try await VestaAPIClient.shared.requestData(
                path: "api/public-config",
                method: "GET",
                retryable: true,
                notifySlowUI: true
            )
            guard let json = try JSONSerialization.jsonObject(with: response.data) as? [String: Any],
                  let link = json["stripePaymentLink"] as? String,
                  link == stripePaymentURL else {
                return false
            }
            return true
        } catch {
            return false
        }
    }

    static func lifetimeCheckoutURL(userId: UUID, email: String) -> URL? {
        guard var components = URLComponents(string: stripePaymentURL),
              !stripePaymentURL.contains("your_payment_link_here") else {
            return nil
        }
        var items = components.queryItems ?? []
        items.append(URLQueryItem(name: "client_reference_id", value: userId.uuidString.lowercased()))
        items.append(URLQueryItem(name: "prefilled_email", value: email))
        components.queryItems = items
        return components.url
    }

    var savedKey: String {
        record.key
    }

    var statusTitle: String {
        statusTitle(for: L10n.savedLanguage())
    }

    func statusTitle(for language: AppLanguage) -> String {
        if isActivated {
            return L10n.string(.activated, language: language)
        }
        if trialDaysRemaining > 0 {
            return L10n.format(.trialRemaining, language, trialDaysRemaining)
        }
        return L10n.string(.notActivated, language: language)
    }

    private init() {
        record = LicenseRecord(key: "", activated: false, trialStart: Date())
        isActivated = false
        trialDaysRemaining = record.trialDaysRemaining
    }

    /// 只读取本机试用记录，会员是否有效严格以服务端 Supabase / Render 状态为准。
    func prepareIfNeeded() {
        guard !didPrepare else { return }
        didPrepare = true
        var loaded = LicenseRecord.load()
        DeviceBinding.reconcile(&loaded)
        record = loaded
        isActivated = MembershipCenter.shared.hasRemoteStatus && MembershipCenter.shared.isLifetimeVip
        trialDaysRemaining = record.trialDaysRemaining
        #if DEBUG
        guard !VestaDevelopmentAccess.enabled else { return }
        #endif
        LicenseGate.shared.setAdvanced(MembershipCenter.shared.hasRemoteStatus && MembershipCenter.shared.isLifetimeVip)
    }

    /// 已移除基于本地密钥长度与 gumroad 连通性的伪激活逻辑；仅允许通过服务端会员状态同步生效。
    func activateOnline(_ key: String) async {
        guard !isActivating else { return }
        isActivating = true
        defer { isActivating = false }
        _ = await MembershipCenter.shared.refresh()
        let serverVip = MembershipCenter.shared.hasRemoteStatus && MembershipCenter.shared.isLifetimeVip
        isActivated = serverVip
        statusMessageKey = serverVip ? .activationSaved : .notActivated
    }

    func syncRemoteActivation(_ active: Bool) {
        if isActivated != active {
            isActivated = active
        }
    }

    /// 刷新本地试用记录并同步服务端 PRO 门禁（不再依据本地 license.json 放行 PRO）。
    func reloadSavedLicense() {
        record = LicenseRecord.load()
        trialDaysRemaining = record.trialDaysRemaining
        let serverVip = MembershipCenter.shared.hasRemoteStatus && MembershipCenter.shared.isLifetimeVip
        isActivated = serverVip
        #if DEBUG
        guard !VestaDevelopmentAccess.enabled else {
            statusMessageKey = serverVip ? .licenseRestoredLocal : .licenseRestoreEmpty
            return
        }
        #endif
        LicenseGate.shared.setAdvanced(serverVip)
        statusMessageKey = serverVip ? .licenseRestoredLocal : .licenseRestoreEmpty
    }
}

struct LicenseStatusBadge: View {
    @ObservedObject private var license = LicenseManager.shared
    @EnvironmentObject private var language: LanguageManager
    @State private var showsEntry = false

    var body: some View {
        Button {
            showsEntry = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: license.isActivated ? "checkmark.seal.fill" : "clock.fill")
                Text(license.statusTitle(for: language.currentLanguage))
                    .lineLimit(2)
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(license.isActivated ? Color.green : Color.orange)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                (license.isActivated ? Color.green : Color.orange).opacity(0.12),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
        }
        .buttonStyle(.plain)
        .help(language.text(.licenseHelp))
        .task { license.prepareIfNeeded() }
        .sheet(isPresented: $showsEntry) {
            VestaAuthMembershipView()
                .environmentObject(language)
        }
    }
}

struct LicenseEntryCard: View {
    var body: some View {
        VestaAuthMembershipView(embedded: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct VestaAuthMembershipView: View {
    var embedded = false

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var language: LanguageManager
    @ObservedObject private var license = LicenseManager.shared
    @ObservedObject private var account = SupabaseManager.shared
    @ObservedObject private var membership = MembershipCenter.shared
    @ObservedObject private var networkStatus = VestaNetworkStatus.shared
    @State private var email = ""
    @State private var emailCode = ""
    @State private var emailCodeSent = false
    @State private var isEmailAuthLoading = false
    @State private var resendAvailableAt: Date?
    @State private var cooldownTick = Date()
    @State private var errorMessage = ""
    @State private var canSelfUnbind = false
    @State private var isUnbinding = false

    var body: some View {
        framed
    }

    private var framed: some View {
        panel
            .padding(24)
            .frame(maxWidth: embedded ? .infinity : 420)
            .frame(width: embedded ? nil : 420, height: embedded ? nil : panelHeight)
            .task(id: resendAvailableAt) {
                while let until = resendAvailableAt, until > Date(), !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    cooldownTick = Date()
                }
            }
    }

    private var panelHeight: CGFloat {
        showsUnlocked ? 420 : 480
    }

    private var showsUnlocked: Bool {
        account.isAuthenticated && membership.hasRemoteStatus && membership.isLifetimeVip
    }

    private var panel: some View {
        VStack(spacing: 20) {
            if showsUnlocked {
                unlocked
            } else {
                ScrollView {
                    VStack(spacing: 20) {
                        brand
                        emailForm
                    }
                }
                .scrollIndicators(.hidden)
            }
            if !embedded {
                Button(language.text(.close)) { dismiss() }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .keyboardShortcut(.cancelAction)
            }
        }
    }

    private var brand: some View {
        VStack(spacing: 6) {
            Image(systemName: "flame.circle.fill")
                .font(.system(size: 44))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.orange)
            Text("Vesta Pro Hub")
                .font(.title2.bold())
            Text(language.text(.vestaAuthSubtitle))
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.top, 10)
    }

    private var emailForm: some View {
        VStack(spacing: 12) {
            if account.isAuthenticated {
                Label(account.currentUserEmail ?? language.text(.accountSignedIn), systemImage: "checkmark.circle.fill")
                    .font(.headline)
                    .foregroundStyle(.green)
                    .frame(maxWidth: .infinity, alignment: .center)
            } else {
                TextField(language.text(.authEmailPlaceholder), text: $email)
                    .textFieldStyle(.roundedBorder)
                    .disabled(emailCodeSent || isEmailAuthLoading)
                if emailCodeSent {
                    TextField(language.text(.authEmailCode), text: $emailCode)
                        .textFieldStyle(.roundedBorder)
                    Button(language.text(.authConfirmLogin)) {
                        Task { await verifyEmailCode() }
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)
                    .disabled(isEmailAuthLoading)
                    Button(resendTitle) {
                        Task { await sendEmailCode() }
                    }
                    .frame(maxWidth: .infinity)
                    .disabled(isEmailAuthLoading || resendWait > 0)
                } else {
                    Button(resendWait > 0 ? resendTitle : language.text(.authSendLink)) {
                        Task { await sendEmailCode() }
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)
                    .disabled(isEmailAuthLoading || !emailLooksValid || resendWait > 0)
                }
                if isEmailAuthLoading {
                    ProgressView()
                        .controlSize(.small)
                }
                if networkStatus.isWakingService && !networkStatus.wakingBannerMessage.isEmpty {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text(networkStatus.wakingBannerMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .multilineTextAlignment(.center)
                }
                if !errorMessage.isEmpty {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if canSelfUnbind {
                    Button(language.text(.deviceSelfUnbind)) {
                        VestaNotice.confirmDeviceUnbind {
                            Task { await performSelfUnbind() }
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(isUnbinding)
                }
            }
        }
        .frame(maxWidth: 300)
        .frame(maxWidth: .infinity)
    }

    private var emailLooksValid: Bool {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.contains("@")
    }

    private var unlocked: some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 40))
                .foregroundStyle(.green)
            Text(language.text(.membershipUnlocked))
                .font(.headline)
                .multilineTextAlignment(.center)
            Text(language.text(.membershipUnlockedDetail))
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let messageKey = license.statusMessageKey {
                Text(language.text(messageKey))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding()
    }

    private var resendWait: Int {
        _ = cooldownTick
        guard let resendAvailableAt else { return 0 }
        return max(0, Int(ceil(resendAvailableAt.timeIntervalSinceNow)))
    }

    private var resendTitle: String {
        resendWait > 0 ? language.format(.authResendWait, resendWait) : language.text(.authResendCode)
    }

    private func sendEmailCode() async {
        errorMessage = ""
        guard resendWait == 0 else { return }
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("@") else {
            errorMessage = language.text(.checkoutNeedsAccount)
            return
        }
        isEmailAuthLoading = true
        defer { isEmailAuthLoading = false }
        do {
            try await account.sendOTP(email: trimmed)
            email = trimmed
            emailCodeSent = true
            resendAvailableAt = Date().addingTimeInterval(60)
        } catch {
            errorMessage = AuthFeedback.message(for: error, send: true)
            if AuthFeedback.isRateLimited(error) {
                resendAvailableAt = Date().addingTimeInterval(60)
            }
        }
    }

    private func verifyEmailCode() async {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = emailCode.filter(\.isNumber)
        let hasOtherLetters = emailCode.contains { $0.isLetter }
        guard digits.count == 6, !hasOtherLetters else {
            errorMessage = language.text(.authCodeInvalid)
            return
        }
        errorMessage = ""
        canSelfUnbind = false
        isEmailAuthLoading = true
        defer { isEmailAuthLoading = false }
        do {
            try await account.verifyOTP(email: trimmedEmail, code: digits)
            if license.takePendingCheckout() {
                _ = await license.openLifetimeCheckout()
            }
        } catch let error as DeviceBindingError {
            errorMessage = error.message
            canSelfUnbind = (error == .otherDevice)
            if error.showsAlert {
                VestaNotice.show(title: language.text(.deviceBindTitle), message: error.message)
            }
        } catch {
            errorMessage = AuthFeedback.message(for: error, send: false)
        }
    }

    private func performSelfUnbind() async {
        isUnbinding = true
        defer { isUnbinding = false }
        if let err = await DeviceBinding.selfUnbind() {
            errorMessage = err
            return
        }
        canSelfUnbind = false
        emailCodeSent = false
        emailCode = ""
        errorMessage = language.text(.deviceUnbindDone)
    }
}

private enum AuthFeedback {
    static func isRateLimited(_ error: Error) -> Bool {
        let raw = error.localizedDescription.lowercased()
        return raw.contains("rate") || raw.contains("once every") || raw.contains("security purposes") || raw.contains("too many")
    }

    static func message(for error: Error, send: Bool) -> String {
        let language = L10n.savedLanguage()
        let raw = error.localizedDescription.lowercased()
        if isRateLimited(error) {
            return language == .chinese ? "发送太频繁，请 60 秒后再试。" : "Too many requests. Wait 60 seconds and try again."
        }
        if raw.contains("network") || raw.contains("offline") || raw.contains("timed out") || raw.contains("internet") || raw.contains("hostname") {
            return L10n.string(.authNetworkFailed, language: language)
        }
        if !send, raw.contains("token") || raw.contains("otp") || raw.contains("invalid") || raw.contains("expired") {
            return L10n.string(.authCodeRejected, language: language)
        }
        return L10n.string(send ? .authSendFailed : .authCodeRejected, language: language)
    }
}
