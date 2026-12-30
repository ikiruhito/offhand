// SPDX-License-Identifier: GPL-3.0
import Combine
import Foundation
import Network

final class RelayClient: ObservableObject {
    @Published var status: String = "未连接"

    private let queue = DispatchQueue(label: "offhand.wired.relay")
    private var connection: NWConnection?
    private var isReady = false
    private var receiveStarted = false
    private var receiveBuffer = Data()

    private weak var wired: WiredServer?
    private var previousOnFrame: ((WiredFrame) -> Void)?
    private var callbackInstalled = false
    private var callbackToken = UUID()

    private var wantConnected = false
    private var lastHost: String?
    private var lastPort: UInt16?
    private var reconnectWired: WiredServer?
    private var reconnectWorkItem: DispatchWorkItem?
    private var reconnectToken = UUID()
    private var reconnectAttempt = 0
    private let reconnectDelays: [TimeInterval] = [2, 4, 8, 16, 30]

    private let maximumFrameLength: UInt32 = 32 * 1024 * 1024

    func connect(host: String, port: String, wired: WiredServer) {
        let cleanPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let portNumber = UInt16(cleanPort), portNumber > 0 else {
            publishStatus("端口无效")
            return
        }
        connect(host: host, port: portNumber, wired: wired)
    }

