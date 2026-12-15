import Accelerate
import CoreImage
import Darwin
import Foundation
import Network
import UIKit
import VideoToolbox

/// ZXMOTO 仪表（EYLink / EryaNet）的输出规格。
///
/// 820R 的「投屏导航」走 EYLink：手机加入仪表热点（`iteAP` 或 `ZXMOTO-…`）后直连仪表网关 `.1`：
/// - TCP 11111：镜像通道（官方 Android App 在无蓝牙/手动连热点时走 TCP），
///   收 `OK` 画面参数、发 `MIRROR_START` 与 H.264 帧；
/// - TCP 11113：控制通道，收发 `EY` JSON 帧（可选，本实现只用来读日志）。
///
/// 仪表尺寸由 `OK` 包协商，默认值只用于 MIRROR_START 的初始请求。
struct EylinkProfile: Equatable {
    let width: Int
    let height: Int
    let fps: Int
    let bitrate: Int
    let label: String

    /// 820R 仪表 `OK` 包实测：镜像窗口 **800×368** @ 30 FPS、3000 kbps。
    /// 这里声明的是 CarPlay 画布：按镜像窗口等比放大 2 倍为 **1600×736**，手机以超宽布局
    /// 原生渲染，再精确缩小 0.5 交给仪表；避免出现左右黑边。真实编码尺寸始终以仪表
    /// `OK` 包回报值为准。
    ///
    /// 这套 EYLink 输出只服务 820R；500RR 使用 `ZxMotoOutput` 的 25/26 款预设。
    static let zxmoto820r = EylinkProfile(width: 1600, height: 736, fps: 30, bitrate: 4_000_000,
                                          label: "张雪 820R")

    /// MIRROR_START 携带的是手机屏幕像素尺寸（官方 Android 用 WindowUtil 的值，
    /// 长边压到 2560 以内）；仪表据此选择镜像布局，真正编码尺寸由 `OK` 包决定。
    static func mirrorRequest(width: Int, height: Int) -> (width: Int, height: Int) {
        var w = width
        var h = height
        let longest = max(w, h)
        if longest > 2560 {
            let scale = 2560.0 / Double(longest)
            w = Int((Double(w) * scale).rounded())
            h = Int((Double(h) * scale).rounded())
        }
        w -= w % 2
        h -= h % 2
        return (max(160, w), max(160, h))
    }

    var encodeWidth: Int { width - width % 2 }
    var encodeHeight: Int { height % 2 == 0 ? height : height + 1 }
    var title: String { "\(width)×\(height)" }
}

/// EYLink 的 12 字节包头 + payload。
///
/// 头部固定为 `AA BB CC func 00 00 00 00`，payload 长度是 bytes[8..12] 的小端
/// uint32；payload 从 byte12 开始。视频 payload 是 `uint32LE 时间戳 + Annex-B H.264`。
private enum EylinkPacket {
    static let videoFunction: UInt8 = 0
    static let mirrorStartFunction: UInt8 = 4
    static let mirrorStopFunction: UInt8 = 5
    static let widthHeightFunction: UInt8 = 6

    static func packet(function: UInt8, payload: Data = Data()) -> Data {
        var data = Data([0xAA, 0xBB, 0xCC, function, 0, 0, 0, 0])
        // 头部固定 12 字节：8 字节魔数/功能码 + 4 字节 payload 长度。
        // payload 为空时长度字段保持 0（MIRROR_STOP 就是 12 字节空包）。
        appendUInt32(UInt32(payload.count), to: &data)
        data.append(payload)
        return data
    }

    static func mirrorStart(width: Int, height: Int) -> Data {
        var payload = Data()
        appendUInt16(UInt16(clamping: min(width, height)), to: &payload)
        appendUInt16(UInt16(clamping: max(width, height)), to: &payload)
        return packet(function: mirrorStartFunction, payload: payload)
    }

    /// WIDTH_HEIGHT（官方 Android 每 2 秒发一次当前手机窗口尺寸）。
    static func widthHeight(width: Int, height: Int) -> Data {
        var payload = Data()
        appendUInt16(UInt16(clamping: width), to: &payload)
        appendUInt16(UInt16(clamping: height), to: &payload)
        return packet(function: widthHeightFunction, payload: payload)
    }

    static func video(_ frame: Data, timestamp: UInt32) -> Data {
        var payload = Data()
        appendUInt32(timestamp, to: &payload)
        payload.append(frame)
        return packet(function: videoFunction, payload: payload)
    }

    /// EYLink 的数值字段全部是小端（官方 Android App 用 intTo2Bytes/intTo4Bytes 写入）。
    static func appendUInt16(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    static func appendUInt32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }
}

/// ZXMOTO 投屏输出：把 CarPlay 的 H.264 解回像素，缩放成仪表协商尺寸重新编码，
/// 再按 EYLink 的镜像协议逐帧发送。
///
/// 网络层使用 BSD socket（`TailingSocket`）而不是 `NWConnection`：iOS 18/26 上
/// `NWConnection` 在本地网络场景可能长时间停在 `.preparing/.waiting` 且不报错，
/// 连 SYN 都不发；BSD `connect()` 会直接返回 errno（拒绝/超时/不可达），便于现场排错。
final class EylinkOutput {
    private let queue: DispatchQueue
    private var session: Session?

    init(name: String = "eylink") {
        queue = DispatchQueue(label: "CarWithin.\(name)", qos: .userInitiated)
    }

    deinit { stop() }

