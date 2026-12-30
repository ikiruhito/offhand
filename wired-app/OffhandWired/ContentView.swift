// SPDX-License-Identifier: GPL-3.0
import SwiftUI
import UIKit
import Foundation

struct ContentView: View {
    @ObservedObject var wired: WiredServer
    @ObservedObject var relay: RelayClient
    @ObservedObject private var backgroundAudio = BackgroundAudio.shared

    @AppStorage("relayHost") private var relayHost = ""
    @AppStorage("relayPort") private var relayPort = "47823"

    @Environment(\.scenePhase) private var scenePhase
    @State private var screenshot: UIImage?
    @State private var screenshotStatus = "尚未收到截图"
    @State private var lastActionStatus = ""
    @State private var didConfigureFrameHandler = false
    @State private var didAutoConnectRelay = false

    init(wired: WiredServer, relay: RelayClient) {
        _wired = ObservedObject(wrappedValue: wired)
        _relay = ObservedObject(wrappedValue: relay)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("状态") {
                    Text("电脑连接状态：\(wiredStatusText)")
                        .fixedSize(horizontal: false, vertical: true)

                    Text("中转状态：\(relay.status)")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(
                        backgroundAudio.isRunning
                            ? "后台保活：运行中"
                            : "后台保活：未运行"
                    )
                }

                Section("服务器连接") {
                    TextField("服务器 host", text: $relayHost)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .keyboardType(.URL)

                    TextField("服务器端口", text: $relayPort)
                        .keyboardType(.numberPad)

                    HStack {
                        Button("连接") {
                            // 手动操作后不再因后续页面回调重复触发自动连接。
                            didAutoConnectRelay = true
                            relay.connect(
                                host: relayHost,
                                port: relayPort,
                                wired: wired
                            )
                        }

                        Spacer()

                        Button("断开") {
                            relay.disconnect()
                        }
                    }
                }

                Section("截图") {
                    Button("截图（宽 1280，质量 80）") {
                        send(0x08, payload: screenshotPayload())
                    }

                    Text(screenshotStatus)
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    if let screenshot = screenshot {
                        Image(uiImage: screenshot)
                            .resizable()
                            .scaledToFit()
                            .frame(maxHeight: 360)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }

                Section {
                    Button("停止") {
                        send(0x06)
                    }
                    .frame(maxWidth: .infinity)
                    .buttonStyle(.borderedProminent)
                    .tint(.red)

                    if !lastActionStatus.isEmpty {
                        Text(lastActionStatus)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .navigationTitle("Offhand 有线版")
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            configureFrameHandlerIfNeeded()
            backgroundAudio.refreshStatus()
            autoConnectRelayIfNeeded()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                backgroundAudio.refreshStatus()
            }
        }
    }

    private var wiredStatusText: String {
        switch wired.status {
        case .stopped:
            return "已停止"

        case .listening(let port):
            return "监听中 · 端口 \(port)，等待电脑接收端连接"

        case .connected:
            return "已连接电脑"

        case .failed(let reason):
            return "失败原因：\(reason)"
        }
    }

    private func autoConnectRelayIfNeeded() {
        guard !didAutoConnectRelay else { return }
        didAutoConnectRelay = true

        let cleanHost = relayHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else { return }

        relay.connect(
            host: cleanHost,
            port: relayPort,
            wired: wired
        )
    }

    private func screenshotPayload() -> Data {
        var width = UInt16(1280).bigEndian
        var payload = Data(capacity: 3)
        withUnsafeBytes(of: &width) { buffer in
            payload.append(contentsOf: buffer)
        }
        payload.append(UInt8(80))
        return payload
    }

    private func configureFrameHandlerIfNeeded() {
        guard !didConfigureFrameHandler else { return }
        didConfigureFrameHandler = true

        let screenshotBinding = $screenshot
        let screenshotStatusBinding = $screenshotStatus

        wired.onFrame = { frame in
            DispatchQueue.main.async {
                switch frame.opcode {
                case 0x88:
                    if let image = UIImage(data: frame.payload) {
                        screenshotBinding.wrappedValue = image
                        screenshotStatusBinding.wrappedValue =
                            "已收到截图，JPEG 数据 \(frame.payload.count) 字节"
                    } else {
                        screenshotStatusBinding.wrappedValue =
                            "收到 0x88，但 JPEG 解码失败"
                    }

                default:
                    break
                }
            }
        }
    }

    private func send(_ opcode: UInt8, payload: Data = Data()) {
        lastActionStatus = ""
        let statusBinding = $lastActionStatus

        wired.send(opcode: opcode, payload: payload) { error in
            guard let error = error else { return }
            DispatchQueue.main.async {
                statusBinding.wrappedValue =
                    "发送失败：\(error.localizedDescription)"
            }
        }
    }
}