    func connect(host: String, port: UInt16, wired: WiredServer) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.cancelScheduledReconnectOnQueue()
            self.reconnectAttempt = 0
            self.wantConnected = false
            self.connectOnQueue(
                host: host,
                port: port,
                wired: wired,
                reconnecting: false
            )
        }
    }

    func disconnect() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.wantConnected = false
            self.cancelScheduledReconnectOnQueue()
            self.reconnectAttempt = 0
            self.cleanupOnQueue()
            self.publishStatus("已断开")
        }
    }

    private func connectOnQueue(
        host: String,
        port: UInt16,
        wired: WiredServer,
        reconnecting: Bool
    ) {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else {
            if !reconnecting {
                wantConnected = false
            }
            publishStatus("host 不能为空")
            return
        }
        guard port > 0, let endpointPort = NWEndpoint.Port(rawValue: port) else {
            if !reconnecting {
                wantConnected = false
            }
            publishStatus("端口无效")
            return
        }

        wantConnected = true
        lastHost = cleanHost
        lastPort = port
        reconnectWired = wired

        if connection != nil || callbackInstalled {
            cleanupOnQueue()
        }

        receiveBuffer.removeAll(keepingCapacity: false)
        installFrameHandlerOnQueue(wired: wired)

        let newConnection = NWConnection(
            host: NWEndpoint.Host(cleanHost),
            port: endpointPort,
            using: .tcp
        )
        connection = newConnection
        isReady = false
        receiveStarted = false

        newConnection.stateUpdateHandler = { [weak self, weak newConnection] state in
            guard let self = self,
                  let connection = newConnection,
                  self.connection === connection else {
                return
            }

            switch state {
            case .setup, .preparing:
                self.isReady = false
                self.publishStatus(
                    reconnecting ? "重连中：正在连接…" : "正在连接…"
                )

            case .waiting(let error):
                self.isReady = false
                if reconnecting {
                    self.publishStatus(
                        "重连中：等待网络：\(error.localizedDescription)"
                    )
                } else {
                    self.publishStatus(
                        "等待网络：\(error.localizedDescription)"
                    )
                }

            case .ready:
                self.isReady = true
                self.cancelScheduledReconnectOnQueue()
                self.reconnectAttempt = 0
                self.publishStatus("已连接服务器")
                if !self.receiveStarted {
                    guard let wired = self.wired else {
                        self.cleanupOnQueue()
                        self.publishStatus("电脑服务不可用，已断开中转")
                        return
                    }
                    self.receiveStarted = true
                    self.receiveNextOnQueue(on: connection, wired: wired)
                }

            case .failed(let error):
                let reason = "连接失败：\(error.localizedDescription)"
                self.cleanupOnQueue()
                self.handleDisconnectOnQueue(reason: reason)

            case .cancelled:
                self.cleanupOnQueue()
                self.handleDisconnectOnQueue(reason: "已断开")

            @unknown default:
                break
            }
        }

        publishStatus(reconnecting ? "重连中：正在连接…" : "正在连接…")
        newConnection.start(queue: queue)
    }

    private func receiveNextOnQueue(on connection: NWConnection, wired: WiredServer) {
        connection.receive(
            minimumIncompleteLength: 1,
            maximumLength: 1024 * 1024
        ) { [weak self, weak connection] content, _, isComplete, error in
            guard let self = self,
                  let connection = connection,
                  self.connection === connection else {
                return
            }

            if let content = content, !content.isEmpty {
                self.receiveBuffer.append(content)
            }

            if !self.parseIncomingBufferOnQueue(wired: wired) {
                return
            }

            if let error = error {
                let reason = "服务器连接中断：\(error.localizedDescription)"
                self.cleanupOnQueue()
                self.handleDisconnectOnQueue(reason: reason)
                return
            }

            if isComplete {
                self.cleanupOnQueue()
                self.handleDisconnectOnQueue(reason: "服务器已断开")
                return
            }

            self.receiveNextOnQueue(on: connection, wired: wired)
        }
    }

    private func parseIncomingBufferOnQueue(wired: WiredServer) -> Bool {
        while true {
            guard receiveBuffer.count >= 4 else { return true }

            var length: UInt32 = 0
            for byte in receiveBuffer.prefix(4) {
                length = (length << 8) | UInt32(byte)
            }

            guard length >= 1, length <= maximumFrameLength else {
                cleanupOnQueue()
                publishStatus("中转帧长度无效，已断开")
                return false
            }

            let totalLength = 4 + Int(length)
            guard receiveBuffer.count >= totalLength else { return true }

            let frameBytes = Array(receiveBuffer.prefix(totalLength))
            receiveBuffer.removeFirst(totalLength)

            let opcode = frameBytes[4]
            let payload = Data(frameBytes.dropFirst(5))
            wired.send(opcode: opcode, payload: payload)
        }
    }

    private func installFrameHandlerOnQueue(wired: WiredServer) {
        let previous = wired.onFrame
        let token = UUID()

        previousOnFrame = previous
        self.wired = wired
        callbackInstalled = true
        callbackToken = token

        wired.onFrame = { [weak self] frame in
            previous?(frame)

            guard let self = self else { return }
            let opcode = frame.opcode
            let payload = frame.payload

            self.queue.async {
                guard self.callbackInstalled,
                      self.callbackToken == token else {
                    return
                }
                self.writeFrameToServerOnQueue(opcode: opcode, payload: payload)
            }
        }
    }

    private func writeFrameToServerOnQueue(opcode: UInt8, payload: Data) {
        guard let connection = connection, isReady else { return }

        var length = UInt32(payload.count + 1).bigEndian
        var data = Data(capacity: payload.count + 5)
        withUnsafeBytes(of: &length) { buffer in
            data.append(contentsOf: buffer)
        }
        data.append(opcode)
        data.append(payload)

        connection.send(content: data, completion: .contentProcessed { [weak self, weak connection] error in
            guard let error = error else { return }
            self?.queue.async {
                guard let self = self,
                      let connection = connection,
                      self.connection === connection else {
                    return
                }
                self.cleanupOnQueue()
                self.publishStatus("转发回服务器失败：\(error.localizedDescription)")
            }
        })
    }

    private func handleDisconnectOnQueue(reason: String) {
        if wantConnected {
            scheduleReconnectOnQueue(reason: reason)
        } else {
            publishStatus(reason)
        }
    }

    private func scheduleReconnectOnQueue(reason: String) {
        guard wantConnected,
              let host = lastHost,
              let port = lastPort,
              let wired = reconnectWired else {
            publishStatus(reason)
            return
        }

        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil

        let token = UUID()
        reconnectToken = token

        let delayIndex = min(reconnectAttempt, reconnectDelays.count - 1)
        let delay = reconnectDelays[delayIndex]
        reconnectAttempt += 1

        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self,
                  self.reconnectToken == token,
                  self.wantConnected else {
                return
            }

            self.reconnectWorkItem = nil
            self.connectOnQueue(
                host: host,
                port: port,
                wired: wired,
                reconnecting: true
            )
        }

        reconnectWorkItem = workItem
        queue.asyncAfter(deadline: .now() + delay, execute: workItem)
        publishStatus("\(reason)，重连中（\(Int(delay)) 秒后重试）")
    }

    private func cancelScheduledReconnectOnQueue() {
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        reconnectToken = UUID()
    }

    private func cleanupOnQueue() {
        isReady = false
        receiveStarted = false
        receiveBuffer.removeAll(keepingCapacity: false)

        let oldConnection = connection
        connection = nil
        oldConnection?.cancel()

        if callbackInstalled {
            wired?.onFrame = previousOnFrame
        }

        wired = nil
        previousOnFrame = nil
        callbackInstalled = false
        callbackToken = UUID()
    }

    private func publishStatus(_ text: String) {
        DispatchQueue.main.async { [weak self] in
            self?.status = text
        }
    }
}
