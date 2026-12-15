import Foundation
import Darwin

/// New profiles only. Existing CFMOTO presets retain their fixed 10930 startup behavior.
final class EasyConnDiscovery: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    struct Endpoint { let address: String; let port: UInt16; let package: String }
    private let browser = NetServiceBrowser()
    private var services: [NetService] = []
    private var result: Endpoint?
    private let completed = DispatchSemaphore(value: 0)
    private let expected: String?
    private let decodesVogeTXT: Bool
    init(expected: String?, decodesVogeTXT: Bool = false) {
        self.expected = expected
        self.decodesVogeTXT = decodesVogeTXT
    }
    static func find(expected: String?, timeout: Double = 4, decodesVogeTXT: Bool = false) -> Endpoint? {
        precondition(!Thread.isMainThread)
        let search = EasyConnDiscovery(expected: expected, decodesVogeTXT: decodesVogeTXT)
        DispatchQueue.main.async { search.browser.delegate = search; search.browser.searchForServices(ofType: "_EasyConn._tcp.", inDomain: "local.") }
        _ = search.completed.wait(timeout: .now() + timeout)
        var endpoint: Endpoint?
        DispatchQueue.main.sync {
            endpoint = search.result
            search.browser.stop(); search.browser.delegate = nil
            search.services.forEach { $0.stop(); $0.delegate = nil }
        }
        return endpoint
    }
    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        services.append(service); service.delegate = self; service.resolve(withTimeout: 3)
    }
    func netServiceDidResolveAddress(_ sender: NetService) {
        guard result == nil, (1...65535).contains(sender.port) else { return }
        let txt = sender.txtRecordData().map(NetService.dictionary(fromTXTRecord:)) ?? [:]
        let package: String
        let port: UInt16
        if decodesVogeTXT {
            let fields = Dictionary(txt.map { ($0.key.lowercased(), Self.vogeTXTValue($0.value)) }, uniquingKeysWith: { first, _ in first })
            let advertisedPackage = fields["packagename"] ?? ""
            let name = sender.name.lowercased()
            guard advertisedPackage.lowercased() == "net.easyconn.carman.neutral"
                    || name.contains("voge") || name.contains("250rr") || name.contains("无极") else { return }
            package = advertisedPackage
            port = fields["port"].flatMap(UInt16.init).flatMap { $0 > 0 ? $0 : nil } ?? UInt16(sender.port)
        } else {
            guard let data = txt["packagename"], let value = String(data: data, encoding: .utf8), !value.isEmpty else { return }
            package = value
            port = UInt16(sender.port)
        }
        for data in sender.addresses ?? [] {
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let ip: String? = data.withUnsafeBytes { raw in
                guard raw.count >= MemoryLayout<sockaddr_in>.size, let base = raw.baseAddress else { return nil }
                let sa = base.assumingMemoryBound(to: sockaddr.self)
                guard sa.pointee.sa_family == sa_family_t(AF_INET),
                      getnameinfo(sa, socklen_t(data.count), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
                return String(cString: host)
            }
            guard let ip, !ip.hasPrefix("127."), expected == nil || expected == ip else { continue }
            result = Endpoint(address: ip, port: port, package: package); completed.signal(); return
        }
    }

    static func vogeTXTValue(_ data: Data) -> String {
        guard let raw = String(data: data, encoding: .utf8) else { return "" }
        let bytes = Array(raw.utf8)
        // Plain TCP port values are decimal. Do not reinterpret them as hex text.
        if UInt16(raw) != nil, bytes.count <= 5 { return raw }
        guard !bytes.isEmpty, bytes.count.isMultiple(of: 2) else { return raw }
        var decoded = Data()
        for index in stride(from: 0, to: bytes.count, by: 2) {
            guard let value = UInt8(String(decoding: bytes[index..<(index + 2)], as: UTF8.self), radix: 16),
                  (32...126).contains(value) else { return raw }
            decoded.append(value)
        }
        return String(decoding: decoded, as: UTF8.self)
    }
}

/// Offline configuration import adapted from xiaoA0v0's EasyConn QR formats in 飞Car #92.
struct EasyConnInstrumentQR {
    let ssid: String
    let password: String?
    let address: String?
    let usesWiFiDirect: Bool

    init?(text: String) {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, raw.utf8.count <= 4096 else { return nil }
        let fields: [String: String]
        if raw.prefix(5).uppercased() == "WIFI:" {
            fields = Self.wifiFields(raw.dropFirst(5))
        } else if let marker = raw.range(of: "Wifi=", options: .caseInsensitive),
                  let separator = raw[marker.upperBound...].firstIndex(of: "#") {
            let name = String(raw[marker.upperBound..<separator])
            let password = String(raw[raw.index(after: separator)...].prefix { $0 != "&" })
            guard let name = name.removingPercentEncoding, let password = password.removingPercentEncoding else { return nil }
            fields = ["ssid": name, "pwd": password]
        } else {
            let query = raw.firstIndex(of: "?").map { raw[raw.index(after: $0)...] } ?? raw[...]
            var parsed: [String: String] = [:]
            for field in query.prefix(while: { $0 != "#" }).split(separator: "&") {
                let pair = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard pair.count == 2 else { continue }
                guard let key = String(pair[0]).removingPercentEncoding,
                      let value = String(pair[1]).removingPercentEncoding else { return nil }
                parsed[key.lowercased()] = value
            }
            fields = parsed
        }

        let isRide = raw.range(of: "_ylqx", options: .caseInsensitive) != nil
        let allowsDeviceName = isRide || raw.range(of: "_sdk", options: .caseInsensitive) != nil
        guard fields["port1"] == nil, fields["port2"] == nil,
              let ssid = fields["ssid"] ?? (allowsDeviceName ? fields["name"] ?? fields["device"] : nil),
              !ssid.isEmpty, ssid.utf8.count <= 32, !ssid.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let security = (fields["auth"] ?? "").lowercased()
        let password = fields["pwd"] ?? fields["password"] ?? fields["pass"]
        guard password.map({ $0.utf8.count <= 63 && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }) ?? true else { return nil }
        let address = (fields["ip"] ?? fields["host"]).flatMap { $0.isEmpty ? nil : $0 }
        if let address {
            var parsed = in_addr()
            guard inet_pton(AF_INET, address, &parsed) == 1 else { return nil }
            let ip = UInt32(bigEndian: parsed.s_addr)
            let isPrivate = ip >> 24 == 10 || ip >> 20 == 0xac1 || ip >> 16 == 0xc0a8
            guard isPrivate, ip & 255 != 0, ip & 255 != 255 else { return nil }
        }
        let action = fields["action"].flatMap(Int.init) ?? 0
        self.ssid = ssid
        self.password = security == "nopass" || security == "open" ? "" : password
        self.address = address
        usesWiFiDirect = ssid.uppercased().hasPrefix("DIRECT-") || (action & 8 != 0 && action & 3 == 0) || (isRide && action == 0)
    }

    private static func wifiFields(_ payload: Substring) -> [String: String] {
        var fields: [String: String] = [:]
        var field = ""
        var escaped = false
        for character in payload {
            if escaped {
                field.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == ";" {
                let pair = field.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                if pair.count == 2, let key = ["S": "ssid", "P": "pwd", "T": "auth"][pair[0].uppercased()] {
                    fields[key] = String(pair[1])
                }
                field = ""
            } else {
                field.append(character)
            }
        }
        return fields
    }
}
