import Foundation
import Darwin
import Security

struct ReceiverConfiguration {
    var name = "飞Car"
    static let discoveryType = "_tds-carkit._tcp."
    var address: String
    var ssid: String
    var password: String
    var port: UInt16 = 7000
    var width = 1280
    var height = 720
    var maxFPS = 60
    var videoCodec: VideoCodec = .h264
    var wifiChannel: UInt8 = 36
    var audioEnabled = true
    var browserAudio = false
    var airPlayStreamID: UUID?
    var rightHandDrive = false
    var videoOutputPort: UInt16?
    /// HTTPS (WebCodecs) port; nil disables it. Defaults to the HTTP port + 1.
    var secureVideoOutputPort: UInt16?
    let deviceID: String
    /// Experimental CarLife output to a head unit; needs H.264 at or below 1920×1080.
    var carLifeEnabled = false
    /// Head unit IPv4 for CarLife discovery; nil sweeps the local network.
    var carLifeAddress: String?
    var zeehoAddress: String?
    var zeehoAutomaticAddress = false
    var zeehoQianjiang = false
    var zeehoHandlebarInput = false
    var zeehoProfile: TailingDisplayProfile = .zeeho62
    var zeehoFrameRate: ZeehoFrameRate = .fps25
    var zeehoVideoMode: ZeehoVideoMode = .transcode
    /// 新一代 6.2 寸（AE4i Pro+）可单独调的码率与 H.264 档位。
    var zeehoBitrate: ZeehoBitrate = .auto
    var zeehoEncodeProfile: ZeehoEncodeProfile = .baseline
    /// 春风仪表（MotoPlay / PXC）：手机监听 10920/10921/10922，向仪表 10930 探测。
    /// 留空表示自动取本机所在网段的网关（仪表热点一般是 .1）。
    var cfmotoAddress: String?
    var cfmotoProfile: CfmotoProfile?
    var motorcycleProfile: MotorcycleProfile?
    var motorcycleAddress: String?
    var eryaVideoPort: UInt16 = 11111
    var eryaControlPort: UInt16 = 11113
    var motorcycleBluetoothID: UUID?
    /// ZXMOTO（EYLink / EryaNet）：手机加入仪表热点（`iteAP` 或 `ZXMOTO-…`）后直连 192.168.43.1，
    /// 镜像走 TCP 11111（BSD socket 直连，连接失败会在日志打印 errno），控制 TCP 11113。
    /// 留空时自动取手机 IP 网段的 .1（如 192.168.21.1 / 192.168.43.1）。
    var eylinkAddress: String?
    var eylinkProfile: EylinkProfile?
    var declaredProtocolOutput: VehiclePreset?
    var ninebotAddress: String?
    var ninebotMode: NinebotOutput.Mode = .fiveInch
    var tailingAddress: String?
    var tailingSevenAddress: String?
    var zxmotoAddress: String?
    var zxmotoPort: UInt16 = 11111
    var tailingPhoneInfo: TailingPhoneInfo?
    var carLinkHeadUnitAddress: String?

    static func validCarLinkAddress(_ address: String) -> Bool {
        var parsed = in_addr()
        guard inet_pton(AF_INET, address, &parsed) == 1 else { return false }
        let value = UInt32(bigEndian: parsed.s_addr)
        let firstOctet = value >> 24
        return firstOctet != 0 && firstOctet != 127 && firstOctet < 224
    }
    var carLinkRelayAddress: String?
    static let carLinkRelayPort: UInt16 = 24890
    /// Physical width declared to the iPhone; larger values fit more (smaller) icons per page.
    var widthPhysicalMM = CarPlayInfo.defaultWidthPhysicalMM
    /// Where CarPlay draws inside the width×height frame; the rest stays black.
    var viewArea = DisplayViewArea.full
    var browserPerformance: BrowserPerformance = .auto
    var showTouches = false
    /// Square PNG (≤ 192 px) for the car button on the CarPlay home screen; nil hides it.
    var oemIconPNG: Data?
    var oemIconLabel = "飞Car"

    /// Choices for "CarPlay 图标大小", as declared screen widths (OpenXPlay offers the same four).
    static let iconSizes: [(title: String, widthMM: Int)] = [(CWL("大"), 125), (CWL("默认"), 200), (CWL("较小"), 250), (CWL("最小"), 300)]

    /// CarPlay day/night appearance. Raw values are persisted.
    enum Appearance: Int, CaseIterable {
        case system = 0, light = 1, dark = 2
        var title: String { [CWL("跟随系统"), CWL("白天"), CWL("夜间")][rawValue] }
    }

    struct Resolution { let label: String; let width: Int; let height: Int }
    /// Offered display sizes, landscape. Index order matches the settings control.
    static let resolutions = [
        Resolution(label: "480P", width: 800, height: 480),
        Resolution(label: "720P", width: 1280, height: 720),
        Resolution(label: "1080P", width: 1920, height: 1080),
        Resolution(label: "2K", width: 2560, height: 1440),
        Resolution(label: "4K", width: 3840, height: 2160)
    ]
    static let defaultResolutionIndex = 1