    func start(localAddress: String?, targetAddress: String, profile: EylinkProfile,
               onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
               requestKeyframe: @escaping () -> Void) {
        stop()
        let next = Session(queue: queue, localAddress: localAddress, targetAddress: targetAddress,
                           profile: profile, onState: onState, onLog: onLog,
                           requestKeyframe: requestKeyframe)
        session = next
        next.start()
    }

    func append(_ data: Data, codec: VideoCodec, keyframe: Bool) {
        guard codec == .h264 else { return }
        session?.append(data, keyframe: keyframe)
    }

    /// 手动重置 EYLink 投屏链路（设置页「重置 EYLink 连接」）。
    func reconnectNow(reason: String = "手动重置 EYLink 链路") {
        session?.reconnectStream(reason: reason, force: true)
    }

    func stop() {
        guard let previous = session else { return }
        session = nil
        previous.cancel()
        queue.async { previous.close() }
    }

    private final class Session: @unchecked Sendable {
        let queue: DispatchQueue
        let localAddress: String?
        let targetAddress: String
        let profile: EylinkProfile
        let onState: (String) -> Void
        let onLog: (String) -> Void
        let requestKeyframe: () -> Void

        /// 镜像通道的收发线程（BSD socket 阻塞读）。
        private let networkQueue = DispatchQueue(label: "CarWithin.eylink.network", qos: .userInitiated)
        /// 控制通道独立线程，避免被镜像读循环阻塞。
        private let controlQueue = DispatchQueue(label: "CarWithin.eylink.control", qos: .utility)
        /// 所有 socket 写操作串行化（视频帧 / MIRROR_START / WIDTH_HEIGHT）。
        private let writeQueue = DispatchQueue(label: "CarWithin.eylink.write", qos: .userInitiated)
        private let lock = NSLock()
        private var cancelled = false
        private var acceptingFrames = true
        private var queued = 0
        private var skipping = false
        private var decoded: CVPixelBuffer?
        private var decodeError: Error?
        private var encoded: Result<H264EncodedFrame, Error>?
        private var inFlight = 0
        private var status = ""

        private var mirrorSocket: TailingSocket?
        private var controlSocket: TailingSocket?
        private var mirrorPending: [UInt8] = []
        private var mirrorReady = false
        private var mirrorAttempts = 0
        private var requestWidth: Int
        private var requestHeight: Int
        private var startTimer: DispatchSourceTimer?
        private var startAttempts = 0
        private var lastSizeReport: TimeInterval = 0
        private var reportedLocalNetworkHint = false

        private var encodeWidth: Int
        private var encodeHeight: Int
        private var encodedFPS: Int
        private var encodedBitrate: Int
        private var configured = false
        private var startTime: TimeInterval = 0
        private var firstFrame = true
        private var waitingForKeyFrameAfterLag = false
        private var carTime: Int?
        private var lastCarTimeAt: TimeInterval = 0

        private var decoder: TailingH264Decoder?
        private var encoder: H264Encoder?
        private var parameters = VideoParameterSets(codec: .h264)
        private var waitingForIDR = true
        private var latest: CVPixelBuffer?
        /// 仅用于宽高比不一致的兜底路径（正常 1600×736 → 800×368 走 vImage，不经过 CoreImage）。
        private lazy var compositor = CIContext(options: [.cacheIntermediates: false])
        private var lastKeyframe = -Double.infinity
        private var lastCodecFailure = -Double.infinity
        /// 缩放入口复用的像素缓冲池：避免每帧 CVPixelBufferCreate 造成的内存增长。
        private var fittedPool: CVPixelBufferPool?
        private var fittedDimensions: (width: Int, height: Int)?
        /// 运行统计（每 5 秒写日志，便于实车判断内存是否稳定）。
        private var decodeCount = 0
        private var encodeCount = 0
        private var skipCount = 0
        private var decoderRebuilds = 0
        private var encoderRebuilds = 0
        private var pipelineRebuilds = 0
        private var lastStatsLog: TimeInterval = 0
        private var lastMemoryCheck: TimeInterval = 0
        private var lastPipelineRebuild: TimeInterval = -Double.infinity
        /// 仪表心跳与视频发送统计，用于定位“仪表画面卡死/心跳变慢”。
        private var lastDashHeartbeat: TimeInterval = -Double.infinity
        private var dashHeartbeatCount = 0
        private var lastGapHintLog: TimeInterval = -Double.infinity
        private var sentFrames = 0
        private var sentBytes = 0
        private var sendErrors = 0
        private var sendErrorStreak = 0
        private var lastReconnect: TimeInterval = -Double.infinity
        private var reconnectCount = 0

        init(queue: DispatchQueue, localAddress: String?, targetAddress: String, profile: EylinkProfile,
             onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
             requestKeyframe: @escaping () -> Void) {
            self.queue = queue
            self.localAddress = localAddress
            self.targetAddress = targetAddress
            self.profile = profile
            self.encodeWidth = profile.encodeWidth
            self.encodeHeight = profile.encodeHeight
            self.encodedFPS = profile.fps
            self.encodedBitrate = profile.bitrate
            self.onState = onState
            self.onLog = onLog
            self.requestKeyframe = requestKeyframe
            let bounds = UIScreen.main.nativeBounds
            let screenWidth = Int(bounds.width)
            let screenHeight = Int(bounds.height)
            if screenWidth >= 160, screenHeight >= 160 {
                let request = EylinkProfile.mirrorRequest(width: screenWidth, height: screenHeight)
                requestWidth = request.width
                requestHeight = request.height
            } else {
                requestWidth = profile.width
                requestHeight = profile.height
            }
        }

