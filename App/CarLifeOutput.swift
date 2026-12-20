// SPDX-FileCopyrightText: 2026 OpenXPlay.org
// SPDX-License-Identifier: AGPL-3.0-only
// Swift port of OpenXPlay-Stream kotlin/carlife (CarlifeFraming, Proto, CarlifeCrypto, CarlifeInput,
// CarlifeSession, CarlifeOutput, ReceiverProfile). Experimental; see THIRD_PARTY_NOTICES.txt.
// 飞Car: USB (ExternalAccessory) transport only; Wi-Fi discovery/TCP removed 2026-12-15.
import Foundation
import AVFoundation
import ExternalAccessory
import CryptoKit
import CommonCrypto
import Security
import Darwin
import CallKit

/// Sends the CarPlay picture to a head unit's CarLife app over USB and takes touches/keys back.
/// The head unit exposes protocol com.baidu.CarLifeVehicleProtocol; one EASession carries all
/// CarLife channels, each packet prefixed with an 8-byte outer header (big-endian channel in bytes 0...3,
/// big-endian inner length in bytes 4...7; verified on-car 2026-12-15: head unit sends
/// 00 00 00 01 | 00 00 00 0c | inner version frame) followed by the usual CarLife framed message.
/// Video is H.264 Annex-B on channel 2. Sound stays on the iPhone / Bluetooth.
final class CarLifeOutput: NSObject, CXCallObserverDelegate {
    static let protocolName = "com.baidu.CarLifeVehicleProtocol"
    private let queue = DispatchQueue(label: "feicar.carlife", qos: .userInitiated)
    private var session: Session?
    private var link: Link?
    private var running = false
    private var videoWidth = 1280, videoHeight = 720, maxFPS = 30
    private var parameters = VideoParameterSets(codec: .h264)
    private var warnedCodec = false
    private var timer: DispatchSourceTimer?
    private var observers: [NSObjectProtocol] = []
    private var receiveBuffer = Data()
    private var rxBytes = 0
    private var firstRxHex = ""
    private var lastState = ""
    private var accessoryDiag = ""
    /// USB11: session-lifecycle diagnostics. Crelay stores the accessory and
    /// compares connectionID in its disconnect handler; we previously ignored
    /// it, so a re-enumerated head unit (new connectionID) could never get a
    /// fresh EASession while the stale link was still set.
    private var accessoryConnectionID: Int = 0
    private var sessionCreateCount = 0

    /// FIX4 diagnostics: appendAudio entry count (== onBrowserAudio calls
    /// routed here), kept apart from frames actually sent to the head unit.
    private let audioDiagLock = NSLock()
    private var appendAudioCalls = 0
    private var audioPeak: Float = 0
    /// FIX9: call/route reclaim. During a call we only RECORD route grabs
    /// (fighting the system mid-call can kill hands-free audio); after the
    /// call ends we reactivate the session, flush stale queued audio and
    /// re-declare the media stream so music returns to the CarPlay channel.
    /// iOS gives no API to force output to the virtual CarPlay route or to
    /// block the system call UI/Bluetooth HFP, so this is best-effort.
    private var callObserver: CXCallObserver?
    private var inCall = false
    private var routeGrabCount = 0
    private var reclaimCount = 0
    private var lastRouteWasGrabbed = false
    private var lastReclaimAt = DispatchTime(uptimeNanoseconds: 0)
    var onLog: ((String) -> Void)?
    var onState: ((String) -> Void)?
    var onTouches: (([TouchPoint]) -> Void)?
    var onControl: ((CarPlayControl) -> Void)?
    var onKeyframeRequest: ((String) -> Void)?

