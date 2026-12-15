import Foundation

/// 春风 CFMOTO 仪表（MotoPlay / EasyConn / PXC）会话。
///
/// 拓扑和台铃/极核不同，是官方 APP 实车抓包确认的那一套：
/// 1. 手机是服务端，监听 10920（视频）/10921（媒体）/10922（控制）；
/// 2. 手机向 仪表:10930 发一次探测帧（0x70000010），仪表回 {"status":true} 后手机主动断开；
/// 3. 仪表反过来连回手机的三个端口，在 10922 上驱动控制握手（通道选择、身份、SN 校验）；
/// 4. 10921 上仪表下发采集配置与开流请求，10920 上仪表用 114 逐帧"拉"裸 H.264。
final class PxcConnection: @unchecked Sendable {
    enum Variant: Equatable {
        case standard, ns150la, ns125la, ns150gx25, yilianTravel, qj600RS, ufr150vvl, easyConnLegacy, zontes150D, cfmoto800MTX, voge250RR, nwt150Pro2025

        var packageName: String? { self == .ns125la || usesWakeProbe ? "com.sundirohonda.app" : nil }
        var reverseMediaPorts: (media: UInt16, video: UInt16) { self == .zontes150D ? (10711, 10710) : (10921, 10920) }
        var skipsEasyConnDiscovery: Bool { self == .ns150la || self == .ns150gx25 || self == .zontes150D || self == .cfmoto800MTX }
        var usesWakeProbe: Bool { self == .ns150la || self == .ns150gx25 }
        var respondsToEveryPull: Bool { self == .ns150la || self == .ns150gx25 || self == .zontes150D || self == .voge250RR }
        /// 800MT-X 需要主动保活。赛 600RS 多轮在开流后约 7 秒断线，复用相同的保活流程。
        var sendsControlHeartbeat: Bool { self == .cfmoto800MTX || self == .qj600RS }
    }

    struct MediaSize: Equatable {
        let width: Int
        let height: Int
        let fps: Int
    }

    private enum Port {
        static let control: UInt16 = 10922
        static let probe: UInt16 = 10930
    }

    private enum Command {
        static let channelControl: UInt32 = 0x10000
        static let channelData: UInt32 = 0x20000
        static let clientInfo: UInt32 = 0x10010
        static let nightMode: UInt32 = 0x10200
        static let phoneCapabilities: UInt32 = 0x10040
        static let querySpeed: UInt32 = 0x10690
        static let channelAuth: UInt32 = 0x103b0
        static let checkSN: UInt32 = 0x103e0
        static let serialResult: UInt32 = 0x201c0
        static let serialResultAck: UInt32 = 0x201c1
        static let queryStatus: UInt32 = 0x10430
        static let queryTime: UInt32 = 0x10450
        static let updateNotice: UInt32 = 0x104a0
        static let syncTime: UInt32 = 0x10600
        static let queryWeather: UInt32 = 0x10630
        static let instrumentLog: UInt32 = 0x10780
        static let clientInfoAck: UInt32 = 0x10040
        static let switchFront: UInt32 = 0x201d0
        static let heartbeat: UInt32 = 0x70000000
        static let heartbeatAck: UInt32 = 0x70000001
        static let probe: UInt32 = 0x70000010
        static let probeAck: UInt32 = 0x70000011

        static let configCapture: UInt16 = 16
        static let getVersion: UInt16 = 48
        static let mediaHeartbeat: UInt16 = 64
        static let configExtend: UInt16 = 96
        static let dataStart: UInt16 = 112
        static let dataNext: UInt16 = 114
    }

    #if canImport(OpenCfMotoCore)
    private var legacy: EasyConnLegacyBridge?
    #endif

    private let localIP: String
    private var targetIP: String
    private var probePort: UInt16 = Port.probe
    private var discoveryPackage: String?
    private let packageOverride: String?
    private let discoversEasyConn: Bool
    private let variant: Variant
    private let acknowledgesChannelAuth: Bool
    private let acknowledgesInstrumentLog: Bool
    private let phone: TailingPhoneInfo
    private let dashboard: String
    private let identityProvider: () throws -> TailingIdentity
    private let log: (String) -> Void
    private let heartbeatInterval: TimeInterval

    private let condition = NSCondition()
    private var resources: [TailingSocket] = []
    private var heartbeatTimers: [ObjectIdentifier: DispatchSourceTimer] = [:]
    private var closed = false
    private var failure: Error?
    private var identity: TailingIdentity?
    private var huid: String?
    private var signedMediaIdentity: Data?
    private var video: TailingSocket?
    /// 10922 上收到 0x00020000 的那条连接（P2C 主动推送通道）。
    private var p2cChannel: TailingSocket?
    private var pendingSwitchFront = false
    private var configured = false
    private var mediaStarted = false
    private var pendingFrameRequests = 0
    private var mediaGeneration = 0
    // Serialize the 112 acknowledgement with replies on 10920, without holding condition
    // across socket writes. After a restart is acknowledged, an old pull cannot emit a frame.
    private let vogeVideoLock = NSLock()
    private var vogeControlSocket: TailingSocket?
    private var vogeMediaSocket: TailingSocket?
    private var vogeHeartbeatDestinations: Set<UInt16> = []
    private var vogeHeartbeat: DispatchSourceTimer?

    var streamGeneration: Int {
        condition.lock(); defer { condition.unlock() }
        return mediaGeneration
    }
    private var negotiated = MediaSize(width: 800, height: 384, fps: 30)
    private var framesSent = 0
    private var lastFrameRequestAt: TimeInterval?
    private var heartbeatAcknowledged: Set<ObjectIdentifier> = []

