import CoreBluetooth
import Foundation
import Network

/// ThinkerRide BLE control plus the three TCP channels used by the Kove 800X TFT.
/// Adapted from MapaX/KoveMirror (MIT), with bounded video writes and reconnect handling.
final class KoveConnection: NSObject, @unchecked Sendable {
    private let profile: Kove800XProfile
    private let localAddress: String
    private let onLog: (String) -> Void
    private let onControl: (CarPlayControl) -> Void
    private let queue = DispatchQueue(label: "CarWithin.kove.connection", qos: .userInitiated)
    private let condition = NSCondition()

    private var closed = false
    private var failure: Error?
    private var videoReady = false
    private var videoGeneration: UInt64 = 0
    private var videoWriteInFlight = false
    private var videoWriteSerial: UInt64 = 0
    private var listeners: [UInt16: NWListener] = [:]
    private var controlConnection: NWConnection?
    private var videoConnection: NWConnection?
    private var heartbeatConnection: NWConnection?
    private var heartbeatTimer: DispatchSourceTimer?
    private var videoHeartbeatTimer: DispatchSourceTimer?
    private var bleHeartbeatTimer: DispatchSourceTimer?
    private var controlHandshakeCompleted = false
    private var controlParser = KoveControlParser()

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?
    private var bleReady = false
    private var mirrorRequested = false
    private var mirrorSent = false
    private var stopping = false
    private var writeQueue: [Data] = []
    private var writing = false
    private var sequence: UInt16 = 0
    private var bleControlParser = KoveControlParser()
    private var lastHandlebarValue: Int?
    private var lastHandlebarAt = Date.distantPast

    private static let peripheralKey = "kove800XLastPeripheral"
    private let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    init(localAddress: String, profile: Kove800XProfile,
         onLog: @escaping (String) -> Void, onControl: @escaping (CarPlayControl) -> Void) {
        self.localAddress = localAddress
        self.profile = profile
        self.onLog = onLog
        self.onControl = onControl
    }

    func start() {
        condition.lock()
        closed = false
        failure = nil
        videoReady = false
        videoWriteInFlight = false
        condition.broadcast()
        condition.unlock()
        queue.async { [self] in
            stopping = false
            mirrorRequested = false
            mirrorSent = false
            bleReady = false
            controlHandshakeCompleted = false
            controlParser = KoveControlParser()
            bleControlParser = KoveControlParser()
            writeQueue.removeAll(); writing = false
            setupListeners()
            central = CBCentralManager(delegate: self, queue: queue)
        }
    }

    func stop() {
        queue.async { [self] in
            guard !closed, !stopping else { return }
            stopping = true
            sendMirror(active: false)
            heartbeatTimer?.cancel(); heartbeatTimer = nil
            videoHeartbeatTimer?.cancel(); videoHeartbeatTimer = nil
            listeners.values.forEach { $0.cancel() }; listeners.removeAll()
            controlConnection?.cancel(); controlConnection = nil
            videoConnection?.cancel(); videoConnection = nil
            heartbeatConnection?.cancel(); heartbeatConnection = nil
            condition.lock()
            videoReady = false
            videoWriteInFlight = false
            condition.broadcast()
            condition.unlock()
            queue.asyncAfter(deadline: .now() + 0.45) { [self] in closeAfterWrites(attempt: 0) }
        }
    }

    private func closeAfterWrites(attempt: Int) {
        guard !closed else { return }
        if (writeQueue.isEmpty && !writing) || attempt >= 20 {
            close()
        } else {
            queue.asyncAfter(deadline: .now() + 0.1) { [self] in closeAfterWrites(attempt: attempt + 1) }
        }
    }

    private func close() {
        condition.lock()
        if closed { condition.unlock(); return }
        closed = true
        videoReady = false
        videoWriteInFlight = false
        condition.broadcast()
        condition.unlock()

        heartbeatTimer?.cancel(); heartbeatTimer = nil
        videoHeartbeatTimer?.cancel(); videoHeartbeatTimer = nil
        bleHeartbeatTimer?.cancel(); bleHeartbeatTimer = nil
        listeners.values.forEach { $0.cancel() }; listeners.removeAll()
        controlConnection?.cancel(); controlConnection = nil
        videoConnection?.cancel(); videoConnection = nil
        heartbeatConnection?.cancel(); heartbeatConnection = nil
        central?.stopScan()
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        central?.delegate = nil; central = nil
        peripheral?.delegate = nil; peripheral = nil
        writeCharacteristic = nil; notifyCharacteristic = nil
        bleReady = false
        mirrorSent = false
        writeQueue.removeAll(); writing = false
        bleControlParser = KoveControlParser()
    }

