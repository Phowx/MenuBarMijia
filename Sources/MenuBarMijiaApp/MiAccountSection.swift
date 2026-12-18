import SwiftUI
import MijiaCore

public typealias MiAccountConnectionCard = MiAccountSection

public struct MiAccountSection: View {
    public let store: HomeStore

    private let showsDiagnostics: Bool
    private let previewTicket: QRLoginTicket?
    @State private var scanRegion: String?

    public init(store: HomeStore, showsDiagnostics: Bool = false, previewTicket: QRLoginTicket? = nil) {
        self.store = store
        self.showsDiagnostics = showsDiagnostics
        self.previewTicket = previewTicket
        _scanRegion = State(initialValue: previewTicket == nil ? nil : store.miCloudRegion.rawValue)
    }

    public var body: some View {
        let _ = store.effectiveLanguage
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(L10n.tr("云端服务器地区", "Cloud Region"))
                    .font(.system(size: DesignTokens.TypeSize.body))
                Spacer()
                Picker(
                    L10n.tr("云端服务器地区", "Cloud Region"),
                    selection: Binding(
                        get: { store.miCloudRegion },
                        set: { store.miCloudRegion = $0 }
                    )
                ) {
                    ForEach(MiCloudRegion.allCases) { region in
                        Text(region.label).tag(region)
                    }
                }
                .labelsHidden()
                .frame(width: DesignTokens.Settings.fieldWidth)
                .controlSize(.regular)
            }

            if let scanRegion {
                MiQRSignInView(region: scanRegion, store: store, previewTicket: previewTicket, onCancel: {
                    self.scanRegion = nil
                }, onComplete: { session in
                    guard self.scanRegion != nil else { return }
                    self.scanRegion = nil
                    store.completeMiLogin(session)
                })
            } else if let masked = store.miSessionMaskedUserId {
                loggedInView(maskedUserId: masked)
            } else {
                loggedOutView
            }
            if showsDiagnostics {
                Divider()
                MiAuthDiagnosticsView(store: store, scanning: scanRegion != nil)
            }
        }
    }

    private func loggedInView(maskedUserId: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "person.crop.circle.badge.checkmark")
                    .font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                    .foregroundStyle(.green)
                Text(L10n.tr("已登录米家账号：\(maskedUserId)", "Signed in to Xiaomi Home: \(maskedUserId)"))
                    .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                Spacer()
            }

            if case .disconnected(let reason) = store.connectionStatus, !reason.isEmpty {
                Text(reason)
                    .font(.system(size: DesignTokens.TypeSize.caption))
                    .foregroundStyle(.orange)
            }

            if let expiresAt = store.miSessionExpiryDate {
                let deadline = expiresAt.formatted(date: .abbreviated, time: .shortened)
                Text(L10n.tr("授权到期时间：\(deadline)", "Sign-in expiry: \(deadline)"))
                    .font(.system(size: DesignTokens.TypeSize.caption))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                Button(L10n.tr("同步设备", "Sync Devices")) {
                    store.refreshNow()
                    store.showToast(L10n.tr("正在同步米家云端设备…", "Syncing Xiaomi Cloud devices…"))
                }
                .buttonStyle(PillActionButtonStyle(isSelected: true, tintColor: .accentColor))

                Button(L10n.tr("重新扫码", "Rescan QR")) {
                    startQRLogin()
                }
                .buttonStyle(PillActionButtonStyle())

                Spacer()

                Button(L10n.tr("退出登录", "Sign Out")) {
                    store.logoutMiAccount()
                }
                .buttonStyle(PillActionButtonStyle())
            }
        }
    }

    private var loggedOutView: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.tr(
                "无需额外部署 Home Assistant，扫码即可通过米家云端直连同步设备与房间。直连使用非官方客户端接口；若介意账号风控，请改用官方开源的 Home Assistant (xiaomi_home) 模式。",
                "No Home Assistant needed. Scan with the Mi Home app to sync devices and rooms directly from Xiaomi Cloud. Direct mode uses an unofficial client API; switch to Home Assistant (xiaomi_home) if you prefer Xiaomi's official integration."
            ))
                .font(.system(size: DesignTokens.TypeSize.caption))
                .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button(L10n.tr("扫码登录米家账号", "Sign In with QR Code")) {
                    startQRLogin()
                }
                .buttonStyle(PillActionButtonStyle(isSelected: true, tintColor: .accentColor))
            }
        }
    }

    private func startQRLogin() {
        scanRegion = store.miCloudRegion.rawValue
    }
}

