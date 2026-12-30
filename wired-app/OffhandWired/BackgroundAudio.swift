// SPDX-License-Identifier: GPL-3.0
import AVFoundation
import Combine
import Foundation

final class BackgroundAudio: ObservableObject {
    static let shared = BackgroundAudio()

    @Published private(set) var isRunning = false

    private var player: AVAudioPlayer?
    private var shouldRun = false
    private var notificationTokens: [NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default

        notificationTokens.append(
            center.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                self?.handleInterruption(notification)
            }
        )

        notificationTokens.append(
            center.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.handleRouteChange()
            }
        )
    }

    deinit {
        let center = NotificationCenter.default
        for token in notificationTokens {
            center.removeObserver(token)
        }
    }

    func start() {
        if Thread.isMainThread {
            startOnMain()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.startOnMain()
            }
        }
    }

    func stop() {
        if Thread.isMainThread {
            stopOnMain()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.stopOnMain()
            }
        }
    }

    func refreshStatus() {
        if Thread.isMainThread {
            refreshRunningOnMain()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.refreshRunningOnMain()
            }
        }
    }

    private func startOnMain() {
        shouldRun = true

        guard configureAudioSession() else {
            refreshRunningOnMain()
            return
        }

        if player == nil {
            do {
                player = try AVAudioPlayer(data: makeSilentWAVData())
            } catch {
                player = nil
                isRunning = false
                return
            }
        }

        guard let player = player else {
            isRunning = false
            return
        }

        player.numberOfLoops = -1
        player.volume = 0.01

        if !player.isPlaying {
            player.prepareToPlay()
            _ = player.play()
        }

        isRunning = player.isPlaying
    }

    private func stopOnMain() {
        shouldRun = false
        player?.stop()

        try? AVAudioSession.sharedInstance().setActive(
            false,
            options: .notifyOthersOnDeactivation
        )
        refreshRunningOnMain()
    }

    private func resumeOnMain() {
        guard shouldRun else {
            refreshRunningOnMain()
            return
        }

        guard configureAudioSession(), let player = player else {
            refreshRunningOnMain()
            return
        }

        player.numberOfLoops = -1
        player.volume = 0.01
        player.prepareToPlay()
        _ = player.play()
        isRunning = player.isPlaying
    }

    private func configureAudioSession() -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, options: .mixWithOthers)
            try session.setActive(true)
            return true
        } catch {
            return false
        }
    }

    private func handleInterruption(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let rawType = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
            refreshRunningOnMain()
            return
        }

        switch type {
        case .began:
            refreshRunningOnMain()

        case .ended:
            let rawOptions = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
            if shouldRun && options.contains(.shouldResume) {
                resumeOnMain()
            } else {
                refreshRunningOnMain()
            }

        @unknown default:
            refreshRunningOnMain()
        }
    }

    private func handleRouteChange() {
        guard shouldRun else {
            refreshRunningOnMain()
            return
        }

        if player?.isPlaying != true {
            resumeOnMain()
        } else {
            refreshRunningOnMain()
        }
    }

    private func refreshRunningOnMain() {
        isRunning = player?.isPlaying ?? false
    }

    private func makeSilentWAVData() -> Data {
        let sampleRate: UInt32 = 8000
        let channelCount: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let blockAlign = channelCount * (bitsPerSample / 8)
        let byteRate = sampleRate * UInt32(blockAlign)
        let dataSize = byteRate

        var data = Data(capacity: 44 + Int(dataSize))
        appendASCII("RIFF", to: &data)
        appendUInt32(36 + dataSize, to: &data)
        appendASCII("WAVE", to: &data)

        appendASCII("fmt ", to: &data)
        appendUInt32(16, to: &data)
        appendUInt16(1, to: &data)
        appendUInt16(channelCount, to: &data)
        appendUInt32(sampleRate, to: &data)
        appendUInt32(byteRate, to: &data)
        appendUInt16(blockAlign, to: &data)
        appendUInt16(bitsPerSample, to: &data)

        appendASCII("data", to: &data)
        appendUInt32(dataSize, to: &data)
        data.append(Data(repeating: 0, count: Int(dataSize)))
        return data
    }

    private func appendASCII(_ string: String, to data: inout Data) {
        data.append(contentsOf: string.utf8)
    }

    private func appendUInt16(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
    }

    private func appendUInt32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(value & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8((value >> 16) & 0xff))
        data.append(UInt8((value >> 24) & 0xff))
    }
}
