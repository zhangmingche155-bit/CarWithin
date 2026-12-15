import Foundation
#if canImport(OpenCfMotoCore)
import OpenCfMotoCore

/// Runs the OpenCfMoto session engine found in the 1.0.86 source lineage.
/// The existing output/encoder calls remain synchronous; socket handlers and pull queues are the real engine.
final class EasyConnLegacyBridge: VideoFrameSource, @unchecked Sendable {
    private let condition = NSCondition()
    private let frames = FrameQueue(capacity: 6)
    private let localIP: String
    private let targetIP: String
    private let port: UInt16
    private let phone: TailingPhoneInfo
    private let log: (String) -> Void
    private var link: EasyConnLink?
    private var eventTask: Task<Void, Never>?
    private var subscription: UUID?
    private var closed = false
    private var failure: Error?
    private let profile: BikeProfileID
    private var canvas: VideoCanvas?
    private var started = false
    private var requests = 0
    private var queued = 0
    private var sent = 0
    private var stateText = "未启动"

    init(localIP: String, targetIP: String, port: UInt16, phone: TailingPhoneInfo, profile: BikeProfileID = .legacy,
         log: @escaping (String) -> Void) {
        self.localIP = localIP; self.targetIP = targetIP; self.port = port
        self.phone = phone; self.profile = profile; self.log = log
    }

    var mediaSize: PxcConnection.MediaSize {
        condition.lock(); defer { condition.unlock() }
        let size = canvas ?? .defaultLandscape
        return .init(width: size.width, height: size.height, fps: 30)
    }

    var hasWrittenVideo: Bool {
        condition.lock(); defer { condition.unlock() }
        return sent > 0
    }

    var diagnosticState: String {
        condition.lock(); defer { condition.unlock() }
        return "EasyConn legacy：状态=\(stateText)，画布=\(canvas.map { "\($0.width)×\($0.height)" } ?? "未收到")，开流=\(started)，待处理拉帧=\(requests)，提交队列=\(queued)，已写入TCP=\(sent)，关键帧门=\(frames.isGateClosed)，关闭=\(closed)"
    }

    func start() throws {
        guard !targetIP.isEmpty, targetIP != localIP else {
            throw TailingError.protocolFailure("未找到有效的仪表地址")
        }
        let signer = try SecKeyHuidSigner()
        let interfaces = InterfaceAddresses.current().filter { $0.ipv4 == localIP }
        var options = LinkOptions()
        let address = localIP
        options.interfaceProvider = { InterfaceAddresses.current().filter { $0.ipv4 == address } }
        options.wifiInterfaceName = interfaces.first?.name
        options.timings.errorRearmInterval = nil
        options.timings.portScanRange = port...port
        options.encoderParameters = { _, _ in
            EncoderParameters(bitrate: 6_000_000, frameRate: 30, keyframeIntervalSeconds: 1,
                              forceBaseline: true, repeatLastFrameAfter: 0.35)
        }
        let config = LinkConfiguration(profileOverride: profile,
            phone: PhoneIdentity(phoneUUID: UUID().uuidString.lowercased(), phoneBrand: "Apple", phoneModel: phone.model,
                                 phoneOsVersion: "35", bluetoothName: "飞Car"),
            localHost: localIP, dashHost: targetIP, maxReconnectAttempts: 0, framePullTimeout: 3)
        let network = SelectedNetwork(localIP: localIP, targetIP: targetIP, port: port)
        let engine = EasyConnLink(configuration: config, network: network, frameSource: self,
                                  signer: signer, gateway: targetIP, options: options)
        let sub = OpenCfMotoCore.Log.shared.subscribe { [weak self] line in
            self?.log("[EasyConn legacy] " + LogRedactor.redact(line.formatted()))
        }
        condition.lock()
        guard !closed else { condition.unlock(); OpenCfMotoCore.Log.shared.unsubscribe(sub); throw TailingError.closed }
        subscription = sub; link = engine
        eventTask = Task { [weak self] in
            for await event in engine.events {
                guard !Task.isCancelled else { break }
                self?.handle(event)
            }
        }
        log("[EasyConn legacy] 启动：本机=\(localIP)，仪表=\(targetIP):\(port)，控制/媒体=OpenCfMoto，profile=\(profile.rawValue)，6Mbps/30FPS/Baseline3.1")
        engine.start()
        let deadline = Date().addingTimeInterval(30)
        while !closed && failure == nil && (canvas == nil || !started) {
            if !condition.wait(until: deadline) {
                let detail = stateText
                condition.unlock()
                close()
                throw TailingError.timeout("EasyConn legacy 等待画布/开流，最后阶段：\(detail)")
            }
        }
        defer { condition.unlock() }
        try checkLocked()
    }