    func start(width: Int, height: Int, fps: Int) {
        queue.async { [weak self] in
            guard let self else { return }
            // USB11: Crelay's start is guarded (already-started returns early).
            // Tearing down and recreating the EASession on every CarPlay start
            // raced the old streams' async close, so the head unit could stay
            // bound to the first session while we wrote to a later one.
            if self.running {
                self.videoWidth = width; self.videoHeight = height; self.maxFPS = max(1, min(60, fps))
                self.connectIfPossible()
                return
            }
            self.stopOnQueue()
            self.running = true
            self.videoWidth = width; self.videoHeight = height; self.maxFPS = max(1, min(60, fps))
            let center = NotificationCenter.default
            self.observers = [
                center.addObserver(forName: .EAAccessoryDidConnect, object: nil, queue: nil) { [weak self] _ in
                    self?.queue.async { self?.connectIfPossible() }
                },
                center.addObserver(forName: .EAAccessoryDidDisconnect, object: nil, queue: nil) { [weak self] note in
                    let disconnectedID = (note.userInfo?[EAAccessoryKey] as? EAAccessory)?.connectionID
                    self?.queue.async { self?.accessoryDisconnected(connectionID: disconnectedID) }
                },
            ]
            EAAccessoryManager.shared().registerForLocalNotifications()
            self.registerAudioReclaimObservers()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [weak self] in
                guard let self, self.running else { return }
                self.session?.tick(); self.checkSession(); self.link?.pump(); self.publishDiag()
                // Poll also when linked: connectIfPossible rebuilds the
                // session if the accessory re-enumerated (new connectionID).
                self.connectIfPossible()
            }
            timer.resume(); self.timer = timer
            self.state(CWL("CarLife：等待 USB 连接车机（请用数据线连接并打开车机 CarLife）"))
            self.connectIfPossible()
        }
    }

    func append(_ accessUnit: Data, codec: VideoCodec) {
        queue.async { [weak self] in self?.appendOnQueue(accessUnit, codec: codec) }
    }

    /// FIX3: decoded CarPlay audio -> 48 kHz stereo Int16 LE PCM for the head unit.
    /// Called on the audio render queue; conversion is cheap linear resampling.
    func appendAudio(_ buffer: AVAudioPCMBuffer) {
        audioDiagLock.lock(); appendAudioCalls += 1; audioDiagLock.unlock()
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        let rate = buffer.format.sampleRate
        guard frames > 0, (1...2).contains(channels), rate > 0, let planes = buffer.floatChannelData else { return }
        let outFrames = max(1, Int((Double(frames) * 48000.0 / rate).rounded()))
        var peak: Float = 0
        var pcm = Data(capacity: outFrames * 4)
        for frame in 0..<outFrames {
            let pos = Double(frame) * rate / 48000.0
            let i0 = min(frames - 1, Int(pos)), i1 = min(frames - 1, i0 + 1)
            let frac = Float(pos - Double(i0))
            for channel in 0..<2 {
                let plane = planes[min(channel, channels - 1)]
                let value = plane[i0] * (1 - frac) + plane[i1] * frac
                let bounded = value.isFinite ? min(1, max(-1, value)) : 0
                if abs(bounded) > peak { peak = abs(bounded) }
                var sample = Int16(bounded * 32767).littleEndian
                withUnsafeBytes(of: &sample) { pcm.append(contentsOf: $0) }
            }
        }
        audioDiagLock.lock(); if peak > audioPeak { audioPeak = peak }; audioDiagLock.unlock()
        queue.async { [weak self] in
            guard let self, self.running, let session = self.session else { return }
            session.audio(pcm: pcm)
        }
    }
    func stop() { queue.async { [weak self] in self?.stopOnQueue() } }

    // MARK: USB accessory

    private func connectIfPossible() {
        guard running else { return }
        guard let accessory = EAAccessoryManager.shared().connectedAccessories.first(where: {
            $0.protocolStrings.contains(Self.protocolName)
        }) else { return }
        if link != nil {
            // Same accessory instance: keep the one session. A changed
            // connectionID means the head unit re-enumerated; the old
            // EASession is stale even if no disconnect/stream-end arrived,
            // so tear it down synchronously before creating the new one.
            guard accessory.connectionID != accessoryConnectionID else { return }
            log("CarLife USB: connectionID \(accessoryConnectionID)→\(accessory.connectionID)，重建 EASession")
            if let session { ended(session, reason: CWL("USB 重新枚举")) }
            else { link?.cancel(); link = nil }
        }
        guard let eaSession = EASession(accessory: accessory, forProtocol: Self.protocolName) else {
            log("CarLife USB: EASession 创建失败（\(accessory.name)）"); return
        }
        sessionCreateCount += 1
        accessoryConnectionID = accessory.connectionID
        let name = accessory.name.isEmpty ? CWL("车机") : accessory.name
        accessoryDiag = "配件 \(name)/\(accessory.manufacturer)/\(accessory.modelNumber) 协议串 \(accessory.protocolStrings.joined(separator: ",")) 会话创建×\(sessionCreateCount) connID \(accessoryConnectionID)"
        log("CarLife USB accessory connected: \(name) protocols=\(accessory.protocolStrings)")
        let newLink = Link(session: eaSession)
        link = newLink
        receiveBuffer = Data(); rxBytes = 0; firstRxHex = ""
        parameters = VideoParameterSets(codec: .h264)
        let newSession = makeSession(peer: name)
        session = newSession
        for channel in 1...7 { newSession.attach(newLink, channel: channel) }
        newLink.onData = { [weak self] data in
            self?.queue.async {
                guard let self, self.link === newLink else { return }
                if self.rxBytes == 0 {
                    self.firstRxHex = data.prefix(24).map { String(format: "%02x", $0) }.joined(separator: " ")
                    self.log("CarLife USB 首包 \(data.count) 字节: \(self.firstRxHex)")
                }
                self.rxBytes += data.count
                self.receiveBuffer.append(data)
                self.drainReceiveBuffer(session: newSession, link: newLink)
                self.publishDiag()
            }
        }
        newLink.onEnd = { [weak self] reason in
            self?.queue.async {
                guard let self, self.link === newLink else { return }
                self.ended(newSession, reason: reason)
            }
        }
        newLink.open()
        state(CWL("CarLife：USB 已连接车机，握手中"))
    }

    private func accessoryDisconnected(connectionID: Int?) {
        // Crelay compares connectionIDs: an unrelated accessory disconnecting
        // must not kill the head-unit session. Unknown ID keeps old behavior.
        if let connectionID, link != nil, connectionID != accessoryConnectionID {
            log("CarLife USB: 忽略无关配件断开 connID \(connectionID)（当前 \(accessoryConnectionID)）")
            return
        }
        guard let session else { link?.cancel(); link = nil; return }
        ended(session, reason: CWL("USB 已断开"))
    }

    private func drainReceiveBuffer(session: Session, link: Link) {
        while receiveBuffer.count >= 8 {
            let bytes = [UInt8](receiveBuffer.prefix(8))
            // Head unit sends channel as big-endian Int32 (byte 3); accept byte 0 too.
            let channel = bytes[3] != 0 ? Int(bytes[3]) : Int(bytes[0])
            let length = Int(UInt32(bytes[4]) << 24 | UInt32(bytes[5]) << 16 | UInt32(bytes[6]) << 8 | UInt32(bytes[7]))
            guard (1...7).contains(channel), length >= 0, length <= CarLifeFraming.maximumMessageBytes else {
                log("CarLife USB: 外层帧头无效 channel=\(channel) length=\(length) 首字节=\(bytes.map { String(format: "%02x", $0) }.joined(separator: " "))，丢弃缓冲等待重同步")
                receiveBuffer = Data(); publishDiag(); return
            }
            guard receiveBuffer.count >= 8 + length else { return }
            var inner = Data(receiveBuffer[(receiveBuffer.startIndex + 8)..<(receiveBuffer.startIndex + 8 + length)])
            receiveBuffer.removeFirst(8 + length)
            do {
                while let message = try CarLifeFraming.take(from: &inner, channel: channel) {
                    try session.receive(message)
                    guard self.session === session else { return }
                }
            } catch {
                ended(session, reason: CWL("协议错误：{1}", [String(describing: error.localizedDescription)])); return
            }
        }
    }

    private func makeSession(peer: String) -> Session {
        let session = Session(peer: peer, width: videoWidth, height: videoHeight, maxFPS: maxFPS)
        session.log = { [weak self] in self?.log("CarLife \($0)") }
        session.onState = { [weak self] in self?.state($0) }
        session.onTouches = { [weak self] in self?.onTouches?($0) }
        session.onControl = { [weak self] in self?.onControl?($0) }
        session.onKeyframeRequest = { [weak self] in self?.onKeyframeRequest?("CarLife：\($0)") }
        return session
    }

    private func ended(_ session: Session, reason: String?) {
        guard self.session === session else { return }
        session.close(reason: reason ?? CWL("会话结束"))
        self.session = nil
        link?.cancel(); link = nil
        receiveBuffer = Data()
        parameters = VideoParameterSets(codec: .h264)
        if running { state(CWL("CarLife：已断开，等待 USB 重新连接车机")) }
    }

    private func checkSession() {
        guard let session, let failure = session.transportFailure() else { return }
        ended(session, reason: failure)
    }

    // MARK: Video

    private func appendOnQueue(_ accessUnit: Data, codec: VideoCodec) {
        guard running else { return }
        guard codec == .h264 else {
            if !warnedCodec { warnedCodec = true; log(CWL("CarLife 只支持 H.264，当前 CarPlay 输出 {1}，已忽略画面", [String(describing: codec.displayName)])) }
            return
        }
        guard let units = try? AnnexB.units(in: accessUnit) else { return }
        var picture: [Data] = []
        var keyframe = false
        for unit in units {
            if codec.parameterSet(unit) != nil { _ = parameters.absorb(unit); continue }
            if codec.isRandomAccess(unit) { keyframe = true }
            picture.append(unit)
        }
        guard !picture.isEmpty, let session, parameters.isComplete else { return }
        session.video(picture: picture, keyframe: keyframe, parameterSets: parameters.ordered)
    }

    // MARK: FIX9 call/route reclaim

    private func registerAudioReclaimObservers() {
        let center = NotificationCenter.default
        observers += [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
                guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
                self?.queue.async { self?.scheduleReclaim(reason: "中断结束") }
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] _ in
                self?.queue.async { self?.noteRouteChange() }
            },
        ]
        let observer = CXCallObserver()
        observer.setDelegate(self, queue: .main)
        callObserver = observer
        inCall = observer.calls.contains { !$0.hasEnded }
    }

    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        queue.async { [weak self] in
            guard let self else { return }
            if call.hasEnded {
                if self.inCall { self.inCall = false; self.scheduleReclaim(reason: "通话结束") }
            } else if !self.inCall {
                self.inCall = true
                self.log(CWL("FIX9：通话开始，只记录路由不抢夺"))
            }
        }
    }

    /// Route left the CarPlay channel for Bluetooth/speaker while the
    /// session is up: count it (diagnostic evidence), never fight mid-call.
    private func noteRouteChange() {
        guard running else { return }
        let types = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType)
        let grabbed = types.contains { [.bluetoothHFP, .bluetoothA2DP, .bluetoothLE, .builtInSpeaker].contains($0) }
        if grabbed && !lastRouteWasGrabbed {
            routeGrabCount += 1
            log(CWL("FIX9：路由被抢×{1}（{2}）{3}", [String(routeGrabCount),
                types.map(\.rawValue).joined(separator: ","),
                inCall ? "，通话中不夺回" : ""]))
        }
        lastRouteWasGrabbed = grabbed
        publishDiag()
    }

    private func scheduleReclaim(reason: String) {
        // Let the system finish tearing the call route down first;
        // reclaiming instantly races it and the head unit may still be
        // in call state (DeepSeek review 2026-12-20).
        queue.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.reclaimAudio(reason: reason)
        }
    }

    private func reclaimAudio(reason: String) {
        guard running, !inCall else { return }
        let now = DispatchTime.now()
        guard now.uptimeNanoseconds - lastReclaimAt.uptimeNanoseconds > 2_000_000_000 else { return }
        lastReclaimAt = now
        reclaimCount += 1
        // Best-effort: reactivation lets iOS re-evaluate the route; there
        // is no API to pin output to the virtual CarPlay route.
        try? AVAudioSession.sharedInstance().setActive(true)
        try? AVAudioSession.sharedInstance().overrideOutputAudioPort(.none)
        session?.flushAudioForReclaim()
        let route = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue).joined(separator: ",")
        log(CWL("FIX9：{1}后夺回×{2}，路由 {3}", [reason, String(reclaimCount), route.isEmpty ? "无" : route]))
        publishDiag()
    }

    private func stopOnQueue() {
        running = false
        timer?.cancel(); timer = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }; observers = []
        callObserver = nil; inCall = false; lastRouteWasGrabbed = false
        session?.close(reason: CWL("CarPlay 已停止")); session = nil
        link?.cancel(); link = nil
        receiveBuffer = Data()
        parameters = VideoParameterSets(codec: .h264); warnedCodec = false
    }

    private func log(_ message: String) { onLog?(message) }
    private func state(_ message: String) {
        lastState = message
        onLog?(message)
        publishDiag()
    }
    /// State line plus wire diagnostics, so a screenshot shows where the handshake stopped.
    private func publishDiag() {
        var text = lastState
        if link != nil {
            text += "\n诊断：已收 \(rxBytes) 字节，已发 \(link?.txBytes ?? 0) 字节，待发 \(link?.pendingBytes ?? 0) 字节"
            if !firstRxHex.isEmpty { text += "，首包 \(firstRxHex)" }
            if let link, !link.firstTxHex.isEmpty { text += "，首发 \(link.firstTxHex)" }
            if let session { text += "，步骤 \(session.diagStep)" }
            audioDiagLock.lock(); let audioCalls = appendAudioCalls; let peak = audioPeak; audioDiagLock.unlock()
            let route = AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
            text += "，音频入口×\(audioCalls)，峰值\(String(format: "%.2f", peak))，路由 \(route.isEmpty ? "无" : route)，FIX9夺回×\(reclaimCount) 路由抢×\(routeGrabCount)\(inCall ? " 通话中" : "")"
            if !accessoryDiag.isEmpty { text += "，\(accessoryDiag)" }
            if let link { text += "，流 \(link.streamDiag)" }
        } else if sessionCreateCount > 0 {
            text += "\n诊断：会话创建×\(sessionCreateCount) connID \(accessoryConnectionID)"
        }
        DispatchQueue.main.async { [weak self] in self?.onState?(text) }
    }
}

