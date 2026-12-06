import SwiftUI
import KagaminaCore

struct MacConnectView: View {
    @Bindable var client: RemoteClientEngine

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    header

                if !client.discoveredHosts.isEmpty {
                    groupBoxSection("近くの Mac (Bonjour 自動検出)") {
                        VStack(spacing: 8) {
                            ForEach(client.discoveredHosts) { host in
                                HStack {
                                    Image(systemName: "desktopcomputer")
                                        .foregroundStyle(.blue)
                                    Text(host.name)
                                        .fontWeight(.medium)
                                    Spacer()
                                    Button("接続") {
                                        client.connect(to: host)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                    .disabled(isConnecting)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                }

                if !client.savedProfiles.isEmpty {
                    groupBoxSection("最近の接続先") {
                        VStack(spacing: 8) {
                            ForEach(Array(client.savedProfiles.enumerated()), id: \.element.id) { index, profile in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(profile.name)
                                            .fontWeight(.medium)
                                        Text("\(profile.hostAddress):\(profile.port)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button("接続") {
                                        client.connect(to: profile)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(isConnecting)

                                    Button(role: .destructive) {
                                        client.deleteSavedProfiles(at: IndexSet(integer: index))
                                    } label: {
                                        Image(systemName: "trash")
                                    }
                                    .buttonStyle(.borderless)
                                    .help("履歴から削除")
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                }

                groupBoxSection("接続先 Mac (Tailscale / LAN)") {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                        GridRow {
                            Text("IP アドレス")
                                .foregroundStyle(.secondary)
                                .frame(width: 90, alignment: .leading)
                            TextField("100.x.y.z", text: $client.hostAddress)
                                .textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            Text("ポート")
                                .foregroundStyle(.secondary)
                            TextField("48100", text: $client.portString)
                                .textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            Text("パスコード")
                                .foregroundStyle(.secondary)
                            TextField("ホスト側メニューバーの6桁", text: $client.passcode)
                                .textFieldStyle(.roundedBorder)
                        }
                    }
                }

                groupBoxSection("画質・配信設定") {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("プリセット", selection: $client.selectedPreset) {
                            ForEach(QualityPreset.allCases) { preset in
                                Text(preset.title).tag(preset)
                            }
                        }
                        Picker("コーデック", selection: $client.selectedCodec) {
                            ForEach(VideoCodecType.allCases) { codec in
                                Text(codec.displayName).tag(codec)
                            }
                        }
                        Toggle("動的ビットレート制御 (ABR)", isOn: $client.adaptiveBitrate)
                        Toggle("自動再接続", isOn: $client.autoReconnect)
                        Toggle("システム音声を転送", isOn: $client.enableAudio)
                        Toggle("仮想ディスプレイを自動生成", isOn: $client.useVirtualDisplay)
                    }
                }

                if case .failed(let message) = client.state {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                }

                Button {
                    if isConnecting {
                        client.disconnect()
                    } else {
                        client.connect()
                    }
                } label: {
                    HStack {
                        Spacer()
                        if isConnecting {
                            ProgressView()
                                .controlSize(.small)
                                .padding(.trailing, 6)
                            Text(client.state == .connecting ? "接続中...（クリックでキャンセル）" : "認証中...（クリックでキャンセル）")
                        } else {
                            Image(systemName: "bolt.horizontal.fill")
                            Text("Mac に接続")
                                .fontWeight(.semibold)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(isConnecting ? .secondary : .accentColor)
                .controlSize(.large)
                .keyboardShortcut(.return, modifiers: .command)
            }
            .padding(24)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .center)
            }
        }
        .onAppear {
            client.startBrowsing()
        }
        .onDisappear {
            client.stopBrowsing()
        }
    }

    private var isConnecting: Bool {
        client.state == .connecting || client.state == .authenticating
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "display.2")
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text("Kagamina Client")
                    .font(.title2.bold())
                Text("Mac to Mac 超低遅延リモートデスクトップ")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private func groupBoxSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.bold())
                .foregroundStyle(.secondary)
            content()
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }
}
