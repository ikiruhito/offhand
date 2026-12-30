// SPDX-License-Identifier: GPL-3.0
import Combine
import Foundation
import Network

final class RelayClient: ObservableObject {
    enum ConnectionState: Equatable {
        case idle
        case connecting
        case connected
        case waitingReconnect
        case manuallyDisconnected

        var title: String {
            switch self {
            case .idle:
                return "未连接"
            case .connecting:
                return "正在连接…"
            case .connected:
                return "已连接"
            case .waitingReconnect:
                return "等待重连"
            case .manuallyDisconnected:
                return "已断开（手动）"
            }
        }
    }

    @Published private(set) var state: ConnectionState = .idle
    @Published private(set) var lastEvent: String =
        RelayClient.makeEventText("初始化，等待连接")
    @Published private(set) var connectedSince: Date?
    @Published private(set) var lastPongAt: Date?

    private let queue = DispatchQueue(label: "offhand.wired.relay")
    private var connection: NWConnection?
    private var connectionGeneration: UInt64 = 0
    private var isReady = false
    private var receiveStarted = false
    private var receiveBuffer = Data()

    private weak var wired: WiredServer?
    private var frameHandlerToken: UUID?
    private var activeHandlerRegistration = UUID()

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

    private var watchdogTimer: DispatchSourceTimer?
    private var pathMonitor: NWPathMonitor?
    private var lastPathSatisfied: Bool?

    // 自动连接只考虑 App 启动后的第一次机会，内部串行状态不依赖 View 的 @State。
    private var autoConnectAttempted = false
    private var userDidManualDisconnect = false

    // 手动断开立即生效的意图锁，防止已排队的旧回调短暂盖过“已断开”。
    private let publicationLock = NSLock()
    private var manualDisconnectIntent = false
    private var nextPublicationSerial: UInt64 = 0

    // 以下三个 serial 只在主线程读取和修改。
    private var appliedStateSerial: UInt64 = 0
    private var appliedEventSerial: UInt64 = 0
    private var appliedPongSerial: UInt64 = 0

    private static let timeFormatterLock = NSLock()
    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private let maximumFrameLength: UInt32 = 32 * 1024 * 1024

    init() {
        startWatchdog()
        startPathMonitor()
    }

    deinit {
        watchdogTimer?.setEventHandler {}
        watchdogTimer?.cancel()

        pathMonitor?.pathUpdateHandler = nil
        pathMonitor?.cancel()
    }

    func connect(host: String, port: String, wired: WiredServer) {
        let cleanPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let portNumber = UInt16(cleanPort), portNumber > 0 else {
            publish(
                event: "端口无效：\(cleanPort)",
                immediately: true
            )
            return
        }
        startManualConnection(
            host: host,
            port: portNumber,
            wired: wired
        )
    }

    func connect(host: String, port: UInt16, wired: WiredServer) {
        guard port > 0 else {
            publish(event: "端口无效：\(port)", immediately: true)
            return
        }
        startManualConnection(host: host, port: port, wired: wired)
    }

    private func startManualConnection(
        host: String,
        port: UInt16,
        wired: WiredServer
    ) {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else {
            publish(event: "host 不能为空", immediately: true)
            return
        }

        setManualDisconnectIntent(false)
        // 点击后在主线程同步发布，不等待 relay 队列或 NWConnection 回调。
        publish(
            state: .connecting,
            event: "正在连接…",
            connectedSince: nil,
            updatesConnectedSince: true,
            immediately: true
        )

        queue.async { [weak self] in
            guard let self = self else { return }
            self.autoConnectAttempted = true
            self.wantConnected = true
            self.reconnectAttempt = 0
            self.connectOnQueue(
                host: cleanHost,
                port: port,
                wired: wired,
                reconnecting: false
            )
        }
    }

    func autoConnectIfNeeded(
        host: String,
        port: String,
        wired: WiredServer
    ) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard !self.autoConnectAttempted,
                  !self.userDidManualDisconnect,
                  !self.wantConnected,
                  !self.hasManualDisconnectIntent() else {
                return
            }

            self.autoConnectAttempted = true
            let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanHost.isEmpty else { return }