// MARK: - USB transport link

/// One EASession multiplexing every CarLife channel. USB11: streams are
/// scheduled on the main run loop in common modes, exactly as Crelay does
/// (setDelegate → scheduleInRunLoop:mainRunLoop forMode:common → open).
/// The previous dedicated-thread run loop plus cross-thread drain() calls
/// violated NSStream's single-thread rule: writes could be accepted by the
/// stream object yet never reach the accessory. All stream access now
/// happens on the main thread; owner closures re-dispatch to the queue.
private final class Link: NSObject, StreamDelegate {
    private let eaSession: EASession
    /// FIX7: queue entries are tagged so stale audio can be dropped from the
    /// shared FIFO without touching video/control packets or packet order.
    private var outQueue: [(data: Data, droppableAudio: Bool)] = []
    /// TX outer-header variant for the on-car A/B rotation (see Session):
    /// 0 = channel in byte 0, 1 = big-endian channel + echo HU reserved bytes,
    /// 2 = channel in byte 0 + echo, 3 = big-endian channel, reserved 0 (USB6 format).
    var txVariant = 0
    /// Outer-header mode for handshake rotation: 0 normal (BE channel, len=inner),
    /// 1 len=inner+8 (includes outer header), 2 no outer header, 3 len=payload only.
    var outerMode = 0
    private(set) var firstTxHex = ""
    private let lock = NSLock()
    private var cancelled = false
    var onData: ((Data) -> Void)?
    var onEnd: ((String) -> Void)?
    private(set) var pendingBytes = 0
    /// FIX7 diagnostics: queued droppable-audio bytes and drop counters.
    private(set) var pendingAudioBytes = 0
    private(set) var droppedAudioFrames = 0
    private(set) var droppedAudioBytes = 0
    /// Bytes the output stream actually accepted; proves writes leave the app.
    private(set) var txBytes = 0
    /// Bytes handed to write() (enqueued), vs txBytes actually accepted by the stream.
    private(set) var enqueuedBytes = 0
    private var outEvents = 0
    private var spaceEvents = 0
    private var progressAt = DispatchTime.now()
    private(set) var streamDiag = "未打开"
    private var writeFailures = 0
    private var lastWriteResult = Int.min  // Int.min = never written yet

    init(session: EASession) { eaSession = session }

