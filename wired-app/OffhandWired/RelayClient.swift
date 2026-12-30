// SPDX-License-Identifier: GPL-3.0
import Combine
import Foundation
import Network

final class RelayClient: ObservableObject {
    @Published var status: String = "未连接"

    private let queue = DispatchQueue(label: "offhand.wired.relay")
    private var connection: NWConnection?
    private var connectionGeneration: UInt64 = 0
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

    private var connectionTimeoutWorkItem: DispatchWorkItem?
    private var connectionTimeoutToken = UUID()
    private var pingTimer: DispatchSourceTimer?
    private var awaitingPong = false

    private let maximumFrameLength: UInt32 = 32 * 1024 * 1024

    func connect(host: String, port: String, wired: WiredServer) {
        let cleanPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let portNumber = UInt16(cleanPort), portNumber > 0 else {
            queue.async { [weak self] in
                guard let self = self else { return }
                self.wantConnected = true
                self.publishStatus("端口无效")
            }
            return
        }
        connect(host: host, port: portNumber, wired: wired)
    }

    func connect(host: String, port: UInt16, wired: WiredServer) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.cancelScheduledReconnectOnQueue()
            self.reconnectAttempt = 0
            // 手动连接后，只有手动 disconnect 才能关闭自动重连。
            self.wantConnected = true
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
            publishStatus("host 不能为空")
            return
        }
        guard port > 0, let endpointPort = NWEndpoint.Port(rawValue: port) else {
            publishStatus("端口无效")
            return
        }

        // cleanup 会增加代次并取消旧连接；旧连接的后续回调因此全部失效。
        cleanupOnQueue()
        let generation = connectionGeneration

        wantConnected = true
        lastHost = cleanHost
        lastPort = port
        reconnectWired = wired
        installFrameHandlerOnQueue(wired: wired, generation: generation)

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.connectionTimeout = 10
        let parameters = NWParameters(tls: nil, tcp: tcpOptions)

        let newConnection = NWConnection(
            host: NWEndpoint.Host(cleanHost),
            port: endpointPort,
            using: parameters
        )
        connection = newConnection
        isReady = false
        receiveStarted = false
        receiveBuffer.removeAll(keepingCapacity: false)

        newConnection.stateUpdateHandler = { [weak self, weak newConnection] state in
            guard let self = self,
                  let currentConnection = newConnection,
                  self.connectionGeneration == generation,
                  self.connection === currentConnection else {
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
                self.stopPingTimerOnQueue()
                self.awaitingPong = false
                if reconnecting {
                    self.publishStatus(
                        "重连中：等待网络：\(error.localizedDescription)"
                    )
                } else {
                    self.publishStatus(
                        "等待网络：\(error.localizedDescription)"
                    )
                }

                // 初始 10 秒看门狗已覆盖本次连接；若看门狗已不存在则补一个。
                if self.connectionTimeoutWorkItem == nil {
                    self.scheduleConnectionTimeoutOnQueue(
                        on: currentConnection,
                        generation: generation,
                        reason: "等待网络超时：\(error.localizedDescription)"
                    )
                }

            case .ready:
                guard self.wantConnected else { return }
                self.isReady = true
                self.cancelConnectionTimeoutOnQueue()
                self.cancelScheduledReconnectOnQueue()
                self.reconnectAttempt = 0
                self.publishStatus("已连接服务器")
                self.startPingTimerOnQueue(generation: generation)

                if !self.receiveStarted {
                    guard let activeWired = self.reconnectWired else {
                        self.cleanupOnQueue()
                        self.handleDisconnectOnQueue(reason: "电脑服务不可用")
                        return
                    }
                    self.receiveStarted = true
                    self.receiveNextOnQueue(
                        on: currentConnection,
                        wired: activeWired,
                        generation: generation
                    )
                }

            case .failed(let error):
                let reason = "连接失败：\(error.localizedDescription)"
                self.cleanupOnQueue()
                self.handleDisconnectOnQueue(reason: reason)

            case .cancelled:
                self.cleanupOnQueue()
                self.handleDisconnectOnQueue(
                    reason: self.wantConnected ? "连接已取消" : "已断开"
                )

            @unknown default:
                break
            }
        }

        scheduleConnectionTimeoutOnQueue(
            on: newConnection,
            generation: generation,
            reason: "连接超时（10 秒未 ready）"
        )
        publishStatus(reconnecting ? "重连中：正在连接…" : "正在连接…")
        newConnection.start(queue: queue)
    }

    private func scheduleConnectionTimeoutOnQueue(
        on target: NWConnection,
        generation: UInt64,
        reason: String
    ) {
        cancelConnectionTimeoutOnQueue()
        let token = UUID()
        connectionTimeoutToken = token

        let workItem = DispatchWorkItem { [weak self, weak target] in
            guard let self = self,
                  let target = target,
                  self.connectionTimeoutToken == token,
                  self.connectionGeneration == generation,
                  self.connection === target,
                  !self.isReady else {
                return
            }

            self.connectionTimeoutWorkItem = nil
            self.cleanupOnQueue()
            self.handleDisconnectOnQueue(reason: reason)
        }

        connectionTimeoutWorkItem = workItem
        queue.asyncAfter(deadline: .now() + 10, execute: workItem)
    }

    private func cancelConnectionTimeoutOnQueue() {
        connectionTimeoutWorkItem?.cancel()
        connectionTimeoutWorkItem = nil
        connectionTimeoutToken = UUID()
    }

    private func receiveNextOnQueue(
        on currentConnection: NWConnection,
        wired activeWired: WiredServer,
        generation: UInt64
    ) {
        currentConnection.receive(
            minimumIncompleteLength: 1,
            maximumLength: 1024 * 1024
        ) { [weak self, weak currentConnection] content, _, isComplete, error in
            guard let self = self,
                  let currentConnection = currentConnection,
                  self.connectionGeneration == generation,
                  self.connection === currentConnection else {
                return
            }

            if let content = content, !content.isEmpty {
                self.receiveBuffer.append(content)
            }

            if !self.parseIncomingBufferOnQueue(wired: activeWired) {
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

            self.receiveNextOnQueue(
                on: currentConnection,
                wired: activeWired,
                generation: generation
            )
        }
    }

    private func parseIncomingBufferOnQueue(wired activeWired: WiredServer) -> Bool {
        while true {
            guard receiveBuffer.count >= 4 else { return true }

            var length: UInt32 = 0
            for byte in receiveBuffer.prefix(4) {
                length = (length << 8) | UInt32(byte)
            }

            guard length >= 1, length <= maximumFrameLength else {
                let reason = "中转帧长度无效（\(length)），已断开"
                cleanupOnQueue()
                handleDisconnectOnQueue(reason: reason)
                return false
            }

            let totalLength = 4 + Int(length)
            guard receiveBuffer.count >= totalLength else { return true }

            // 使用 prefix 的顺序视图，不依赖 Data 的内部 startIndex。
            let frameBytes = Array(receiveBuffer.prefix(totalLength))
            receiveBuffer.removeFirst(totalLength)
            receiveBuffer = Data(receiveBuffer)

            let opcode = frameBytes[4]
            let payload = Data(frameBytes.dropFirst(5))
            let opcodeText = String(format: "0x%02X", Int(opcode))

            if let validationError = frameValidationError(
                opcode: opcode,
                payload: payload
            ) {
                // 帧边界已经由长度前缀确定，只丢这一帧，后续帧仍能继续对齐。
                publishStatus(
                    "已丢弃不合规中转帧 \(opcodeText)：\(validationError)"
                )
                continue
            }

            var outgoingPayload = payload
            if opcode == 0x08 {
                let bytes = Array(payload)
                if bytes[2] == 0 {
                    outgoingPayload = Data([
                        bytes[0],
                        bytes[1],
                        UInt8(80)
                    ])
                }
            }

            let sendGeneration = connectionGeneration
            activeWired.send(
                opcode: opcode,
                payload: outgoingPayload
            ) { [weak self] error in
                guard let error = error else { return }
                self?.queue.async {
                    guard let self = self,
                          self.connectionGeneration == sendGeneration else {
                        return
                    }
                    if opcode == 0x08 {
                        self.publishStatus(
                            "截图请求未发送到电脑（电脑未连接或隧道异常）：\(error.localizedDescription)"
                        )
                    } else {
                        self.publishStatus(
                            "中转帧 \(opcodeText) 未发送到电脑：\(error.localizedDescription)"
                        )
                    }
                }
            }
        }
    }

    private func frameValidationError(
        opcode: UInt8,
        payload: Data
    ) -> String? {
        guard opcode >= 0x01, opcode <= 0x08 else {
            return "opcode 不在 0x01-0x08 范围内"
        }

        let expectedLength: Int?
        switch opcode {
        case 0x01:
            expectedLength = nil
        case 0x02:
            expectedLength = 2
        case 0x03:
            expectedLength = 4
        case 0x04:
            expectedLength = 1
        case 0x05:
            expectedLength = 2
        case 0x06:
            expectedLength = 0
        case 0x07:
            expectedLength = 0
        case 0x08:
            expectedLength = 3
        default:
            return "不支持的 opcode"
        }

        if let expectedLength = expectedLength,
           payload.count != expectedLength {
            return "payload 长度应为 \(expectedLength)，实际为 \(payload.count)"
        }

        if opcode == 0x08 {
            let bytes = Array(payload)
            let width = (Int(bytes[0]) << 8) | Int(bytes[1])
            let quality = Int(bytes[2])
            guard width <= 4096 else {
                return "截图宽度 \(width) 超过 4096"
            }
            guard quality == 0 || (quality >= 1 && quality <= 100) else {
                return "截图质量 \(quality) 不在 1-100 范围内"
            }
        }

        return nil
    }

    private func installFrameHandlerOnQueue(
        wired activeWired: WiredServer,
        generation: UInt64
    ) {
        let previous = activeWired.onFrame
        let token = UUID()

        previousOnFrame = previous
        wired = activeWired
        callbackInstalled = true
        callbackToken = token

        activeWired.onFrame = { [weak self] frame in
            previous?(frame)

            guard let self = self else { return }
            let opcode = frame.opcode
            let payload = frame.payload

            self.queue.async {
                guard self.callbackInstalled,
                      self.callbackToken == token,
                      self.connectionGeneration == generation else {
                    return
                }

                if opcode == 0x87 {
                    self.awaitingPong = false
                }
                self.writeFrameToServerOnQueue(
                    opcode: opcode,
                    payload: payload,
                    generation: generation
                )
            }
        }
    }

    private func writeFrameToServerOnQueue(
        opcode: UInt8,
        payload: Data,
        generation: UInt64
    ) {
        guard let currentConnection = connection, isReady else { return }
        guard payload.count + 1 <= Int(maximumFrameLength) else {
            publishStatus("电脑回传帧过大，已丢弃")
            return
        }

        var length = UInt32(payload.count + 1).bigEndian
        var data = Data(capacity: payload.count + 5)
        withUnsafeBytes(of: &length) { buffer in
            data.append(contentsOf: buffer)
        }
        data.append(opcode)
        data.append(payload)

        currentConnection.send(
            content: data,
            completion: .contentProcessed { [weak self, weak currentConnection] error in
                guard let error = error else { return }
                self?.queue.async {
                    guard let self = self,
                          let currentConnection = currentConnection,
                          self.connectionGeneration == generation,
                          self.connection === currentConnection else {
                        return
                    }

                    let reason = "转发回服务器失败：\(error.localizedDescription)"
                    self.cleanupOnQueue()
                    self.handleDisconnectOnQueue(reason: reason)
                }
            }
        )
    }

    private func startPingTimerOnQueue(generation: UInt64) {
        stopPingTimerOnQueue()
        awaitingPong = false

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + .seconds(20),
            repeating: .seconds(20)
        )
        timer.setEventHandler { [weak self] in
            guard let self = self,
                  self.connectionGeneration == generation,
                  self.wantConnected,
                  self.isReady,
                  self.connection != nil else {
                return
            }
            self.sendPingOnQueue(generation: generation)
        }

        pingTimer = timer
        timer.resume()
    }

    private func stopPingTimerOnQueue() {
        pingTimer?.setEventHandler {}
        pingTimer?.cancel()
        pingTimer = nil
        awaitingPong = false
    }

    private func sendPingOnQueue(generation: UInt64) {
        // 上一轮 ping 在 20 秒内没有经电脑回 pong，视为链路失效并走重连。
        if awaitingPong {
            cleanupOnQueue()
            handleDisconnectOnQueue(reason: "保活超时：未收到电脑 pong")
            return
        }

        guard let activeWired = reconnectWired else {
            publishStatus("保活失败：电脑服务不可用")
            return
        }

        awaitingPong = true
        activeWired.send(opcode: 0x07, payload: Data()) { [weak self] error in
            guard let error = error else { return }
            self?.queue.async {
                guard let self = self,
                      self.connectionGeneration == generation else {
                    return
                }
                self.awaitingPong = false
                self.publishStatus(
                    "保活 ping 未发送到电脑：\(error.localizedDescription)"
                )
            }
        }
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
              let activeWired = reconnectWired else {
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
                wired: activeWired,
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
        // 先让代次失效，再取消连接，保证取消回调不会碰到新连接。
        connectionGeneration &+= 1
        cancelConnectionTimeoutOnQueue()
        stopPingTimerOnQueue()

        isReady = false
        receiveStarted = false
        receiveBuffer.removeAll(keepingCapacity: false)

        let oldConnection = connection
        connection = nil
        oldConnection?.stateUpdateHandler = nil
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