    init(localIP: String, targetIP: String, phone: TailingPhoneInfo, dashboard: String,
         identityProvider: @escaping () throws -> TailingIdentity = TailingIdentity.load,
         discoversEasyConn: Bool = false,
         variant: Variant = .standard,
         acknowledgesChannelAuth: Bool = false,
         acknowledgesInstrumentLog: Bool = false,
         packageOverride: String? = nil,
         heartbeatInterval: TimeInterval = 2.0,
         usesAdvancedEasyConnProfile: Bool = false,
         log: @escaping (String) -> Void) {
        self.heartbeatInterval = heartbeatInterval
        self.packageOverride = packageOverride
        self.discoversEasyConn = discoversEasyConn
        self.variant = variant
        self.acknowledgesChannelAuth = acknowledgesChannelAuth
        self.acknowledgesInstrumentLog = acknowledgesInstrumentLog
        self.localIP = localIP
        self.targetIP = targetIP
        self.phone = phone
        self.dashboard = dashboard
        self.identityProvider = identityProvider
        self.log = log
        #if canImport(OpenCfMotoCore)
        if variant == .easyConnLegacy {
            let destination = targetIP.isEmpty ? (Self.gateway(for: localIP) ?? "") : targetIP
            legacy = EasyConnLegacyBridge(localIP: localIP, targetIP: destination, port: Port.probe,
                                          phone: phone, profile: usesAdvancedEasyConnProfile ? .nkAdvanced : .legacy, log: log)
        }
        #endif
    }

    /// 仪表在媒体配置里要求的实际编码尺寸（已按 16 对齐）。
    var mediaSize: MediaSize {
        #if canImport(OpenCfMotoCore)
        if let legacy { return legacy.mediaSize }
        #endif
        condition.lock(); defer { condition.unlock() }
        return negotiated
    }

    var hasWrittenLegacyVideo: Bool {
        #if canImport(OpenCfMotoCore)
        return legacy?.hasWrittenVideo ?? false
        #else
        return false
        #endif
    }

    /// 由本机 IP 推出来的仪表网关地址：春风仪表热点固定把仪表放在网关（.1）。
    static func gateway(for localIP: String) -> String? {
        var parts = localIP.split(separator: ".").map(String.init)
        guard parts.count == 4, Int(parts[3]) != nil else { return nil }
        parts[3] = "1"
        return parts.joined(separator: ".")
    }

    static func ns150laRetryAddress(initial: String, current: String?) -> String? {
        guard let current, let expectedGateway = gateway(for: initial),
              current != expectedGateway, gateway(for: current) == expectedGateway else { return nil }
        return current
    }

    struct CaptureConfiguration {
        let size: MediaSize
        let reportedFPS: UInt32?
        let encoder: UInt32
        let extensionFlag: UInt8?
        let yilian: Bool

        var replyPayload: Data {
            var payload = Data()
            payload.appendLE(encoder)
            payload.appendLE(UInt16(size.width))
            payload.appendLE(UInt16(size.height))
            if !yilian, let extensionFlag { payload.append(extensionFlag) }
            return payload
        }
    }

    static func captureConfiguration(_ body: Data, variant: Variant = .standard) throws -> CaptureConfiguration {
        // The fork accepts older short configurations and unspecified FPS (zero).
        // Encoding is a peer protocol field, not a proven 0/2-only enumeration.
        guard body.count >= 4 else { throw TailingError.protocolFailure("仪表媒体配置缺少完整尺寸") }
        let width = Int(body.uint16LE(0)), height = Int(body.uint16LE(2))
        let validBounds: Bool
        if variant == .cfmoto800MTX {
            validBounds = (240...1920).contains(width) && (240...1920).contains(height) && width * height <= 1920 * 1080
        } else {
            validBounds = (240...1920).contains(width) && (240...1080).contains(height)
        }
        guard validBounds else {
            throw TailingError.protocolFailure("仪表媒体尺寸超出安全范围：\(width)×\(height)")
        }
        let reportedFPS = body.count >= 8 ? body.uint32LE(4) : nil
        let minimumFPS: UInt32 = variant == .ns125la ? 10 : 1
        let fallbackFPS = variant == .ns125la ? 24 : (width == 800 && height == 386 ? 25 : 30)
        let fps = reportedFPS.flatMap { (minimumFPS...60).contains($0) ? Int($0) : nil } ?? fallbackFPS
        let encoder = body.count >= 12 ? body.uint32LE(8) : 2
        let requestedExtension = body.count >= 30 ? body[body.startIndex + 29] : 0
        let extensionFlag: UInt8?
        switch variant {
        case .easyConnLegacy, .standard, .nwt150Pro2025, .qj600RS, .ns150gx25, .ufr150vvl, .cfmoto800MTX, .voge250RR: extensionFlag = requestedExtension
        case .yilianTravel, .zontes150D: extensionFlag = nil
        case .ns150la: extensionFlag = nil
        case .ns125la: extensionFlag = requestedExtension == 0 ? nil : requestedExtension
        }
        let yilian = variant == .yilianTravel
        let evenHeight = variant == .voge250RR ? height & ~1 : height + height % 2
        let size = (yilian || variant == .cfmoto800MTX)
            ? MediaSize(width: width & ~15, height: height & ~15, fps: fps)
            : MediaSize(width: width & ~1, height: evenHeight, fps: fps)
        let replyEncoder: UInt32
        switch variant {
        case .easyConnLegacy, .standard, .nwt150Pro2025, .qj600RS, .ns150gx25, .ufr150vvl, .cfmoto800MTX: replyEncoder = encoder == 0 ? 2 : encoder
        case .ns150la, .ns125la: replyEncoder = 3
        case .zontes150D: replyEncoder = 2
        case .yilianTravel: replyEncoder = 0
        case .voge250RR: replyEncoder = 2
        }
        return CaptureConfiguration(size: size, reportedFPS: reportedFPS, encoder: replyEncoder,
                                    extensionFlag: extensionFlag, yilian: yilian)
    }

    static func validatedMediaSize(_ body: Data) throws -> MediaSize {
        try captureConfiguration(body).size
    }