    func checkHealth() throws {
        condition.lock(); defer { condition.unlock() }
        try checkLocked()
    }

    private func checkLocked() throws {
        if let failure { throw failure }
        if closed { throw TailingError.closed }
    }

    @discardableResult
    func waitForVideo(timeout: TimeInterval = 60) throws -> UInt64 {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while !closed && failure == nil && !videoReady {
            if !condition.wait(until: deadline) {
                throw TailingError.timeout("等待凯越 800X 视频通道，请在仪表上打开屏幕导航")
            }
        }
        try checkLocked()
        return videoGeneration
    }

    /// Sends one complete Annex-B access unit and waits for Network.framework to consume it.
    /// This bounds latency instead of queuing seconds of H.264 behind a slow Wi-Fi link.
    func sendH264(_ accessUnit: Data) throws {
        guard accessUnit.count > 4, accessUnit.count <= 8 * 1024 * 1024,
              accessUnit.prefix(4) == Data([0, 0, 0, 1]) else {
            throw TailingError.protocolFailure("凯越 800X H.264 Annex B 帧无效或过长")
        }
        condition.lock()
        guard !closed, failure == nil, videoReady, let video = videoConnection else {
            let error: Error = failure ?? TailingError.closed
            condition.unlock()
            throw error
        }
        videoWriteSerial &+= 1
        let writeSerial = videoWriteSerial
        videoWriteInFlight = true
        condition.unlock()

        queue.async { [self] in
            video.send(content: accessUnit, completion: .contentProcessed { [self] error in
                condition.lock()
                if videoWriteSerial == writeSerial {
                    videoWriteInFlight = false
                    if let error, videoConnection === video, failure == nil {
                        failure = TailingError.channel("发送凯越 800X H.264", error)
                    }
                }
                condition.broadcast()
                condition.unlock()
            })
        }

        condition.lock()
        defer { condition.unlock() }
        var error: Error?
        let deadline = Date().addingTimeInterval(2)
        while videoWriteSerial == writeSerial && videoWriteInFlight && !closed && failure == nil {
            if !condition.wait(until: deadline) {
                // A stalled write drops this video generation only; the session survives and
                // the next frame waits for a fresh VideoSize handshake and IDR.
                error = TailingError.timeout("凯越 800X 视频通道写入")
                videoReady = false
                videoWriteSerial &+= 1
                videoWriteInFlight = false
                condition.broadcast()
                queue.async { [self] in
                    markVideoDisconnected(video, reason: "写入超时")
                    video.cancel()
                }
                break
            }
        }
        if let error { throw error }
        try checkLocked()
    }

    private func fail(_ error: Error) {
        condition.lock()
        guard !closed, failure == nil else { condition.unlock(); return }
        failure = error
        condition.broadcast()
        condition.unlock()
        onLog("凯越 800X 连接异常：\(error.localizedDescription)")
    }

    // MARK: - TCP listeners

    private func setupListeners() {
        setupListener(port: KoveProtocol.controlPort, name: "控制") { [weak self] in self?.acceptControl($0) }
        setupListener(port: KoveProtocol.heartbeatPort, name: "心跳") { [weak self] in self?.acceptHeartbeat($0) }
        setupListener(port: KoveProtocol.videoPort, name: "视频") { [weak self] in self?.acceptVideo($0) }
        onLog("凯越 800X 正在监听 \(localAddress):\(KoveProtocol.controlPort)/\(KoveProtocol.heartbeatPort)/\(KoveProtocol.videoPort)")
    }

