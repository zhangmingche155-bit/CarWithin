import Foundation

/// Opt-in foreground discovery. An open port alone is never accepted as a PXC instrument.
enum PxcAutoStartProbe {
    enum PhoneType: String { case android = "Android", iOS = "iOS" }

    static func verify(localIP: String, targetIP: String, port: UInt16 = 10930, phoneType: PhoneType = .android, hello: Data? = nil, package: String? = nil) -> Bool {
        do {
            let socket = try TailingSocket.create()
            defer { socket.close() }
            try socket.connect(localIP: localIP, remoteIP: targetIP, port: port, timeout: 0.6)
            let payload = try TailingProtocol.json(["phoneType": phoneType.rawValue, "packageName": package ?? Bundle.main.bundleIdentifier ?? "飞Car"])
            try socket.write(hello ?? TailingProtocol.control(0x70000010, payload: payload))
            let reply = try TailingProtocol.readControl { count in
                guard count <= 1024 else { throw TailingError.protocolFailure("探测应答过长") }
                return try socket.readExactly(count, timeout: 0.6)
            }
            let status = try TailingProtocol.object(reply.payload)["status"] as? Bool
            return reply.command == 0x70000011 && status == true
        } catch { return false }
    }
}