    func start() throws {
        #if canImport(OpenCfMotoCore)
        if let legacy { try legacy.start(); return }
        #endif
        #if !canImport(OpenCfMotoCore)
        if variant == .easyConnLegacy { throw TailingError.protocolFailure("EasyConn legacy requires OpenCfMotoCore") }
        #endif
        if discoversEasyConn {
            // NS150LA and NS150GX (2025) hotspots use the fixed PXC probe port without mDNS.
            if !variant.skipsEasyConnDiscovery, let endpoint = EasyConnDiscovery.find(
                expected: targetIP.isEmpty ? nil : targetIP, decodesVogeTXT: variant == .voge250RR),
                variant != .nwt150Pro2025 || TailingDiscovery.isOnSameSubnet(localIP: localIP, peerIP: endpoint.address) {
                targetIP = endpoint.address; probePort = endpoint.port; discoveryPackage = endpoint.package
                log("EasyConn mDNS：\(endpoint.address):\(endpoint.port)，\(endpoint.package)")
            } else {
                if targetIP.isEmpty { targetIP = Self.gateway(for: localIP) ?? "" }
                log("EasyConn 未发现 mDNS，尝试用户地址/网关的 10930 完整握手；失败不会视为已找到仪表")
            }
            guard !targetIP.isEmpty, targetIP != localIP else { throw TailingError.protocolFailure("未找到仪表地址") }
        }
        if variant == .nwt150Pro2025, !TailingDiscovery.isOnSameSubnet(localIP: localIP, peerIP: targetIP) {
            throw TailingError.protocolFailure(CWL("仪表 IP 不在当前 Wi-Fi 网段，请清空仪表 IP 后重试。"))
        }
        let loaded = try identityProvider()
        if variant == .ns150la {
            log("\(dashboard) PXC 公钥指纹 SHA256/64=\(try NS150LAIdentity.fingerprint(loaded))")
        }
        condition.lock(); identity = loaded; condition.unlock()

        var listeners: [(UInt16, TailingSocket)] = []
        for port in [Port.control, variant.reverseMediaPorts.media, variant.reverseMediaPorts.video] {
            let server = try tracked(TailingSocket.create())
            try server.listen(localIP: localIP, port: port)
            listeners.append((port, server))
        }
        for (port, server) in listeners {
            DispatchQueue.global(qos: .userInitiated).async { [self] in accept(server, port: port) }
        }
        log("\(dashboard) TCP 已监听 \(localIP):\(Port.control)/\(variant.reverseMediaPorts.media)/\(variant.reverseMediaPorts.video)，正在探测仪表")

        if variant == .voge250RR { startVogeHeartbeat() }
        let deadline: Date
        if variant.usesWakeProbe {
            deadline = Date().addingTimeInterval(20)
            try wakeNS150LA(until: deadline)
        } else {
            try probe()
            deadline = Date().addingTimeInterval(20)
        }
        condition.lock()
        defer { condition.unlock() }
        while !closed && failure == nil && (huid == nil || !configured || !mediaStarted || video == nil) {
            if !condition.wait(until: deadline) {
                if variant.usesWakeProbe {
                    let stages = "身份已回应=\(huid != nil)，媒体已配置=\(configured)，收到开流请求=\(mediaStarted)，视频已回连=\(video != nil)"
                    throw TailingError.timeout("仪表未完成媒体协商（\(stages)），请确认仪表停在「手机互联」页面并退出官方投屏")
                }
                throw TailingError.timeout("仪表未完成媒体协商，请确认仪表停在「手机互联」页面并退出官方投屏")
            }
        }
        try checkLocked()
        log("\(dashboard) 媒体协商完成，\(negotiated.width)×\(negotiated.height)@\(negotiated.fps)，等待仪表逐帧请求")
    }

    private func probe() throws {
        var lastError: Error?
        for attempt in 1...4 {
            do {
                let socket = try TailingSocket.create()
                defer { socket.close() }
                try socket.connect(localIP: localIP, remoteIP: targetIP, port: probePort, timeout: 3)
                try exchangeProbe(on: socket, attempt: attempt)
                return
            } catch {
                lastError = error
                log("\(dashboard) 探测仪表\(targetIP):\(Port.probe) 第 \(attempt) 次失败：\(error.localizedDescription)")
                if let tailing = error as? TailingError, case .system(_, let code) = tailing, code == EPERM {
                    log("系统拒绝访问局域网（EPERM）。请到 iPhone「设置 → 隐私与安全性 → 本地网络」把 飞Car 打开后重试。")
                }
                if attempt < 4 { Thread.sleep(forTimeInterval: 1.2) }
            }
        }
        throw lastError ?? TailingError.timeout("探测仪表")
    }

    private func exchangeProbe(on socket: TailingSocket, attempt: Int, deadline: Date? = nil) throws {
        func timeout(_ fallback: TimeInterval) -> TimeInterval {
            guard let deadline else { return fallback }
            return max(0.001, min(fallback, deadline.timeIntervalSinceNow))
        }
        let body = try TailingProtocol.json(["phoneType": variant == .zontes150D ? "iOS" : "Android", "packageName": packageOverride ?? variant.packageName ?? discoveryPackage ?? phone.package])
        try socket.write(TailingProtocol.control(Command.probe, payload: body), timeout: timeout(5))
        let reply = try TailingProtocol.readControl { try socket.readExactly($0, timeout: timeout(4)) }
        let text = String(data: reply.payload, encoding: .utf8) ?? ""
        log("\(dashboard) 探测#\(attempt) ← 0x\(String(format: "%08x", reply.command)) \(text)")
        guard reply.command == Command.probeAck, try TailingProtocol.object(reply.payload)["status"] as? Bool == true else {
            throw TailingError.protocolFailure("仪表拒绝了投屏探测：\(text)")
        }
        log("\(dashboard) 仪表同意投屏，正在等它回连 \(Port.control)/\(variant.reverseMediaPorts.media)/\(variant.reverseMediaPorts.video)")
    }

    private func wakeNS150LA(until deadline: Date) throws {
        var attempt = 0
        var lastError: Error?
        while try !waitForNS150LAIdentity(until: Date()), deadline.timeIntervalSinceNow > 0 {
            attempt += 1
            let nextProbe = min(deadline, Date().addingTimeInterval(2))
            do {
                let socket = try tracked(TailingSocket.create())
                defer { socket.close() }
                try socket.connect(localIP: localIP, remoteIP: targetIP, port: probePort,
                                   timeout: max(0.001, nextProbe.timeIntervalSinceNow))
                try exchangeProbe(on: socket, attempt: attempt, deadline: nextProbe)
                return
            } catch {
                if try waitForNS150LAIdentity(until: Date()) { return }
                if let tailing = error as? TailingError, case .system(_, let code) = tailing,
                   code == EPERM || code == EADDRNOTAVAIL { throw error }
                lastError = error
                log("\(dashboard) 唤醒探测 \(localIP) → \(targetIP):\(probePort) 第 \(attempt) 次失败：\(error.localizedDescription)")
                if try waitForNS150LAIdentity(until: nextProbe) { return }
            }
        }
        if try waitForNS150LAIdentity(until: Date()) { return }
        throw lastError ?? TailingError.timeout("唤醒探测 10930")
    }

