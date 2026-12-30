// SPDX-License-Identifier: GPL-3.0
import SwiftUI
import UIKit
import Foundation

struct ContentView: View {
    @ObservedObject var wired: WiredServer
    @ObservedObject var relay: RelayClient

    @AppStorage("relayHost") private var relayHost = ""
    @AppStorage("relayPort") private var relayPort = "47821"

    @State private var textToSend = ""
    @State private var pingStatus = "尚未 ping"
    @State private var pongCount = 0
    @State private var screenshot: UIImage?
    @State private var screenshotStatus = "尚未收到截图"
    @State private var lastActionStatus = ""
    @State private var didConfigureFrameHandler = false

    init(wired: WiredServer, relay: RelayClient) {
        _wired = ObservedObject(wrappedValue: wired)
        _relay = ObservedObject(wrappedValue: relay)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    serverStatusView

                    Divider()

                    testPanel

                    Divider()

                    relayPanel
                }
                .padding()
            }
            .navigationTitle("Offhand 有线版")
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            configureFrameHandlerIfNeeded()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    @ViewBuilder
    private var serverStatusView: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch wired.status {
            case .stopped:
                Text("已停止")
                    .font(.title.bold())

            case .listening(let port):
                Text("监听中 · 端口 \(port)")
                    .font(.title.bold())
                    .foregroundStyle(.blue)
                Text("等待电脑接收端连接")
                    .foregroundStyle(.secondary)

            case .connected:
                Text("已连接电脑")
                    .font(.title.bold())
                    .foregroundStyle(.green)

            case .failed(let reason):
                Text("失败原因：\(reason)")
                    .font(.title.bold())
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var testPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("测试面板")
                .font(.title2.bold())

            TextField("输入要发送的文本", text: $textToSend)
                .textFieldStyle(.roundedBorder)

            HStack {
                Button("发送文本") {
                    send(0x01, payload: Data(textToSend.utf8))
                }
                .buttonStyle(.borderedProminent)
                .disabled(textToSend.isEmpty)

                Button("回车") {
                    send(0x02, payload: Data([0x00, 0x0D]))
                }
                .buttonStyle(.bordered)
            }

            Text("鼠标移动")
                .font(.headline)

            LazyVGrid(
                columns: [
                    GridItem(.flexible()),
                    GridItem(.flexible())
                ],
                spacing: 10
            ) {
                Button("上移 50") {
                    send(0x03, payload: movePayload(dx: 0, dy: -50))
                }
                .buttonStyle(.bordered)

                Button("下移 50") {
                    send(0x03, payload: movePayload(dx: 0, dy: 50))
                }
                .buttonStyle(.bordered)

                Button("左移 50") {
                    send(0x03, payload: movePayload(dx: -50, dy: 0))
                }
                .buttonStyle(.bordered)

                Button("右移 50") {
                    send(0x03, payload: movePayload(dx: 50, dy: 0))
                }
                .buttonStyle(.bordered)
            }

            HStack {
                Button("左键点击") {
                    leftClick()
                }
                .buttonStyle(.bordered)

                Button("滚轮上 +120") {
                    send(0x05, payload: wheelPayload(120))
                }
                .buttonStyle(.bordered)
            }

            HStack {
                Button("滚轮下 -120") {
                    send(0x05, payload: wheelPayload(-120))
                }
                .buttonStyle(.bordered)

                Button("Ping（0x07）") {
                    pingStatus = "已发送 ping，等待 pong…"
                    send(0x07)
                }
                .buttonStyle(.bordered)
            }

            Text(pingStatus)
                .foregroundStyle(.secondary)

            Button("截图（宽 1280，质量 80）") {
                var width = UInt16(1280).bigEndian
                var payload = Data(capacity: 3)
                withUnsafeBytes(of: &width) { buffer in
                    payload.append(contentsOf: buffer)
                }
                payload.append(UInt8(80))
                send(0x08, payload: payload)
            }
            .buttonStyle(.bordered)

            Text(screenshotStatus)
                .font(.footnote)
                .foregroundStyle(.secondary)

            if let screenshot = screenshot {
                Image(uiImage: screenshot)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 360)
                    .background(Color.black.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }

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
            }
        }
    }

    @ViewBuilder
    private var relayPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("服务器中转")
                .font(.title2.bold())

            TextField("服务器 host", text: $relayHost)
                .textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .keyboardType(.URL)

            TextField("服务器端口", text: $relayPort)
                .textFieldStyle(.roundedBorder)
                .keyboardType(.numberPad)

            HStack {
                Button("连接") {
                    relay.connect(host: relayHost, port: relayPort, wired: wired)
                }
                .buttonStyle(.borderedProminent)

                Button("断开") {
                    relay.disconnect()
                }
                .buttonStyle(.bordered)
            }

            Text("中转状态：\(relay.status)")
                .font(.body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func configureFrameHandlerIfNeeded() {
        guard !didConfigureFrameHandler else { return }
        didConfigureFrameHandler = true

        let pongCountBinding = $pongCount
        let pingStatusBinding = $pingStatus
        let screenshotBinding = $screenshot
        let screenshotStatusBinding = $screenshotStatus

        wired.onFrame = { frame in
            DispatchQueue.main.async {
                switch frame.opcode {
                case 0x87:
                    pongCountBinding.wrappedValue += 1
                    pingStatusBinding.wrappedValue =
                        "pong 已到达（累计 \(pongCountBinding.wrappedValue) 次）"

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
        let lastActionBinding = $lastActionStatus
        lastActionBinding.wrappedValue = ""

        wired.send(opcode: opcode, payload: payload) { error in
            guard let error = error else { return }
            DispatchQueue.main.async {
                lastActionBinding.wrappedValue = "发送失败：\(error.localizedDescription)"
            }
        }
    }

    private func leftClick() {
        send(0x04, payload: Data([1]))
        let server = wired
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            server.send(opcode: 0x04, payload: Data([0]), completion: nil)
        }
    }

    private func movePayload(dx: Int16, dy: Int16) -> Data {
        var dxBigEndian = dx.bigEndian
        var dyBigEndian = dy.bigEndian
        var data = Data(capacity: 4)

        withUnsafeBytes(of: &dxBigEndian) { buffer in
            data.append(contentsOf: buffer)
        }
        withUnsafeBytes(of: &dyBigEndian) { buffer in
            data.append(contentsOf: buffer)
        }
        return data
    }

    private func wheelPayload(_ delta: Int16) -> Data {
        var deltaBigEndian = delta.bigEndian
        var data = Data(capacity: 2)
        withUnsafeBytes(of: &deltaBigEndian) { buffer in
            data.append(contentsOf: buffer)
        }
        return data
    }
}