    private func setupListener(port: UInt16, name: String,
                               handler: @escaping (NWConnection) -> Void) {
        do {
            let parameters = NWParameters.tcp
            parameters.requiredInterfaceType = .wifi
            let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port)!)
            listener.newConnectionHandler = handler
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.onLog("凯越 800X \(name)通道 TCP\(port) 已就绪")
                case .failed(let error):
                    self.fail(TailingError.channel("凯越 800X \(name)监听 TCP\(port)", error))
                default:
                    break
                }
            }
            listeners[port] = listener
            listener.start(queue: queue)
        } catch { fail(error) }
    }

    private func acceptControl(_ connection: NWConnection) {
        controlConnection?.cancel()
        controlConnection = connection
        controlHandshakeCompleted = false
        controlParser = KoveControlParser()
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self else { return }
            switch state {
            case .ready:
                guard let connection else { return }
                self.onLog("凯越 800X 仪表已回连控制通道")
                for packet in KoveProtocol.initialControlSequence() { self.send(connection, packet) }
                self.receiveControl(connection)
            case .failed(let error):
                if self.controlConnection === connection {
                    self.onLog("凯越 800X 控制通道断开：\(error.localizedDescription)")
                }
            case .cancelled:
                if self.controlConnection === connection { self.controlHandshakeCompleted = false }
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func receiveControl(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
            [weak self, weak connection] data, _, complete, error in
            guard let self, let connection else { return }
            if let error {
                self.onLog("凯越 800X 控制读取中断：\(error.localizedDescription)")
                return
            }
            if let data, !data.isEmpty {
                for event in self.controlParser.append(data) {
                    switch event {
                    case .heartbeat:
                        self.send(connection, KoveProtocol.tcpHeartbeat)
                    case .json(let json):
                        self.processIncomingJSON(json)
                    }
                }
                if !self.controlHandshakeCompleted {
                    self.controlHandshakeCompleted = true
                    self.queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                        guard let self, !self.stopping, !self.closed,
                              self.controlConnection === connection else { return }
                        for packet in KoveProtocol.controlHandshakeSequence() { self.send(connection, packet) }
                        self.onLog("凯越 800X 控制握手完成，已请求开启屏幕导航")
                        self.sendMirror(active: true)
                    }
                }
            }
            if !complete { self.receiveControl(connection) }
        }
    }

    private func acceptHeartbeat(_ connection: NWConnection) {
        heartbeatConnection?.cancel()
        heartbeatConnection = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self else { return }
            switch state {
            case .ready:
                guard let connection else { return }
                self.onLog("凯越 800X 独立心跳通道已连接")
                self.startHeartbeat(connection)
            case .failed, .cancelled:
                guard let connection, self.heartbeatConnection === connection else { return }
                self.heartbeatTimer?.cancel()
                self.heartbeatTimer = nil
                self.heartbeatConnection = nil
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func startHeartbeat(_ connection: NWConnection) {
        heartbeatTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 0.2)
        timer.setEventHandler { [weak self, weak connection] in
            guard let self, let connection, self.heartbeatConnection === connection else { return }
            self.send(connection, KoveProtocol.tcpHeartbeat)
        }
        heartbeatTimer = timer
        timer.resume()
    }

    private func acceptVideo(_ connection: NWConnection) {
        condition.lock()
        let previous = videoConnection
        videoConnection = connection
        // Invalidate the old generation so no frame reaches the new socket before its
        // 69-byte VideoSize header completion sets videoReady again.
        videoReady = false
        videoWriteSerial &+= 1
        videoWriteInFlight = false
        condition.broadcast()
        condition.unlock()
        previous?.cancel()
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self else { return }
            switch state {
            case .ready:
                guard let connection else { return }
                self.onLog("凯越 800X 视频通道已连接：\(self.profile.title) · H.264")
                let header = KoveProtocol.videoSizeHeader(width: self.profile.width, height: self.profile.height)
                connection.send(content: header, completion: .contentProcessed { [weak self, weak connection] error in
                    guard let self, let connection, self.videoConnection === connection else { return }
                    if let error {
                        self.fail(TailingError.channel("发送凯越 800X 视频尺寸头", error))
                        return
                    }
                    self.startVideoHeartbeat(connection)
                    self.condition.lock()
                    self.videoGeneration &+= 1
                    self.videoReady = true
                    self.condition.broadcast()
                    self.condition.unlock()
                })
            case .failed(let error):
                self.markVideoDisconnected(connection, reason: error.localizedDescription)
            case .cancelled:
                self.markVideoDisconnected(connection, reason: "连接已关闭")
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func markVideoDisconnected(_ connection: NWConnection?, reason: String) {
        if let connection, videoConnection !== connection { return }
        condition.lock()
        let changed = videoReady
        videoReady = false
        condition.broadcast()
        condition.unlock()
        videoHeartbeatTimer?.cancel(); videoHeartbeatTimer = nil
        if changed { onLog("凯越 800X 视频通道等待重连：\(reason)") }
    }

    private func startVideoHeartbeat(_ connection: NWConnection) {
        videoHeartbeatTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self, weak connection] in
            guard let self, let connection, self.videoConnection === connection else { return }
            self.send(connection, KoveProtocol.tcpHeartbeat)
        }
        videoHeartbeatTimer = timer
        timer.resume()
    }

    private func send(_ connection: NWConnection, _ data: Data) {
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if let error { self?.onLog("凯越 800X TCP 写入异常：\(error.localizedDescription)") }
        })
    }

    // MARK: - BLE discovery and GATT

    private var serviceUUIDs: [CBUUID] { KoveProtocol.serviceUUIDs.map(CBUUID.init(string:)) }

    private func startScanning(servicesOnly: Bool = false) {
        guard let central, central.state == .poweredOn, !closed else { return }
        onLog("正在搜索凯越 800X 蓝牙仪表…")
        central.scanForPeripherals(withServices: servicesOnly ? serviceUUIDs : nil,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    @discardableResult
    private func reconnectSavedPeripheral() -> Bool {
        guard let central,
              let value = UserDefaults.standard.string(forKey: Self.peripheralKey),
              let identifier = UUID(uuidString: value),
              let saved = central.retrievePeripherals(withIdentifiers: [identifier]).first else { return false }
        peripheral = saved
        saved.delegate = self
        if saved.state == .connected {
            onLog("复用已连接的凯越仪表 \(saved.name ?? "TFT")")
            saved.discoverServices(nil)
        } else {
            onLog("正在重连凯越仪表 \(saved.name ?? "TFT")…")
            central.connect(saved, options: nil)
        }
        return true
    }

    private func sendMirror(active: Bool) {
        if active {
            guard !stopping, !closed else { return }
        }
        mirrorRequested = active
        guard bleReady else {
            if active { onLog("凯越 800X 等待蓝牙握手后开启投屏") }
            return
        }
        guard mirrorSent != active else { return }
        mirrorSent = active
        for message in KoveProtocol.mirrorMessages(active: active) {
            sendJSON(message, allowDuringStop: !active)
        }
        onLog("凯越 800X 已发送\(active ? "开启" : "关闭")屏幕导航指令")
    }

    private func sendJSON(_ json: String, allowDuringStop: Bool = false) {
        guard bleReady, allowDuringStop || !stopping, peripheral != nil, writeCharacteristic != nil else { return }
        writeQueue.append(contentsOf: KoveProtocol.bleFrames(for: json, sequence: &sequence))
        if !writing { writing = true; drainWriteQueue() }
    }

    private func drainWriteQueue() {
        guard let peripheral, let characteristic = writeCharacteristic else { writing = false; return }
        guard !writeQueue.isEmpty else { writing = false; return }
        let type: CBCharacteristicWriteType = characteristic.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        if type == .withoutResponse && !peripheral.canSendWriteWithoutResponse {
            writing = false
            return
        }
        let data = writeQueue.removeFirst()
        let maximum = max(1, peripheral.maximumWriteValueLength(for: type))
        let count = min(maximum, data.count)
        let end = data.index(data.startIndex, offsetBy: count)
        peripheral.writeValue(data.subdata(in: data.startIndex..<end), for: characteristic, type: type)
        // One MTU slice per drain: the remaining bytes wait for the ACK callback
        // so a small MTU cannot push several chunks in a row.
        if end < data.endIndex {
            writeQueue.insert(Data(data[end...]), at: 0)
        }
        if type == .withoutResponse {
            queue.asyncAfter(deadline: .now() + 0.12) { [weak self] in self?.drainWriteQueue() }
        }
    }

    private func startBLEHeartbeat() {
        bleHeartbeatTimer?.cancel()
        sendJSON(KoveProtocol.bleHeartbeat)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in self?.sendJSON(KoveProtocol.bleHeartbeat) }
        bleHeartbeatTimer = timer
        timer.resume()
    }

    private func beginBLEHandshakeIfReady() {
        guard !bleReady, !stopping, !closed,
              writeCharacteristic != nil, notifyCharacteristic?.isNotifying == true else { return }
        bleReady = true
        sequence = 0
        onLog("凯越 800X BLE 通道已就绪，开始 ThinkerRide 握手")
        for message in KoveProtocol.initialBLEMessages(time: timeFormatter.string(from: Date())) { sendJSON(message) }
        startBLEHeartbeat()
        if mirrorRequested { sendMirror(active: true) }
    }

    private func processIncomingJSON(_ text: String) {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if object["msg_id"] as? Int == 10, object["item"] as? Int == 4 {
            let tag = object["tag"] as? Int ?? 0
            sendJSON(KoveProtocol.timeMessage(timeFormatter.string(from: Date()), tag: tag))
            return
        }

        let function = (object["func"] as? String)?.uppercased() ?? ""
        let action = (object["act"] as? String)?.lowercased() ?? ""
        let candidateFunctions: Set<String> = ["MUSIC", "KEY", "MEDIA", "MOTOR_SIGNAL", "HANDLEBAR", "KEY_SIGNAL", "NAVI_KEY", "CONTROL", "BT_KEY"]
        let candidate = candidateFunctions.contains(function) || ["send_signal", "control", "key"].contains(action)
            || object["value"] != nil || object["key"] != nil || object["button"] != nil
        guard candidate else { return }
        let value = (object["value"] as? Int) ?? (object["key"] as? Int)
            ?? (object["button"] as? Int) ?? (object["status"] as? Int) ?? -1
        let pressed = (object["status"] as? Int ?? 1) == 1 || object["value"] != nil || object["key"] != nil
        guard pressed, (0...3).contains(value) else { return }
        let now = Date()
        guard lastHandlebarValue != value || now.timeIntervalSince(lastHandlebarAt) > 0.25 else { return }
        lastHandlebarValue = value; lastHandlebarAt = now
        let control: CarPlayControl
        switch value {
        case 0: control = .back
        case 1: control = .select
        case 2: control = .knobPrevious
        default: control = .knobNext
        }
        onLog("凯越车把按键 \(value) → \(control.title)")
        onControl(control)
    }
}