    /// The instrument may connect before its wake response reaches us. Only a completed
    /// identity exchange counts here; the idle 10922 push socket cannot satisfy the wait.
    private func waitForNS150LAIdentity(until deadline: Date) throws -> Bool {
        condition.lock()
        defer { condition.unlock() }
        while huid == nil && !closed && failure == nil {
            if !condition.wait(until: deadline) { break }
        }
        try checkLocked()
        return huid != nil
    }

    // MARK: - 反向连接

    private func accept(_ server: TailingSocket, port: UInt16) {
        do {
            while true {
                let socket = try tracked(server.accept(remoteIP: targetIP))
                log("\(dashboard) ★ 仪表回连 TCP\(port)（来自 \(targetIP)）")
                if port == variant.reverseMediaPorts.video {
                    condition.lock()
                    if video == nil && !closed { video = socket; condition.broadcast() }
                    else {
                        if variant == .voge250RR {
                            condition.unlock()
                            socket.close()
                            continue
                        }
                        socket.close()
                        // Sundiro Honda instruments with pull pacing treat a closed video socket as a session failure.
                        if variant.respondsToEveryPull {
                            condition.unlock()
                            continue
                        }
                    }
                    condition.unlock()
                }
                if variant == .voge250RR {
                    condition.lock()
                    // The dashboard can open TCP10922 twice. Match the Android
                    // session and route keepalives to the latest connection.
                    if port == Port.control || port == variant.reverseMediaPorts.media {
                        if port == Port.control { vogeControlSocket = socket }
                        else { vogeMediaSocket = socket }
                        vogeHeartbeatDestinations.remove(port)
                    }
                    condition.unlock()
                }
                DispatchQueue.global(qos: .userInitiated).async { [self] in serve(socket, port: port) }
            }
        } catch { fail(error) }
    }

