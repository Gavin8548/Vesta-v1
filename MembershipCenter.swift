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

    private let cacheKey = "Vesta.membership.snapshot"
    private let localService = URL(string: "https://vesta-v1.onrender.com")

    private init() {
        UserDefaults.standard.removeObject(forKey: cacheKey)
        isLifetimeVip = false
        hasRemoteStatus = false
    }

    func clearRemoteState() {
        UserDefaults.standard.removeObject(forKey: cacheKey)
        isLifetimeVip = false
        membershipType = "none"
        notices = []
        hasRemoteStatus = false
        deviceMessage = ""
        statusMessage = ""
        applyGate()
    }

    /// 返回 true 表示这次查询才确认开通了永久会员，用来在回到前台时提示一次。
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
        if let snapshot = await Self.loadFromLocalService(base: localService, token: session.accessToken) {
            apply(snapshot)
            hasRemoteStatus = true
            applyGate()
            statusMessage = ""
            await syncDevice()
            return newlyUnlocked(wasVip: wasVip, wasConfirmedNonVip: wasConfirmedNonVip, hadPendingCheckout: hadPendingCheckout)
        }
        do {
            let snapshot = try await Self.loadFromSupabase(userId: session.user.id)
            apply(snapshot)
            hasRemoteStatus = true
            applyGate()
            statusMessage = ""
            await syncDevice()
            return newlyUnlocked(wasVip: wasVip, wasConfirmedNonVip: wasConfirmedNonVip, hadPendingCheckout: hadPendingCheckout)
        } catch {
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
            if await Self.markReadOnLocalService(base: localService, token: session.accessToken, id: id) {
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
        let raw = error.localizedDescription.lowercased()
        let offline = raw.contains("network") || raw.contains("offline") || raw.contains("timed out") || raw.contains("internet") || raw.contains("hostname")
        let language = L10n.savedLanguage()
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
        guard !VestaDevelopmentAccess.enabled else { return }
        LicenseGate.shared.setAdvanced((hasRemoteStatus && isLifetimeVip) || LicenseManager.shared.hasSavedKey)
    }

    private static func loadFromLocalService(base: URL?, token: String) async -> MembershipSnapshot? {
        guard let base else { return nil }
        var statusRequest = URLRequest(url: base.appending(path: "api/membership/status"), timeoutInterval: 4)
        var notesRequest = URLRequest(url: base.appending(path: "api/notifications"), timeoutInterval: 4)
        statusRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        notesRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        do {
            let (statusData, statusResponse) = try await URLSession.shared.data(for: statusRequest)
            guard let statusHTTP = statusResponse as? HTTPURLResponse, statusHTTP.statusCode == 200 else { return nil }
            let status = try JSONDecoder().decode(LocalMembershipStatus.self, from: statusData)
            var notices: [MembershipNotice] = []
            let (notesData, notesResponse) = try await URLSession.shared.data(for: notesRequest)
            if let notesHTTP = notesResponse as? HTTPURLResponse, notesHTTP.statusCode == 200,
               let inbox = try? JSONDecoder().decode(LocalInbox.self, from: notesData) {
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

    private static func markReadOnLocalService(base: URL?, token: String, id: UUID?) async -> Bool {
        guard let base else { return false }
        var request = URLRequest(url: base.appending(path: "api/notifications/read"), timeoutInterval: 4)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any]
        if let id {
            body = ["ids": [id.uuidString]]
        } else {
            body = ["all": true]
        }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return false }
            return http.statusCode == 200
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

private struct LocalMembershipStatus: Decodable {
    let isLifetimeVip: Bool
    let membershipType: String?
}

private struct LocalInbox: Decodable {
    let messages: [LocalNotice]
}

private struct LocalNotice: Decodable {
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
