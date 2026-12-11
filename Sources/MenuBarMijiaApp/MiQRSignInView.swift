import SwiftUI
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import MijiaCore

struct MiQRSignInView: View {
    let region: String
    let previewTicket: QRLoginTicket?
    let onCancel: () -> Void
    let onComplete: (MiSession) -> Void

    private enum ScanPhase: Equatable {
        case loadingTicket
        case waitingForScan(ticket: QRLoginTicket, expiresAt: Date)
        case failed(String)
    }

    @State private var phase: ScanPhase
    @State private var attempt = 0

    init(region: String, previewTicket: QRLoginTicket? = nil, onCancel: @escaping () -> Void, onComplete: @escaping (MiSession) -> Void) {
        self.region = region
        self.previewTicket = previewTicket
        self.onCancel = onCancel
        self.onComplete = onComplete
        if let previewTicket {
            _phase = State(initialValue: .waitingForScan(ticket: previewTicket, expiresAt: Date().addingTimeInterval(previewTicket.timeout)))
        } else {
            _phase = State(initialValue: .loadingTicket)
        }
    }

    var body: some View {
        Group {
            switch phase {
            case .loadingTicket:
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.regular)
                    Text(L10n.tr("正在获取小米登录二维码…", "Fetching Xiaomi QR code…"))
                        .font(.system(size: DesignTokens.TypeSize.caption))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(L10n.tr("取消", "Cancel")) {
                        onCancel()
                    }
                    .buttonStyle(PillActionButtonStyle())
                }
                .padding(.vertical, 6)

            case .waitingForScan(let ticket, let expiresAt):
                qrCodeScanningView(ticket: ticket, expiresAt: expiresAt)

            case .failed(let message):
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(message)
                            .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.9))
                    }

                    HStack {
                        Button(L10n.tr("取消", "Cancel")) {
                            onCancel()
                        }
                        .buttonStyle(PillActionButtonStyle())

                        Spacer()

                        Button(L10n.tr("重试获取二维码", "Retry QR Code")) {
                            attempt += 1
                        }
                        .buttonStyle(PillActionButtonStyle(isSelected: true, tintColor: .accentColor))
                    }
                }
            }
        }
        .task(id: attempt) {
            if previewTicket == nil { await startQRLogin(attempt: attempt) }
        }
    }

    private func startQRLogin(attempt requestedAttempt: Int) async {
        phase = .loadingTicket
        let login = MiAccountLogin(region: region)
        do {
            let ticket = try await login.start()
            try Task.checkCancellation()
            guard requestedAttempt == attempt else { return }
            phase = .waitingForScan(ticket: ticket, expiresAt: Date().addingTimeInterval(ticket.timeout))
            let session = try await login.waitForScan(ticket)
            try Task.checkCancellation()
            guard requestedAttempt == attempt else { return }
            onComplete(session)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, requestedAttempt == attempt else { return }
            phase = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    private func qrCodeScanningView(ticket: QRLoginTicket, expiresAt: Date) -> some View {
        VStack(spacing: 8) {
            if let qrImage = Self.makeQRImage(from: ticket.loginURL.absoluteString) {
                Image(nsImage: qrImage)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 144, height: 144)
                    .padding(8)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.inset, style: .continuous))
            }

            Text(L10n.tr("使用手机「米家」App 或小米账号扫码确认登录", "Scan with the Mi Home app on your phone to confirm sign-in"))
                .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                .multilineTextAlignment(.center)

            TimelineView(.periodic(from: .now, by: 1.0)) { context in
                let remaining = max(0, Int(expiresAt.timeIntervalSince(context.date).rounded()))
                Text(L10n.tr("二维码有效剩余 \(remaining)s", "QR code expires in \(remaining)s"))
                    .font(.system(size: DesignTokens.TypeSize.caption))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            HStack(spacing: 8) {
                Button(L10n.tr("取消", "Cancel")) {
                    onCancel()
                }
                .buttonStyle(PillActionButtonStyle())

                Button(L10n.tr("刷新二维码", "Refresh QR")) {
                    attempt += 1
                }
                .buttonStyle(PillActionButtonStyle())
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
    }

    private static func makeQRImage(from string: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let rep = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}

/// Reauthentication card for the menu bar panel.
struct MiRescanCard: View {
    let region: String
    var previewTicket: QRLoginTicket?
    let onCancel: () -> Void
    let onComplete: (MiSession) -> Void

    var body: some View {
        VStack(spacing: 12) {
            Text(L10n.tr("重新扫码登录米家", "Sign in to Xiaomi Home again"))
                .font(.headline)
            MiQRSignInView(region: region, previewTicket: previewTicket, onCancel: onCancel, onComplete: onComplete)
        }
        .padding(16)
        .frame(maxWidth: 320)
        .fixedSize(horizontal: false, vertical: true)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("mi-rescan-dialog")
    }
}
