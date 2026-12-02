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

    /// 已激活，或仍在试用期内，才能使用 DXVK / Metal / Esync。开发阶段直接视为专业版。
    var hasProAccess: Bool {
        VestaDevelopmentAccess.enabled || record.allowsAdvanced || MembershipCenter.shared.isLifetimeVip
    }

    var hasSavedKey: Bool {
        record.activated && !record.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
        guard var components = URLComponents(string: "http://127.0.0.1:8787/checkout") else { return nil }
        components.queryItems = [
            URLQueryItem(name: "client_reference_id", value: userId),
            URLQueryItem(name: "prefilled_email", value: email)
        ]
        return components.url
    }

    static func localCheckoutIsReachable() async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:8787/api/public-config") else { return false }
        var request = URLRequest(url: url, timeoutInterval: 2)
        request.httpMethod = "GET"
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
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

    /// 开发模式不再假装已经开通。这里只读取本机授权文件，会员是否有效以后续 Supabase 查询为准。
    func prepareIfNeeded() {
        guard !didPrepare else { return }
        didPrepare = true
        var loaded = LicenseRecord.load()
        DeviceBinding.reconcile(&loaded)
        record = loaded
        isActivated = hasSavedKey
        trialDaysRemaining = record.trialDaysRemaining
        guard !VestaDevelopmentAccess.enabled else { return }
        LicenseGate.shared.setAdvanced(record.allowsAdvanced || MembershipCenter.shared.isLifetimeVip)
    }

    /// 密钥太短会拒绝。格式完整时先访问购买页，再把授权记在这台 Mac 上。
    func activateOnline(_ key: String) async {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 8 else {
            statusMessageKey = .keyTooShort
            return
        }
        guard !isActivating else { return }
        isActivating = true
        let binding = await DeviceBinding.claim(
            email: SupabaseManager.shared.currentUserEmail,
            licenseKey: trimmed,
            markActivated: true
        )
        if binding != .accepted {
            switch binding {
            case .otherDevice:
                statusMessageKey = .deviceBoundElsewhere
            case .otherEmail:
                statusMessageKey = .deviceBoundOtherEmail
            case .accepted, .unavailable, .notSaved:
                statusMessageKey = .deviceBindFailed
            }
            if let error = DeviceBindingError.make(binding), error.showsAlert {
                VestaNotice.show(title: L10n.string(.deviceBindTitle, language: L10n.savedLanguage()), message: error.message)
            }
            isActivating = false
            return
        }
        let online = await Self.purchaseHostResponded()
        var updated = record
        updated.key = trimmed
        updated.activated = true
        guard updated.save() else {
            statusMessageKey = .licenseKeychainFailed
            isActivating = false
            return
        }
        record = updated
        isActivated = true
        trialDaysRemaining = record.trialDaysRemaining
        LicenseGate.shared.setAdvanced(record.allowsAdvanced)
        statusMessageKey = online ? .activationSaved : .activationOffline
        isActivating = false
    }

    /// 只重新读取钥匙串里的激活码，不查询云端账单。
    func reloadSavedLicense() {
        record = LicenseRecord.load()
        trialDaysRemaining = record.trialDaysRemaining
        isActivated = hasSavedKey
        guard !VestaDevelopmentAccess.enabled else {
            statusMessageKey = isActivated ? .licenseRestoredLocal : .licenseRestoreEmpty
            return
        }
        LicenseGate.shared.setAdvanced(record.allowsAdvanced || MembershipCenter.shared.isLifetimeVip)
        statusMessageKey = isActivated ? .licenseRestoredLocal : .licenseRestoreEmpty
    }

    private static func purchaseHostResponded() async -> Bool {
        var request = URLRequest(url: purchaseURL, timeoutInterval: 8)
        request.httpMethod = "GET"
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            return response is HTTPURLResponse
        } catch {
            return false
        }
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
    @State private var selectedTab: AuthTab = .login
    @State private var email = ""
    @State private var emailCode = ""
    @State private var emailCodeSent = false
    @State private var isEmailAuthLoading = false
    @State private var resendAvailableAt: Date?
    @State private var cooldownTick = Date()
    @State private var phoneNumber = ""
    @State private var countryCode = CountryCode.preferred.code
    @State private var countryName = CountryCode.preferred.nameZh
    @State private var licenseKeyInput = ""
    @State private var authMethod: AuthMethod = .email
    @State private var errorMessage = ""

    private enum AuthTab {
        case login
        case licenseKey
    }

    private enum AuthMethod {
        case email
        case phone
    }

    var body: some View {
        framed
    }

    private var framed: some View {
        panel
            .padding(24)
            .frame(maxWidth: embedded ? .infinity : 420)
            .frame(width: embedded ? nil : 420, height: embedded ? nil : panelHeight)
            .onAppear(perform: loadSavedKey)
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
                        modePicker
                        if selectedTab == .login {
                            loginSection
                        } else {
                            licenseKeySection
                        }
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

    private var modePicker: some View {
        Picker("", selection: $selectedTab) {
            Text(language.text(.authTabAccount)).tag(AuthTab.login)
            Text(language.text(.authTabKey)).tag(AuthTab.licenseKey)
        }
        .pickerStyle(.segmented)
        .padding(.horizontal)
    }

    private var loginSection: some View {
        VStack(spacing: 16) {
            methodPicker
            if authMethod == .email {
                emailForm
            } else {
                phoneForm
            }
            if authMethod == .phone {
                notice
            }
        }
        .padding(.horizontal)
    }

    private var methodPicker: some View {
        Picker("", selection: $authMethod) {
            Text(language.text(.authEmail)).tag(AuthMethod.email)
            Text(language.text(.authPhone)).tag(AuthMethod.phone)
        }
        .pickerStyle(.segmented)
        .padding(.bottom, 4)
    }

    private var emailForm: some View {
        VStack(spacing: 12) {
            if account.isAuthenticated {
                Label(account.currentUserEmail ?? language.text(.accountSignedIn), systemImage: "checkmark.circle.fill")
                    .font(.headline)
                    .foregroundStyle(.green)
                    .frame(maxWidth: .infinity, alignment: .leading)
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
                if !errorMessage.isEmpty {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var emailLooksValid: Bool {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.contains("@")
    }

    private var phoneForm: some View {
        GlobalPhoneLoginView(
            selectedCountryName: $countryName,
            selectedCode: $countryCode,
            phoneNumber: $phoneNumber,
            onRequestCode: showAccountLoginUnavailable
        )
    }

    private var licenseKeySection: some View {
        VStack(spacing: 16) {
            Text(language.text(.authKeyHint))
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            VStack(alignment: .leading, spacing: 8) {
                TextField(language.text(.authKeyPlaceholder), text: $licenseKeyInput)
                    .textFieldStyle(.roundedBorder)
                Button(language.text(.authActivate)) {
                    validateKey()
                }
                .buttonStyle(.borderedProminent)
                .frame(maxWidth: .infinity)
                .disabled(license.isActivating || licenseKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if license.isActivating {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .padding()
            .background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            notice
        }
        .padding(.horizontal)
    }

    @ViewBuilder
    private var notice: some View {
        if !errorMessage.isEmpty {
            Text(errorMessage)
                .font(.caption)
                .foregroundStyle(.red)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        } else if let messageKey = license.statusMessageKey, !license.isActivated {
            Text(language.text(messageKey))
                .font(.caption)
                .foregroundStyle(.red)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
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

    private func loadSavedKey() {
        if licenseKeyInput.isEmpty {
            licenseKeyInput = license.savedKey
        }
    }

    private func showAccountLoginUnavailable() {
        errorMessage = language.text(.authUnavailable)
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
        isEmailAuthLoading = true
        defer { isEmailAuthLoading = false }
        do {
            try await account.verifyOTP(email: trimmedEmail, code: digits)
            if license.takePendingCheckout() {
                _ = await license.openLifetimeCheckout()
            }
        } catch let error as DeviceBindingError {
            errorMessage = error.message
            if error.showsAlert {
                VestaNotice.show(title: language.text(.deviceBindTitle), message: error.message)
            }
        } catch {
            errorMessage = AuthFeedback.message(for: error, send: false)
        }
    }

    private func validateKey() {
        let trimmed = licenseKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 10 else {
            errorMessage = language.text(.keyTooShort)
            return
        }
        errorMessage = ""
        Task { await license.activateOnline(trimmed) }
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