extension KoveConnection: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        // 排障：把 CoreBluetooth 的原始状态打出来（同一份代码在 1.1.0 能扫到、在我们的包扫不到时，
        // 差别就在这个状态或系统蓝牙授权上，而不是协议）。
        onLog("凯越 800X 蓝牙状态=\(central.state.rawValue)（5=poweredOn 3=unauthorized）")
        switch central.state {
        case .poweredOn:
            onLog("凯越 800X 蓝牙已就绪")
            if !reconnectSavedPeripheral() { startScanning() }
        case .poweredOff:
            onLog("请打开 iPhone 蓝牙以连接凯越 800X")
        case .unauthorized:
            onLog("请在系统设置中允许 飞Car 使用蓝牙")
        default:
            onLog("凯越 800X 等待蓝牙状态恢复")
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? ""
        let advertised = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let upper = name.uppercased()
        let matched = ["CQKY", "KOVE", "THINKER", "TFT", "ZFBT"].contains(where: { upper.contains($0) })
            || advertised.contains(where: serviceUUIDs.contains)
        guard matched, !closed, !stopping else { return }
        // A second matching TFT must not steal the target while one is already connecting.
        if let current = self.peripheral, current !== peripheral,
           current.state == .connected || current.state == .connecting { return }
        guard peripheral.state == .disconnected else { return }
        onLog("发现凯越仪表 \(name.isEmpty ? "TFT" : name)，信号 \(RSSI)")
        self.peripheral = peripheral
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: Self.peripheralKey)
        central.stopScan()
        peripheral.delegate = self
        central.connect(peripheral, options: [
            CBConnectPeripheralOptionNotifyOnConnectionKey: true,
            CBConnectPeripheralOptionNotifyOnDisconnectionKey: true,
            CBConnectPeripheralOptionNotifyOnNotificationKey: true
        ])
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard self.peripheral === peripheral, !closed, !stopping else { return }
        onLog("凯越 800X BLE 已连接，正在发现服务")
        writeCharacteristic = nil; notifyCharacteristic = nil
        bleReady = false
        mirrorSent = false
        writeQueue.removeAll(); writing = false
        bleControlParser = KoveControlParser()
        peripheral.delegate = self
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard self.peripheral === peripheral, !closed, !stopping else { return }
        onLog("凯越 800X BLE 连接失败：\(error?.localizedDescription ?? "已取消")，重新搜索")
        self.peripheral = nil
        startScanning()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard self.peripheral === peripheral else { return }
        onLog("凯越 800X BLE 已断开：\(error?.localizedDescription ?? "连接结束")，等待重连")
        bleReady = false
        mirrorSent = false
        writeCharacteristic = nil; notifyCharacteristic = nil
        writeQueue.removeAll(); writing = false
        bleControlParser = KoveControlParser()
        bleHeartbeatTimer?.cancel(); bleHeartbeatTimer = nil
        condition.lock()
        let dropped = videoConnection
        videoConnection = nil
        videoReady = false
        videoWriteSerial &+= 1
        videoWriteInFlight = false
        condition.broadcast()
        condition.unlock()
        videoHeartbeatTimer?.cancel(); videoHeartbeatTimer = nil
        dropped?.cancel()
        guard !closed, !stopping else { return }
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, !self.closed, !self.stopping else { return }
            central.connect(peripheral, options: nil)
            self.startScanning(servicesOnly: true)
        }
    }
}