    private func startVogeHeartbeat() {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 1, repeating: .seconds(1))
        timer.setEventHandler { [weak self] in
            self?.sendVogeHeartbeats()
        }
        condition.lock()
        if !closed { vogeHeartbeat = timer }
        else { timer.cancel() }
        timer.resume()
        condition.unlock()
    }

    private func sendVogeHeartbeats() {
        condition.lock()
        let destinations = [(Port.control, vogeControlSocket), (variant.reverseMediaPorts.media, vogeMediaSocket)]
        condition.unlock()
        guard let packet = try? TailingProtocol.control(Command.heartbeat) else { return }
        for (port, destination) in destinations {
            guard let socket = destination else { continue }
            do {
                try socket.write(packet, timeout: 0.5)
            } catch {
                if !isClosed { log("\(dashboard) TCP\(port) 心跳发送失败：\(error.localizedDescription)") }
                continue
            }
            condition.lock()
            let current = port == Port.control ? vogeControlSocket : vogeMediaSocket
            let first = !closed && current === socket && vogeHeartbeatDestinations.insert(port).inserted
            condition.unlock()
            if first { log("\(dashboard) TCP\(port) 新连接已发送心跳") }
        }
    }

    private func serve(_ socket: TailingSocket, port: UInt16) {
        defer { if port == Port.control && variant.sendsControlHeartbeat { stopHeartbeat(for: socket) } }
        do {
            if port == Port.control {
                var readingHeader = true
                while true {
                    let request = try TailingProtocol.readControl { count in
                        defer { readingHeader = false }
                        return try socket.readExactly(count, waitForFirstByte: readingHeader)
                    }
                    readingHeader = true
                    try control(socket, request)
                }
            } else {
                var readingHeader = true
                while true {
                    let request = try TailingProtocol.readAuxiliary { count in
                        defer { readingHeader = false }
                        return try socket.readExactly(count, waitForFirstByte: readingHeader)
                    }
                    readingHeader = true
                    try media(socket, port: port, request)
                }
            }
        } catch {
            if variant == .voge250RR {
                condition.lock()
                let current = !closed && (video === socket || vogeControlSocket === socket || vogeMediaSocket === socket)
                condition.unlock()
                if !current { return }
            }
            // 已启用保活的档位在活动视频链路收到 EOF 时也需要重连。
            let failOnClose = (port == variant.reverseMediaPorts.video && (variant.respondsToEveryPull || (variant.sendsControlHeartbeat && isCurrentVideo(socket))))
                || (port == Port.control && variant.sendsControlHeartbeat && hasHeartbeat(for: socket))
            if let tailing = error as? TailingError, case .closed = tailing,
               !failOnClose || isClosed { return }
            if !isClosed {
                let detail = condition.withLock { streamProgress }
                log("\(dashboard) TCP\(port) 链路中断：\(error.localizedDescription) · \(detail)")
            }
            condition.lock()
            if p2cChannel === socket { p2cChannel = nil }
            condition.unlock()
            fail(error)
        }
    }

    // MARK: - 控制面

    private func control(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws {
        switch request.command {
        case Command.channelControl:
            try reply(socket, request, payload: Data())
            if variant.usesWakeProbe { log("\(dashboard) 主控制通道握手 0x00010000 → 0x00010001") }
            if variant.sendsControlHeartbeat { startControlHeartbeat(socket, label: "CAR_CTRL") }
        case Command.channelData:
            try reply(socket, request, payload: Data())
            if variant == .zontes150D {
                try socket.write(TailingProtocol.control(0x202d0, identifier: 4))
                let display = ["width": phone.width, "height": phone.height, "mode": 2, "displayRotation": 0]
                try socket.write(TailingProtocol.control(0x20020, identifier: 8, payload: TailingProtocol.json(display)))
                break
            }
            if variant.sendsControlHeartbeat { startControlHeartbeat(socket, label: "CAR_DATA") }
            guard variant == .ns125la else { break }
            // 收到 0x00020000 的这条 10922 连接就是 P2C 主动推送通道。
            condition.lock()
            p2cChannel = socket
            let pending = pendingSwitchFront
            pendingSwitchFront = false
            condition.unlock()
            log("\(dashboard) P2C 通道就绪（0x00020000）")
            if pending { try sendSwitchFront(socket) }
        case Command.clientInfo:
            try clientInfo(socket, request)
        case Command.querySpeed:
            log("\(dashboard) 仪表查询链路速度：\(String(data: request.payload, encoding: .utf8) ?? "")")
            try reply(socket, request, payload: Data())
        case Command.channelAuth where acknowledgesChannelAuth:
            try socket.write(TailingProtocol.control(request.command &+ 1, identifier: request.identifier))
            log("\(dashboard) 通道热点/鉴权信息 0x000103b0（\(request.payload.count) 字节，已脱敏）→ 回空确认 0x000103b1")
        case Command.checkSN:
            try checkSerialNumber(socket, request)
        case Command.clientInfoAck where variant == .nwt150Pro2025:
            try reply(socket, request, payload: Data())
            log("\(dashboard) NWT 控制确认 0x00010041")
        case Command.clientInfoAck where variant == .ns125la:
            log("\(dashboard) 仪表下发 0x00010040：\(String(data: request.payload, encoding: .utf8) ?? "")")
            try reply(socket, request, payload: Data())
            log("\(dashboard) → 已回 0x00010041")
        case Command.clientInfoAck where variant == .voge250RR,
             0x10740 where variant == .voge250RR,
             0x10780 where variant == .voge250RR:
            try reply(socket, request, payload: Data())
        case Command.queryStatus where variant == .qj600RS || variant == .yilianTravel,
             Command.queryTime where variant == .qj600RS || variant == .yilianTravel:
            try travelClockReply(socket, request)
        case Command.nightMode where variant == .zontes150D:
            try reply(socket, request, payload: Data())
            log("升仕 150D 已确认 0x10200 日夜状态")
        case Command.queryTime where variant == .zontes150D:
            let utc = Int64(Date().timeIntervalSince1970 * 1_000)
            let zone = TimeZone.current
            try reply(socket, request, payload: try TailingProtocol.json([
                "time": utc, "currentTime": utc + Int64(zone.secondsFromGMT()) * 1_000,
                "currentTimeZone": zone.identifier
            ]))
        case Command.syncTime where variant == .cfmoto800MTX:
            try travelClockReply(socket, request)
        case Command.queryTime where variant == .ns125la || variant == .nwt150Pro2025
            || variant == .cfmoto800MTX || variant == .voge250RR:
            log("\(dashboard) 仪表请求同步时间")
            try reply(socket, request, payload: try Self.queryTimeReply())
        case Command.heartbeat &+ 1 where variant == .voge250RR: break
        case Command.heartbeat:
            try reply(socket, request, payload: Data())
        case Command.heartbeatAck where variant.sendsControlHeartbeat:
            let key = ObjectIdentifier(socket)
            let first = condition.withLock {
                heartbeatTimers[key] != nil && heartbeatAcknowledged.insert(key).inserted
            }
            if first { log("\(dashboard) TCP10922 收到该控制连接的首个保活应答") }
        case Command.serialResultAck where variant == .cfmoto800MTX:
            break
        case Command.phoneCapabilities where variant.usesWakeProbe,
             Command.queryStatus where variant.usesWakeProbe,
             Command.queryWeather where variant.usesWakeProbe:
            try reply(socket, request, payload: Data())
        case Command.updateNotice where variant.usesWakeProbe || variant == .cfmoto800MTX || variant == .voge250RR:
            // Match the instrument's empty acknowledgement without opening an update session.
            try reply(socket, request, payload: Data())
            log("\(dashboard) 收到 0x000104a0，已回复空确认 0x000104a1")
        case Command.queryTime where variant.usesWakeProbe:
            try reply(socket, request, payload: Self.timePayload())
        case Command.instrumentLog where acknowledgesInstrumentLog:
            try socket.write(TailingProtocol.control(request.command &+ 1, identifier: request.identifier))
            log("\(dashboard) 已确认仪表运行日志（0x00010781）")
        case 0x107a0 where variant == .ufr150vvl, 0x10630 where variant == .ufr150vvl:
            try reply(socket, request, payload: Data())
        default:
            log(String(format: "\(dashboard) 控制通道未命名命令 0x%08x（%d 字节）",
                       request.command, request.payload.count))
            if (variant == .ns125la || variant == .ns150gx25 || variant == .qj600RS || variant == .yilianTravel || variant == .cfmoto800MTX), Self.needsGenericAck(request.command) {
                try reply(socket, request, payload: Data())
                log(String(format: "\(dashboard) → 已回 0x%08x", request.command &+ 1))
            }
        }
    }

    private func travelClockReply(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws {
        let replyCommand = request.command &+ 1
        let payload = request.payload
        let length = max(45, payload.count)
        var out = Data(repeating: 0, count: length)
        let copyLength = min(payload.count, length)
        if copyLength > 0 { out.replaceSubrange(0..<copyLength, with: payload.prefix(copyLength)) }
        if payload.count < 16 {
            var head = Data()
            head.appendLE(Int32(-2)); head.appendLE(Int32(0))
            head.appendLE(Int32(1)); head.appendLE(Int32(0))
            out.replaceSubrange(0..<16, with: head)
        }
        var stamp = ""
        if payload.count >= 16 {
            let end = min(payload.count, 16 + 29)
            stamp = String(decoding: payload[16..<end], as: UTF8.self)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\0 "))
        }
        let year = Int(stamp.prefix(4)) ?? 0
        let echo = payload.count >= 16 && !stamp.isEmpty && !(1969...1971).contains(year)
        if !echo {
            let now = Date()
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            formatter.locale = Locale(identifier: "en_US_POSIX")
            let milliseconds = Int((now.timeIntervalSince1970 * 1000).truncatingRemainder(dividingBy: 1000))
            let text = formatter.string(from: now) + String(format: ".%03d000000", milliseconds)
            let bytes = Array(text.utf8).prefix(29)
            if bytes.count > 0 { out.replaceSubrange(16..<(16 + bytes.count), with: bytes) }
        }
        try socket.write(TailingProtocol.control(replyCommand, payload: out))
        log("\(dashboard) 仪表时间查询（\(payload.count) 字节）→ 回 0x\(String(replyCommand, radix: 16))（\(out.count) 字节，\(echo ? "回显" : "本机时间")）")
    }

    private func clientInfo(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws {
        let encoded = String(data: request.payload, encoding: .utf8) ?? ""
        if variant != .voge250RR { log("\(dashboard) ★ 仪表自报身份：\(encoded.prefix(240))") }
        guard let object = try? TailingProtocol.object(request.payload) else {
            log("\(dashboard) 仪表身份不是 JSON，跳过")
            return
        }
        let name = (object["HUName"] ?? object["huName"]).map { "\($0)" } ?? "-"
        guard let huid = (object["HUID"] ?? object["huid"]).map({ "\($0)" }), !huid.isEmpty else {
            throw TailingError.protocolFailure("仪表自报身份缺少 HUID")
        }
        condition.lock(); let identity = self.identity; condition.unlock()
        guard let identity else { throw TailingError.closed }
        let supportFunction = (object["supportFunction"] as? NSNumber)?.intValue ?? 0
        let signature = try identity.sign(huid)
        var replyObject: [String: Any] = [
            "pxcVersion": "1.0.2",
            "phoneUUID": identity.phoneID,
            "phoneBrand": "Apple",
            "phoneModel": phone.model,
            "phoneOsVersion": phone.systemVersion,
            "phoneOs": variant.packageName == nil ? "iOS" : "Android",
            "package": packageOverride ?? variant.packageName ?? (variant == .cfmoto800MTX ? discoveryPackage : nil) ?? phone.package,
            "versionCode": variant == .ns125la ? 100 : phone.versionCode,
            "token": 0,
            "pubkey": try identity.publicKey().base64EncodedString(),
            "encryptedHUID": signature.base64EncodedString(),
            "bluetoothName": "飞Car",
            "supportH264IFrame": true,
            "supportFunction": variant == .cfmoto800MTX ? 128 : (variant == .ns125la ? supportFunction : 0),
            "appVersionFingerPrint": variant == .ns125la ? "1.0.0" : "carwithin"
        ]
        if variant == .cfmoto800MTX { replyObject["supportSyncCorrectTime"] = false }
        if variant.packageName != nil { replyObject["supportFunctionEx"] = 0 }
        if variant == .zontes150D {
            condition.lock()
            signedMediaIdentity = signature
            condition.unlock()
        }
        try reply(socket, request, payload: try TailingProtocol.json(replyObject))
        condition.lock()
        self.huid = huid
        condition.broadcast()
        condition.unlock()
        let channel = object["channel"].map { "\($0)" } ?? "-"
        let flavor = object["flavor"].map { "\($0)" } ?? "-"
        if variant == .voge250RR {
            log("\(dashboard) 已回应仪表身份请求")
        } else {
            log("\(dashboard) 仪表型号=\(name) HUID=\(huid) channel=\(channel) flavor=\(flavor)，已回应本机 RSA 身份")
        }
    }

    private func checkSerialNumber(_ socket: TailingSocket, _ request: TailingProtocol.Control) throws {
        let text = String(data: request.payload, encoding: .utf8) ?? ""
        let object = (try? TailingProtocol.object(request.payload)) ?? [:]
        let sn = object["sn"].map { "\($0)" } ?? ""
        if variant != .voge250RR { log("\(dashboard) SN 校验：\(text)") }
        if variant != .ns150la { try reply(socket, request, payload: Data()) }
        let result: [String: Any] = ["isOk": true, "errCode": 0, "errMsg": "", "id": sn,
                                     "client_set": (variant == .ns150la || variant == .ns150gx25) ? "" : "easy_conn"]
        let identifier = variant == .voge250RR ? request.identifier : 0
        try socket.write(TailingProtocol.control(Command.serialResult, identifier: identifier, payload: try TailingProtocol.json(result)))
        log("\(dashboard) → SN 校验通过")
    }

    /// 车机规则：未命名的偶数命令回 cmd+1；应答（奇数）、错误/推送（0x80/0x60 段）和固定例外不回。
    static func needsGenericAck(_ command: UInt32) -> Bool {
        if command & 1 == 1 { return false }
        let high = command & 0xff00_0000
        if high == 0x8000_0000 || high == 0x6000_0000 { return false }
        switch command {
        case 0x0004_0010, 0x0003_0020, 0x0003_0030, 0x0003_0040, 0x0001_02b0: return false
        default: return true
        }
    }

    /// 仪表同步时间请求的回复，字段与官方 Carman SDK 一致。
    static func queryTimeReply() throws -> Data {
        let now = Date()
        let zone = TimeZone.current
        let utcMilliseconds = Int64((now.timeIntervalSince1970 * 1000).rounded())
        let localMilliseconds = utcMilliseconds + Int64(zone.secondsFromGMT(for: now)) * 1000
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = "dd.MM.yyyy HH:mm:ss:SSS"
        return try TailingProtocol.json([
            "time": utcMilliseconds,
            "currentTime": localMilliseconds,
            "currentTimeZone": zone.identifier,
            "dateTime": formatter.string(from: now)
        ])
    }

    /// 本田：回完采集配置后，在 10922 P2C 通道推 0x000201D0，车机才切到镜像页开始拉帧。
    private func sendSwitchFront(_ socket: TailingSocket) throws {
        try socket.write(TailingProtocol.control(Command.switchFront, payload: Data()))
        log("\(dashboard) → 已发 0x000201d0 SWITCH_FRONT")
    }

    private func reply(_ socket: TailingSocket, _ request: TailingProtocol.Control, payload: Data) throws {
        try socket.write(Self.controlReplyFrame(to: request, variant: variant, payload: payload))
    }

    static func controlReplyFrame(to request: TailingProtocol.Control, variant: Variant, payload: Data) throws -> Data {
        let isNWTReply = variant == .nwt150Pro2025
            && (request.command == Command.clientInfoAck || request.command == Command.queryTime)
        let echoesIdentifier = isNWTReply || variant == .ns150gx25 || variant == .zontes150D || variant == .voge250RR
        return try TailingProtocol.control(request.command &+ 1,
                                           identifier: echoesIdentifier ? request.identifier : 0, payload: payload)
    }

    static func timePayload(now: Date = Date(), timeZone: TimeZone = .current) throws -> Data {
        let milliseconds = Int64(now.timeIntervalSince1970 * 1_000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "dd.MM.yyyy HH:mm:ss:SSS"
        return try TailingProtocol.json([
            "time": milliseconds,
            "currentTime": milliseconds + Int64(timeZone.secondsFromGMT(for: now)) * 1_000,
            "currentTimeZone": timeZone.identifier,
            "dateTime": formatter.string(from: now)
        ])
    }

    // MARK: - 媒体面

    private func media(_ socket: TailingSocket, port: UInt16, _ request: TailingProtocol.Auxiliary) throws {
        switch request.command {
        case Command.configCapture:
            let body = request.payload
            log("\(dashboard) 媒体配置 command=16，长度=\(body.count)，原始字节=\(body.prefix(64).map { String(format: "%02x", $0) }.joined())")
            if variant == .zontes150D {
                let expected = condition.withLock { signedMediaIdentity }
                guard body.count >= 32, let expected,
                      Data(base64Encoded: body.dropFirst(32), options: .ignoreUnknownCharacters) == expected else {
                    throw TailingError.protocolFailure("升仕 150D 媒体身份回显不匹配")
                }
            }
            let capture = try Self.captureConfiguration(body, variant: variant)
            let size = capture.size
            let width = Int(body.uint16LE(0)), height = Int(body.uint16LE(2))
            let fps = size.fps, encoder = capture.encoder
            let alignedWidth = size.width, alignedHeight = size.height
            condition.lock()
            let changed = configured && (negotiated.width != size.width || negotiated.height != size.height)
            condition.unlock()
            guard !changed else { throw TailingError.protocolFailure("仪表会话内媒体尺寸发生变化，请重新连接") }
            try socket.write(TailingProtocol.auxiliary(Command.configCapture + 1, token: variant == .yilianTravel ? 0 : request.token, payload: capture.replyPayload))
            if variant == .ns125la {
                condition.lock()
                let target = p2cChannel
                if target == nil { pendingSwitchFront = true }
                condition.unlock()
                if let target { try sendSwitchFront(target) }
                else { log("\(dashboard) P2C 通道尚未就绪，SWITCH_FRONT 待补发") }
            }
            condition.lock()
            negotiated = MediaSize(width: alignedWidth, height: alignedHeight, fps: fps > 0 ? fps : 30)
            configured = true
            condition.broadcast()
            condition.unlock()
            log("\(dashboard) 仪表要求 \(width)×\(height)，原始帧率=\(capture.reportedFPS.map(String.init) ?? "缺省")，帧率参考=\(fps)，回应编码字段=\(encoder) → 回 17（\(alignedWidth)×\(alignedHeight)）")
        case Command.getVersion:
            var payload = Data()
            payload.appendLE(UInt32(3))
            payload.appendLE(UInt32(1))
            try socket.write(TailingProtocol.auxiliary(Command.getVersion + 1, token: request.token, payload: payload))
        case Command.mediaHeartbeat:
            try socket.write(TailingProtocol.auxiliary(Command.mediaHeartbeat + 1, token: request.token, payload: Data()))
        case Command.configExtend:
            let payload = try TailingProtocol.json(["state": 0])
            try socket.write(TailingProtocol.auxiliary(Command.configExtend + 1, token: request.token, payload: payload))
            log("\(dashboard) 扩展采集配置 \(request.payload.count) 字节 → 回 97")
        case Command.dataStart:
            if variant == .voge250RR {
                try vogeVideoLock.withLock {
                    let current = try condition.withLock {
                        try checkLocked()
                        guard socket === vogeMediaSocket || socket === video else { return false }
                        guard configured else { throw TailingError.protocolFailure("仪表在媒体配置前请求开流") }
                        mediaGeneration += 1
                        pendingFrameRequests = 0
                        condition.broadcast()
                        return true
                    }
                    guard current else { return }
                    try socket.write(TailingProtocol.auxiliary(Command.dataStart + 1, token: request.token, payload: Data()))
                    condition.withLock {
                        mediaStarted = true
                        condition.broadcast()
                    }
                }
                log("\(dashboard) 仪表要求开流，已回 113（等待仪表逐帧拉画面）")
                return
            }
            condition.lock()
            guard configured else { condition.unlock(); throw TailingError.protocolFailure("仪表在媒体配置前请求开流") }
            condition.unlock()
            try socket.write(TailingProtocol.auxiliary(Command.dataStart + 1, token: request.token, payload: Data()))
            condition.lock()
            mediaStarted = true; condition.broadcast(); condition.unlock()
            log("\(dashboard) 仪表要求开流，已回 113（等待仪表逐帧拉画面）")
        case Command.dataNext:
            condition.lock()
            if variant == .voge250RR, !(socket === vogeMediaSocket || socket === video) {
                condition.unlock()
                return
            }
            // These instruments expect a reply for every pull.
            if variant == .voge250RR && pendingFrameRequests >= 64 {
                condition.unlock()
                throw TailingError.protocolFailure("无极 250RR 拉帧请求积压")
            }
            pendingFrameRequests = variant.respondsToEveryPull ? pendingFrameRequests + 1 : 1
            lastFrameRequestAt = ProcessInfo.processInfo.systemUptime
            condition.broadcast()
            condition.unlock()
        default:
            log(String(format: "\(dashboard) 媒体通道 TCP%d 未命名命令 %d（%d 字节）",
                       Int(port), Int(request.command), request.payload.count))
        }
    }

    // MARK: - 逐帧发送

    @discardableResult
    func waitForH264Request() throws -> Int {
        #if canImport(OpenCfMotoCore)
        if let legacy { try legacy.waitForH264Request(); return 0 }
        #endif
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(10)
        while !closed && failure == nil && pendingFrameRequests == 0 {
            if !condition.wait(until: deadline) {
                throw TailingError.timeout("等待仪表逐帧拉取画面 · \(streamProgress)")
            }
        }
        try checkLocked()
        pendingFrameRequests -= 1
        return mediaGeneration
    }

    func hasQueuedVogePull(generation: Int) -> Bool {
        condition.withLock { mediaGeneration == generation && pendingFrameRequests > 0 }
    }

    @discardableResult
    func sendVogeVideo(_ accessUnit: Data?, keyframe: Bool = false, generation: Int) throws -> Bool {
        try vogeVideoLock.withLock {
            guard streamGeneration == generation else { return false }
            if let accessUnit {
                try sendH264(accessUnit, keyframe: keyframe)
            } else {
                try sendEmptyFrame()
            }
            return true
        }
    }

    func sendH264(_ accessUnit: Data, keyframe: Bool = false) throws {
        #if canImport(OpenCfMotoCore)
        if let legacy { try legacy.sendH264(accessUnit, keyframe: keyframe); return }
        #endif
        guard accessUnit.count > 4, accessUnit.count <= 8 * 1_024 * 1_024,
              accessUnit.prefix(4) == Data([0, 0, 0, 1]) else {
            throw TailingError.protocolFailure("H.264 Annex B 帧无效或过长")
        }
        let count = condition.withLock { framesSent }
        var packet = Data()
        if variant == .zontes150D {
            packet = try TailingProtocol.h264(accessUnit, includePrefix: count == 0)
        } else {
            packet.appendLE(UInt32(accessUnit.count))
            packet.append(accessUnit)
        }
        try writeVideo(packet)
        condition.lock()
        let sentCount = framesSent + 1
        framesSent = sentCount
        condition.unlock()
        if sentCount <= 3 {
            let head = accessUnit.prefix(8).map { String(format: "%02x", $0) }.joined(separator: " ")
            log("\(dashboard) 第 \(sentCount) 帧 \(accessUnit.count) 字节 关键帧=\(keyframe) 头=[\(head)]")
        } else if sentCount % 60 == 0 {
            log("\(dashboard) 第 \(sentCount) 帧 \(accessUnit.count) 字节 已送")
        }
        if sentCount == 1, variant == .ns125la {
            condition.lock(); let target = p2cChannel; condition.unlock()
            if let target { try sendSwitchFront(target) }
        }
    }

    func sendEmptyFrame() throws {
        #if canImport(OpenCfMotoCore)
        if let legacy { try legacy.checkHealth(); return }
        #endif
        try writeVideo(Data(repeating: 0, count: 4))
    }

    private func writeVideo(_ packet: Data) throws {
        condition.lock()
        guard let socket = video, !closed else { condition.unlock(); throw TailingError.closed }
        condition.unlock()
        do {
            try socket.write(packet)
        } catch {
            throw terminalError(or: TailingError.channel("发送 H.264", error))
        }
    }

    private var isClosed: Bool { condition.lock(); defer { condition.unlock() }; return closed }

    /// Access with condition held.
    private var streamProgress: String {
        let lastPull = lastFrameRequestAt.map {
            String(format: "距上次拉帧 %.1f 秒", ProcessInfo.processInfo.systemUptime - $0)
        } ?? "尚未收到拉帧请求"
        return "已发送 \(framesSent) 帧，\(lastPull)"
    }

    private func isCurrentVideo(_ socket: TailingSocket) -> Bool {
        condition.lock(); defer { condition.unlock() }
        return video === socket
    }

    private func hasHeartbeat(for socket: TailingSocket) -> Bool {
        condition.lock(); defer { condition.unlock() }
        return heartbeatTimers[ObjectIdentifier(socket)] != nil
    }

    /// 在仪表选定的 10922 通道上主动发 0x70000000，避免仪表因静默约 7 秒复位整个会话。
    private func startControlHeartbeat(_ socket: TailingSocket, label: String) {
        let interval = max(0.05, heartbeatInterval)
        let key = ObjectIdentifier(socket)
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "CarWithin.pxc.heartbeat.\(label)"))
        timer.schedule(deadline: .now() + interval, repeating: interval)
        var beats = 0
        timer.setEventHandler { [weak self, weak socket] in
            guard let self, let socket else { return }
            do {
                try socket.write(TailingProtocol.control(Command.heartbeat), timeout: min(5, max(1.5, interval * 2)))
                beats += 1
                if beats == 1 || beats % 30 == 0 { self.log("\(self.dashboard) → \(label) 心跳 #\(beats)") }
            } catch {
                self.stopHeartbeat(for: socket)
                guard !self.isClosed else { return }
                self.log("\(self.dashboard) \(label) 心跳发送失败：\(error.localizedDescription)")
                self.fail(TailingError.channel("发送\(label)保活心跳", error))
            }
        }
        condition.lock()
        let shouldStart = !closed && heartbeatTimers[key] == nil
        if shouldStart { heartbeatTimers[key] = timer }
        condition.unlock()
        // 先 resume 再 cancel，避免释放未激活的 dispatch source。
        timer.resume()
        if shouldStart {
            log("\(dashboard) 已启动 \(label) 主动心跳（0x70000000，间隔 \(String(format: "%.1f", interval))s）")
        } else {
            timer.cancel()
        }
    }

    private func stopHeartbeat(for socket: TailingSocket) {
        condition.lock()
        let timer = heartbeatTimers.removeValue(forKey: ObjectIdentifier(socket))
        heartbeatAcknowledged.remove(ObjectIdentifier(socket))
        condition.unlock()
        timer?.cancel()
    }

    func checkHealth() throws {
        #if canImport(OpenCfMotoCore)
        if let legacy { try legacy.checkHealth(); return }
        #endif
        condition.lock()
        defer { condition.unlock() }
        try checkLocked()
    }

    private func checkLocked() throws {
        if let failure { throw failure }
        if closed { throw TailingError.closed }
    }

    private func terminalError(or fallback: Error) -> Error {
        do { try checkHealth() } catch { return error }
        return fallback
    }

    private func tracked(_ socket: TailingSocket) throws -> TailingSocket {
        condition.lock()
        defer { condition.unlock() }
        if closed { socket.close(); throw TailingError.closed }
        resources.append(socket)
        return socket
    }

    private func fail(_ error: Error) {
        condition.lock()
        let shouldFail = !closed && failure == nil
        if shouldFail { failure = error }
        condition.unlock()
        if shouldFail { close() }
    }

    func close() {
        #if canImport(OpenCfMotoCore)
        if let legacy { legacy.close(); return }
        #endif
        condition.lock()
        if closed { condition.unlock(); return }
        closed = true
        p2cChannel = nil
        vogeControlSocket = nil
        vogeMediaSocket = nil
        vogeHeartbeat?.cancel()
        vogeHeartbeat = nil
        pendingSwitchFront = false
        let sockets = resources
        resources.removeAll()
        let timers = Array(heartbeatTimers.values)
        heartbeatTimers.removeAll()
        heartbeatAcknowledged.removeAll()
        condition.broadcast()
        condition.unlock()
        timers.forEach { $0.cancel() }
        sockets.forEach { $0.close() }
    }
}
