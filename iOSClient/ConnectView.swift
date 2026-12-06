import SwiftUI
import KagaminaCore

struct ConnectView: View {
    @Bindable var client: RemoteClientEngine
    @State private var showQRScanner = false

    var body: some View {
        NavigationStack {
            Form {
                if !client.discoveredHosts.isEmpty {
                    Section("近くの Mac (Bonjour 自動検出)") {
                        ForEach(client.discoveredHosts) { host in
                            Button {
                                client.connect(to: host)
                            } label: {
                                HStack {
                                    Image(systemName: "desktopcomputer")
                                        .foregroundStyle(.blue)
                                    Text(host.name)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text("タップして接続")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .disabled(client.state == .connecting || client.state == .authenticating)
                        }
                    }
                }

                if !client.savedProfiles.isEmpty {
                    Section("最近の接続先") {
                        ForEach(client.savedProfiles) { profile in
                            Button {
                                client.connect(to: profile)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(profile.name)
                                            .foregroundStyle(.primary)
                                            .fontWeight(.medium)
                                        Text("\(profile.hostAddress):\(profile.port)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "arrow.right.circle.fill")
                                        .foregroundStyle(.blue)
                                }
                            }
                            .disabled(client.state == .connecting || client.state == .authenticating)
                        }
                        .onDelete { offsets in
                            client.deleteSavedProfiles(at: offsets)
                        }
                    }
                }

                Section("接続先 Mac (Tailscale / LAN)") {
                    HStack {
                        Text("IP アドレス")
                        Spacer()
                        TextField("100.x.y.z", text: $client.hostAddress)
                            .keyboardType(.numbersAndPunctuation)
                            .multilineTextAlignment(.trailing)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }

                    HStack {
                        Text("ポート")
                        Spacer()
                        TextField("48100", text: $client.portString)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                    }

                    HStack {
                        Text("パスコード")
                        Spacer()
                        TextField("Mac 側メニューバーの6桁", text: $client.passcode)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                    }
                }

                Section("画質・配信設定") {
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
                    Toggle("自動再接続（バックグラウンド復帰対応）", isOn: $client.autoReconnect)
                    Toggle("システム音声を転送", isOn: $client.enableAudio)
                    Toggle("仮想ディスプレイを自動生成", isOn: $client.useVirtualDisplay)
                }

                Section {
                    Button {
                        client.connect()
                    } label: {
                        HStack {
                            Spacer()
                            if client.state == .connecting || client.state == .authenticating {
                                ProgressView()
                                    .padding(.trailing, 8)
                                Text(client.state == .connecting ? "接続中..." : "認証中...")
                            } else {
                                Image(systemName: "bolt.horizontal.fill")
                                Text("Mac に接続")
                                    .bold()
                            }
                            Spacer()
                        }
                        .padding(.vertical, 4)
                    }
                    .disabled(client.state == .connecting || client.state == .authenticating)
                }

                if case .failed(let message) = client.state {
                    Section("エラー") {
                        Text(message)
                            .foregroundStyle(.red)
                            .font(.footnote)
                    }
                }

                Section("ジェスチャー早見表") {
                    LabeledContent("1本指ドラッグ / タップ", value: "カーソル移動 / 左クリック")
                    LabeledContent("長押し＋ドラッグ", value: "ウィンドウ移動・範囲選択")
                    LabeledContent("2本指タップ / ドラッグ", value: "右クリック / スクロール")
                    LabeledContent("ピンチイン・アウト", value: "画面ズーム (最大4.5倍)")
                    LabeledContent("3本指左右スワイプ", value: "デスクトップ(Space)切替")
                    LabeledContent("3本指上スワイプ", value: "Mission Control")
                }
                .font(.footnote)
            }
            .navigationTitle("Kagamina")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showQRScanner = true
                    } label: {
                        Label("QR 読取", systemImage: "qrcode.viewfinder")
                    }
                }
            }
            .sheet(isPresented: $showQRScanner) {
                QRScannerSheet { url in
                    client.applyPairingURL(url)
                }
            }
            .onAppear {
                client.startBrowsing()
            }
            .onDisappear {
                client.stopBrowsing()
            }
        }
    }
}
