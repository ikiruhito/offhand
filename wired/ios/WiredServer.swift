// SPDX-License-Identifier: GPL-3.0
import Combine
import Foundation
import Network

/// 一个已经去掉长度前缀的协议帧。payload 不含 opcode。
public struct WiredFrame {
    public let opcode: UInt8
    public let payload: Data

    public init(opcode: UInt8, payload: Data) {
        self.opcode = opcode
        self.payload = payload
    }
}

public enum WiredServerError: Error {
    case invalidPort
    case notConnected
    case frameTooLarge
    case invalidFrameLength(UInt32)
}

/// iPhone 侧 USB 隧道端：在 47821 监听，供电脑接收端通过 usbmux 连接。
///
/// 本文件不主动连接服务器。上层负责把服务器帧交给 send，
/// 并通过 addFrameHandler 接收 USB 隧道帧后重新封装给服务器。
public final class WiredServer: ObservableObject {
    public enum Status: Equatable {
        case stopped
        case listening(port: UInt16)
        case connected
        case failed(String)
    }

    @Published public private(set) var status: Status = .stopped
    @Published public private(set) var lastScreenshotData: Data?
    @Published public private(set) var lastScreenshotAt: Date?

    /// 兼容旧调用方。内部同样走 handler 注册表，所有 handler 均在串行队列调用。
    public var onFrame: ((WiredFrame) -> Void)? {
        get {
            if isOnQueue {
                return compatibilityHandlerOnQueue()
            }
            return queue.sync {
                self.compatibilityHandlerOnQueue()
            }
        }
        set {
            if isOnQueue {
                setCompatibilityHandlerOnQueue(newValue)
            } else {
                queue.sync {
                    self.setCompatibilityHandlerOnQueue(newValue)
                }
            }
        }
    }

    /// 已建立的 USB 对端断开时调用；回调在内部串行队列执行。
    public var onDisconnect: (() -> Void)?

    private let queue = DispatchQueue(label: "offhand.wired.usb-server", qos: .userInitiated)
    private let queueSpecificKey = DispatchSpecificKey<Void>()

    private var frameHandlers: [UUID: (WiredFrame) -> Void] = [:]
    private var compatibilityHandlerToken: UUID?

    private var listener: NWListener?
    private var connection: NWConnection?
    private var receiveBuffer = Data()
    private var ready = false
    private var listenPort: UInt16 = 47821

    private let maxFrameLength: UInt32 = 32 * 1024 * 1024

    public init() {
        queue.setSpecific(key: queueSpecificKey, value: ())
    }

    /// 当前是否已有 ready 的电脑接收端。同步返回但不允许在内部队列自死锁。
    public var isComputerConnected: Bool {
        if isOnQueue {
            return ready && connection != nil
        }
        return queue.sync {
            self.ready && self.connection != nil
        }
    }

    @discardableResult
    public func addFrameHandler(
        _ handler: @escaping (WiredFrame) -> Void
    ) -> UUID {
        let token = UUID()
        if isOnQueue {
            frameHandlers[token] = handler
        } else {
            queue.sync {
                self.frameHandlers[token] = handler
            }
        }
        return token
    }

    public func removeFrameHandler(_ token: UUID) {
        if isOnQueue {
            frameHandlers.removeValue(forKey: token)
        } else {
            queue.sync {
                self.frameHandlers.removeValue(forKey: token)
            }
        }
    }