        func start() {
            report("正在连接\(profile.label)仪表…")
            let localText = localAddress ?? "未检测到"
            onLog("EYLink 目标 \(targetAddress)：镜像 TCP 11111、控制 TCP 11113；本机 Wi-Fi 地址 \(localText)")
            if localAddress?.isEmpty != false {
                onLog("未检测到本机 Wi-Fi 地址：请先在 设置 → Wi-Fi 加入仪表热点（iteAP 或 ZXMOTO-…）再启动")
            }
            networkQueue.async { [self] in runMirror() }
            controlQueue.async { [self] in runControl() }
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                encodeLoop()
            }
            queue.asyncAfter(deadline: .now() + 12) { [weak self] in
                guard let self, self.active, !self.mirrorReady, !self.configured else { return }
                self.report("ZXMOTO 仪表未连接：请确认已加入仪表热点（iteAP 或 ZXMOTO-…），并查看连接日志里的 errno 提示")
            }
        }

        private var active: Bool { lock.withLock { !cancelled } }

        func cancel() {
            lock.withLock { cancelled = true; acceptingFrames = false }
            stopStartTimer()
            if let socket = mirrorSocket {
                writeQueue.async {
                    try? socket.write(EylinkPacket.packet(function: EylinkPacket.mirrorStopFunction))
                    socket.close()
                }
            }
            controlSocket?.close()
        }

        func close() {
            lock.withLock { acceptingFrames = false }
            stopStartTimer()
            mirrorSocket?.close()
            mirrorSocket = nil
            controlSocket?.close()
            controlSocket = nil
            decoder?.invalidate()
            decoder = nil
            encoder?.invalidate()
            encoder = nil
            latest = nil
        }

        // MARK: - EYLink 连接（BSD TCP，带 errno 诊断）

        /// 本机绑定地址：优先使用已探测到的 Wi-Fi IPv4；没有时交给系统选路。
        private var bindAddress: String {
            guard let localAddress, !localAddress.isEmpty else { return "0.0.0.0" }
            return localAddress
        }

        private func runMirror() {
            while active {
                do {
                    let socket = try TailingSocket.create()
                    mirrorSocket = socket
                    mirrorPending.removeAll()
                    mirrorAttempts += 1
                    onLog("EYLink 镜像 TCP \(bindAddress) → \(targetAddress):11111 连接中（第 \(mirrorAttempts) 次）…")
                    try socket.connect(localIP: bindAddress, remoteIP: targetAddress, port: 11111, timeout: 3)
                    mirrorAttempts = 0
                    mirrorReady = true
                    report("EYLink 镜像通道已连接，正在请求仪表开启投屏…")
                    onLog("EYLink 镜像 TCP 11111 已连接")
                    beginStartTimer()
                    readMirror(socket)
                } catch {
                    mirrorReady = false
                    stopStartTimer()
                    guard active else { return }
                    onLog("EYLink 镜像连接失败：\(describeSocketError(error))")
                    if Self.isPermissionError(error) { noteLocalNetworkBlocked() }
                    if mirrorAttempts >= 3 {
                        report("ZXMOTO 仪表 11111 连接失败：\(describeSocketError(error))")
                        mirrorAttempts = 0
                    }
                }
                guard active else { return }
                Thread.sleep(forTimeInterval: 2)
            }
        }

        private func mirrorNext(_ socket: TailingSocket, count: Int) throws -> [UInt8] {
            var result: [UInt8] = []
            if !mirrorPending.isEmpty {
                let take = min(count, mirrorPending.count)
                result.append(contentsOf: mirrorPending.prefix(take))
                mirrorPending.removeFirst(take)
            }
            if result.count < count {
                let rest = try socket.readExactly(count - result.count, timeout: 1)
                result.append(contentsOf: rest)
            }
            return result
        }

        private func readMirror(_ socket: TailingSocket) {
            while active, mirrorSocket === socket {
                do {
                    let head = try mirrorNext(socket, count: 2)
                    if head[0] == 0x4F, head[1] == 0x4B {
                        let body = try mirrorNext(socket, count: 11)
                        let packet = [0x4F, 0x4B] + body
                        queue.async { [weak self] in self?.handleOK(packet) }
                    } else if head[0] == 0x54, head[1] == 0x50 {
                        _ = try mirrorNext(socket, count: 13)
                        onLog("EYLink 仪表使用 TP 旧格式，暂不支持")
                    } else if head[0] == 0xAA, head[1] == 0xBB {
                        let tail = try mirrorNext(socket, count: 2)
                        guard tail[0] == 0xCC, tail[1] == 0x0F else { continue }
                        let lengthBytes = try mirrorNext(socket, count: 8)
                        let length = Int(lengthBytes[4]) | Int(lengthBytes[5]) << 8
                            | Int(lengthBytes[6]) << 16 | Int(lengthBytes[7]) << 24
                        guard length >= 0, length <= 2048 else { continue }
                        if length > 0 {
                            let payload = try mirrorNext(socket, count: length)
                            queue.async { [weak self] in self?.handleHeartbeat(payload) }
                        }
                    } else {
                        // 未知字节：丢掉一个继续同步，避免脏数据把后续 OK 包卡住。
                        mirrorPending.insert(head[1], at: 0)
                    }
                } catch {
                    if let text = error as? TailingError, case .timeout = text { continue }
                    guard active, mirrorSocket === socket else { return }
                    mirrorReady = false
                    stopStartTimer()
                    onLog("EYLink 镜像通道中断：\(describeSocketError(error))")
                    return
                }
            }
        }

