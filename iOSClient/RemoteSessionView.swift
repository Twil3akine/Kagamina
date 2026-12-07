import SwiftUI
import KagaminaCore

struct RemoteSessionView: View {
    @Bindable var client: RemoteClientEngine
    let hostName: String

    @AppStorage("Kagamina.TouchMode") private var touchMode: TouchInteractionMode = .trackpad
    @AppStorage("Kagamina.CursorSensitivity") private var cursorSensitivity: Double = 1.65
    @AppStorage("Kagamina.Sharpness") private var sharpness: Double = 0.45
    @AppStorage("Kagamina.EdgeSwipeSpaceSwitch") private var edgeSwipeSpaceSwitch: Bool = true
    @State private var resetZoomTrigger: Int = 0
    @State private var isDragLocked: Bool = false

    @State private var showToolbar: Bool = false
    @AppStorage("Kagamina.ShowHUD") private var showHUD: Bool = true
    @State private var showJapaneseComposer: Bool = false
    @State private var showSettingsSheet: Bool = false
    @State private var isLandscapeLocked: Bool = false

    @State private var composeText: String = ""
    @AppStorage("Kagamina.SendEnterWithText") private var sendEnterWithText: Bool = false
    @FocusState private var composerFocused: Bool

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            MetalVideoView(
                client: client,
                touchMode: touchMode,
                cursorSensitivity: cursorSensitivity,
                sharpness: client.selectedPreset == .powerSaver ? 0.0 : sharpness,
                edgeSwipeSpaceSwitch: edgeSwipeSpaceSwitch,
                resetZoomTrigger: resetZoomTrigger,
                isDragLocked: $isDragLocked,
                onInteraction: {
                    if showToolbar {
                        withAnimation(.spring(duration: 0.2)) {
                            showToolbar = false
                        }
                    }
                }
            )
            .ignoresSafeArea()