    struct AspectRatio {
        let width: Int
        let height: Int
        var title: String { "\(width):\(height)" }
    }
    static let aspectRatios = [
        AspectRatio(width: 16, height: 9), .init(width: 16, height: 10),
        .init(width: 4, height: 3), .init(width: 3, height: 2), .init(width: 1, height: 1),
        .init(width: 21, height: 9), .init(width: 32, height: 9),
        .init(width: 3, height: 1), .init(width: 4, height: 1),
        .init(width: 3, height: 4), .init(width: 9, height: 16), .init(width: 9, height: 19),
        .init(width: 9, height: 20), .init(width: 1, height: 3), .init(width: 1, height: 4)
    ]

    /// Treat the resolution tier as a pixel budget. Align both edges for video encoding.
    static func fixedDisplaySize(area: Int, ratio: AspectRatio, maxWidth: Int, maxHeight: Int) -> (Int, Int) {
        let aspect = min(max(Double(ratio.width) / Double(ratio.height), 320 / Double(maxHeight)),
                         Double(maxWidth) / 320)
        let height = max(320, 320 / aspect, min(Double(maxHeight), Double(maxWidth) / aspect,
                                               (Double(area) / aspect).squareRoot()))
        return (min(maxWidth, max(320, Int(height * aspect / 2) * 2)),
                min(maxHeight, max(320, Int(height / 2) * 2)))
    }

    static func wifiIPv4Address() -> String? {
        localIPv4Addresses(interface: "en0").first
    }

