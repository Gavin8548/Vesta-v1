import Combine
import Foundation
import Supabase
import SwiftUI

@MainActor
final class MembershipCenter: ObservableObject {
    static let shared = MembershipCenter()

    @Published private(set) var isLifetimeVip = false
    @Published private(set) var membershipType = "none"
    @Published private(set) var notices: [MembershipNotice] = []
    @Published private(set) var isRefreshing = false
    @Published private(set) var statusMessage = ""
    /// 只有本地服务或 Supabase 成功返回后才为 true。启动时不能拿缓存当成已开通。
    @Published private(set) var hasRemoteStatus = false
    @Published private(set) var deviceMessage = ""

    var unreadCount: Int {
        notices.filter { !$0.isRead }.count
    }

    /// 会话内离线宽限期（仅对本次启动后已获服务端确认的会员态生效；冷启动仍严格以远端返回为准）。
    static let offlineGraceInterval: TimeInterval = 15 * 60

    private let cacheKey = "Vesta.membership.snapshot"
    private var lastRemoteConfirmedAt: Date?

    private init() {
        UserDefaults.standard.removeObject(forKey: cacheKey)
        isLifetimeVip = false
        hasRemoteStatus = false
        lastRemoteConfirmedAt = nil
    }

    func clearRemoteState() {
        UserDefaults.standard.removeObject(forKey: cacheKey)
        isLifetimeVip = false
        membershipType = "none"
        notices = []
        hasRemoteStatus = false
        lastRemoteConfirmedAt = nil
        deviceMessage = ""
        statusMessage = ""
        applyGate()
    }

    /// 返回 true 表示这次查询才确认开通了永久会员，用来在回到前台时提示一次。
    @discardableResult
    func refresh() async -> Bool {
        guard !isRefreshing else { return false }
        isRefreshing = true
        defer { isRefreshing = false }
        let wasVip = hasRemoteStatus && isLifetimeVip
        let wasConfirmedNonVip = hasRemoteStatus && !isLifetimeVip
        let hadPendingCheckout = UserDefaults.standard.string(forKey: LicenseManager.pendingUserKey)?.isEmpty == false
        let session: Supabase.Session
        do {
            session = try await SupabaseManager.shared.client.auth.session
        } catch {
            clearRemoteState()
            statusMessage = MembershipCopy.signIn(L10n.savedLanguage())
            return false
        }
        guard session.accessToken.isEmpty == false else {
            clearRemoteState()
            statusMessage = MembershipCopy.signIn(L10n.savedLanguage())
            return false
        }
        if let snapshot = await Self.loadFromLocalService(token: session.accessToken) {
            apply(snapshot)
            hasRemoteStatus = true
            lastRemoteConfirmedAt = Date()
            applyGate()
            statusMessage = ""
            await syncDevice()
            return newlyUnlocked(wasVip: wasVip, wasConfirmedNonVip: wasConfirmedNonVip, hadPendingCheckout: hadPendingCheckout)
        }
        do {
            let snapshot = try await Self.loadFromSupabase(userId: session.user.id)
            apply(snapshot)
            hasRemoteStatus = true
            lastRemoteConfirmedAt = Date()
            applyGate()
            statusMessage = ""
            await syncDevice()
            return newlyUnlocked(wasVip: wasVip, wasConfirmedNonVip: wasConfirmedNonVip, hadPendingCheckout: hadPendingCheckout)
        } catch {
            if hasRemoteStatus,
               let confirmedAt = lastRemoteConfirmedAt,
               Date().timeIntervalSince(confirmedAt) <= Self.offlineGraceInterval {
                // 仍在会话宽限期内，保留上次已确认的服务端状态，仅提示网络暂未刷新
                statusMessage = Self.readable(error)
                return false
            }
            clearRemoteState()
            statusMessage = Self.readable(error)
            return false
        }
    }

    private func syncDevice() async {
        switch await DeviceBinding.syncServerMachine() {
        case .other:
            deviceMessage = DeviceBinding.otherMacMessage
        default:
            deviceMessage = ""
        }
    }

    private func newlyUnlocked(wasVip: Bool, wasConfirmedNonVip: Bool, hadPendingCheckout: Bool) -> Bool {
        let nowVip = hasRemoteStatus && isLifetimeVip
        guard nowVip else { return false }
        UserDefaults.standard.removeObject(forKey: LicenseManager.pendingUserKey)
        UserDefaults.standard.removeObject(forKey: LicenseManager.pendingStartedKey)
        return !wasVip && (wasConfirmedNonVip || hadPendingCheckout)
    }