        private func runControl() {
            while active {
                do {
                    let socket = try TailingSocket.create()
                    controlSocket = socket
                    try socket.connect(localIP: bindAddress, remoteIP: targetAddress, port: 11113, timeout: 3)
                    onLog("EYLink 控制 TCP 11113 已连接")
                    readControl(socket)
                } catch {
                    guard active else { return }
                    onLog("EYLink 控制通道失败：\(describeSocketError(error))")
                    if Self.isPermissionError(error) { noteLocalNetworkBlocked() }
                }
                guard active else { return }
                Thread.sleep(forTimeInterval: 2)
            }
        }

        private func readControl(_ socket: TailingSocket) {
            while active, controlSocket === socket {
                do {
                    let head = try socket.readExactly(2, timeout: 1)
                    guard head[0] == 0x45, head[1] == 0x59 else { continue }
                    let lengths = try socket.readExactly(8, timeout: 2)
                    let jsonLength = Int(lengths[0]) << 24 | Int(lengths[1]) << 16
                        | Int(lengths[2]) << 8 | Int(lengths[3])
                    let extraLength = Int(lengths[4]) << 24 | Int(lengths[5]) << 16
                        | Int(lengths[6]) << 8 | Int(lengths[7])
                    guard jsonLength >= 0, jsonLength <= 1 << 20,
                          extraLength >= 0, extraLength <= 1 << 20 else { continue }
                    var json = Data()
                    if jsonLength > 0 { json = try socket.readExactly(jsonLength, timeout: 2) }
                    if extraLength > 0 { _ = try socket.readExactly(extraLength, timeout: 2) }
                    if let text = String(data: json, encoding: .utf8), !text.isEmpty {
                        onLog("EYLink 控制消息：\(text.prefix(300))")
                    }
                } catch {
                    if let text = error as? TailingError, case .timeout = text { continue }
                    guard active, controlSocket === socket else { return }
                    onLog("EYLink 控制通道中断：\(describeSocketError(error))")
                    return
                }
            }
        }

        private func describeSocketError(_ error: Error) -> String {
            if let socketError = error as? TailingError {
                switch socketError {
                case .system(let operation, let code):
                    return "\(operation)失败 errno \(code)（\(Self.errnoText(code))）"
                case .timeout(let operation):
                    return "\(operation)超时"
                case .closed:
                    return "连接被关闭"
                case .channel(let name, let error):
                    return "\(name)：\(error.localizedDescription)"
                case .protocolFailure(let text):
                    return text
                }
            }
            return error.localizedDescription
        }

        private static func errnoText(_ code: Int32) -> String {
            switch code {
            case ECONNREFUSED: return "仪表端口未开放或被拒绝，可能需官方 App/BLE 先触发投屏"
            case ETIMEDOUT: return "连接超时，目标 IP 无响应"
            case EHOSTUNREACH: return "主机不可达"
            case ENETUNREACH, ENETDOWN: return "网络不可达，请检查热点、网段与本地网络权限"
            case EPERM: return "权限被系统拒绝，请检查 设置 → 隐私与安全性 → 本地网络"
            case ECONNRESET: return "连接被重置"
            default: return "系统错误 \(code)"
            }
        }

        private static func isPermissionError(_ error: Error) -> Bool {
            guard let socketError = error as? TailingError,
                  case let .system(_, code) = socketError else { return false }
            return code == EPERM || code == ENETUNREACH || code == ENETDOWN
        }

        private func noteLocalNetworkBlocked() {
            guard !reportedLocalNetworkHint else { return }
            reportedLocalNetworkHint = true
            onLog("本地网络可能被系统拦截（errno \(EPERM)/\(ENETUNREACH)/\(ENETDOWN)）：请到 设置 → 隐私与安全性 → 本地网络 确认 飞Car 已允许；iOS 18/26 有“已授权仍报错”的已知问题，可重启 iPhone 后再试。")
        }

        private func handleOK(_ bytes: [UInt8]) {
            guard bytes.count >= 13, bytes[0] == 0x4F, bytes[1] == 0x4B else { return }
            func value(_ index: Int) -> Int { Int(bytes[index]) | Int(bytes[index + 1]) << 8 }
            let portraitWidth = value(2)
            let portraitHeight = value(4)
            let landscapeWidth = value(6)
            let landscapeHeight = value(8)
            let fps = Int(bytes[10])
            let bitrateKbps = value(11)
            onLog("EYLink OK 原始字节：\(bytes.map { String(format: "%02X", $0) }.joined(separator: " "))")
            onLog("EYLink OK 参数：portrait \(portraitWidth)×\(portraitHeight)，landscape \(landscapeWidth)×\(landscapeHeight)，fps \(fps)，\(bitrateKbps) kbps")
            let width = landscapeWidth > 0 && landscapeHeight > 0 ? landscapeWidth : portraitWidth
            let height = landscapeWidth > 0 && landscapeHeight > 0 ? landscapeHeight : portraitHeight
            guard width >= 160, height >= 160, fps > 0 else {
                onLog("EYLink 仪表返回了无效画面参数：\(width)×\(height) @ \(fps) FPS")
                return
            }
            guard !configured else { return }
            configured = true
            encodeWidth = max(160, width + width % 2)
            encodeHeight = max(160, height + height % 2)
            encodedFPS = max(1, min(60, fps))
            encodedBitrate = bitrateKbps > 0 ? bitrateKbps * 1000 : profile.bitrate
            lastKeyframe = -.infinity
            firstFrame = true
            waitingForIDR = true
            encoder?.invalidate()
            encoder = nil
            stopStartTimer()
            report("仪表已就绪 · \(encodeWidth)×\(encodeHeight) · \(encodedFPS) FPS")
            onLog("EYLink 编码参数：\(encodeWidth)×\(encodeHeight) @ \(encodedFPS) FPS，\(encodedBitrate) bps（CarPlay 画布 \(profile.width)×\(profile.height) → 仪表窗口 \(encodeWidth)×\(encodeHeight)，缩放 \(String(format: "%.3f", Double(encodeWidth) / Double(max(1, profile.width))))×）")
            requestKeyframe()
        }