            let cleanPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let portNumber = UInt16(cleanPort), portNumber > 0 else {
                self.publishEventOnQueue("自动连接失败：端口无效")
                return
            }

            self.wantConnected = true
            self.reconnectAttempt = 0
            self.connectOnQueue(
                host: cleanHost,
                port: portNumber,
                wired: wired,
                reconnecting: false
            )
        }
    }

    func disconnect() {
        setManualDisconnectIntent(true)
        publish(
            state: .manuallyDisconnected,
            event: "手动断开",
            connectedSince: nil,
            updatesConnectedSince: true,
            immediately: true
        )

        queue.async { [weak self] in
            guard let self = self else { return }
            self.userDidManualDisconnect = true
            self.autoConnectAttempted = true
            self.wantConnected = false
            self.cancelScheduledReconnectOnQueue()
            self.reconnectAttempt = 0
            self.cleanupOnQueue()
            // UI 状态已在主线程立即发布，这里不再异步补发旧字符串。
        }
    }

    /// 前台恢复和看门狗共用：只恢复仍希望保持的连接，手动断开后绝不动作。
    func resumeIfNeeded() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.recoveryCheckOnQueue(reason: "前台恢复检查：连接已中断")
        }
    }

    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + .seconds(5),
            repeating: .seconds(5)
        )
        timer.setEventHandler { [weak self] in
            self?.recoveryCheckOnQueue(reason: "看门狗发现连接已中断")
        }
        watchdogTimer = timer
        timer.resume()
    }

    private func recoveryCheckOnQueue(reason: String) {
        guard wantConnected, !hasManualDisconnectIntent() else { return }
        guard !isReady else { return }

        // 已有退避任务时不重复排任务；已有连接时由连接超时负责取消。
        if reconnectWorkItem != nil {
            return
        }

        if connection == nil {
            scheduleReconnectOnQueue(reason: reason)
            return
        }

        if connectionTimeoutWorkItem == nil,
           let currentConnection = connection {
            scheduleConnectionTimeoutOnQueue(
                on: currentConnection,
                generation: connectionGeneration,
                reason: "连接长时间未就绪（10 秒超时）"
            )
        }
    }

    private func startPathMonitor() {
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            // start(queue:) 指定本队列，回调只在这里更新路径与连接状态。
            guard let self = self else { return }
            self.handlePathOnQueue(path)
        }
        monitor.start(queue: queue)
    }

    private func handlePathOnQueue(_ path: NWPath) {
        let satisfied = path.status == .satisfied
        let previous = lastPathSatisfied
        lastPathSatisfied = satisfied

        guard satisfied,
              wantConnected,
              !isReady,
              !hasManualDisconnectIntent() else {
            return
        }

        // 从不可用恢复，或首次路径回调时发现已有退避任务，都取消退避立即尝试。
        let recovered = previous == false
        let initialPathWithPendingRetry = previous == nil && reconnectWorkItem != nil
        guard recovered || initialPathWithPendingRetry else { return }

        reconnectImmediatelyOnQueue(reason: "网络路径恢复可用")
    }

    private func reconnectImmediatelyOnQueue(reason: String) {
        guard wantConnected,
              !isReady,
              !hasManualDisconnectIntent(),
              let host = lastHost,
              let port = lastPort,
              let activeWired = reconnectWired else {
            return
        }

        cancelScheduledReconnectOnQueue()
        publishEventOnQueue("\(reason)，立即重连")
        connectOnQueue(
            host: host,
            port: port,
            wired: activeWired,
            reconnecting: true
        )
    }

    private func connectOnQueue(
        host: String,
        port: UInt16,
        wired: WiredServer,
        reconnecting: Bool
    ) {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else {
            wantConnected = false
            cleanupOnQueue()
            publish(
                state: .idle,
                event: "host 不能为空",
                connectedSince: nil,
                updatesConnectedSince: true
            )
            return
        }
        guard port > 0, let endpointPort = NWEndpoint.Port(rawValue: port) else {
            wantConnected = false
            cleanupOnQueue()
            publish(
                state: .idle,
                event: "端口无效",
                connectedSince: nil,
                updatesConnectedSince: true
            )
            return
        }

        cancelScheduledReconnectOnQueue()

        // cleanup 会增加代次并取消旧连接，旧连接的后续回调全部失效。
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
        if #available(iOS 17.0, *) {
            tcpOptions.keepaliveIdle = 15
            tcpOptions.keepaliveInterval = 5
            tcpOptions.keepaliveCount = 3
        }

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
                guard self.wantConnected else { return }
                self.isReady = false
                self.publish(
                    state: .connecting,
                    event: reconnecting ? "自动重连：正在连接…" : "正在连接…",
                    connectedSince: nil,
                    updatesConnectedSince: true
                )

            case .waiting(let error):
                guard self.wantConnected else { return }
                self.isReady = false
                self.stopPingTimerOnQueue()
                self.awaitingPong = false

                // waiting 不是已连接，也不是退避完成；只显示真实原因，并重置 10 秒超时。
                self.publish(
                    state: .connecting,
                    event: "等待网络：\(error.localizedDescription)，10 秒未就绪将重连",
                    connectedSince: nil,
                    updatesConnectedSince: true
                )
                self.scheduleConnectionTimeoutOnQueue(
                    on: currentConnection,
                    generation: generation,
                    reason: "等待网络超时（10 秒未 ready）：\(error.localizedDescription)"
                )

            case .ready:
                guard self.wantConnected,
                      !self.hasManualDisconnectIntent() else {
                    self.cleanupOnQueue()
                    return
                }

                self.isReady = true
                self.cancelConnectionTimeoutOnQueue()
                self.cancelScheduledReconnectOnQueue()
                self.reconnectAttempt = 0
                self.awaitingPong = false

                let connectedAt = Date()
                self.publish(
                    state: .connected,
                    event: "已连接服务器",
                    connectedSince: connectedAt,
                    updatesConnectedSince: true
                )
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
                let reason = self.wantConnected ? "连接已取消" : "已断开"
                self.cleanupOnQueue()
                self.handleDisconnectOnQueue(reason: reason)

            @unknown default:
                break
            }
        }

        scheduleConnectionTimeoutOnQueue(
            on: newConnection,
            generation: generation,
            reason: "连接超时（10 秒未 ready）"
        )
        publish(
            state: .connecting,
            event: reconnecting ? "自动重连：正在连接…" : "正在连接…",
            connectedSince: nil,
            updatesConnectedSince: true
        )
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

            // 使用顺序视图和数组索引，不依赖 Data 删除后的 startIndex。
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
                // 坏帧只写事件，不改变状态机；长度边界已知，后续帧继续对齐。
                publishEventOnQueue(
                    "已丢弃不合规中转帧 \(opcodeText)：\(validationError)"
                )
                continue
            }

            var outgoingPayload = payload
            if opcode == 0x08 {
                let bytes = Array(payload)
                if bytes.count == 3, bytes[2] == 0 {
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

                    // 电脑未连接或截图转发失败是瞬时事件，不能把“已连接”覆盖掉。
                    if opcode == 0x08 {
                        self.publishEventOnQueue(
                            "截图请求未发送到电脑（电脑未连接或隧道异常）：\(error.localizedDescription)"
                        )
                    } else if opcode == 0x09 {
                        self.publishEventOnQueue(
                            "命令帧未发送到电脑：\(error.localizedDescription)"
                        )
                    } else {
                        self.publishEventOnQueue(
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
        guard opcode >= 0x01, opcode <= 0x09 else {
            return "opcode 不在 0x01-0x09 范围内"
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
        case 0x09:
            expectedLength = nil
        default:
            return "不支持的 opcode"
        }

        if let expectedLength = expectedLength,
           payload.count != expectedLength {
            return "payload 长度应为 \(expectedLength)，实际为 \(payload.count)"
        }

        if opcode == 0x08 {
            let bytes = Array(payload)
            guard bytes.count == 3 else {
                return "截图参数长度无效"
            }
            let width = (Int(bytes[0]) << 8) | Int(bytes[1])
            let quality = Int(bytes[2])
            guard width <= 4096 else {
                return "截图宽度 \(width) 超过 4096"
            }
            guard quality == 0 || (quality >= 1 && quality <= 100) else {
                return "截图质量 \(quality) 不在 1-100 范围内"
            }
        }

        if opcode == 0x09 {
            // payload = [id:uint32 大端][timeoutSec:uint16 大端][命令 UTF-8]，命令字节数 <= 65536。
            guard payload.count >= 7, payload.count <= 6 + 65536 else {
                return "远程命令 payload 长度无效：\(payload.count)，应在 7-\(6 + 65536) 之间"
            }
            let headerBytes = Array(payload.prefix(6))
            let timeoutSec = (Int(headerBytes[4]) << 8) | Int(headerBytes[5])
            guard timeoutSec <= 600 else {
                return "远程命令 timeoutSec \(timeoutSec) 超过 600"
            }
            let commandBytes = payload.dropFirst(6)
            guard !commandBytes.isEmpty else {
                return "远程命令内容为空"
            }
        }

        return nil
    }

    private func installFrameHandlerOnQueue(
        wired activeWired: WiredServer,
        generation: UInt64
    ) {
        wired = activeWired
        let registration = UUID()
        activeHandlerRegistration = registration

        let token = activeWired.addFrameHandler { [weak self] frame in
            guard let self = self else { return }
            let opcode = frame.opcode
            let payload = frame.payload

            self.queue.async {
                guard self.frameHandlerToken != nil,
                      self.activeHandlerRegistration == registration,
                      self.connectionGeneration == generation else {
                    return
                }

                if opcode == 0x87 {
                    self.awaitingPong = false
                    self.publishLastPongOnQueue(Date())
                }
                if opcode == 0x89 {
                    self.publishEventOnQueue("收到命令结果，正在转发服务器")
                }
                self.writeFrameToServerOnQueue(
                    opcode: opcode,
                    payload: payload,
                    generation: generation
                )
            }
        }

        frameHandlerToken = token
    }

    private func writeFrameToServerOnQueue(
        opcode: UInt8,
        payload: Data,
        generation: UInt64
    ) {
        guard let currentConnection = connection, isReady else { return }
        guard payload.count + 1 <= Int(maximumFrameLength) else {
            publishEventOnQueue("电脑回传帧过大，已丢弃")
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

                    // 回服务器 TCP 写失败代表中转链路本身失败，不是普通 USB 发送失败。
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
        if awaitingPong {
            guard let activeWired = reconnectWired else {
                awaitingPong = false
                publishEventOnQueue("电脑服务不可用，忽略本次 pong 超时")
                return
            }

            // 只有电脑当前仍连接，pong 超时才能证明 USB/中转链路失效。
            if activeWired.isComputerConnected {
                cleanupOnQueue()
                handleDisconnectOnQueue(reason: "保活超时：电脑在线但未收到 pong")
            } else {
                awaitingPong = false
                publishEventOnQueue("电脑未连接，忽略本次 pong 超时，中转保持原状态")
            }
            return
        }

        guard let activeWired = reconnectWired else {
            publishEventOnQueue("保活失败：电脑服务不可用")
            return
        }

        guard activeWired.isComputerConnected else {
            publishEventOnQueue("电脑未连接，跳过本次保活 ping")
            return
        }

        awaitingPong = true
        activeWired.send(opcode: 0x07, payload: Data()) { [weak self] error in
            guard let error = error else { return }
            self?.queue.async {
                guard let self = self,
                      self.connectionGeneration == generation,
                      self.wantConnected else {
                    return
                }
                self.awaitingPong = false
                self.publishEventOnQueue(
                    "保活 ping 未发送到电脑：\(error.localizedDescription)"
                )
            }
        }
    }

    private func handleDisconnectOnQueue(reason: String) {
        guard wantConnected, !hasManualDisconnectIntent() else { return }
        scheduleReconnectOnQueue(reason: reason)
    }

    private func scheduleReconnectOnQueue(reason: String) {
        guard wantConnected, !hasManualDisconnectIntent() else { return }

        guard let host = lastHost,
              let port = lastPort,
              let activeWired = reconnectWired else {
            publish(
                state: .waitingReconnect,
                event: "\(reason)，缺少重连参数",
                connectedSince: nil,
                updatesConnectedSince: true
            )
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
                  self.reconnectToken == token else {
                return
            }

            self.reconnectWorkItem = nil
            guard self.wantConnected,
                  !self.hasManualDisconnectIntent() else {
                return
            }

            self.connectOnQueue(
                host: host,
                port: port,
                wired: activeWired,
                reconnecting: true
            )
        }

        reconnectWorkItem = workItem
        queue.asyncAfter(deadline: .now() + delay, execute: workItem)
        publish(
            state: .waitingReconnect,
            event: "\(reason)，\(Int(delay)) 秒后重试",
            connectedSince: nil,
            updatesConnectedSince: true
        )
    }

    private func cancelScheduledReconnectOnQueue() {
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        reconnectToken = UUID()
    }

    private func cleanupOnQueue() {
        // 先让代次失效，再取消连接和移除 handler，旧回调全部无法作用于新连接。
        connectionGeneration &+= 1
        cancelConnectionTimeoutOnQueue()
        stopPingTimerOnQueue()

        isReady = false
        receiveStarted = false
        receiveBuffer.removeAll(keepingCapacity: false)

        let tokenToRemove = frameHandlerToken
        let handlerOwner = wired
        frameHandlerToken = nil
        activeHandlerRegistration = UUID()
        wired = nil

        if let tokenToRemove = tokenToRemove {
            handlerOwner?.removeFrameHandler(tokenToRemove)
        }

        let oldConnection = connection
        connection = nil
        oldConnection?.stateUpdateHandler = nil
        oldConnection?.cancel()
    }

    private func publishEventOnQueue(_ text: String) {
        publish(event: text)
    }

    private func publishLastPongOnQueue(_ date: Date) {
        let serial = nextSerial()
        DispatchQueue.main.async { [weak self] in
            guard let self = self,
                  serial > self.appliedPongSerial else {
                return
            }
            self.appliedPongSerial = serial
            self.lastPongAt = date
        }
    }

    private func publish(
        state newState: ConnectionState? = nil,
        event: String? = nil,
        connectedSince newConnectedSince: Date? = nil,
        updatesConnectedSince: Bool = false,
        immediately: Bool = false
    ) {
        let serial = nextSerial()
        let eventText = event.map { Self.makeEventText($0) }

        let work: () -> Void = { [weak self] in
            guard let self = self else { return }

            // 手动断开后的旧连接、旧定时器回调不得恢复状态或覆盖最近事件。
            if self.hasManualDisconnectIntent() {
                guard let requestedState = newState,
                      requestedState == .manuallyDisconnected else {
                    return
                }
            }

            if let requestedState = newState,
               serial > self.appliedStateSerial {
                self.appliedStateSerial = serial
                self.state = requestedState
                if updatesConnectedSince {
                    self.connectedSince = newConnectedSince
                }
            }

            if let eventText = eventText,
               serial > self.appliedEventSerial {
                self.appliedEventSerial = serial
                self.lastEvent = eventText
            }
        }

        if immediately {
            if Thread.isMainThread {
                work()
            } else {
                DispatchQueue.main.sync(execute: work)
            }
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    private func nextSerial() -> UInt64 {
        publicationLock.lock()
        defer { publicationLock.unlock() }
        nextPublicationSerial &+= 1
        return nextPublicationSerial
    }

    private func setManualDisconnectIntent(_ value: Bool) {
        publicationLock.lock()
        manualDisconnectIntent = value
        publicationLock.unlock()
    }

    private func hasManualDisconnectIntent() -> Bool {
        publicationLock.lock()
        defer { publicationLock.unlock() }
        return manualDisconnectIntent
    }

    private static func makeEventText(_ text: String) -> String {
        "\(formatTime(Date())) \(text)"
    }

    private static func formatTime(_ date: Date) -> String {
        timeFormatterLock.lock()
        defer { timeFormatterLock.unlock() }
        return timeFormatter.string(from: date)
    }
}