    func open() {
        // No first frame is sent on open: Crelay also waits for the head
        // unit's version packet before writing anything.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isCancelled,
                  let input = self.eaSession.inputStream, let output = self.eaSession.outputStream else {
                if self?.isCancelled == false { self?.onEnd?(CWL("USB 通道打开失败")) }
                return
            }
            input.delegate = self; output.delegate = self
            input.schedule(in: .main, forMode: .common)
            output.schedule(in: .main, forMode: .common)
            input.open(); output.open()
            self.drain()
        }
    }

    private var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    func write(_ data: Data, channel: Int, droppableAudio: Bool = false) {
        var packet = Data(capacity: 8 + data.count)
        if outerMode != 2 {
            packet.append(contentsOf: [0, 0, 0, UInt8(channel)])
            let length: UInt32
            switch outerMode {
            case 1: length = UInt32(data.count + 8)
            case 3: length = UInt32(max(0, data.count - 8))
            default: length = UInt32(data.count)
            }
            packet.append(contentsOf: [UInt8(length >> 24), UInt8((length >> 16) & 255),
                                       UInt8((length >> 8) & 255), UInt8(length & 255)])
        }
        packet.append(data)
        if firstTxHex.isEmpty {
            firstTxHex = packet.prefix(24).map { String(format: "%02x", $0) }.joined(separator: " ")
        }
        lock.lock()
        if outQueue.isEmpty { progressAt = .now() }
        outQueue.append((packet, droppableAudio))
        pendingBytes += packet.count
        if droppableAudio { pendingAudioBytes += packet.count }
        enqueuedBytes += packet.count
        lock.unlock()
        // Stream writes only on the main thread (its run loop's thread).
        if Thread.isMainThread { drain() }
        else { DispatchQueue.main.async { [weak self] in self?.drain() } }
    }

    /// FIX7: cap queued audio so a backlog cannot pin playback seconds behind
    /// realtime. Drops the OLDEST complete audio packets (never the head entry,
    /// which may be partially written; never video/control), preserving the
    /// relative order of everything that remains. Returns frames dropped.
    @discardableResult
    func trimDroppableAudio(capBytes: Int) -> Int {
        lock.lock(); defer { lock.unlock() }
        var dropped = 0
        while pendingAudioBytes > capBytes {
            guard let index = outQueue.indices.dropFirst().first(where: { outQueue[$0].droppableAudio }) else { break }
            let packet = outQueue.remove(at: index).data
            pendingBytes -= packet.count
            pendingAudioBytes -= packet.count
            droppedAudioFrames += 1
            droppedAudioBytes += packet.count
            dropped += 1
        }
        return dropped
    }

    /// FIX9: drop every queued audio packet except a possibly-partial head
    /// (track change / call reclaim: stale audio must not play out first).
    @discardableResult
    func flushDroppableAudio() -> Int {
        lock.lock(); defer { lock.unlock() }
        var dropped = 0
        var index = 1
        while index < outQueue.count {
            if outQueue[index].droppableAudio {
                let packet = outQueue.remove(at: index).data
                pendingBytes -= packet.count
                pendingAudioBytes -= packet.count
                droppedAudioFrames += 1
                droppedAudioBytes += packet.count
                dropped += 1
            } else { index += 1 }
        }
        return dropped
    }

    /// Fallback pump (owner timer, 1s): EASession does not always re-fire
    /// hasSpaceAvailable after a partial/zero write.
    func pump() {
        if Thread.isMainThread { drain() }
        else { DispatchQueue.main.async { [weak self] in self?.drain() } }
    }

    private func drain() {
        guard Thread.isMainThread, !isCancelled, let output = eaSession.outputStream else { return }
        lock.lock(); defer { lock.unlock() }
        // One outer packet per write() call: EASession may preserve write
        // boundaries, and the head unit may parse per packet, so never coalesce
        // several framed packets into a single write (USB6 coalesced them).
        while !outQueue.isEmpty, output.hasSpaceAvailable {
            let entry = outQueue[0]
            let packet = entry.data
            let written = packet.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return output.write(base.assumingMemoryBound(to: UInt8.self), maxLength: packet.count)
            }
            if written > 0 {
                lastWriteResult = written
                txBytes += written
                pendingBytes -= written
                if entry.droppableAudio { pendingAudioBytes -= written }
                progressAt = .now()
                if written == packet.count { outQueue.removeFirst() }
                else { outQueue[0] = (Data(packet.dropFirst(written)), entry.droppableAudio); break }
            } else {
                lastWriteResult = written; writeFailures += 1
                streamDiag = "写失败×\(writeFailures) ret=\(written) err=\(String(describing: output.streamError)) status=\(output.streamStatus.rawValue) space=\(output.hasSpaceAvailable)"
                break
            }
        }
    }

    func cancel() {
        lock.lock(); cancelled = true; outQueue = []; pendingBytes = 0; pendingAudioBytes = 0; lock.unlock()
        // Close synchronously on the main thread (Crelay: close → remove
        // from main run loop → delegate nil) so a replacement EASession is
        // never created while the old streams are still closing.
        let closeStreams = { [eaSession] in
            for stream in [eaSession.inputStream, eaSession.outputStream] {
                guard let stream else { continue }
                stream.close()
                stream.remove(from: .main, forMode: .common)
                stream.delegate = nil
            }
        }
        if Thread.isMainThread { closeStreams() }
        else { DispatchQueue.main.sync(execute: closeStreams) }
    }

    var stalled: Bool {
        lock.lock(); defer { lock.unlock() }
        return pendingBytes > 0 && DispatchTime.now().uptimeNanoseconds - progressAt.uptimeNanoseconds > 4_000_000_000
    }

    func stream(_ stream: Stream, handle eventCode: Stream.Event) {
        let kind = stream is InputStream ? "入" : "出"
        if stream is OutputStream {
            outEvents += 1
            if eventCode == .hasSpaceAvailable { spaceEvents += 1 }
        }
        // Refresh on every event: the old code only updated on open/error/end, so the
        // screenshot showed the stale initial 末写ret=0 from input-open time even
        // though hundreds of bytes had since been accepted by the output stream.
        let lastWrite = lastWriteResult == Int.min ? "未写" : "\(lastWriteResult)"
        streamDiag = "\(kind)流事件 \(eventCode.rawValue) status=\(stream.streamStatus.rawValue) err=\(String(describing: stream.streamError)) 出流事件×\(outEvents) 空间事件×\(spaceEvents) 入队 \(enqueuedBytes) 实写 \(txBytes) 写失败×\(writeFailures) 末写ret=\(lastWrite)"
        switch eventCode {
        case .hasBytesAvailable:
            guard let input = stream as? InputStream else { return }
            var bytes = [UInt8](repeating: 0, count: 256 * 1024)
            let count = input.read(&bytes, maxLength: bytes.count)
            if count > 0 { onData?(Data(bytes.prefix(count))) }
            else if count < 0 { onEnd?(CWL("USB 读取失败")) }
        case .hasSpaceAvailable:
            drain()
        case .openCompleted:
            if stream is OutputStream { drain() }
        case .endEncountered:
            onEnd?(CWL("车机关闭了 USB 连接"))
        case .errorOccurred:
            onEnd?(CWL("USB 连接出错"))
        default:
            break
        }
    }
}

// MARK: - Framing

struct CarLifeMessage { let channel: Int; let id: Int; var payload: Data; var frameType: Int = 0; var reserved: Int = 0; var timestamp: UInt32 = 0 }

enum CarLifeError: LocalizedError {
    case protocolViolation(String)
    var errorDescription: String? { if case .protocolViolation(let code) = self { return code }; return nil }
}

private func require(_ condition: Bool, _ code: String) throws {
    if !condition { throw CarLifeError.protocolViolation(code) }
}

enum CarLifeFraming {
    static let maximumMessageBytes = 67_108_864
    /// Channels 1 (command) and 6 (touch) use 8-byte headers, the rest 12.
    static func headerSize(_ channel: Int) -> Int { channel == 1 || channel == 6 ? 8 : 12 }

    static func encode(_ message: CarLifeMessage) throws -> Data {
        let header = headerSize(message.channel)
        try require(message.payload.count <= maximumMessageBytes - header, "invalid_payload_length")
        var data = Data(capacity: header + message.payload.count)
        if header == 8 {
            try require(message.payload.count <= 65535, "invalid_payload_length")
            data.appendBE(UInt16(message.payload.count)); data.appendBE(UInt16(truncatingIfNeeded: message.frameType))
        } else {
            data.appendBE(UInt32(message.payload.count)); data.appendBE(message.timestamp)
        }
        data.appendBE(UInt32(truncatingIfNeeded: message.id))
        data.append(message.payload)
        return data
    }

    /// Removes one complete message from `buffer`, or returns nil when more bytes are needed.
    static func take(from buffer: inout Data, channel: Int) throws -> CarLifeMessage? {
        let size = headerSize(channel)
        guard buffer.count >= size else { return nil }
        let bytes = [UInt8](buffer.prefix(size))
        let length: Int, id: Int
        var reserved = 0
        if size == 8 {
            length = Int(bytes[0]) << 8 | Int(bytes[1])
            reserved = Int(bytes[2]) << 8 | Int(bytes[3])
            id = Int(UInt32(bytes[4]) << 24 | UInt32(bytes[5]) << 16 | UInt32(bytes[6]) << 8 | UInt32(bytes[7]))
        } else {
            length = Int(UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3]))
            id = Int(UInt32(bytes[8]) << 24 | UInt32(bytes[9]) << 16 | UInt32(bytes[10]) << 8 | UInt32(bytes[11]))
        }
        try require((0...(maximumMessageBytes - size)).contains(length), "invalid_payload_length")
        // Bounded input: only the video channel carries large messages, and it is outbound.
        try require(length <= 4 * 1024 * 1024, "payload_too_large")
        guard buffer.count >= size + length else { return nil }
        let payload = Data(buffer[(buffer.startIndex + size)..<(buffer.startIndex + size + length)])
        buffer.removeFirst(size + length)
        return CarLifeMessage(channel: channel, id: id, payload: payload, reserved: reserved)
    }
}

private extension Data {
    mutating func appendBE<T: FixedWidthInteger>(_ value: T) { Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) } }
}

// MARK: - Protobuf subset

/// Presence-aware subset of proto2; unknown fields are skipped, never interpreted.
struct CarLifeProto {
    private(set) var integers: [Int: Int64] = [:]
    private(set) var strings: [Int: [Data]] = [:]
    func number(_ field: Int) -> Int64? { integers[field] }
    func text(_ field: Int) -> String? { strings[field]?.last.map { String(decoding: $0, as: UTF8.self) } }
    func messages(_ field: Int) -> [CarLifeProto] { (strings[field] ?? []).compactMap { try? CarLifeProto(parsing: $0) } }

