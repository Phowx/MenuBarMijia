import SwiftUI
import MijiaCore

public typealias MiAccountConnectionCard = MiAccountSection

public struct MiAccountSection: View {
    public let store: HomeStore

    private let previewTicket: QRLoginTicket?
    @State private var scanRegion: String?

    public init(store: HomeStore, previewTicket: QRLoginTicket? = nil) {
        self.store = store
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
                MiQRSignInView(region: scanRegion, previewTicket: previewTicket, onCancel: {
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
