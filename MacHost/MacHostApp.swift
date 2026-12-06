import SwiftUI
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import KagaminaCore

@main
struct MacHostApp: App {
    @State private var engine = HostEngine()

    var body: some Scene {
        MenuBarExtra {
            HostMenuView(engine: engine)
        } label: {
            Image(systemName: engine.connectedClientName != nil ? "display.and.arrow.down" : "display")
                .symbolRenderingMode(.hierarchical)
        }
        .menuBarExtraStyle(.window)
    }
}

struct HostMenuView: View {
    @Bindable var engine: HostEngine
    @State private var showQRCode: Bool = false

    private static let ciContext = CIContext()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection
            Divider()
            connectionInfoSection
            Divider()
            permissionsSection
            Divider()
            Toggle("ログイン時に自動起動", isOn: Binding(
                get: { engine.launchAtLogin },
                set: { engine.setLaunchAtLogin($0) }
            ))
            .font(.caption)
            if engine.connectedClientName != nil {
                Divider()
                telemetrySection
            }
            if let err = engine.lastError {
                Divider()
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            footerActions
        }
        .padding(14)
        .frame(width: 310)
        .onAppear {
            engine.refreshPermissions()
            engine.refreshTailscaleIP()
            engine.refreshLaunchAtLogin()
            engine.refreshDisplays()
            if !engine.isListening {
                engine.startListening()
            }
        }
    }

    private var headerSection: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Kagamina Host")
                    .font(.headline)
                Text(engine.statusText)
                    .font(.caption)
                    .foregroundStyle(engine.connectedClientName != nil ? .green : .secondary)
            }
            Spacer()
            Circle()
                .fill(engine.connectedClientName != nil ? Color.green : (engine.isListening ? Color.blue : Color.gray))
                .frame(width: 9, height: 9)
        }
    }

    private var connectionInfoSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Tailscale IP")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(engine.tailscaleIP):\(engine.port)")
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(engine.tailscaleIP, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help("IPをコピー")
            }

            HStack {
                Text("パスコード")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(engine.passcode)
                    .font(.system(.body, design: .monospaced).bold())
                    .textSelection(.enabled)
                Button {
                    engine.regeneratePasscode()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("パスコードを再生成")

                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        showQRCode.toggle()
                    }
                } label: {
                    Image(systemName: showQRCode ? "qrcode.viewfinder" : "qrcode")
                        .foregroundStyle(showQRCode ? .blue : .primary)
                }
                .buttonStyle(.borderless)
                .help("QRコードでペアリング")
            }

            if showQRCode, let payload = engine.pairingURLString, let qrImage = generateQRCode(from: payload) {
                VStack(spacing: 6) {
                    Image(nsImage: qrImage)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 152, height: 152)
                        .padding(10)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    Text("iPhone の Kagamina で読み取って接続")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 4)
            }
        }
    }

    private func generateQRCode(from string: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage else { return nil }
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cgImage = Self.ciContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }

    private var permissionsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: engine.hasScreenRecordingPermission ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(engine.hasScreenRecordingPermission ? .green : .orange)
                Text("画面収録権限")
                    .font(.caption)
                Spacer()
                if !engine.hasScreenRecordingPermission {
                    Button("設定を開く") {
                        engine.requestScreenRecordingPermission()
                        engine.openScreenRecordingSettings()
                    }
                    .controlSize(.small)
                }
            }

            HStack {
                Image(systemName: engine.hasAccessibilityPermission ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(engine.hasAccessibilityPermission ? .green : .orange)
                Text("アクセシビリティ権限")
                    .font(.caption)
                Spacer()
                if !engine.hasAccessibilityPermission {
                    Button("設定を開く") {
                        engine.openAccessibilitySettings()
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private var telemetrySection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("配信ステータス")
                .font(.caption.bold())
                .foregroundStyle(.secondary)
            HStack {
                Text("\(engine.captureWidth)×\(engine.captureHeight)")
                Spacer()
                Text(String(format: "%.1f fps", engine.encodedFps))
                Spacer()
                Text(String(format: "%.1f Mbps", Double(engine.currentBitrateBps) / 1_000_000.0))
            }
            .font(.system(.caption, design: .monospaced))
            HStack {
                Text(engine.activeCodec.displayName)
                Spacer()
                Text(engine.virtualDisplayActive ? "仮想ディスプレイ" : "物理ディスプレイ")
                Spacer()
                Text(engine.audioActive ? "音声ON" : "音声OFF")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            if !engine.virtualDisplayActive && engine.availableDisplays.count > 1 {
                Picker("ディスプレイ", selection: Binding(
                    get: { engine.activeDisplayID },
                    set: { engine.switchDisplay(to: $0) }
                )) {
                    ForEach(engine.availableDisplays) { disp in
                        Text("\(disp.name) (\(disp.width)×\(disp.height))").tag(disp.id)
                    }
                }
                .font(.caption)
                .controlSize(.small)
            }
        }
    }

    private var footerActions: some View {
        HStack {
            if engine.connectedClientName != nil {
                Button("切断") {
                    engine.disconnectClient()
                }
                .controlSize(.small)
            } else {
                Button(engine.isListening ? "待機停止" : "待機開始") {
                    if engine.isListening {
                        engine.stopListening()
                    } else {
                        engine.startListening()
                    }
                }
                .controlSize(.small)
            }
            Spacer()
            Button("権限再確認") {
                engine.refreshPermissions()
                engine.refreshTailscaleIP()
            }
            .controlSize(.small)
            Button("終了") {
                engine.stopListening()
                NSApplication.shared.terminate(nil)
            }
            .controlSize(.small)
        }
    }
}
