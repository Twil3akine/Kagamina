import SwiftUI
import AppKit
import KagaminaCore

struct MacSessionView: View {
    @Bindable var client: RemoteClientEngine
    let hostName: String

    @AppStorage("Kagamina.Sharpness") private var sharpness: Double = 0.45
    @AppStorage("Kagamina.ShowHUD") private var showHUD: Bool = true
    @AppStorage("Kagamina.SendEnterWithText") private var sendEnterWithText: Bool = false
    @State private var showControls: Bool = false
    @State private var showSettingsPopover: Bool = false
    @State private var showJapaneseComposer: Bool = false
    @State private var composeText: String = ""
    @State private var resetZoomTrigger: Int = 0
    @State private var inputInterceptor = MacSystemInputInterceptor()
    @FocusState private var composerFocused: Bool

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            MacMetalVideoView(
                client: client,
                sharpness: client.selectedPreset == .powerSaver ? 0.0 : sharpness,
                resetZoomTrigger: resetZoomTrigger,
                onInteraction: {
                    if showControls {
                        withAnimation(.spring(duration: 0.2)) {
                            showControls = false
                        }
                    }
                }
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

                if showJapaneseComposer {
                    japaneseInputBar
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .navigationTitle("Kagamina — \(hostName)")
        .onAppear {
            inputInterceptor.start(client: client)
        }
        .onDisappear {
            inputInterceptor.stop()
        }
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
                drawerButton("日本語入力バー", icon: "character.textbox.ja", tint: .blue) {
                    showControls = false
                    withAnimation(.easeOut(duration: 0.18)) {
                        showJapaneseComposer = true
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                        composerFocused = true
                    }
                }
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
        .frame(width: 164)
        .frame(maxHeight: 360)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var japaneseInputBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                TextField("日本語を入力して Return で送信...", text: $composeText)
                    .textFieldStyle(.roundedBorder)
                    .focused($composerFocused)
                    .onSubmit {
                        commitComposedText()
                    }

                Button("送信") {
                    commitComposedText()
                }
                .buttonStyle(.borderedProminent)

                Button {
                    withAnimation(.easeIn(duration: 0.15)) {
                        showJapaneseComposer = false
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            HStack {
                Toggle("送信後に Return を押す", isOn: $sendEnterWithText)
                    .font(.caption)
                Spacer()
                Button("↵ Return") { client.sendInput(.systemAction(.enter)) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(12)
        .frame(maxWidth: 540)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.horizontal, 16)
        .padding(.bottom, 14)
    }

    private func commitComposedText() {
        let text = composeText
        guard !text.isEmpty else {
            if sendEnterWithText {
                client.sendInput(.systemAction(.enter))
            }
            return
        }
        client.sendInput(.commitText(text: text, pressEnterAfter: sendEnterWithText))
        composeText = ""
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
            Toggle("フルスクリーン時に Space/⌘Tab をホストへ転送", isOn: $inputInterceptor.captureSystemShortcutsInFullScreen)
            Toggle("ウィンドウ選択中も常にシステム操作を転送", isOn: $inputInterceptor.captureSystemShortcutsAlwaysWhenFocused)

            if !inputInterceptor.hasAccessibilityPermission {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("Space切替の横取り防止にはアクセシビリティ権限が必要です")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("許可") {
                        inputInterceptor.requestAccessibilityPermission()
                        inputInterceptor.openAccessibilitySettings()
                    }
                    .controlSize(.small)
                }
            }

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
        .frame(width: 360)
    }
}