    public func start(port: UInt16 = 47821) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard port != 0 else {
                self.publish(.failed(WiredServerError.invalidPort.localizedDescription))
                return
            }
            guard self.listener == nil else { return }
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                self.publish(.failed(WiredServerError.invalidPort.localizedDescription))
                return
            }

            self.listenPort = port
            do {
                let parameters = NWParameters.tcp
                let newListener = try NWListener(using: parameters, on: nwPort)
                self.listener = newListener

                newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                    guard let self = self, let newListener = newListener else { return }
                    guard self.listener === newListener else { return }
                    switch state {
                    case .ready:
                        self.publish(.listening(port: port))
                    case .failed(let error):
                        self.publish(.failed(error.localizedDescription))
                    case .cancelled:
                        self.publish(.stopped)
                    default:
                        break
                    }
                }

                newListener.newConnectionHandler = { [weak self] newConnection in
                    self?.accept(newConnection)
                }
                newListener.start(queue: queue)
            } catch {
                listener = nil
                publish(.failed(error.localizedDescription))
            }
        }
    }

    public func stop() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.listener?.stateUpdateHandler = nil
            self.listener?.newConnectionHandler = nil
            self.listener?.cancel()
            self.listener = nil

            let hadReadyConnection = self.ready
            self.connection?.stateUpdateHandler = nil
            self.connection?.cancel()
            self.connection = nil
            self.ready = false
            self.receiveBuffer.removeAll(keepingCapacity: false)
            self.publish(.stopped)
            if hadReadyConnection {
                self.onDisconnect?()
            }
        }
    }

    /// 发送一帧。completion 只表示数据是否交给 Network 框架，不代表电脑已完成注入。
    public func send(
        opcode: UInt8,
        payload: Data = Data(),
        completion: ((Error?) -> Void)? = nil
    ) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard self.connection != nil, self.ready else {
                completion?(WiredServerError.notConnected)
                return
            }
            guard payload.count + 1 <= Int(self.maxFrameLength) else {
                completion?(WiredServerError.frameTooLarge)
                return
            }

            var length = UInt32(payload.count + 1).bigEndian
            var frame = Data()
            frame.reserveCapacity(payload.count + 5)
            withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
            frame.append(opcode)
            frame.append(payload)

            self.connection?.send(
                content: frame,
                completion: .contentProcessed { error in
                    completion?(error)
                }
            )
        }
    }

    private var isOnQueue: Bool {
        DispatchQueue.getSpecific(key: queueSpecificKey) != nil
    }

    private func compatibilityHandlerOnQueue() -> ((WiredFrame) -> Void)? {
        guard let token = compatibilityHandlerToken else { return nil }
        return frameHandlers[token]
    }

    private func setCompatibilityHandlerOnQueue(
        _ handler: ((WiredFrame) -> Void)?
    ) {
        if let oldToken = compatibilityHandlerToken {
            frameHandlers.removeValue(forKey: oldToken)
            compatibilityHandlerToken = nil
        }

        if let handler = handler {
            let token = UUID()
            frameHandlers[token] = handler
            compatibilityHandlerToken = token
        }
    }

    private func accept(_ newConnection: NWConnection) {
        // 一次只服务一个接收端；新连接替换旧连接。
        self.connection?.cancel()
        self.connection = newConnection
        self.ready = false
        self.receiveBuffer.removeAll(keepingCapacity: true)

        newConnection.stateUpdateHandler = { [weak self, weak newConnection] state in
            guard let self = self, let newConnection = newConnection else { return }
            guard self.connection === newConnection else { return }
            switch state {
            case .ready:
                self.ready = true
                self.publish(.connected)
                self.receiveNext(from: newConnection)
            case .failed(let error):
                self.publish(.failed(error.localizedDescription))
                self.disconnect(newConnection)
            case .cancelled:
                self.disconnect(newConnection)
            default:
                break
            }
        }
        newConnection.start(queue: queue)
    }

    private func receiveNext(from expected: NWConnection) {
        expected.receive(
            minimumIncompleteLength: 1,
            maximumLength: 64 * 1024
        ) { [weak self, weak expected] data, _, isComplete, error in
            guard let self = self, let expected = expected else { return }
            guard self.connection === expected else { return }

            if let data = data, !data.isEmpty {
                self.receiveBuffer.append(data)
                do {
                    try self.drainFrames()
                } catch {
                    self.publish(.failed(error.localizedDescription))
                    self.disconnect(expected)
                    return
                }
            }

            if error != nil || isComplete {
                self.disconnect(expected)
                return
            }
            self.receiveNext(from: expected)
        }
    }

    private func drainFrames() throws {
        while receiveBuffer.count >= 4 {
            // Data 经过删除后可能有非零 startIndex，只用顺序前缀和数组索引。
            let header = Array(receiveBuffer.prefix(4))
            let length: UInt32 =
                (UInt32(header[0]) << 24) |
                (UInt32(header[1]) << 16) |
                (UInt32(header[2]) << 8) |
                UInt32(header[3])

            guard length >= 1, length <= maxFrameLength else {
                throw WiredServerError.invalidFrameLength(length)
            }

            let total = 4 + Int(length)
            guard receiveBuffer.count >= total else {
                return
            }

            let frameBytes = Array(receiveBuffer.prefix(total))
            let opcode = frameBytes[4]
            let payload = Data(frameBytes.dropFirst(5))

            receiveBuffer.removeFirst(total)
            receiveBuffer = Data(receiveBuffer)

            let frame = WiredFrame(opcode: opcode, payload: payload)
            if opcode == 0x88 {
                publishScreenshot(payload, at: Date())
            }

            // 快照当前注册表并分发全部 handler，不再由单一闭包互相覆盖或链式恢复。
            let handlers = Array(frameHandlers.values)
            for handler in handlers {
                handler(frame)
            }
        }
    }

    private func publishScreenshot(_ data: Data, at date: Date) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.lastScreenshotData = data
            self.lastScreenshotAt = date
        }
    }

    private func disconnect(_ expected: NWConnection) {
        guard connection === expected else { return }
        let wasReady = ready
        expected.stateUpdateHandler = nil
        expected.cancel()
        connection = nil
        ready = false
        receiveBuffer.removeAll(keepingCapacity: true)

        if listener != nil {
            publish(.listening(port: listenPort))
        } else {
            publish(.stopped)
        }
        if wasReady {
            onDisconnect?()
        }
    }

    private func publish(_ newStatus: Status) {
        DispatchQueue.main.async { [weak self] in
            self?.status = newStatus
        }
    }
}

private extension Error {
    var localizedDescription: String {
        return (self as NSError).localizedDescription
    }
}
