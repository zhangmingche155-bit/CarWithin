import CoreMedia
import Foundation

/// Reverse TCP video transport for the experimental 7-inch preset.
// Wire layout cross-checked against https://github.com/moonheart/tailg-cast and 飞Car issue #16.
final class TailingSevenOutput {
    static let width = 1024
    static let height = 600
    struct Ports {
        var video: UInt16 = 15456
        var heartbeat: UInt16 = 15457
        var control: UInt16 = 17818
    }

    private var session: Session?

    func start(local: String, instrument: String, state: @escaping (String) -> Void,
               log: @escaping (String) -> Void, requestKeyframe: @escaping () -> Void,
               ports: Ports = .init()) {
        stop()
        let run = Session(instrument: instrument, state: state, log: log, requestKeyframe: requestKeyframe)
        do {
            try run.listen(local: local, ports: ports)
            session = run
        } catch {
            run.stop()
            state(CWL("台铃 7 寸监听失败") + " · " + error.localizedDescription)
            log("台铃 7 寸：\(error.localizedDescription)")
        }
    }

    func append(_ data: Data, codec: VideoCodec) {
        if codec == .h264 { session?.append(data) }
    }

    func stop() { session?.stop(); session = nil }

    static func videoHeader(width: UInt16, height: UInt16) -> Data {
        var header = Data([0])
        header.append(Data("android".utf8))
        header.append(Data(repeating: 0, count: 65 - header.count))
        header.putBE16(width)
        header.putBE16(height)
        return header
    }

    static func controlFrame(_ type: UInt8, _ command: UInt8, payload: Data = Data()) -> Data {
        var result = Data([type, command])
        result.putBE32(UInt32(payload.count))
        result.append(payload)
        if type == 0xee && command == 0xfd { result.append(0xff) }
        return result
    }

    private final class Session: @unchecked Sendable {
        private enum Channel { case video, heartbeat, control }
        private let instrument: String
        private let state: (String) -> Void
        private let log: (String) -> Void
        private let requestKeyframe: () -> Void
        private let condition = NSCondition()
        private var sockets: [TailingSocket] = []
        private var closed = false
        private var videoSocket: TailingSocket?
        private var frames: [Data] = []
        private var waitingForKeyframe = true
        private var parameters = VideoParameterSets(codec: .h264)
        private var dimensionsMatch = false

        init(instrument: String, state: @escaping (String) -> Void, log: @escaping (String) -> Void,
             requestKeyframe: @escaping () -> Void) {
            self.instrument = instrument
            self.state = state
            self.log = log
            self.requestKeyframe = requestKeyframe
        }

        func listen(local: String, ports: Ports) throws {
            let channels: [(Channel, UInt16)] = [(.video, ports.video), (.heartbeat, ports.heartbeat), (.control, ports.control)]
            let listeners = try channels.map { channel, port in
                let listener = try TailingSocket.listening(localIP: local, port: port)
                sockets.append(listener)
                return (channel, port, listener)
            }
            state(CWL("等待台铃 7 寸仪表回连"))
            for (channel, port, listener) in listeners {
                DispatchQueue.global(qos: .userInitiated).async { [self] in accept(listener, channel: channel, port: port) }
            }
        }

        private var active: Bool { condition.withLock { !closed } }

        private func accept(_ listener: TailingSocket, channel: Channel, port: UInt16) {
            while active {
                let socket: TailingSocket
                do { socket = try listener.accept(remoteIP: instrument) }
                catch {
                    if active { log("台铃 7 寸 TCP\(port) 监听结束：\(error.localizedDescription)") }
                    return
                }
                let accepted = condition.withLock {
                    guard !closed else { return false }
                    sockets.append(socket)
                    return true
                }
                guard accepted else { socket.close(); return }
                log("台铃 7 寸仪表已回连 TCP\(port)")
                do {
                    switch channel {
                    case .video: try sendVideo(socket)
                    case .heartbeat: try heartbeat(socket)
                    case .control: try control(socket)
                    }
                } catch {
                    if active { log("台铃 7 寸 TCP\(port) 中断：\(error.localizedDescription)") }
                }
                socket.close()
                condition.withLock { sockets.removeAll { $0 === socket } }
            }
        }

        func append(_ data: Data) {
            guard data.count <= 2 * 1024 * 1024, let units = try? AnnexB.units(in: data) else { return }
            let needsKeyframe = condition.withLock {
                guard !closed else { return false }
                var changed = false
                for unit in units { if parameters.absorb(unit) { changed = true } }
                if changed {
                    dimensionsMatch = matchingDimensions()
                    frames.removeAll()
                    waitingForKeyframe = true
                }
                guard videoSocket != nil, dimensionsMatch else { return false }
                let keyframe = units.contains(where: VideoCodec.h264.isRandomAccess)
                let overflow = frames.count >= 6
                if overflow {
                    frames.removeAll()
                    waitingForKeyframe = true
                }
                guard !waitingForKeyframe || keyframe else { return overflow }
                if keyframe {
                    waitingForKeyframe = false
                    var frame = Data()
                    for unit in parameters.ordered + units.filter({ VideoCodec.h264.parameterSet($0) == nil }) {
                        frame.append(contentsOf: [0, 0, 0, 1])
                        frame.append(unit)
                    }
                    frames.append(frame)
                } else {
                    frames.append(data)
                }
                condition.signal()
                return false
            }
            if needsKeyframe { requestKeyframe() }
        }