    static func localIPv4Addresses(interface: String? = nil) -> [String] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var result: [String] = []
        var current = first
        while let entry = current {
            defer { current = entry.pointee.ifa_next }
            let name = String(cString: entry.pointee.ifa_name)
            guard interface == nil || interface == name,
                  let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  entry.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  entry.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let value = String(cString: host)
                if interface != nil && (value.hasPrefix("169.254.") || value.hasPrefix("0.")) { continue }
                if name == "en0" { result.insert(value, at: 0) }
                else { result.append(value) }
            }
        }
        return result
    }

    static func persistentDeviceID() -> String {
        if let existing = UserDefaults.standard.string(forKey: "receiverDeviceID") { return existing }
        var random = [UInt8](repeating: 0, count: 6)
        _ = SecRandomCopyBytes(kSecRandomDefault, random.count, &random)
        random[0] = (random[0] | 2) & 0xfe
        let value = random.map { String(format: "%02X", $0) }.joined(separator: ":")
        UserDefaults.standard.set(value, forKey: "receiverDeviceID")
        return value
    }

    func validate(requiresLocalAddress: Bool = true, requiresWiFiCredentials: Bool = true) throws {
        var parsed = in_addr()
        guard inet_pton(AF_INET, address, &parsed) == 1 else {
            throw ConfigurationError(CWL("请选择有效的 IPv4 地址。"))
        }
        if requiresLocalAddress && !Self.localIPv4Addresses().contains(address) {
            throw ConfigurationError(CWL("请选择属于本机当前网络连接的 IP 地址。"))
        }
        // Fixed presets or a size that follows the head unit: even, within 320…3840 per side and
        // at most 4K in area; the requested CarPlay frame rate is 30–60 in steps of 5.
        guard (320...3840).contains(width), (320...3840).contains(height), width % 2 == 0, height % 2 == 0,
              width * height <= 3840 * 2160,
              (30...60).contains(maxFPS), maxFPS % 5 == 0, (100...400).contains(widthPhysicalMM) else {
            throw ConfigurationError(CWL("请选择受支持的分辨率和帧率。"))
        }
        if let carLifeAddress {
            var parsedCarLife = in_addr()
            guard inet_pton(AF_INET, carLifeAddress, &parsedCarLife) == 1 else {
                throw ConfigurationError(CWL("CarLife 车机 IP 地址无效，请填写 IPv4 地址或留空。"))
            }
        }
        if let zeehoAddress, !zeehoAutomaticAddress {
            var target = in_addr()
            guard inet_pton(AF_INET, zeehoAddress, &target) == 1, zeehoAddress != address,
                  !zeehoAddress.hasPrefix("127."), !zeehoAddress.hasPrefix("0."),
                  !zeehoAddress.hasPrefix("169.254."), UInt32(bigEndian: target.s_addr) < 0xe0000000 else {
                throw ConfigurationError(CWL("请输入有效的极核仪表 IPv4 地址，与本机 IP 不同。"))
            }
        }
        if let cfmotoAddress, !cfmotoAddress.isEmpty {
            var target = in_addr()
            guard inet_pton(AF_INET, cfmotoAddress, &target) == 1, cfmotoAddress != address,
                  !cfmotoAddress.hasPrefix("127."), !cfmotoAddress.hasPrefix("0."),
                  !cfmotoAddress.hasPrefix("169.254."), UInt32(bigEndian: target.s_addr) < 0xe0000000,
                  !cfmotoAddress.hasSuffix(".0"), !cfmotoAddress.hasSuffix(".255") else {
                throw ConfigurationError("请输入春风仪表真实的 IPv4 地址（不能用网段地址 .0 或广播地址 .255），留空则自动取网关 .1。")
            }
        }
        if let profile = motorcycleProfile {
            if profile.usesEryaPorts && (eryaVideoPort == 0 || eryaControlPort == 0 || eryaVideoPort == eryaControlPort) {
                throw ConfigurationError(CWL("请输入 1–65535 范围内的不同画面和控制端口。"))
            }
            if let ip = motorcycleAddress, !ip.isEmpty {
                var target = in_addr()
                guard inet_pton(AF_INET, ip, &target) == 1, ip != address,
                      !ip.hasPrefix("127."), !ip.hasPrefix("0."), !ip.hasPrefix("169.254."),
                      UInt32(bigEndian: target.s_addr) < 0xe0000000,
                      !ip.hasSuffix(".0"), !ip.hasSuffix(".255") else { throw ConfigurationError(CWL("请输入有效的仪表 IPv4 地址。")) }
            }
            if profile.transport == .thinkerRide && motorcycleBluetoothID == nil { throw ConfigurationError(CWL("请先扫描并选择仪表蓝牙。")) }
        }
        if let eylinkAddress, !eylinkAddress.isEmpty {
            var target = in_addr()
            guard inet_pton(AF_INET, eylinkAddress, &target) == 1, eylinkAddress != address,
                  !eylinkAddress.hasPrefix("127."), !eylinkAddress.hasPrefix("0."),
                  !eylinkAddress.hasPrefix("169.254."), UInt32(bigEndian: target.s_addr) < 0xe0000000,
                  !eylinkAddress.hasSuffix(".0"), !eylinkAddress.hasSuffix(".255") else {
                throw ConfigurationError(CWL("请输入 ZXMOTO 仪表真实的 IPv4 地址（不能用 .0/.255），默认 192.168.43.1。"))
            }
        }
        if let ninebotAddress {
            var target = in_addr()
            guard inet_pton(AF_INET, ninebotAddress, &target) == 1, ninebotAddress != address,
                  !ninebotAddress.hasPrefix("127."), !ninebotAddress.hasPrefix("0."),
                  !ninebotAddress.hasPrefix("169.254."), UInt32(bigEndian: target.s_addr) < 0xe0000000 else {
                throw ConfigurationError(CWL("请输入有效的九号仪表 IPv4 地址，与本机 IP 不同。"))
            }
        }
        if let tailingAddress = tailingAddress ?? tailingSevenAddress {
            var target = in_addr()
            guard inet_pton(AF_INET, tailingAddress, &target) == 1, tailingAddress != address,
                  !tailingAddress.hasPrefix("127."), !tailingAddress.hasPrefix("0."),
                  UInt32(bigEndian: target.s_addr) < 0xe0000000 else {
                throw ConfigurationError(CWL("请输入有效的台铃仪表 IPv4 地址，与本机 IP 不同。"))
            }
        }
        if let zxmotoAddress, !zxmotoAddress.isEmpty {
            var target = in_addr()
            guard inet_pton(AF_INET, zxmotoAddress, &target) == 1, zxmotoAddress != address,
                  !zxmotoAddress.hasPrefix("127."), !zxmotoAddress.hasPrefix("0."),
                  !zxmotoAddress.hasPrefix("169.254."), UInt32(bigEndian: target.s_addr) < 0xe0000000,
                  !zxmotoAddress.hasSuffix(".0"), !zxmotoAddress.hasSuffix(".255"),
                  zxmotoPort > 0 else {
                throw ConfigurationError(CWL("请输入 ZxMoto 仪表真实的 IPv4 地址和端口。"))
            }
        }
        if let declaredProtocolOutput, declaredProtocolOutput.address == address {
            throw ConfigurationError(CWL("仪表地址不能与本机地址相同。"))
        }
        if let carLinkHeadUnitAddress, !Self.validCarLinkAddress(carLinkHeadUnitAddress) || carLinkHeadUnitAddress == address {
            throw ConfigurationError(CWL("请输入 CarLink 车机的 IPv4 地址。"))
        }
        if let carLinkRelayAddress {
            var address = in_addr()
            guard inet_pton(AF_INET, carLinkRelayAddress, &address) == 1 else {
                throw ConfigurationError(CWL("请输入 CarLink 中继的 IPv4 地址。"))
            }
        }
        guard requiresWiFiCredentials else { return }
        guard !ssid.isEmpty, ssid.utf8.count <= 32 else {
            throw ConfigurationError(ssid.isEmpty ? CWL("启动前请输入 Wi-Fi 名称。") : CWL("Wi-Fi 名称不能超过 32 个 UTF-8 字节。"))
        }
        guard password.isEmpty || (8...63).contains(password.utf8.count) else {
            throw ConfigurationError(CWL("请输入 8–63 字节的 Wi-Fi 密码，开放网络则留空。"))
        }
    }
}

struct ConfigurationError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