    func markRead(id: UUID?) async {
        do {
            let session = try await SupabaseManager.shared.client.auth.session
            if await Self.markReadOnLocalService(token: session.accessToken, id: id) {
                await refresh()
                return
            }
            let userId = session.user.id
            let update = MembershipReadUpdate(isRead: true)
            if let id {
                try await SupabaseManager.shared.client
                    .from("notifications")
                    .update(update)
                    .eq("id", value: id)
                    .eq("user_id", value: userId)
                    .execute()
            } else {
                try await SupabaseManager.shared.client
                    .from("notifications")
                    .update(update)
                    .eq("user_id", value: userId)
                    .eq("is_read", value: false)
                    .execute()
            }
            await refresh()
        } catch {
            statusMessage = Self.readable(error)
        }
    }

    func noteDevice(_ message: String) {
        deviceMessage = message
    }

    private static func readable(_ error: Error) -> String {
        let language = L10n.savedLanguage()
        if let apiError = error as? VestaAPIError {
            return apiError.userFacingMessage(language)
        }
        let raw = error.localizedDescription.lowercased()
        let offline = raw.contains("network") || raw.contains("offline") || raw.contains("timed out") || raw.contains("internet") || raw.contains("hostname")
        if offline {
            return L10n.string(.authNetworkFailed, language: language)
        }
        return language == .chinese ? "会员状态暂时没有刷新，请稍后再试。" : "Membership could not be refreshed. Try again shortly."
    }

    private func apply(_ snapshot: MembershipSnapshot) {
        isLifetimeVip = snapshot.isLifetimeVip
        membershipType = snapshot.membershipType
        notices = snapshot.notices
    }

    private func applyGate() {
        let serverVip = hasRemoteStatus && isLifetimeVip
        LicenseManager.shared.syncRemoteActivation(serverVip)
        #if DEBUG
        guard !VestaDevelopmentAccess.enabled else { return }
        #endif
        LicenseGate.shared.setAdvanced(serverVip)
    }

    private static func loadFromLocalService(token: String) async -> MembershipSnapshot? {
        do {
            let status = try await VestaAPIClient.shared.requestJSON(
                LocalMembershipStatus.self,
                path: "api/membership/status",
                method: "GET",
                bearerToken: token,
                retryable: true,
                notifySlowUI: true
            )
            var notices: [MembershipNotice] = []
            if let inbox = try? await VestaAPIClient.shared.requestJSON(
                LocalInbox.self,
                path: "api/notifications",
                method: "GET",
                bearerToken: token,
                retryable: true,
                notifySlowUI: true
            ) {
                notices = inbox.messages.map(MembershipNotice.init)
            }
            return MembershipSnapshot(
                isLifetimeVip: status.isLifetimeVip,
                membershipType: status.membershipType ?? (status.isLifetimeVip ? "lifetime" : "none"),
                notices: notices
            )
        } catch {
            return nil
        }
    }

    private static func markReadOnLocalService(token: String, id: UUID?) async -> Bool {
        let body: [String: Any] = id.map { ["ids": [$0.uuidString]] } ?? ["all": true]
        guard let payload = try? JSONSerialization.data(withJSONObject: body) else { return false }
        do {
            _ = try await VestaAPIClient.shared.requestData(
                path: "api/notifications/read",
                method: "POST",
                bearerToken: token,
                jsonBody: payload,
                retryable: true,
                notifySlowUI: true
            )
            return true
        } catch {
            return false
        }
    }

    private static func loadFromSupabase(userId: UUID) async throws -> MembershipSnapshot {
        let profiles: [MembershipProfileRow] = try await SupabaseManager.shared.client
            .from("profiles")
            .select("is_lifetime_vip,membership_type,vip_activated_at")
            .eq("id", value: userId)
            .limit(1)
            .execute()
            .value
        let rows: [MembershipNoticeRow] = try await SupabaseManager.shared.client
            .from("notifications")
            .select("id,title,category,body,is_read,created_at")
            .eq("user_id", value: userId)
            .order("created_at", ascending: false)
            .limit(50)
            .execute()
            .value
        let profile = profiles.first
        return MembershipSnapshot(
            isLifetimeVip: profile?.isLifetimeVip == true,
            membershipType: profile?.membershipType ?? "none",
            notices: rows.map(MembershipNotice.init)
        )
    }
}

struct MembershipNotice: Identifiable, Codable, Equatable {
    let id: UUID
    let title: String
    let category: String
    let body: String
    let isRead: Bool
    let createdAt: String

