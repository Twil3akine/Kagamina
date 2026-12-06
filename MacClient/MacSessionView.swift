import SwiftUI
import AppKit
import KagaminaCore

struct MacSessionView: View {
    @Bindable var client: RemoteClientEngine
    let hostName: String

    @AppStorage("Kagamina.Sharpness") private var sharpness: Double = 0.45
    @AppStorage("Kagamina.ShowHUD") private var showHUD: Bool = true
    @State private var showControls: Bool = false
    @State private var showSettingsPopover: Bool = false
    @State private var resetZoomTrigger: Int = 0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            MacMetalVideoView(
                client: client,
                sharpness: sharpness,
                resetZoomTrigger: resetZoomTrigger
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                HStack(alignment: .top, spacing: 8) {
                    if showHUD {
                        telemetryPill
                    }
                    if client.isReconnecting {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.mini)
                            Text("再接続中 (\(client.reconnectAttempt)/5)...")
                        }
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.orange.opacity(0.85), in: Capsule())
                    }
                    Spacer()

                    VStack(alignment: .trailing, spacing: 6) {
                        HStack(spacing: 6) {
                            Button {
                                showSettingsPopover.toggle()
                            } label: {
                                Image(systemName: "gearshape")
                                    .foregroundStyle(.white)
                                    .padding(7)
                                    .background(.ultraThinMaterial, in: Circle())
                            }
                            .buttonStyle(.plain)
                            .popover(isPresented: $showSettingsPopover, arrowEdge: .bottom) {
                                settingsPopover
                            }
                            .help("配信・画質設定")

                            Button {
                                withAnimation(.spring(duration: 0.2)) {
                                    showControls.toggle()
                                }
                            } label: {
                                Image(systemName: showControls ? "chevron.up.circle.fill" : "slider.horizontal.3")
                                    .foregroundStyle(.white)
                                    .padding(7)
                                    .background(.ultraThinMaterial, in: Circle())
                            }
                            .buttonStyle(.plain)
                            .help("ショートカットメニュー")
                        }

                        if showControls {
                            quickActionDrawer
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)

                Spacer()
            }
        }
        .navigationTitle("Kagamina — \(hostName)")
    }

    private var telemetryPill: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(client.rttMs < 50 ? Color.green : (client.rttMs < 120 ? Color.orange : Color.red))
                .frame(width: 7, height: 7)
            Text(hostName)
                .fontWeight(.semibold)
            Text("\(client.rttMs)ms")
            Text(String(format: "%.0ffps", client.decodedFps))
            if let st = client.hostStatus {
                Text("\(st.captureWidth)×\(st.captureHeight)")
                Text(String(format: "%.1fMbps", Double(st.currentBitrateBps) / 1_000_000.0))
            }
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
    }

    private var quickActionDrawer: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(spacing: 6) {
                drawerButton("◀︎ Space", icon: nil) { client.sendInput(.systemAction(.spaceLeft)) }
                drawerButton("Space ▶︎", icon: nil) { client.sendInput(.systemAction(.spaceRight)) }
                drawerButton("Mission Control", icon: "rectangle.3.group") { client.sendInput(.systemAction(.missionControl)) }
                drawerButton("⌘Space", icon: "magnifyingglass") { client.sendInput(.systemAction(.spotlight)) }
                drawerButton("⌘Tab", icon: "square.on.square") { client.sendInput(.systemAction(.appSwitcher)) }
                drawerButton("クリップ送信", icon: "doc.on.clipboard") { client.pushClipboardToMac() }
                drawerButton("ズーム解除", icon: "arrow.up.left.and.arrow.down.right") { resetZoomTrigger += 1 }
                drawerButton("フルスクリーン", icon: "arrow.up.left.and.arrow.down.right.and.arrow.up.right.and.arrow.down.left") {
                    NSApp.keyWindow?.toggleFullScreen(nil)
                }
                drawerButton("切断", icon: "xmark.circle", tint: .red) { client.disconnect() }
            }
            .padding(8)
        }
        .frame(width: 156)
        .frame(maxHeight: 340)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func drawerButton(_ title: String, icon: String?, tint: Color = .clear, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let icon {
                    Image(systemName: icon)
                        .font(.caption)
                        .frame(width: 14)
                }
                Text(title)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                tint == .clear ? Color.white.opacity(0.16) : tint.opacity(0.78),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
        }
        .buttonStyle(.plain)
    }

    private var settingsPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("ステータス HUD を表示", isOn: $showHUD)

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                Text(String(format: "文字シャープニング (CAS): %d%%", Int((sharpness * 100).rounded())))
                    .font(.caption)
                Slider(value: $sharpness, in: 0.0...1.0, step: 0.05)
            }

            Divider()

            Picker("プリセット", selection: $client.selectedPreset) {
                ForEach(QualityPreset.allCases) { preset in
                    Text(preset.title).tag(preset)
                }
            }
            Toggle("動的ビットレート制御 (ABR)", isOn: $client.adaptiveBitrate)
            Toggle("音声転送", isOn: $client.enableAudio)
            Toggle("仮想ディスプレイ", isOn: $client.useVirtualDisplay)

            if !client.useVirtualDisplay && client.availableDisplays.count > 1 {
                Picker("ディスプレイ", selection: Binding(
                    get: { client.selectedDisplayID ?? client.availableDisplays.first?.id ?? 0 },
                    set: { client.selectedDisplayID = $0 }
                )) {
                    ForEach(client.availableDisplays) { disp in
                        Text("\(disp.name) (\(disp.width)×\(disp.height))").tag(disp.id)
                    }
                }
            }

            HStack {
                Spacer()
                Button("この設定を適用") {
                    client.sendCurrentStreamConfig()
                    showSettingsPopover = false
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
        .frame(width: 320)
    }
}