    init(parsing data: Data) throws {
        let bytes = [UInt8](data)
        var offset = 0
        func varint() throws -> UInt64 {
            var value: UInt64 = 0
            for index in 0..<10 {
                try require(offset < bytes.count, "malformed_protobuf")
                let next = bytes[offset]; offset += 1
                if index == 9 { try require(next <= 1, "malformed_protobuf") }
                value |= UInt64(next & 127) << UInt64(index * 7)
                if next < 128 { return value }
            }
            throw CarLifeError.protocolViolation("malformed_protobuf")
        }
        func skip(_ count: Int) throws {
            try require(count >= 0 && count <= bytes.count - offset, "malformed_protobuf"); offset += count
        }
        func field(_ tag: UInt64, depth: Int, collect: Bool) throws {
            try require(depth < 32 && (1...536_870_911).contains(tag >> 3), "malformed_protobuf")
            let number = Int(tag >> 3)
            switch tag & 7 {
            case 0: let value = try varint(); if collect { integers[number] = Int64(bitPattern: value) }
            case 1: try skip(8)
            case 2:
                let length = try varint()
                try require(length <= UInt64(bytes.count - offset), "malformed_protobuf")
                let end = offset + Int(length)
                if collect { strings[number, default: []].append(Data(bytes[offset..<end])) }
                offset = end
            case 3:
                while true {
                    let nested = try varint()
                    if nested & 7 == 4 { try require(nested >> 3 == UInt64(number), "malformed_protobuf"); break }
                    try field(nested, depth: depth + 1, collect: false)
                }
            case 5: try skip(4)
            default: throw CarLifeError.protocolViolation("malformed_protobuf")
            }
        }
        while offset < bytes.count { try field(try varint(), depth: 0, collect: true) }
    }
}

struct CarLifeProtoWriter {
    private(set) var data = Data()
    private mutating func varint(_ number: UInt64) {
        var value = number
        while value & ~UInt64(127) != 0 { data.append(UInt8(value & 127) | 128); value >>= 7 }
        data.append(UInt8(value))
    }
    func number(_ field: Int, _ value: Int64) -> Self {
        var copy = self; copy.varint(UInt64(field) << 3); copy.varint(UInt64(bitPattern: value)); return copy
    }
    func text(_ field: Int, _ value: String) -> Self { bytes(field, Data(value.utf8)) }
    func bytes(_ field: Int, _ value: Data) -> Self {
        var copy = self; copy.varint(UInt64(field) << 3 | 2); copy.varint(UInt64(value.count)); copy.data.append(value); return copy
    }
}

// MARK: - Crypto

private final class CarLifeCrypto {
    private var key: Data?
    private(set) var active = false

    /// RSA-PKCS#1 encrypts a fresh AES-128 key with the head unit's SubjectPublicKeyInfo.
    func negotiate(publicKey base64: String) throws -> String {
        guard let der = Data(base64Encoded: base64) else { throw CarLifeError.protocolViolation("invalid_public_key") }
        let pkcs1 = Self.rsaKey(fromSPKI: der) ?? der
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        guard let publicKey = SecKeyCreateWithData(pkcs1 as CFData, attributes as CFDictionary, nil) else {
            throw CarLifeError.protocolViolation("invalid_public_key")
        }
        var fresh = Data(count: 16)
        let status = fresh.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        try require(status == errSecSuccess, "random_failed")
        guard let encrypted = SecKeyCreateEncryptedData(publicKey, .rsaEncryptionPKCS1, fresh as CFData, nil) as Data? else {
            throw CarLifeError.protocolViolation("content_encryption_failed")
        }
        key = fresh
        return encrypted.base64EncodedString()
    }

    func activate() throws { try require(key != nil, "unexpected_phase"); active = true }

    func transform(_ message: CarLifeMessage, encrypt: Bool) throws -> CarLifeMessage {
        guard active, message.id != 98305, !message.payload.isEmpty, let key else { return message }
        var output = Data(count: message.payload.count + kCCBlockSizeAES128)
        let outputCount = output.count
        var moved = 0
        let status = output.withUnsafeMutableBytes { out in
            message.payload.withUnsafeBytes { input in
                key.withUnsafeBytes { k in
                    CCCrypt(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
                            k.baseAddress, kCCKeySizeAES128, nil,
                            input.baseAddress, message.payload.count, out.baseAddress, outputCount, &moved)
                }
            }
        }
        try require(status == kCCSuccess, "content_encryption_failed")
        output.count = moved
        var result = message; result.payload = output
        return result
    }

    /// MD5 over "CARLIFE" + brand + model + sdk + the challenge after its "2.0;" prefix.
    static func authenticate(brand: String, model: String, sdk: String, challenge: String) throws -> String {
        try require(challenge.hasPrefix("2.0;") && challenge.count > 4, "unsupported_auth_challenge")
        let text = "CARLIFE" + brand + model + sdk + challenge.dropFirst(4)
        return Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// SubjectPublicKeyInfo → PKCS#1 RSAPublicKey (the BIT STRING contents), as SecKey expects.
    private static func rsaKey(fromSPKI der: Data) -> Data? {
        let bytes = [UInt8](der)
        func tlv(_ at: Int) -> (tag: UInt8, start: Int, end: Int)? {
            guard at + 1 < bytes.count else { return nil }
            var length = Int(bytes[at + 1]), start = at + 2
            if length & 0x80 != 0 {
                let count = length & 0x7f
                guard count > 0, count <= 4, start + count <= bytes.count else { return nil }
                length = bytes[start..<(start + count)].reduce(0) { $0 << 8 | Int($1) }
                start += count
            }
            guard start + length <= bytes.count else { return nil }
            return (bytes[at], start, start + length)
        }
        guard let outer = tlv(0), outer.tag == 0x30,
              let algorithm = tlv(outer.start), algorithm.tag == 0x30,
              let bits = tlv(algorithm.end), bits.tag == 0x03, bits.end > bits.start + 1, bytes[bits.start] == 0 else { return nil }
        return Data(bytes[(bits.start + 1)..<bits.end])
    }
}

// MARK: - Session

/// One head unit and one authenticated lifetime; a reconnect always gets a new instance.
/// Confined to the CarLifeOutput queue.
private final class Session {
    /// 3.x receivers (protocol 1) neither challenge nor accept parameter sets on every keyframe.
    private enum Profile { case legacy, current
        init?(major: Int64) { switch major { case 1: self = .legacy; case 0, 3, 4: self = .current; default: return nil } }
    }
    // Device information the auth hash is computed over; kept equal to the OpenXPlay relay.
    private static let brand = "OpenXPlay", model = "Relay", sdk = "1"