        private static func eylinkInteger(_ value: Any?) -> Int? {
            if let number = value as? Int { return number }
            if let number = value as? Double { return Int(number) }
            if let text = value as? String, let number = Int(text) { return number }
            return nil
        }

        private var loggedRawHeartbeat = false

        private func handleHeartbeat(_ payload: [UInt8]) {
            guard let text = String(bytes: payload, encoding: .utf8),
                  let data = text.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data),
                  let json = object as? [String: Any] else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if lastDashHeartbeat > 0 {
                let gap = now - lastDashHeartbeat
                if gap > 6, now - lastGapHintLog > 10 {
                    lastGapHintLog = now
                    onLog(String(format: "EYLink 仪表心跳间隔异常：%.1f 秒（正常约 2 秒），仪表侧可能卡顿", gap))
                }
            }
            lastDashHeartbeat = now
            dashHeartbeatCount += 1
            if !loggedRawHeartbeat {
                loggedRawHeartbeat = true
                let preview = text.count > 300 ? String(text.prefix(300)) : text
                onLog("EYLink 心跳原文：\(preview)")
            }
            if let timestamp = Self.eylinkInteger(json["timestamp"]) {
                carTime = timestamp
                lastCarTimeAt = ProcessInfo.processInfo.systemUptime
            }
            if let version = json["ver"] as? String, !version.isEmpty {
                onLog("EYLink 仪表心跳 ver=\(version)")
            }
        }

        private func beginStartTimer() {
            guard !configured, startTimer == nil else { return }
            startAttempts = 0
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(500))
            timer.setEventHandler { [weak self] in self?.sendMirrorStart() }
            startTimer = timer
            timer.resume()
        }

        private func stopStartTimer() {
            startTimer?.setEventHandler {}
            startTimer?.cancel()
            startTimer = nil
        }

        private func sendMirrorStart() {
            guard active, !configured, mirrorReady, let socket = mirrorSocket else { return }
            startAttempts += 1
            if startAttempts > 15 {
                stopStartTimer()
                report("仪表未响应投屏请求（已重发 15 次 MIRROR_START），请确认仪表在投屏导航页面")
                return
            }
            if startAttempts == 1 {
                report("正在请求仪表开启投屏…")
            }
            // 官方 App 在每次 sendStartMirror 时都重置 startTime；视频时间戳必须与
            // 仪表心跳里的 carTime 用同一条时间轴，否则会永久进入“只发关键帧”的追帧模式。
            startTime = ProcessInfo.processInfo.systemUptime
            waitingForKeyFrameAfterLag = false
            let packet = EylinkPacket.mirrorStart(width: requestWidth, height: requestHeight)
            writeQueue.async { [weak self] in
                guard let self, self.active, self.mirrorSocket === socket else { return }
                do { try socket.write(packet) }
                catch { self.onLog("EYLink MIRROR_START 发送失败：\(self.describeSocketError(error))") }
            }
            if startAttempts == 1 {
                onLog("EYLink 已发送 MIRROR_START（\(requestWidth)×\(requestHeight)，等待仪表 OK）")
            }
        }

        // MARK: - 视频编码

        private func encodeLoop() {
            var nextFrame = ProcessInfo.processInfo.systemUptime
            while active {
                let ready = queue.sync { configured && latest != nil }
                if !ready {
                    Thread.sleep(forTimeInterval: 0.02)
                    continue
                }
                let (fps, width, height) = queue.sync { (encodedFPS, encodeWidth, encodeHeight) }
                let remaining = nextFrame - ProcessInfo.processInfo.systemUptime
                if remaining > 0 {
                    Thread.sleep(forTimeInterval: min(remaining, 0.04))
                    continue
                }
                nextFrame = ProcessInfo.processInfo.systemUptime + 1.0 / Double(max(1, fps))
                guard active else { break }
                let result = queue.sync { () -> H264EncodedFrame? in
                    guard active else { return nil }
                    maintainPipeline()
                    guard let image = latest else { return nil }
                    return encode(image, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: firstFrame)
                }
                if let result {
                    queue.sync {
                        firstFrame = false
                        sendVideo(result)
                        report("正在投屏 · \(width)×\(height) · H.264")
                    }
                }
            }
        }

        private func sendVideo(_ frame: H264EncodedFrame) {
            let elapsed = ProcessInfo.processInfo.systemUptime - startTime
            let timestamp = UInt32(truncatingIfNeeded: max(0, Int(elapsed * 1000)))
            if let carTime, carTime != 0 {
                let lag = abs(Int(timestamp) - carTime)
                if lag > 60_000 {
                    // 仪表的 timestamp 可能是另一个时钟域（例如 epoch 秒/毫秒）。
                    // 此时按官方“延迟 >2s 只发关键帧”会永久卡在关键帧，直接关闭追帧判断。
                    self.carTime = nil
                    onLog("EYLink 仪表时间戳与本地时间轴不同，已关闭追帧判断（仪表值 \(carTime)）")
                } else if lag > 2000 {
                    // 仪表时钟已经跑远：先丢非关键帧，等下一个 IDR 再恢复。
                    waitingForKeyFrameAfterLag = true
                }
            }
            if waitingForKeyFrameAfterLag {
                guard frame.isKeyframe else { return }
                waitingForKeyFrameAfterLag = false
            }
            let shouldSend = lock.withLock { () -> Bool in
                guard !cancelled, acceptingFrames else { return false }
                if inFlight > 10, !frame.isKeyframe { return false }
                inFlight += 1
                return true
            }
            guard shouldSend else { return }
            guard let socket = mirrorSocket, mirrorReady else {
                lock.withLock { inFlight -= 1 }
                return
            }
            // 官方 Android 每 2 秒补一个 WIDTH_HEIGHT，参考实现也把它放在首个 IDR 前。
            // 这里按横屏（长边在前）上报手机窗口尺寸，便于仪表决定镜像区域的摆放。
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastSizeReport >= 2 {
                lastSizeReport = now
                let landscapeWidth = max(requestWidth, requestHeight)
                let landscapeHeight = min(requestWidth, requestHeight)
                let report = EylinkPacket.widthHeight(width: landscapeWidth, height: landscapeHeight)
                writeQueue.async { [weak self] in
                    guard let self, self.active, self.mirrorSocket === socket else { return }
                    try? socket.write(report)
                }
            }
            let packet = EylinkPacket.video(frame.data, timestamp: timestamp)
            let packetBytes = packet.count
            writeQueue.async { [weak self] in
                guard let self else { return }
                defer { self.lock.withLock { self.inFlight -= 1 } }
                guard self.active, self.mirrorSocket === socket else { return }
                do {
                    try socket.write(packet)
                    self.lock.withLock {
                        self.sentFrames += 1
                        self.sentBytes += packetBytes
                        self.sendErrorStreak = 0
                    }
                } catch {
                    let streak = self.lock.withLock { () -> Int in
                        self.sendErrors += 1
                        self.sendErrorStreak += 1
                        return self.sendErrorStreak
                    }
                    self.onLog("EYLink 视频发送失败：\(self.describeSocketError(error))")
                    if streak >= 3 {
                        self.queue.async { [self] in
                            self.reconnectStream(reason: "连续 \(streak) 次视频写入失败")
                        }
                    }
                }
            }
        }

        // MARK: - H.264 解码 / 编码（与 CfmotoOutput 相同的管线）

        func append(_ data: Data, keyframe: Bool) {
            let (accepted, needsKeyframe) = lock.withLock {
                guard !cancelled, acceptingFrames else { return (false, false) }
                if queued >= 6 {
                    let request = !skipping
                    skipping = true
                    skipCount += 1
                    return (false, request)
                }
                guard !skipping || keyframe else { skipCount += 1; return (false, false) }
                skipping = false
                queued += 1
                return (true, false)
            }
            if needsKeyframe { requestKeyframe() }
            guard accepted else { return }
            queue.async { [self] in
                defer { lock.withLock { queued -= 1 } }
                guard lock.withLock({ !cancelled && acceptingFrames }) else { return }
                decode(data, keyframe: keyframe)
            }
        }

        private func decode(_ data: Data, keyframe: Bool) {
            do {
                var picture: [Data] = []
                for unit in try AnnexB.units(in: data) {
                    if VideoCodec.h264.parameterSet(unit) != nil {
                        if parameters.absorb(unit) { waitingForIDR = true }
                    } else {
                        picture.append(unit)
                    }
                }
                if waitingForIDR {
                    guard parameters.isComplete, keyframe, !picture.isEmpty else { return }
                    guard ProcessInfo.processInfo.systemUptime - lastCodecFailure >= 0.5 else {
                        requestKeyframe()
                        return
                    }
                    decoder?.invalidate()
                    decoder = try TailingH264Decoder(configuration: parameters.decoderConfigurationRecord(),
                        output: { [weak self] image in
                            guard let self else { return }
                            self.lock.withLock { self.decoded = image }
                        }, failure: { [weak self] error in
                            guard let self else { return }
                            self.lock.withLock { self.decodeError = error }
                        })
                    waitingForIDR = false
                }
                guard let decoder, !picture.isEmpty else { return }
                try decoder.decode(AnnexB.lengthPrefixed(picture),
                    presentationTimeMicroseconds: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000),
                    isKeyframe: keyframe)
                decoder.waitForFrames()
                let (image, error) = lock.withLock {
                    defer { decoded = nil; decodeError = nil }
                    return (decoded, decodeError)
                }
                if let error { throw error }
                if let image {
                    latest = image
                    decodeCount += 1
                }
            } catch {
                decoder?.invalidate()
                decoder = nil
                lock.withLock { decoded = nil; decodeError = nil }
                waitingForIDR = true
                decoderRebuilds += 1
                logCodecFailure("解码", error)
                requestKeyframe()
            }
        }

        private func encode(_ image: CVPixelBuffer, at now: Double, forceKeyframe: Bool) -> H264EncodedFrame? {
            do {
                if encoder == nil {
                    guard now - lastCodecFailure >= 0.5 else { return nil }
                    encoder = try H264Encoder(width: encodeWidth, height: encodeHeight,
                                              fps: encodedFPS, bitrate: encodedBitrate) { [weak self] result in
                        guard let self else { return }
                        self.lock.withLock { self.encoded = result }
                    }
                    lastKeyframe = -.infinity
                }
                guard let encoder else { return nil }
                let stamp = CMTime(seconds: now, preferredTimescale: 1_000_000)
                try encoder.encode(try fittedImage(image), presentationTime: stamp,
                                   forceKeyframe: forceKeyframe || lastKeyframe == -.infinity)
                encoder.complete()
                let result = lock.withLock {
                    defer { encoded = nil }
                    return encoded
                }
                let frame = try result?.get()
                if frame != nil { encodeCount += 1 }
                if frame?.isKeyframe == true { lastKeyframe = now }
                return frame
            } catch H264EncoderError.frameDropped {
                return nil
            } catch {
                encoder?.invalidate()
                encoder = nil
                lastKeyframe = -.infinity
                lock.withLock { encoded = nil }
                encoderRebuilds += 1
                logCodecFailure("编码", error)
                return nil
            }
        }

        /// 把 CarPlay 解码帧缩放成仪表协商尺寸。
        ///
        /// 正常路径：CarPlay 画布 1600×736 与仪表窗口 800×368 宽高比完全一致，
        /// 直接用 Accelerate（vImage）做 0.5 倍缩放，目标 buffer 从 CVPixelBufferPool 复用。
        /// 旧实现每帧 `CVPixelBufferCreate` + 软件 `CIContext.render`，在实车上观察到内存
        /// 以约 70–100 MB/s 增长（iOS 27，被 jetsam 杀掉），因此改为池化 + vImage。
        private func fittedImage(_ image: CVPixelBuffer) throws -> CVPixelBuffer {
            let width = encodeWidth, height = encodeHeight
            let sourceWidth = CVPixelBufferGetWidth(image)
            let sourceHeight = CVPixelBufferGetHeight(image)
            if sourceWidth == width, sourceHeight == height { return image }
            let sourceAspect = Double(sourceWidth) / Double(max(1, sourceHeight))
            let targetAspect = Double(width) / Double(max(1, height))
            if abs(sourceAspect - targetAspect) / targetAspect > 0.01 {
                // 宽高比不一致（例如 CarPlay 拒绝了 1600×736 而回落到 800×480）：
                // 仍用 CoreImage 做等比缩放 + 黑边兜底，保证画面不变形。
                return try fittedImageCompat(image, width: width, height: height)
            }
            let pool = try fittedBufferPool(width: width, height: height)
            var destination: CVPixelBuffer?
            let poolStatus = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &destination)
            guard poolStatus == kCVReturnSuccess, let destination else {
                throw EylinkPipelineError.pixelBufferPool(poolStatus)
            }
            guard CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else {
                throw EylinkPipelineError.lockFailed
            }
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            guard CVPixelBufferLockBaseAddress(destination, []) == kCVReturnSuccess else {
                throw EylinkPipelineError.lockFailed
            }
            defer { CVPixelBufferUnlockBaseAddress(destination, []) }
            guard let sourceBase = CVPixelBufferGetBaseAddress(image),
                  let destinationBase = CVPixelBufferGetBaseAddress(destination) else {
                throw EylinkPipelineError.lockFailed
            }
            var sourceBuffer = vImage_Buffer(data: sourceBase,
                                             height: vImagePixelCount(sourceHeight),
                                             width: vImagePixelCount(sourceWidth),
                                             rowBytes: CVPixelBufferGetBytesPerRow(image))
            var destinationBuffer = vImage_Buffer(data: destinationBase,
                                                  height: vImagePixelCount(height),
                                                  width: vImagePixelCount(width),
                                                  rowBytes: CVPixelBufferGetBytesPerRow(destination))
            let scaleStatus = vImageScale_ARGB8888(&sourceBuffer, &destinationBuffer, nil,
                                                    vImage_Flags(kvImageHighQualityResampling))
            guard scaleStatus == kvImageNoError else {
                throw EylinkPipelineError.scaleFailed(scaleStatus)
            }
            return destination
        }

        private func fittedBufferPool(width: Int, height: Int) throws -> CVPixelBufferPool {
            if let pool = fittedPool, let dimensions = fittedDimensions,
               dimensions.width == width, dimensions.height == height {
                return pool
            }
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                kCVPixelBufferPoolMinimumBufferCountKey: 3,
            ]
            var pool: CVPixelBufferPool?
            let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
            guard status == kCVReturnSuccess, let pool else {
                throw EylinkPipelineError.pixelBufferPool(status)
            }
            fittedPool = pool
            fittedDimensions = (width: width, height: height)
            return pool
        }

        /// 仅当 CarPlay 画布与仪表窗口宽高比不一致时使用的旧 CoreImage 路径。
        private func fittedImageCompat(_ image: CVPixelBuffer, width: Int, height: Int) throws -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                             [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
            guard status == kCVReturnSuccess, let buffer else {
                throw ConfigurationError("无法分配\(profile.label)缩放画面（\(status)）")
            }
            let source = CIImage(cvPixelBuffer: image)
            let scale = min(CGFloat(width) / source.extent.width, CGFloat(height) / source.extent.height)
            let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let positioned = scaled.transformed(by: CGAffineTransform(
                translationX: (CGFloat(width) - scaled.extent.width) / 2,
                y: (CGFloat(height) - scaled.extent.height) / 2))
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            compositor.render(positioned.composited(over: CIImage(color: .black)).cropped(to: bounds),
                              to: buffer, bounds: bounds, colorSpace: CGColorSpaceCreateDeviceRGB())
            return buffer
        }

        /// 每 2 秒检查一次：写运行统计（每 5 秒一条）、内存过高时重建编解码管线。
        ///
        /// 实车发现 iOS 27 上长时间投屏内存会以 70–100 MB/s 增长（约 6 GB 后被系统杀掉），
        /// 先怀疑每帧图形缓冲/编解码会话的系统侧缓存；这里的统计和自愈逻辑既用于兜底，
        /// 也用于收集“重建后内存是否回落”的证据。
        private func maintainPipeline() {
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastMemoryCheck >= 2 else { return }
            lastMemoryCheck = now
            let footprint = Self.currentMemoryMB()
            if now - lastStatsLog >= 5 {
                lastStatsLog = now
                let (skipped, sent, megabytes, writeErrors) = lock.withLock {
                    (skipCount, sentFrames, Double(sentBytes) / 1_048_576, sendErrors)
                }
                var heartbeat = "，仪表心跳 \(dashHeartbeatCount) 次"
                if mirrorReady, lastDashHeartbeat > 0 {
                    heartbeat += String(format: "（最近 %.1f 秒前）", now - lastDashHeartbeat)
                }
                onLog("EYLink 运行统计：内存 \(footprint) MB，解码 \(decodeCount) 帧，编码 \(encodeCount) 帧，"
                      + String(format: "发送 %d 帧/%.1f MB，写失败 %d，丢弃 %d 帧", sent, megabytes, writeErrors, skipped)
                      + heartbeat + "，编解码器重建 \(decoderRebuilds + encoderRebuilds + pipelineRebuilds) 次")
            }
            if mirrorReady, configured, lastDashHeartbeat > 0,
               now - lastDashHeartbeat > 60, now - lastReconnect > 30 {
                onLog("EYLink 仪表心跳已停止 \(Int(now - lastDashHeartbeat)) 秒，重建镜像连接…")
                reconnectStream(reason: "仪表心跳超时")
                return
            }
            if footprint > 1200, now - lastPipelineRebuild > 10 {
                lastPipelineRebuild = now
                onLog("EYLink 内存偏高（\(footprint) MB），已重建编解码管线")
                rebuildPipeline()
                onLog("EYLink 内存重建后：\(Self.currentMemoryMB()) MB")
            }
        }

        private func rebuildPipeline() {
            decoder?.invalidate()
            decoder = nil
            encoder?.invalidate()
            encoder = nil
            fittedPool = nil
            fittedDimensions = nil
            latest = nil
            waitingForIDR = true
            lastKeyframe = -.infinity
            firstFrame = true
            lock.withLock { decoded = nil; encoded = nil; decodeError = nil }
            pipelineRebuilds += 1
            requestKeyframe()
        }

        /// 重建 EYLink 镜像/控制连接：先补发 MIRROR_STOP，再关闭两条 socket，
        /// 由现有的 runMirror()/runControl() 循环自动重连并重新握手。
        func reconnectStream(reason: String, force: Bool = false) {
            let now = ProcessInfo.processInfo.systemUptime
            guard active else { return }
            if !force, now - lastReconnect < 10 {
                onLog("EYLink 重建请求过于频繁，已忽略（\(reason)）")
                return
            }
            lastReconnect = now
            reconnectCount += 1
            onLog("EYLink 重建镜像连接（\(reason)）")
            stopStartTimer()
            mirrorReady = false
            configured = false
            startAttempts = 0
            lastSizeReport = 0
            lastDashHeartbeat = 0
            dashHeartbeatCount = 0
            let mirror = mirrorSocket
            mirrorSocket = nil
            controlSocket?.close()
            controlSocket = nil
            if let mirror {
                writeQueue.async {
                    try? mirror.write(EylinkPacket.packet(function: EylinkPacket.mirrorStopFunction))
                    mirror.close()
                }
            }
            encoder?.invalidate()
            encoder = nil
            decoder?.invalidate()
            decoder = nil
            fittedPool = nil
            fittedDimensions = nil
            latest = nil
            waitingForIDR = true
            lastKeyframe = -.infinity
            firstFrame = true
            lock.withLock { decoded = nil; encoded = nil; decodeError = nil; inFlight = 0 }
        }

        private static func currentMemoryMB() -> Int {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            let result = withUnsafeMutablePointer(to: &info) { pointer -> kern_return_t in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound -> kern_return_t in
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
                }
            }
            guard result == KERN_SUCCESS else { return 0 }
            return Int(info.phys_footprint / 1_048_576)
        }

        private enum EylinkPipelineError: LocalizedError {
            case pixelBufferPool(OSStatus)
            case scaleFailed(Int)
            case lockFailed

            var errorDescription: String? {
                switch self {
                case .pixelBufferPool(let status):
                    return "无法从缓冲池分配缩放画面（\(status)）"
                case .scaleFailed(let status):
                    return "vImage 缩放失败（\(status)）"
                case .lockFailed:
                    return "无法锁定像素缓冲"
                }
            }
        }

        private func logCodecFailure(_ stage: String, _ error: Error) {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastCodecFailure > 4 {
                onLog("\(profile.label)\(stage)恢复：\(error.localizedDescription)")
            }
            lastCodecFailure = now
        }

        private func report(_ message: String) {
            let changed = lock.withLock { () -> Bool in
                guard message != status else { return false }
                status = message
                return true
            }
            guard changed else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active else { return }
                self.onState(message)
            }
        }
    }
}