extension KoveConnection: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard self.peripheral === peripheral, !closed, !stopping else { return }
        if let error { onLog("凯越 800X 服务发现失败：\(error.localizedDescription)"); return }
        guard let services = peripheral.services else { return }
        if let service = services.first(where: { serviceUUIDs.contains($0.uuid) }) {
            peripheral.discoverCharacteristics([
                CBUUID(string: KoveProtocol.writeCharacteristicUUID),
                CBUUID(string: KoveProtocol.notifyCharacteristicUUID)
            ], for: service)
        } else {
            for service in services { peripheral.discoverCharacteristics(nil, for: service) }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard self.peripheral === peripheral, !closed, !stopping else { return }
        if let error { onLog("凯越 800X 特征发现失败：\(error.localizedDescription)"); return }
        guard let characteristics = service.characteristics else { return }
        for characteristic in characteristics {
            if characteristic.uuid.uuidString.lowercased() == KoveProtocol.writeCharacteristicUUID {
                writeCharacteristic = characteristic
            } else if writeCharacteristic == nil,
                      characteristic.properties.contains(.write) || characteristic.properties.contains(.writeWithoutResponse) {
                writeCharacteristic = characteristic
            }
            if characteristic.uuid.uuidString.lowercased() == KoveProtocol.notifyCharacteristicUUID {
                notifyCharacteristic = characteristic
            } else if notifyCharacteristic == nil,
                      characteristic.properties.contains(.notify) || characteristic.properties.contains(.indicate) {
                notifyCharacteristic = characteristic
            }
        }
        if let notifyCharacteristic, !notifyCharacteristic.isNotifying {
            peripheral.setNotifyValue(true, for: notifyCharacteristic)
        }
        beginBLEHandshakeIfReady()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral === peripheral, !closed, !stopping else { return }
        if let error { onLog("凯越 800X 订阅失败：\(error.localizedDescription)"); return }
        if characteristic.isNotifying {
            notifyCharacteristic = characteristic
            onLog("凯越 800X BLE 通知已开启")
            beginBLEHandshakeIfReady()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral === peripheral, !closed, error == nil,
              characteristic.uuid == notifyCharacteristic?.uuid,
              let data = characteristic.value, !data.isEmpty else { return }
        for event in bleControlParser.append(data) {
            if case .json(let json) = event { processIncomingJSON(json) }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error { onLog("凯越 800X BLE 写入异常：\(error.localizedDescription)") }
        queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.drainWriteQueue() }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        if !writing { writing = true; drainWriteQueue() }
    }
}