    let peer: String
    private(set) var active = true
    private(set) var authenticated = false
    var diagStep: String {
        var text = authenticated ? "已建立会话" : deviceSent ? "已发设备信息" : profile != nil ? "已回版本" : "等车机首包"
        if versionPackets > 1 { text += "（版本包×\(versionPackets)）" }
        if lastCommand >= 0 { text += "，末命令 0x" + String(lastCommand, radix: 16) }
        text += "，推流\(streaming ? "开" : "关")，已发视频帧 \(framesSent)"
        if !commandHistory.isEmpty {
            text += "，收命令史 " + commandHistory.suffix(8).map { "0x" + String($0, radix: 16) }.joined(separator: ">")
        }
        text += "，握手 FIX9 夺回+80K，音频帧 \(audioFramesSent)，音频已发\(audioBytesSent / 1024)KB，音频待发\((channels[3]?.pendingAudioBytes ?? 0) / 1024)KB/估延迟\(String(format: "%.2f", Double(channels[3]?.pendingAudioBytes ?? 0) / 192000))s，音频丢弃×\(channels[3]?.droppedAudioFrames ?? 0)/\((channels[3]?.droppedAudioBytes ?? 0) / 1024)KB，清队×\(audioFlushCount)，车机音频应答×\(huAudioResponses)\(huAudioLastHex.isEmpty ? "" : "[\(huAudioLastHex)]")\(huPayloadDiag.isEmpty ? "" : "，车机载荷 \(huPayloadDiag)")"
        if lastKeyCode >= 0 { text += "，末按键码 \(lastKeyCode)" }
        if !sentHistory.isEmpty {
            text += "，发命令史 " + sentHistory.suffix(8).map { "0x" + String($0, radix: 16) }.joined(separator: ">")
        }
        return text
    }
    private var channels: [Int: Link] = [:]
    private let crypto = CarLifeCrypto()
    private var profile: Profile?
    private var deviceSent = false, authAnswered = false, authAccepted = false, capabilitySent = false
    private var lastCommand = -1
    private var commandHistory: [Int] = []
    private var sentHistory: [Int] = []
    private var versionPackets = 0
    /// True once the HU sends anything beyond the version packet (heartbeat gate).
    private var txVariantLocked = false
    private var heartbeatCounter: Int64 = 0
    private var pendingKeyframe: (picture: [Data], parameterSets: [Data])?
    private var streaming = false
    private var encryptionRequested = false
    private let width: Int, height: Int, maxFPS: Int
    private var fps: Int
    private var encoderChannel = 1
    private var lastSent = DispatchTime.now()
    private var lastKeyframeRequest = DispatchTime(uptimeNanoseconds: 0)
    private let createdAt = DispatchTime.now()
    private var framesSent = 0
    private var audioPending = Data()
    private var audioBytesSent: UInt64 = 0
    private var audioFramesSent = 0
    private var huAudioResponses = 0
    private var huPayloadDiag = ""
    private var huAudioLastHex = ""
    private var audioDeclaredForStream = false
    /// FIX9: last PCM arrival, for track-change gap detection.
    private var lastAudioAt = DispatchTime(uptimeNanoseconds: 0)
    private(set) var audioFlushCount = 0
    private var lastKeyCode: Int64 = -1
    private var waitingForKeyframe = true
    private var parameterSetsSent = false
    private var skips = 0
    /// Held fingers in the order they went down; pointer-up indexes refer to this order.
    private var touches: [TouchPoint] = []
    /// Above this backlog on the video socket, frames are skipped to the next keyframe.
    private let skipPendingBytes = 1024 * 1024

    var log: ((String) -> Void)?
    var onState: ((String) -> Void)?
    var onTouches: (([TouchPoint]) -> Void)?
    var onControl: ((CarPlayControl) -> Void)?
    var onKeyframeRequest: ((String) -> Void)?

    init(peer: String, width: Int, height: Int, maxFPS: Int) {
        self.peer = peer; self.width = width; self.height = height; self.maxFPS = maxFPS; fps = maxFPS
    }

    func attach(_ link: Link, channel: Int) { channels[channel] = link }
    func owns(_ link: Link) -> Bool { channels.values.contains { $0 === link } }
    func ownsChannel(_ channel: Int) -> Bool { channels[channel] != nil }

    func receive(_ wire: CarLifeMessage) throws {
        guard active else { return }
        let message = try crypto.transform(wire, encrypt: false)
        lastCommand = message.id
        if message.id != 98305 { txVariantLocked = true }
        if [98313, 98437, 98450, 98344].contains(message.id) {
            huPayloadDiag = "0x" + String(message.id, radix: 16) + "[" + message.payload.prefix(24).map { String(format: "%02x", $0) }.joined(separator: " ") + "]"
        }
        if commandHistory.last != lastCommand { commandHistory.append(lastCommand); if commandHistory.count > 32 { commandHistory.removeFirst() } }
        guard profile != nil || message.id == 98305 || message.id == 98307 || message.id == 98343 else { return }
        func proto() throws -> CarLifeProto { try CarLifeProto(parsing: message.payload) }
        switch message.id {
        case 98305:
            // Wired (USB) handshake as reverse-engineered from Crelay: no MD5 authentication.
            // Reply version-match, then immediately device info and two empty control frames.
            let payload = try? proto()
            let major = payload?.number(1) ?? 0
            profile = Profile(major: major) ?? .current
            versionPackets += 1
            if versionPackets > 1 {
                deviceSent = false; authAnswered = false; authAccepted = false; capabilitySent = false; streaming = false
            }
            log?(CWL("协议版本 {1}.{2}", [String(describing: major), String(describing: payload?.number(2) ?? 0)]))
            // FIX1 (2026-12-16): single fixed burst, exact bytes from Crelay static
            // analysis. Inner-header reserved: MATCH=2, MD_INFO/FOREGROUND/SCREEN_ON=3
            // (USB12 strategies all sent reserved 0 and were ignored). Repeated
            // version packets resend the whole group, same as Crelay.
            channels.values.forEach { $0.outerMode = 0 }
            send(1, 65538, CarLifeProtoWriter().number(1, 1).data, frameType: 2)
            sendDevice()
            send(1, 65563, frameType: 3)
            send(1, 65560, frameType: 3)
            authenticated = true
            onState?(CWL("CarLife：车机 {1} 已连接，握手中", [String(describing: peer)]))
        case 98371:
            // Head unit requests capability declaration + module list (Crelay wired flow).
            requestKeyframe(CWL("提前请求关键帧"))
            sendCapabilityGroup()
        case 98343:
            // FIX2 (2026-12-17): Crelay answers HU_INFO/STATISTIC with the same
            // capability group as the 0x18043 subscription; Honda may never send
            // 0x18043, so waiting for it deadlocks the handshake (in-car evidence).
            log?(CWL("车机统计包已收到"))
            sendCapabilityGroup()
        case 98307:
            sendCapabilityGroup()
        case 98376:
            try require(deviceSent, "unexpected_phase")
            guard let challenge = try proto().text(1) else { throw CarLifeError.protocolViolation("malformed_protobuf") }
            let answer = try CarLifeCrypto.authenticate(brand: Self.brand, model: Self.model, sdk: Self.sdk, challenge: challenge)
            send(1, 65609, CarLifeProtoWriter().text(1, answer).data)
            authAnswered = true
        case 98378:
            try require(authAnswered, "unexpected_phase")
            try require(try proto().number(1) == 1, "auth_rejected")
            authAccepted = true
            send(1, 65611, CarLifeProtoWriter().number(1, 1).data, frameType: 2)
        case 98380:
            try require(authAccepted, "unexpected_phase")
            established(reason: CWL("认证通过"))
            let flags: [(String, Int64)] = [("AAC_SUPPORT", 0), ("CONTENT_ENCRYPTION", 0), ("CONNECT_TYPE", 2)]
            var writer = CarLifeProtoWriter().number(1, Int64(flags.count))
            for (key, value) in flags { writer = writer.bytes(2, CarLifeProtoWriter().text(1, key).number(2, value).data) }
            send(1, 65617, writer.data, frameType: 1)
        case 98386:
            log?(CWL("车机功能列表已收到"))
        case 98411:
            try require(authenticated && !crypto.active, "unexpected_phase")
            guard let key = try proto().text(1) else { throw CarLifeError.protocolViolation("malformed_protobuf") }
            send(1, 65644, CarLifeProtoWriter().text(1, try crypto.negotiate(publicKey: key)).data)
        case 98413:
            try require(!crypto.active, "unexpected_phase")
            send(1, 65646)
        case 98415:
            try crypto.activate()
            log?(CWL("内容加密已启用"))
        case 98311:
            // A receiver that does not challenge establishes the session at video negotiation.
            if !authenticated, profile == .legacy { established(reason: CWL("车机无需认证")) }
            try require(authenticated, "unexpected_phase")
            let payload = try proto()
            guard let rawWidth = payload.number(1), let rawHeight = payload.number(2),
                  (16...16384).contains(rawWidth), (16...16384).contains(rawHeight) else {
                throw CarLifeError.protocolViolation("invalid_display")
            }
            let requestedFPS = Int(payload.number(3) ?? 0)
            fps = requestedFPS > 0 ? min(max(requestedFPS, 1), maxFPS) : maxFPS
            encoderChannel = message.channel
            log?(CWL("车机屏幕 {1}×{2}，请求 {3} FPS；发送 {4}×{5} @ {6} FPS H.264", [String(describing: rawWidth), String(describing: rawHeight), String(describing: requestedFPS), String(describing: width), String(describing: height), String(describing: fps)]))
            send(encoderChannel, 65544, CarLifeProtoWriter().number(1, Int64(width)).number(2, Int64(height)).number(3, Int64(fps)).data, frameType: 3)
        case 98313:
            try require(authenticated, "unexpected_phase")
            // Crelay audio start sequence: sync, audio params (media ch), metadata, sync, sync,
            // module 3 on. Then flush any keyframe cached before handshake end.
            // FIX3: Crelay start order FOREGROUND, metadata, FOREGROUND x2, params, module.
            sendAudioDeclaration()
            // PCM may start much later; re-declare right before first frame.
            audioDeclaredForStream = false
            streaming = true; waitingForKeyframe = true
            onState?(CWL("CarLife：车机已请求画面，正在发送"))
            if let pending = pendingKeyframe {
                pendingKeyframe = nil
                video(picture: pending.picture, keyframe: true, parameterSets: pending.parameterSets)
            }
            requestKeyframe(CWL("车机请求画面"))
        case 98314:
            streaming = false; audioDeclaredForStream = false
            releaseTouches()
            onState?(CWL("CarLife：车机暂停了画面"))
        case 98344:
            // FIX5: HU audio response (0x18028). Crelay re-declares audio
            // params+metadata when the HU opens/acks the audio channel;
            // FIX4 never handled it, so PCM may flow into a closed channel.
            huAudioResponses += 1
            huAudioLastHex = message.payload.prefix(16).map { String(format: "%02x", $0) }.joined(separator: " ")
            log?(CWL("车机音频应答×{1} [{2}]，重发音频声明", [String(huAudioResponses), huAudioLastHex]))
            if streaming { sendAudioDeclaration() }
        case 98389:
            if let code = try? proto().text(1) { log?(CWL("车机状态码 {1}", [String(describing: code.prefix(40))])) }
        case 425985, 425998:
            guard authenticated else { break }
            do { try touch(message.payload, raw: message.id == 425998) }
            catch { log?(CWL("忽略无效触控数据")) }
        case 425992:
            guard authenticated, let code = try? proto().number(1) else { break }
            lastKeyCode = code
            if let control = Self.control(forKey: code) { onControl?(control) }
            else { log?(CWL("未知方向盘按键码 {1}", [String(code)])) }
        default:
            // Empty keepalives and unknown extension messages need no reply.
            break
        }
    }