    private func handle(_ event: LinkEvent) {
        condition.lock()
        guard !closed else { condition.unlock(); return }
        var message: String?
        switch event {
        case .state(let state):
            stateText = state.description
            message = "[EasyConn 阶段] \(state.description)"
            if case .failed(let error) = state { failure = TailingError.protocolFailure(error.description) }
        case .canvas(let value): canvas = value
        case .mediaStarted: started = true
        case .stats(let stats):
            sent = stats.framesSent
            message = "[EasyConn 发送统计] 已写入TCP=\(stats.framesSent)帧 / \(stats.bytesSent)字节，关键帧=\(stats.keyframesSent)，空拉帧=\(stats.missedPulls)；TCP写入不等于仪表已显示"
        case .dashIdentified(let info):
            message = "[EasyConn 仪表] \(info.huName)，channel=\(info.channel)，profile=\(info.profile.rawValue)"
        default: break
        }
        condition.broadcast(); condition.unlock()
        if let message { log(message) }
    }

    func prepare(canvas next: VideoCanvas, parameters: EncoderParameters) {
        condition.lock()
        if let previous = canvas, previous.width != next.width || previous.height != next.height {
            failure = TailingError.protocolFailure("仪表会话内修改画布，请重新开启输出")
        }
        canvas = next
        condition.broadcast(); condition.unlock()
    }
    func resynchronize() {
        frames.resynchronize()
        condition.lock(); requests = 0; condition.broadcast(); condition.unlock()
    }
    func nextFrame(timeout: TimeInterval) async -> EncodedFrame? {
        notePull()
        return await frames.next(timeout: timeout)
    }
    private func notePull() {
        condition.lock(); requests += 1; condition.broadcast(); condition.unlock()
    }
    func mediaStopped() {
        condition.lock(); started = false; requests = 0; condition.broadcast(); condition.unlock()
        frames.resynchronize()
    }
    func waitForH264Request() throws {
        condition.lock(); defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(10)
        while requests == 0 && !closed && failure == nil {
            if !condition.wait(until: deadline) { throw TailingError.timeout("EasyConn legacy 未收到仪表114拉帧请求，阶段：\(stateText)") }
        }
        try checkLocked()
        requests -= 1
    }
    func sendH264(_ data: Data, keyframe: Bool) throws {
        try checkHealth()
        guard data.count > 4, data.count <= 8 * 1024 * 1024, data.prefix(4) == Data([0,0,0,1]) else {
            throw TailingError.protocolFailure("EasyConn H.264 Annex B 无效")
        }
        frames.push(EncodedFrame(accessUnit: data, isKeyframe: keyframe))
        condition.lock(); queued += 1; condition.unlock()
    }
    func checkHealth() throws {
        condition.lock(); defer { condition.unlock() }; try checkLocked()
    }
    private func checkLocked() throws {
        if let failure { throw failure }
        if closed { throw TailingError.closed }
    }
    func close() {
        condition.lock()
        guard !closed else { condition.unlock(); return }
        closed = true
        let engine = link; link = nil
        let task = eventTask; eventTask = nil
        let sub = subscription; subscription = nil
        condition.broadcast(); condition.unlock()
        engine?.stop(); task?.cancel(); frames.close()
        if let sub { OpenCfMotoCore.Log.shared.unsubscribe(sub) }
        log("[EasyConn 恢复] 本轮连接已关闭，10920/10921/10922 监听已释放")
    }

    /// Preserve the user's exact destination/port; the engine's discovery retries cannot probe other hosts.
    private final class SelectedNetwork: NetworkProvider, @unchecked Sendable {
        let provider: POSIXNetworkProvider
        let targetIP: String
        let port: UInt16
        init(localIP: String, targetIP: String, port: UInt16) {
            self.targetIP = targetIP; self.port = port
            // Hotspot restarts can replace the interface while keeping the same IPv4.
            // Resolve the current interface for each socket, never retain its old index.
            provider = POSIXNetworkProvider(options: .init(bindHost: localIP,
                interfaceProvider: { InterfaceAddresses.current().filter { $0.ipv4 == localIP } }))
        }
        func listen(port: UInt16) async throws -> any StreamListener { try await provider.listen(port: port) }
        func connect(host: String, port: UInt16, timeout: TimeInterval) async throws -> any ByteStream {
            guard host == targetIP else { throw TransportError.failed("已固定用户指定仪表地址") }
            return try await provider.connect(host: host, port: self.port, timeout: timeout)
        }
    }
}
#endif