        private func matchingDimensions() -> Bool {
            guard let sps = parameters.sps, let pps = parameters.pps else { return false }
            var format: CMFormatDescription?
            let status = sps.withUnsafeBytes { spsBytes in
                pps.withUnsafeBytes { ppsBytes in
                    let pointers = [spsBytes.bindMemory(to: UInt8.self).baseAddress!,
                                    ppsBytes.bindMemory(to: UInt8.self).baseAddress!]
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault, parameterSetCount: 2, parameterSetPointers: pointers,
                        parameterSetSizes: [sps.count, pps.count], nalUnitHeaderLength: 4,
                        formatDescriptionOut: &format)
                }
            }
            guard status == noErr, let format else { return false }
            let dimensions = CMVideoFormatDescriptionGetDimensions(format)
            return dimensions.width == TailingSevenOutput.width && dimensions.height == TailingSevenOutput.height
        }

        private func sendVideo(_ socket: TailingSocket) throws {
            condition.withLock {
                videoSocket = socket
                waitingForKeyframe = true
                frames.removeAll()
            }
            defer {
                clearVideo(socket)
                if active { state(CWL("台铃 7 寸视频连接已断开，等待回连")) }
            }
            try socket.write(TailingSevenOutput.videoHeader(width: UInt16(TailingSevenOutput.width),
                                                            height: UInt16(TailingSevenOutput.height)), timeout: 2)
            // Catch a peer closing while CarPlay has no new frame to send.
            DispatchQueue.global(qos: .utility).async { [self] in
                while (try? socket.readExactly(1, waitForFirstByte: true)) != nil {}
                clearVideo(socket)
                socket.close()
            }
            requestKeyframe()
            state(CWL("台铃 7 寸已回连，等待 CarPlay 画面"))
            var sentFirst = false
            while active {
                let frame: Data? = condition.withLock {
                    while frames.isEmpty && !closed && videoSocket === socket { condition.wait() }
                    guard !closed, videoSocket === socket else { return nil }
                    return frames.removeFirst()
                }
                guard let frame else { break }
                try socket.write(frame, timeout: 2)
                if !sentFirst {
                    sentFirst = true
                    state(CWL("已向台铃 7 寸发送 CarPlay 画面"))
                }
            }
        }

        private func clearVideo(_ socket: TailingSocket) {
            condition.withLock {
                guard videoSocket === socket else { return }
                videoSocket = nil
                frames.removeAll()
                condition.broadcast()
            }
        }

        private func heartbeat(_ socket: TailingSocket) throws {
            while active {
                try socket.write(TailingSevenOutput.controlFrame(2, 1), timeout: 1)
                Thread.sleep(forTimeInterval: 0.45)
            }
        }

        private func control(_ socket: TailingSocket) throws {
            func send(_ type: UInt8, _ command: UInt8, payload: Data = Data()) throws {
                try socket.write(TailingSevenOutput.controlFrame(type, command, payload: payload), timeout: 2)
            }
            func fixedText(_ value: String, bytes: Int) -> Data {
                let text = Data(value.utf8.prefix(bytes - 1))
                return text + Data(repeating: 0, count: bytes - text.count)
            }
            try send(0xee, 0xfd, payload: Data(#"{"msg_id":27,"func":"TUC","act":"GET"}"#.utf8))
            try send(1, 1)
            try send(1, 0x17, payload: Data([0, 0, 0, 2]))
            try send(1, 0x0c, payload: fixedText("飞Car", bytes: 256))
            let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            timer.schedule(deadline: .now() + 2, repeating: 2)
            timer.setEventHandler {
                do { try send(2, 1) } catch { socket.close() }
            }
            timer.resume()
            defer { timer.cancel() }
            while active {
                let header = try socket.readExactly(6, timeout: 5, waitForFirstByte: true)
                let type = header[0], command = header[1]
                let length = Int(header.be32(2))
                guard length <= 64 * 1024 else { throw ProtocolError.limitExceeded("台铃 7 寸控制帧") }
                _ = try socket.readExactly(length + (type == 0xee && command == 0xfd ? 1 : 0), timeout: 2)
                switch (type, command) {
                case (2, 1): try send(2, 1)
                case (1, 1) where length == 0:
                    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
                    try send(1, 2, payload: fixedText("飞Car " + version, bytes: 128) +
                             Data(repeating: 0, count: 384))
                case (1, 0x0e) where length == 0: try send(1, 0x0f, payload: Data([0, 0, 0, 7]))
                case (1, 0x14) where length == 0: try send(1, 0x15, payload: Data([0, 0, 0, 2]))
                default: break
                }
            }
        }

        func stop() {
            let open = condition.withLock {
                closed = true
                condition.broadcast()
                let result = sockets
                sockets.removeAll()
                return result
            }
            open.forEach { $0.close() }
        }
    }
}