            // Top overlay: telemetry HUD + drag-lock indicator + right-side vertical menu drawer
            VStack(spacing: 0) {
                HStack(alignment: .top, spacing: 8) {
                    if showHUD {
                        telemetryPill
                    }
                    if client.isReconnecting {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.white)
                            Text("再接続中 (\(client.reconnectAttempt)/5)...")
                        }
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.orange.opacity(0.85), in: Capsule())
                        .transition(.scale.combined(with: .opacity))
                    }
                    if isDragLocked {
                        Button {
                            isDragLocked = false
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "hand.pinch.fill")
                                Text("ドラッグ固定中・タップで解除")
                            }
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.blue.opacity(0.85), in: Capsule())
                        }
                        .transition(.scale.combined(with: .opacity))
                    }
                    Spacer()

                    VStack(alignment: .trailing, spacing: 8) {
                        Button {
                            withAnimation(.spring(duration: 0.25)) {
                                showToolbar.toggle()
                            }
                        } label: {
                            Image(systemName: showToolbar ? "chevron.up.circle.fill" : "slider.horizontal.3")
                                .font(.title3)
                                .foregroundStyle(.white)
                                .padding(8)
                                .background(.ultraThinMaterial, in: Circle())
                        }

                        if showToolbar && !showJapaneseComposer {
                            macControlDock
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)

                Spacer()

                if showJapaneseComposer {
                    japaneseInputBar
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .defersSystemGestures(on: [.bottom, .leading, .trailing])
        .onDisappear {
            isLandscapeLocked = false
            OrientationManager.shared.unlockAll()
        }
        .sheet(isPresented: $showSettingsSheet) {
            sessionSettingsSheet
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
                Text(String(format: "%.1fMbps", Double(st.currentBitrateBps) / 1_000_000.0))
            }
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
    }

    private var macControlDock: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(spacing: 6) {
                actionChip(
                    isLandscapeLocked ? "縦画面に戻す" : "横画面にする",
                    icon: isLandscapeLocked ? "iphone" : "iphone.landscape",
                    tint: isLandscapeLocked ? .indigo : .clear
                ) {
                    isLandscapeLocked.toggle()
                    OrientationManager.shared.setLandscape(isLandscapeLocked)
                }

                actionChip("日本語入力", icon: "character.textbox.ja", tint: .blue) {
                    withAnimation(.easeOut(duration: 0.2)) {
                        showJapaneseComposer = true
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                        composerFocused = true
                    }
                }

                actionChip(isDragLocked ? "ドラッグ解除" : "ドラッグ固定", icon: "hand.pinch", tint: isDragLocked ? .blue : .clear) {
                    isDragLocked.toggle()
                }
                actionChip("◀︎ Space", icon: nil) { client.sendInput(.systemAction(.spaceLeft)) }
                actionChip("Space ▶︎", icon: nil) { client.sendInput(.systemAction(.spaceRight)) }
                actionChip("Mission", icon: "rectangle.3.group") { client.sendInput(.systemAction(.missionControl)) }
                actionChip("⌘Space", icon: "magnifyingglass") { client.sendInput(.systemAction(.spotlight)) }
                actionChip("⌘Tab", icon: "square.on.square") { client.sendInput(.systemAction(.appSwitcher)) }
                actionChip("Esc", icon: nil) { client.sendInput(.systemAction(.escape)) }
                actionChip("Tab", icon: nil) { client.sendInput(.systemAction(.tab)) }
                actionChip("Return", icon: "return") { client.sendInput(.systemAction(.enter)) }
                actionChip("⌫", icon: nil) { client.sendInput(.systemAction(.backspace)) }
                actionChip("Ctrl+C", icon: nil) { client.sendInput(.systemAction(.ctrlC)) }
                actionChip("⌘C", icon: nil) { client.sendInput(.systemAction(.copy)) }
                actionChip("⌘V", icon: nil) { client.sendInput(.systemAction(.paste)) }
                actionChip("⌘Z", icon: nil) { client.sendInput(.systemAction(.undo)) }
                actionChip("←", icon: nil) { client.sendInput(.systemAction(.arrowLeft)) }
                actionChip("↓", icon: nil) { client.sendInput(.systemAction(.arrowDown)) }
                actionChip("↑", icon: nil) { client.sendInput(.systemAction(.arrowUp)) }
                actionChip("→", icon: nil) { client.sendInput(.systemAction(.arrowRight)) }
                actionChip("クリップ送信", icon: "doc.on.clipboard") { client.pushClipboardToMac() }
                actionChip("ズーム解除", icon: "arrow.up.left.and.arrow.down.right") { resetZoomTrigger += 1 }
                actionChip("設定", icon: "gearshape") { showSettingsSheet = true }
                actionChip("切断", icon: "xmark.circle", tint: .red) { client.disconnect() }
            }
            .padding(8)
        }
        .frame(width: 144)
        .frame(maxHeight: isLandscapeLocked ? 240 : 420)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func actionChip(_ title: String, icon: String?, tint: Color = .clear, action: @escaping () -> Void) -> some View {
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
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                tint == .clear ? Color.white.opacity(0.16) : tint.opacity(0.75),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
        }
    }

    private var japaneseInputBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                TextField("日本語・英数字をそのまま入力して送信...", text: $composeText, axis: .vertical)
                    .lineLimit(1...3)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                    .foregroundStyle(.white)
                    .focused($composerFocused)
                    .submitLabel(.send)
                    .onSubmit {
                        commitComposedText()
                    }

                Button {
                    commitComposedText()
                } label: {
                    Text("送信")
                        .font(.subheadline.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Color.blue, in: RoundedRectangle(cornerRadius: 10))
                }

                Button {
                    composerFocused = false
                    withAnimation(.easeOut(duration: 0.2)) {
                        showJapaneseComposer = false
                    }
                } label: {
                    Image(systemName: "xmark")
                        .foregroundStyle(.white)
                        .padding(9)
                        .background(Color.white.opacity(0.16), in: Circle())
                }
            }

            HStack {
                Toggle("送信後に Return を押す", isOn: $sendEnterWithText)
                    .font(.caption)
                    .foregroundStyle(.white)
                    .tint(.blue)
                Spacer()
                Button("⌫ 削除") { client.sendInput(.systemAction(.backspace)) }
                    .font(.caption)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.16), in: Capsule())
                Button("↵ Return") { client.sendInput(.systemAction(.enter)) }
                    .font(.caption)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.16), in: Capsule())
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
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

    private var sessionSettingsSheet: some View {
        NavigationStack {
            Form {
                Section("操作") {
                    Picker("タッチモード", selection: $touchMode) {
                        ForEach(TouchInteractionMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }

                    VStack(alignment: .leading) {
                        Text(String(format: "カーソル感度: %.2fx", cursorSensitivity))
                        Slider(value: $cursorSensitivity, in: 0.7...3.0, step: 0.05)
                    }

                    Toggle("画面端スワイプでスペース切替", isOn: $edgeSwipeSpaceSwitch)
                    Toggle("ステータス HUD を表示", isOn: $showHUD)
                }

                Section("映像表示（iOS 側リアルタイム処理）") {
                    VStack(alignment: .leading) {
                        Text(String(format: "文字シャープニング (CAS): %d%%", Int((sharpness * 100).rounded())))
                        Slider(value: $sharpness, in: 0.0...1.0, step: 0.05)
                    }
                }

                Section("配信品質（リアルタイム変更）") {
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

                    Button("この設定を適用") {
                        client.sendCurrentStreamConfig()
                        showSettingsSheet = false
                    }
                    .bold()
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("閉じる") { showSettingsSheet = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