private struct MiAuthDiagnosticsView: View {
    let store: HomeStore
    let scanning: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if store.miSessionMaskedUserId != nil {
                Toggle(L10n.tr("每 5 天主动续期", "Renew automatically every 5 days"), isOn: Binding(
                    get: { store.miProactiveRenewalEnabled },
                    set: { store.setMiProactiveRenewal($0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.regular)
                .disabled(!store.hasMiRenewalCredential && !store.miProactiveRenewalEnabled)
                if let last = store.miLastAuthorization {
                    let time = last.formatted(date: .abbreviated, time: .standard)
                    Text(L10n.tr("上次授权成功：\(time)", "Last successful sign-in or renewal: \(time)"))
                        .foregroundStyle(.secondary)
                }
                if let next = store.miNextRenewal {
                    let time = next.formatted(date: .abbreviated, time: .standard)
                    Text(L10n.tr("下次主动续期：\(time)", "Next scheduled renewal: \(time)"))
                        .foregroundStyle(.secondary)
                } else if store.miProactiveRenewalEnabled && store.hasMiRenewalCredential {
                    Text(L10n.tr("主动续期已暂停，请检查授权或客户端版本", "Scheduled renewal paused. Check sign-in or client version"))
                        .foregroundStyle(.orange)
                }
                HStack(spacing: 8) {
                    Text(status)
                        .font(.system(size: DesignTokens.TypeSize.caption))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(store.isMiRenewing ? L10n.tr("续期中…", "Renewing…") : L10n.tr("手动续期", "Renew Now")) {
                        store.renewMiSessionNow()
                    }
                    .buttonStyle(PillActionButtonStyle())
                    .disabled(scanning || store.isShowingMiRescan || !store.hasMiRenewalCredential || store.isMiRenewing)
                }
            }
            HStack {
                Text(L10n.tr("授权诊断日志", "Sign-in Diagnostics"))
                    .font(.system(size: DesignTokens.TypeSize.body, weight: .medium))
                Spacer()
                Text(L10n.tr("最近 30 天", "Last 30 days"))
                    .foregroundStyle(.secondary)
                Button(L10n.tr("清空", "Clear")) { store.clearMiAuthDiagnostics() }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .disabled(store.miAuthDiagnostics.isEmpty)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if store.miAuthDiagnostics.isEmpty {
                        Text(L10n.tr("暂无授权记录", "No sign-in events yet"))
                            .foregroundStyle(.secondary)
                    }
                    ForEach(store.miAuthDiagnostics) { entry in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(entry.date, format: .dateTime.month(.twoDigits).day(.twoDigits).hour().minute().second())
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .fixedSize()
                            Text(entry.event.message)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .padding(10)
            }
            .frame(height: 148)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.inset))
        }
        .font(.system(size: DesignTokens.TypeSize.caption))
    }

    private var status: String {
        if !store.hasMiRenewalCredential {
            return L10n.tr("缺少续期凭据，请重新扫码。", "No renewal credential. Scan again to sign in.")
        }
        if store.miSessionExpiryDate == nil {
            return L10n.tr("到期时间未知，可尝试续期。", "Expiry unknown. Renewal is available.")
        }
        return L10n.tr("已获取续期凭据", "Renewal credential available")
    }
}