    // Capability declaration group, byte-exact from Crelay static analysis
    // (reserved 0x44=3, 0x4b=2, 0x51=1, 0x26=3, 0x31=3); sent once per session.
    private func sendCapabilityGroup() {
        guard !capabilitySent else { return }
        capabilitySent = true
        send(1, 65604, CarLifeProtoWriter().number(1, 1)
            .bytes(2, CarLifeProtoWriter().number(1, 0).number(2, 1).data).data, frameType: 3)
        send(1, 65611, CarLifeProtoWriter().number(1, 1).data, frameType: 2)
        send(1, 65617, Data(), frameType: 1)
        var modules = CarLifeProtoWriter().number(1, 4)
        for moduleID: Int64 in [1, 3, 4, 2] {
            modules = modules.bytes(2, CarLifeProtoWriter().number(1, moduleID).number(2, 0).data)
        }
        send(1, 65574, modules.data, frameType: 3)
        send(1, 65585, frameType: 3)
        established(reason: CWL("能力声明已发送"))
    }

    private func established(reason: String) {
        authenticated = true
        onState?(CWL("CarLife：已与车机 {1} 建立会话（{2}）", [String(describing: peer), String(describing: reason)]))
    }

    private func sendDevice() {
        guard !deviceSent else { return }
        var system = utsname(); uname(&system)
        let machine = withUnsafeBytes(of: &system.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let osVersion = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        send(1, 65540, CarLifeProtoWriter().text(1, "iOS").text(4, "iOS").text(7, "iPhone")
            .text(14, machine.isEmpty ? "iPhone" : machine)
            .text(36, osVersion)
            .text(38, "TempDMToken123").data, frameType: 3)
        deviceSent = true
    }

    // MARK: Video

    func video(picture: [Data], keyframe: Bool, parameterSets: [Data]) {
        guard active, authenticated, let videoLink = channels[2], let profile else { return }
        guard streaming else {
            // Cache the latest keyframe so handshake end can flush it immediately (Crelay).
            if keyframe { pendingKeyframe = (picture, parameterSets) }
            return
        }
        if waitingForKeyframe {
            guard keyframe else { return }
            waitingForKeyframe = false
        } else if !keyframe, videoLink.pendingBytes > skipPendingBytes {
            // Never drop a single dependent frame: skip the rest of this GOP and ask for an IDR.
            waitingForKeyframe = true; skips += 1
            if skips == 1 || skips % 10 == 0 { log?(CWL("车机网络跟不上，跳到下一个关键帧（第 {1} 次）", [String(describing: skips)])) }
            requestKeyframe(CWL("网络积压"))
            return
        }
        func annexB(_ units: [Data]) -> Data {
            units.reduce(into: Data()) { $0.append(contentsOf: [0, 0, 0, 1]); $0.append($1) }
        }
        var units = picture
        if keyframe {
            switch profile {
            case .current:
                units = parameterSets + picture
            case .legacy:
                // A 3.x receiver keeps the first parameter sets and supplies them itself after a
                // decoder reset, but only to a keyframe whose first NAL is the IDR slice.
                let idr = Array(picture.drop { VideoCodec.h264.nalType($0) != 5 })
                if !idr.isEmpty {
                    units = (parameterSetsSent ? [] : parameterSets) + idr
                    parameterSetsSent = true
                }
            }
        }
        guard send(2, 131073, annexB(units)) else { return }
        framesSent += 1
        if framesSent == 1 { onState?(CWL("CarLife：正在向车机 {1} 发送 CarPlay 画面", [String(describing: peer)])) }
    }

    /// FIX6: wire ids are standard CarLife MEDIA_INIT 0x30001 / MEDIA_DATA 0x30006.
    /// Crelay's internal ids (0x10003 / 0x60003) are half-swapped by its encoder
    /// (0x1b0d00 rev+split); FIX3-FIX5 wrote the internal form straight BE, so the
    /// HU never recognised the media channel and never answered 0x18028.
    /// PCM data frames: channel 3, 4096-byte slices,
    /// inner [len u32BE][timestamp_ms u32BE][serviceType 6 u16BE][reserved 3 u16BE][PCM].
    /// Crelay audio start sequence; re-sent on HU audio response and
    /// before the first PCM of a stream (stream rebuild re-declare).
    private func sendAudioDeclaration() {
        send(1, 65563, frameType: 3)
        send(1, 65589, CarLifeProtoWriter().text(1, "").text(2, "").text(3, "").text(4, "").text(5, "").data)
        send(1, 65563, frameType: 3); send(1, 65563, frameType: 3)
        send(3, 0x00030001, CarLifeProtoWriter().number(1, 48000).number(2, 2).number(3, 16).data, frameType: 3)
        send(1, 65574, CarLifeProtoWriter().number(1, 1)
            .bytes(2, CarLifeProtoWriter().number(1, 3).number(2, 1).data).data, frameType: 3)
        audioDeclaredForStream = true
    }

    /// FIX9: after a call, drop stale queued audio and force the next PCM
    /// frame to re-declare the media stream to the head unit.
    func flushAudioForReclaim() {
        channels[3]?.flushDroppableAudio()
        audioPending = Data()
        audioDeclaredForStream = false
        audioFlushCount += 1
    }

    func audio(pcm: Data) {
        guard active, authenticated, streaming, let link = channels[3] else { return }
        // FIX9 track-change speedup: a >0.8 s PCM gap means a new track /
        // stream restart; queued audio from before the gap is stale and
        // would play out before the new track, so drop it immediately.
        let now = DispatchTime.now()
        if audioFramesSent > 0,
           now.uptimeNanoseconds - lastAudioAt.uptimeNanoseconds > 800_000_000 {
            link.flushDroppableAudio()
            audioPending = Data()
            audioFlushCount += 1
        }
        lastAudioAt = now
        if !audioDeclaredForStream { sendAudioDeclaration() }
        // FIX7: FIX6 only dropped NEW audio once the shared queue passed
        // 512 KiB (~2.73 s of PCM), so queued stale audio pinned playback
        // 2-3 s behind realtime. Cap queued audio and drop the oldest
        // queued audio to catch up to realtime.
        // FIX8: cap 96 KiB (~0.5 s) -> 128 KiB (~0.67 s); FIX7 latency was
        // fine in-car but slight stutter remained, so trade a little
        // latency for fewer drop-oldest jumps.
        // FIX9: 128 -> 80 KiB (~0.42 s) for faster track changes; the gap
        // flush above does most of the work, the lower cap is secondary.
        audioPending.append(pcm)
        while audioPending.count >= 4096 {
            let chunk = Data(audioPending.prefix(4096))
            audioPending.removeFirst(4096)
            let stamp = UInt32(truncatingIfNeeded: audioBytesSent * 1000 / 192000)
            guard send(3, 0x00030006, chunk, timestamp: stamp) else { return }
            audioBytesSent += 4096
            audioFramesSent += 1
        }
        link.trimDroppableAudio(capBytes: 80 * 1024)
    }

    func tick() {
        guard active, profile != nil, txVariantLocked else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        if now - lastSent.uptimeNanoseconds > 1_000_000_000 {
            heartbeatCounter += 200
            send(1, 65590, CarLifeProtoWriter().number(1, heartbeatCounter).data, frameType: 2) // clientHeartbeat 0x10036
        }
        // Some head units only recover from decoder resets at a keyframe; keep them regular.
        if streaming, now - lastKeyframeRequest.uptimeNanoseconds >= 1_500_000_000 { requestKeyframe(nil) }
    }

    private func requestKeyframe(_ reason: String?) {
        lastKeyframeRequest = .now()
        onKeyframeRequest?(reason ?? CWL("定期刷新"))
    }

    func transportFailure() -> String? {
        if channels.values.contains(where: \.stalled) { return CWL("车机连接写入超时") }
        if !authenticated, DispatchTime.now().uptimeNanoseconds - createdAt.uptimeNanoseconds >= 30_000_000_000 { return CWL("车机认证超时") }
        return nil
    }

    @discardableResult
    private func send(_ channel: Int, _ id: Int, _ payload: Data = Data(), frameType: Int = 0, timestamp: UInt32 = 0) -> Bool {
        guard active, let link = channels[channel] else { return false }
        do {
            // frameType is the inner-header reserved u16 (FIX1: MATCH=2, others=3).
            let reserved = frameType
            let message = try crypto.transform(CarLifeMessage(channel: channel, id: id, payload: payload, frameType: reserved, timestamp: timestamp), encrypt: true)
            link.write(try CarLifeFraming.encode(message), channel: channel, droppableAudio: id == 0x00030006)
            if id != 0x00030006, sentHistory.last != id { sentHistory.append(id); if sentHistory.count > 32 { sentHistory.removeFirst() } }
            lastSent = .now()
            return true
        } catch {
            log?(CWL("发送失败：{1}", [String(describing: error.localizedDescription)])); return false
        }
    }

    // MARK: Input

    /// Action (low byte): 0 down, 1 up, 2 move, 3 cancel, 5 pointer down, 6 pointer up (index in bits 8–15).
    private func touch(_ payload: Data, raw: Bool) throws {
        var contacts: [(id: Int, x: Int, y: Int)] = []
        let action: Int
        if raw {
            let bytes = [UInt8](payload)
            try require(bytes.count >= 4 && (bytes.count - 4) % 5 == 0 && (bytes.count - 4) / 5 <= 10, "invalid_touch")
            action = Int(Int32(bitPattern: UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3])))
            var offset = 4
            while offset < bytes.count {
                contacts.append((Int(bytes[offset]), Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2]),
                                 Int(bytes[offset + 3]) << 8 | Int(bytes[offset + 4])))
                offset += 5
            }
        } else {
            let proto = try CarLifeProto(parsing: payload)
            guard let value = proto.number(1) else { throw CarLifeError.protocolViolation("invalid_touch") }
            action = Int(truncatingIfNeeded: value)
            if let x = proto.number(2), let y = proto.number(3) { contacts.append((0, Int(x), Int(y))) }
            else { try require([1, 3, 6].contains(action & 255), "invalid_touch") }
            let px = Int(proto.number(4) ?? 0), py = Int(proto.number(5) ?? 0)
            if px != 0 || py != 0 { contacts.append((1, px, py)) }
        }
        let masked = action & 255
        try require([0, 1, 2, 3, 5, 6].contains(masked), "invalid_touch")
        func point(_ c: (id: Int, x: Int, y: Int)) -> TouchPoint {
            TouchPoint(id: c.id, x: min(max(Double(c.x) / Double(width), 0), 1), y: min(max(Double(c.y) / Double(height), 0), 1))
        }
        let valid = contacts.filter { (0...9).contains($0.id) }
        func merge(_ update: [(id: Int, x: Int, y: Int)]) {
            for contact in update {
                if let index = touches.firstIndex(where: { $0.id == contact.id }) { touches[index] = point(contact) }
                else { touches.append(point(contact)) }
            }
        }
        switch masked {
        case 1, 3:
            // Move to the release position first, so the lift happens where the finger was.
            let moved = valid.filter { contact in touches.contains { $0.id == contact.id } }
            if !moved.isEmpty { merge(moved); onTouches?(touches) }
            touches.removeAll()
        case 6:
            let releasedIndex = (action >> 8) & 255
            let releasedID = contacts.indices.contains(releasedIndex) ? contacts[releasedIndex].id
                : touches.indices.contains(releasedIndex) ? touches[releasedIndex].id : nil
            merge(valid)
            if let releasedID {
                // Report the lift position first, then release that finger.
                onTouches?(touches)
                touches.removeAll { $0.id == releasedID }
            }
        default:
            var seen = Set<Int>()
            touches = valid.filter { seen.insert($0.id).inserted }.map(point)
        }
        onTouches?(touches)
    }

    private func releaseTouches() {
        guard !touches.isEmpty else { return }
        touches.removeAll(); onTouches?([])
    }

    /// CarLife key codes (Crelay wired map): 14 back, 15 previous, 16 next.
    /// Legacy Android codes kept as fallback; unknown codes are logged + shown in diagnostics.
    private static func control(forKey code: Int64) -> CarPlayControl? {
        switch code {
        case 14: .back
        case 15: .previous
        case 16: .next
        case 3: .home
        case 4: .back
        case 19, 21: .knobPrevious
        case 20, 22: .knobNext
        case 23, 66: .select
        case 79, 85: .playPause
        case 87: .next
        case 88: .previous
        case 219, 231: .siri
        default: nil
        }
    }

    func close(reason: String) {
        guard active else { return }
        active = false
        log?(CWL("会话结束：{1}（已发送 {2} 帧）", [String(describing: reason), String(describing: framesSent)]))
        Set(channels.values.map(ObjectIdentifier.init)).count; channels.values.first?.cancel()
        channels.removeAll()
        releaseTouches()
    }
}