    fileprivate init(_ row: MembershipNoticeRow) {
        id = row.id
        title = row.title
        category = row.category
        body = row.body
        isRead = row.isRead
        createdAt = row.createdAt
    }

    fileprivate init(_ row: LocalNotice) {
        id = row.id
        title = row.title
        category = row.category
        body = row.body
        isRead = row.isRead
        createdAt = row.createdAt
    }
}

private struct MembershipSnapshot: Codable {
    let isLifetimeVip: Bool
    let membershipType: String
    let notices: [MembershipNotice]
}

private struct MembershipProfileRow: Decodable {
    let isLifetimeVip: Bool
    let membershipType: String
    let vipActivatedAt: String?

    enum CodingKeys: String, CodingKey {
        case isLifetimeVip = "is_lifetime_vip"
        case membershipType = "membership_type"
        case vipActivatedAt = "vip_activated_at"
    }
}

private struct MembershipNoticeRow: Decodable {
    let id: UUID
    let title: String
    let category: String
    let body: String
    let isRead: Bool
    let createdAt: String

    enum CodingKeys: String, CodingKey {
        case id, title, category, body
        case isRead = "is_read"
        case createdAt = "created_at"
    }
}

nonisolated private struct LocalMembershipStatus: Decodable, Sendable {
    let isLifetimeVip: Bool
    let membershipType: String?
}

nonisolated private struct LocalInbox: Decodable, Sendable {
    let messages: [LocalNotice]
}

nonisolated private struct LocalNotice: Decodable, Sendable {
    let id: UUID
    let title: String
    let category: String
    let body: String
    let isRead: Bool
    let createdAt: String
}

private struct MembershipReadUpdate: Encodable {
    let isRead: Bool

    enum CodingKeys: String, CodingKey {
        case isRead = "is_read"
    }
}

enum MembershipCopy {
    static func lifetime(_ language: AppLanguage) -> String {
        language == .chinese ? "永久会员" : "Lifetime"
    }

    static func messages(_ language: AppLanguage) -> String {
        language == .chinese ? "消息" : "Messages"
    }

    static func refresh(_ language: AppLanguage) -> String {
        language == .chinese ? "刷新会员状态" : "Refresh membership"
    }

    static func markRead(_ language: AppLanguage) -> String {
        language == .chinese ? "标为已读" : "Mark read"
    }

    static func markAll(_ language: AppLanguage) -> String {
        language == .chinese ? "全部标为已读" : "Mark all read"
    }

    static func empty(_ language: AppLanguage) -> String {
        language == .chinese ? "还没有消息。" : "No messages yet."
    }

    static func signIn(_ language: AppLanguage) -> String {
        language == .chinese ? "登录后才能同步永久会员和站内消息。" : "Sign in to sync Lifetime membership and messages."
    }
}

struct MembershipMessageCenter: View {
    @EnvironmentObject private var language: LanguageManager
    @ObservedObject private var membership = MembershipCenter.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(MembershipCopy.messages(language.currentLanguage))
                    .font(.title2.bold())
                if membership.unreadCount > 0 {
                    Text("\(membership.unreadCount)")
                        .font(.caption.bold())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.red, in: Capsule())
                        .foregroundStyle(.white)
                }
                Spacer()
                Button(MembershipCopy.markAll(language.currentLanguage)) {
                    Task { await membership.markRead(id: nil) }
                }
                .disabled(membership.unreadCount == 0)
            }
            if membership.hasRemoteStatus && membership.isLifetimeVip {
                Label(MembershipCopy.lifetime(language.currentLanguage), systemImage: "checkmark.seal.fill")
                    .foregroundStyle(.orange)
            }
            if membership.notices.isEmpty {
                Text(membership.statusMessage.isEmpty ? MembershipCopy.empty(language.currentLanguage) : membership.statusMessage)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(membership.notices) { notice in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(notice.title).font(.headline)
                                Text(notice.body)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                if !notice.isRead {
                                    Button(MembershipCopy.markRead(language.currentLanguage)) {
                                        Task { await membership.markRead(id: notice.id) }
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.primary.opacity(notice.isRead ? 0.04 : 0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                    }
                }
            }
            Button(MembershipCopy.refresh(language.currentLanguage)) {
                Task { await membership.refresh() }
            }
            .disabled(membership.isRefreshing)
            if membership.isRefreshing {
                ProgressView().controlSize(.small)
            }
        }
        .padding(20)
        .frame(width: 460, height: 520)
        .task { await membership.refresh() }
    }
}
