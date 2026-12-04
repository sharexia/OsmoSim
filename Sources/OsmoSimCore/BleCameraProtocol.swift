import Foundation

// MARK: - 蓝牙相机: 相机这一侧的 DUML 状态机
//
// App 经 BLE 控制 DJI 相机有两条流程, 这里都按真相机的样子应答:
//   - RTMP 推流链(核心库 LinkBS::StartLiveStream): 配对 07/45 → 停流清残留 02/8E → 准备直播 02/E1 [1A]
//     → 配网 07/47 → (Action 5 Pro: 图像稳定 02/8E) → 启动推流 08/78 → (新协议机型: confirm 02/8E)
//     → 推流中相机每秒推状态包 0D/02(App 从里面取电量)
//   - 低延迟入网(核心库 StationJoin): 配对 → 保活 00/2B → 身份 07/07 → 录像模式 02/E1 [01]
//     → 角色 07/39 → 切 STA 07/48 → 入网 07/47
//   另有 Wi-Fi 扫描: 07/AB → 相机推 AP 列表 07/AC。
//
// 取值依据, 都不是凭想象:
//   - 回包字节: 2026-11-30 Android 真机日志(Pocket 4 / Action 5 Pro 跑本 App)里相机的原始回包,
//     测试逐字节比对。规律: 序号原样带回, flags 一律 0xC0, 发送方 = 请求的接收方(扫描例外, 见下)。
//   - AP 列表与状态包格式: Mimo 抓包(Action 5 Pro)与同一份日志。
//   - 低延迟入网各步回包: 核心库 StationJoin 注释记录的 iOS 实测(Pocket 3 / Pocket 4 Pro)。
// 本文件只有逻辑, 不碰 CoreBluetooth; 时间由调用方传入(秒, 单调时钟), 便于单测。

// MARK: - 机型

/// 模拟的相机机型。广播名里的写法就是 rawValue: OsmoSim-P3-0001。
public enum BleCameraModel: String, Codable, CaseIterable {
    case p3 = "P3"
    case p4 = "P4"
    case a5p = "A5P"

    public var title: String {
        switch self {
        case .p3: return "Osmo Pocket 3"
        case .p4: return "Osmo Pocket 4"
        case .a5p: return "Osmo Action 5 Pro"
        }
    }

    /// 启动推流载荷: Pocket 4 走 JSON, 其余走旧二进制(核心库 PlanStreamingFor)。
    public var startStreamingFormat: BleStreamRequest.Format { self == .p4 ? .json : .binary }
    /// 新协议机型启动推流后还要等 App 追发 confirm 才真推流(Moblin: "send the confirmation payload to actually start")。
    public var requiresConfirm: Bool { self != .p3 }
    /// 0x07/0x39 能否读出 Wi-Fi 角色。Pocket 3 / Action 5 Pro 回 E0(不支持查询), App 对这两款放宽。
    public var reportsWifiRole: Bool { self == .p4 }
    /// App 配网后会先发图像稳定配置(configure)的机型。
    public var expectsConfigure: Bool { self == .a5p }
}

/// 配对时相机怎么回 0x07/0x45。
public enum BlePairingMode: String, Codable, CaseIterable {
    /// 回 00 01(已配对)。
    case alreadyPaired
    /// 首次回 00 02, 过一会儿相机发 07/46(模拟用户在相机屏幕上点了确认); 本次运行内记住, 之后回 00 01。
    case confirmOnce
    /// 每次连接都回 00 02 并要确认。
    case confirmEveryTime
    /// 回 00 02 后再无下文(用户一直没点确认), 测 App 的看门狗。
    case neverConfirm

    public var title: String {
        switch self {
        case .alreadyPaired: return "已配对"
        case .confirmOnce: return "首次需在相机上确认"
        case .confirmEveryTime: return "每次都要确认"
        case .neverConfirm: return "一直不确认"
        }
    }
}

/// 相机对 0x07/0x47(配网 / 入网)的回答。两条流程共用这一条命令。
public enum BleWifiJoinResult: String, Codable, CaseIterable {
    /// 00 00, 隔几秒才回: 这次真正连上。
    case success
    /// 00 00 00, 秒回: 相机自称本来就在这个网络上。低延迟入网算成功; RTMP 推流链只认 00 00, 会判失败。
    case alreadyOnNetwork
    /// 01 01: 密码错。
    case wrongPassword
    /// 01 FF: 找不到网络。低延迟入网会隔 5 秒重试, 共 3 次。
    case networkNotFound
    /// 一直不回。低延迟入网会转去局域网确认; RTMP 推流链等到 30 秒看门狗。
    case noReply

    public var replyPayload: Data? {
        switch self {
        case .success: return Data([0x00, 0x00])
        case .alreadyOnNetwork: return Data([0x00, 0x00, 0x00])
        case .wrongPassword: return Data([0x01, 0x01])
        case .networkNotFound: return Data([0x01, 0xFF])
        case .noReply: return nil
        }
    }

    public var joined: Bool { self == .success || self == .alreadyOnNetwork }

    public var title: String {
        switch self {
        case .success: return "成功 00 00"
        case .alreadyOnNetwork: return "已在网上 00 00 00"
        case .wrongPassword: return "密码错 01 01"
        case .networkNotFound: return "找不到网络 01 FF"
        case .noReply: return "不回"
        }
    }
}

/// 扫描时推给 App 的一个假接入点。
public struct BleAccessPoint: Codable, Equatable {
    public var ssid: String
    /// 认证/加密类型枚举, 含义未解, App 只透传。真机见过 1 / 2 / 3。
    public var security: UInt8
    /// 信号分级: 0 最强 → 2 最弱。
    public var signalGrade: UInt8
    public var is5GHz: Bool

    public init(ssid: String, security: UInt8 = 1, signalGrade: UInt8 = 0, is5GHz: Bool = false) {
        self.ssid = ssid
        self.security = security
        self.signalGrade = signalGrade
        self.is5GHz = is5GHz
    }

    /// 5 字节属性: [类型][恒 1][信号分级][1 = 5GHz][恒 0](Action 5 Pro 实测)。
    public var attributes: Data { Data([security, 0x01, signalGrade, is5GHz ? 0x01 : 0x00, 0x00]) }

    public static let defaults: [BleAccessPoint] = [
        BleAccessPoint(ssid: "OsmoSim-Office-5G", security: 1, signalGrade: 0, is5GHz: true),
        BleAccessPoint(ssid: "OsmoSim-Office", security: 1, signalGrade: 1, is5GHz: false),
        BleAccessPoint(ssid: "OsmoSim-Lab", security: 3, signalGrade: 2, is5GHz: true),
        BleAccessPoint(ssid: "OsmoSim-Guest", security: 2, signalGrade: 2, is5GHz: false),
    ]
}

/// 各条回包的延迟(毫秒)。默认值取自真机日志里"发出 → 收到回包"的间隔。
public struct BleReplyDelays: Codable, Equatable {
    public var pairMs = 100
    /// 回 00 02 之后多久相机发 07/46(模拟用户在相机屏幕上点确认)。
    public var confirmRequestMs = 3000
    /// 停止推流: 清残留时(没在推)约 0.1 秒回, 推流中约 0.8 秒回。
    public var stopMs = 100
    public var stopWhileStreamingMs = 800
    /// 准备直播(02/E1 [1A]): 真机 2.6~3 秒。
    public var prepareMs = 2500
    /// RTMP 推流链的配网: 真机 3~7 秒。
    public var setupWifiMs = 4000
    public var configureMs = 150
    public var startStreamingMs = 120
    /// confirm 的回包真机约 1.1 秒。
    public var confirmMs = 1000
    public var scanReplyMs = 100
    /// 扫描回包之后多久推 AP 列表。
    public var accessPointListMs = 1500
    public var identityMs = 100
    public var videoModeMs = 100
    public var roleMs = 100
    public var switchStationMs = 300
    /// Pocket 4 切 STA 后多久角色读回 00 01(App 每 2 秒轮询, 最多 6 次)。
    public var roleSwitchMs = 1000
    /// 低延迟入网成功: 真机 2~5 秒。
    public var stationJoinMs = 3000
    /// 00 00 00 秒回: 真机 0.1~0.3 秒。
    public var alreadyOnNetworkMs = 200

    public init() {}

    /// 全部为 0, 测试用。
    public static var immediate: BleReplyDelays {
        var d = BleReplyDelays()
        d.pairMs = 0; d.confirmRequestMs = 0; d.stopMs = 0; d.stopWhileStreamingMs = 0; d.prepareMs = 0
        d.setupWifiMs = 0; d.configureMs = 0; d.startStreamingMs = 0; d.confirmMs = 0; d.scanReplyMs = 0
        d.accessPointListMs = 0; d.identityMs = 0; d.videoModeMs = 0; d.roleMs = 0; d.switchStationMs = 0
        d.roleSwitchMs = 0; d.stationJoinMs = 0; d.alreadyOnNetworkMs = 0
        return d
    }
}

/// 蓝牙相机的全部设置。界面、控制口改的都是它; 改了即时生效(机型 / 编号变了外设会重新广播)。
public struct BleCameraConfig: Codable, Equatable {
    public var model: BleCameraModel = .p3
    /// 广播名里的编号: OsmoSim-<机型>-<编号>。App 的 Debug 规则按这个格式认机型。
    public var id = "0001"
    /// 相机热点 SSID, 也是 0x07/0x07 的身份。必须与 CameraConfig.name 一致:
    /// App 入网后在局域网上用 DUML 读身份比对, 对不上就不认这台相机。
    public var cameraName = "OsmoSim-0001"
    public var pairing: BlePairingMode = .alreadyPaired
    public var wifiJoinResult: BleWifiJoinResult = .success
    /// 推流中状态包里的电量(%)。
    public var batteryPercent = 80
    /// 推流中状态包的间隔(秒), 真机约 1 秒; 0 = 不推。
    public var statusIntervalSeconds: Double = 1
    public var accessPoints = BleAccessPoint.defaults
    /// 即使装得下也把 AP 列表拆成 2 片推(真机在列表超过一帧时才拆), 测 App 的分片合并。
    public var splitAccessPointList = false
    /// 启动推流载荷的格式与机型不符(Pocket 4 收到二进制 / 其它机型收到 JSON)时照回包但不推流, 并报错。
    public var strictPayloadFormat = true
    /// 长帧通知按多少字节分片。真相机长帧(AP 列表 900+ 字节)按 248 字节分片, 与 MTU 无关;
    /// 实际取它与 maximumUpdateValueLength 的较小值。
    public var notifyChunkBytes = 248
    public var delays = BleReplyDelays()

    public init() {}

    /// 广播名, App 的 Debug 规则据此认出"OsmoSim 扮演的某款 DJI 相机"。
    public var advertisedName: String { "OsmoSim-\(model.rawValue)-\(id)" }

    /// 0x07/0x07 回包: 00 + 长度 + 相机热点 SSID(与 DUML 链路的身份同格式)。
    public var identityPayload: Data {
        let ssid = Data(cameraName.utf8.prefix(255))
        var d = Data([0x00, UInt8(ssid.count)])
        d.append(ssid)
        return d
    }

    /// 局部修改: 只改 JSON 里带了的字段(给控制口用), 嵌套的 delays 同样逐字段合并。
    public func merged(withJSON data: Data) throws -> BleCameraConfig {
        let current = try JSONSerialization.jsonObject(with: JSONEncoder().encode(self)) as? [String: Any] ?? [:]
        guard let patch = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.coderReadCorrupt)
        }
        let merged = Self.merge(current, patch)
        return try JSONDecoder().decode(BleCameraConfig.self, from: JSONSerialization.data(withJSONObject: merged))
    }

    private static func merge(_ base: [String: Any], _ patch: [String: Any]) -> [String: Any] {
        var out = base
        for (key, value) in patch {
            if let sub = value as? [String: Any], let old = base[key] as? [String: Any] {
                out[key] = merge(old, sub)
            } else {
                out[key] = value
            }
        }
        return out
    }
}

// MARK: - 启动推流请求

public enum BleStreamResolution: String, Codable {
    case r480p = "480p"
    case r720p = "720p"
    case r1080p = "1080p"
    case unknown

    /// 协议字节来自逆向(核心库 ResolutionByte): 0x47 / 0x04 / 0x0A。
    public init(byte: UInt8) {
        switch byte {
        case 0x47: self = .r480p
        case 0x04: self = .r720p
        case 0x0A: self = .r1080p
        default: self = .unknown
        }
    }

    public var width: Int? {
        switch self {
        case .r480p: return 854
        case .r720p: return 1280
        case .r1080p: return 1920
        case .unknown: return nil
        }
    }

    public var height: Int? {
        switch self {
        case .r480p: return 480
        case .r720p: return 720
        case .r1080p: return 1080
        case .unknown: return nil
        }
    }
}

/// 从 0x08/0x78 载荷里解出的推流参数。
public struct BleStreamRequest: Codable, Equatable {
    public enum Format: String, Codable {
        /// [00][正文长度 LE16][分辨率][码率 LE16][02 00][帧率][00 00 00][URL 长度][00][URL]
        case binary
        /// [01][正文长度 LE16][分辨率][码率 LE16][middle 2][帧率][00 00 00][JSON 长度 LE16][JSON]
        case json
    }

    public var url: String
    public var resolution: BleStreamResolution
    public var resolutionByte: UInt8
    /// 25 / 30; 0 = 用相机默认帧率(协议里只有这三种取值)。
    public var fps: Int
    public var bitrateKbps: Int
    public var model: BleCameraModel
    public var format: Format
    /// 仅 JSON 载荷有。
    public var codec: String?
    public var enhancedRtmp: Bool?

    public init(url: String, resolution: BleStreamResolution, resolutionByte: UInt8, fps: Int, bitrateKbps: Int,
                model: BleCameraModel, format: Format, codec: String? = nil, enhancedRtmp: Bool? = nil) {
        self.url = url
        self.resolution = resolution
        self.resolutionByte = resolutionByte
        self.fps = fps
        self.bitrateKbps = bitrateKbps
        self.model = model
        self.format = format
        self.codec = codec
        self.enhancedRtmp = enhancedRtmp
    }

    public var summary: String {
        var s = "\(url) \(resolution.rawValue) \(fps == 0 ? "默认帧率" : "\(fps)fps") \(bitrateKbps)kbps \(format.rawValue)"
        if let codec { s += " \(codec)" }
        if let enhancedRtmp { s += enhancedRtmp ? " EnhancedRTMP" : "" }
        return s
    }
}

// MARK: - 事件与输出

public enum BleCameraEvent: Equatable {
    /// 配对完成。viaConfirmation = 走了"相机屏幕确认"(相机发了 07/46)。
    case paired(viaConfirmation: Bool)
    /// RTMP 推流链里的配网(收 07/47 时已进直播准备态)。
    case wifiSetup(ssid: String, password: String, result: BleWifiJoinResult)
    /// 低延迟入网成功(07/47 回了 00 00 或 00 00 00)。
    case stationJoined(ssid: String)
    case stationJoinFailed(ssid: String, result: BleWifiJoinResult)
    /// 相机开始往 url 推 RTMP。新协议机型要等到 App 的 confirm 才发出。
    case startStreaming(BleStreamRequest)
    /// 推流中收到停止。
    case stopStreaming
    case accessPointsPushed(count: Int, parts: Int)
}

/// 状态机的输出: 要通知给 App 的整帧(外设负责按 MTU 分片)、事件、日志。
public enum BleOutput: Equatable {
    case notify(Data)
    case event(BleCameraEvent)
    case log(EventKind, String)
}

public struct BleCameraSnapshot: Codable, Equatable {
    public var connected = false
    public var paired = false
    public var awaitingConfirmation = false
    public var livePrepared = false
    public var streaming = false
    /// 已收到启动推流, 等 App 追发 confirm。
    public var waitingForConfirm = false
    public var stream: BleStreamRequest?
    /// "AP" / "STA"。Pocket 3 / Action 5 Pro 读不出角色, 这里仍记着它被切到了哪。
    public var wifiRole = "AP"
    public var lastSsid: String?
    public var commands = 0
    public var keepalives = 0
    public var statusPushes = 0

    public init() {}
}

// MARK: - 载荷编解码

public enum BlePayload {
    /// 配对载荷: 33 字节固定前缀 + [长度][PIN]。相机只校验格式、不校验 PIN 内容。
    static let pairPrefixLength = 33
    /// 状态包里电量的下标(核心库 kBatteryPercentageOffset)。
    public static let batteryOffset = 20

    /// 真机推流中的状态包载荷(34 字节, 2026-11-30 Android 日志), 只替换电量字节。其它字段未解。
    static let statusTemplate: [UInt8] = [
        0x00, 0xDE, 0x0E, 0x00, 0x00, 0xE3, 0xFD, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x68, 0x01, 0x00, 0x31, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x20, 0x04, 0x00, 0x00, 0x00,
        0x00, 0x01,
    ]

    public static func pairPin(_ payload: Data) -> String? {
        let b = [UInt8](payload)
        guard b.count > pairPrefixLength else { return nil }
        let length = Int(b[pairPrefixLength])
        let start = pairPrefixLength + 1
        guard start + length <= b.count else { return nil }
        return String(decoding: b[start..<(start + length)], as: UTF8.self)
    }

    /// 0x07/0x47: [长度][SSID][长度][密码]。两条流程同格式。
    public static func wifiCredentials(_ payload: Data) -> (ssid: String, password: String)? {
        let b = [UInt8](payload)
        guard b.count >= 2 else { return nil }
        let ssidLength = Int(b[0])
        guard ssidLength > 0, 1 + ssidLength < b.count else { return nil }
        let passwordLength = Int(b[1 + ssidLength])
        let passwordStart = 2 + ssidLength
        guard passwordStart + passwordLength <= b.count else { return nil }
        return (String(decoding: b[1..<(1 + ssidLength)], as: UTF8.self),
                String(decoding: b[passwordStart..<(passwordStart + passwordLength)], as: UTF8.self))
    }

    /// 解 0x08/0x78 启动推流载荷。格式按首字节(类型)判断, 不按机型; 与机型是否相符由调用方判断。
    /// warnings 是"能解但与 App 核心库的写法不一致"的地方(长度字段、固定填充), 真相机对其中多数是宽容的。
    public static func startStreaming(_ payload: Data, model: BleCameraModel) -> (request: BleStreamRequest, warnings: [String])? {
        let b = [UInt8](payload)
        guard b.count >= 3 else { return nil }
        let declared = Int(b[1]) | (Int(b[2]) << 8)
        let body = Array(b[3...])
        var warnings: [String] = []
        if declared != body.count { warnings.append("正文长度字段 \(declared) 与实际 \(body.count) 不符") }
        guard body.count >= 11 else { return nil }

        let resolutionByte = body[0]
        let bitrate = Int(body[1]) | (Int(body[2]) << 8)
        let fpsByte = body[5]
        if body[6..<9] != [0x00, 0x00, 0x00] { warnings.append("帧率后的 3 字节填充不是 00 00 00") }
        let fps: Int
        switch fpsByte {
        case 2: fps = 25
        case 3: fps = 30
        case 0: fps = 0
        default:
            fps = 0
            warnings.append("帧率字节 \(fpsByte) 不在协议取值内(0/2/3)")
        }

        switch b[0] {
        case 0x00:
            if body[3..<5] != [0x02, 0x00] { warnings.append("码率后的填充不是 02 00") }
            let urlLength = Int(body[9])
            if body[10] != 0x00 { warnings.append("URL 长度后应为 00(PackUrl), 实际 \(body[10])") }
            guard 11 + urlLength <= body.count else { return nil }
            let url = String(decoding: body[11..<(11 + urlLength)], as: UTF8.self)
            let request = BleStreamRequest(url: url, resolution: BleStreamResolution(byte: resolutionByte),
                                           resolutionByte: resolutionByte, fps: fps, bitrateKbps: bitrate,
                                           model: model, format: .binary)
            return (request, warnings)
        case 0x01:
            let middle = Array(body[3..<5])
            if model == .p4 && middle != [0x02, 0x01] {
                warnings.append(String(format: "Pocket 4 的 middle 应为 02 01, 实际 %02x %02x", middle[0], middle[1]))
            }
            let jsonLength = Int(body[9]) | (Int(body[10]) << 8)
            guard 11 + jsonLength <= body.count,
                  let object = try? JSONSerialization.jsonObject(with: Data(body[11..<(11 + jsonLength)])),
                  let json = object as? [String: Any],
                  let url = json["rtmpAddress"] as? String else { return nil }
            let request = BleStreamRequest(url: url, resolution: BleStreamResolution(byte: resolutionByte),
                                           resolutionByte: resolutionByte, fps: fps, bitrateKbps: bitrate,
                                           model: model, format: .json,
                                           codec: json["codec"] as? String, enhancedRtmp: json["EnhancedRTMP"] as? Bool)
            return (request, warnings)
        default:
            return nil
        }
    }

    /// 状态包载荷(0x0D/0x02), 电量在第 20 字节。
    public static func deviceStatus(battery: Int) -> Data {
        var b = statusTemplate
        b[batteryOffset] = UInt8(max(0, min(100, battery)))
        return Data(b)
    }

    /// AP 列表推送载荷(0x07/0xAC): [01][总片数<<4 | 本片序号][00][00] + 条目, 条目 = [总长][5 字节属性][SSID]。
    /// 装不进一帧(DUML 帧长上限 1023, 真机见过的最长 997)就拆片; forceSplit 时装得下也拆成 2 片。
    public static func accessPointLists(_ accessPoints: [BleAccessPoint], maxFrameBytes: Int = 1000,
                                        forceSplit: Bool = false) -> [Data] {
        let entries: [Data] = accessPoints.map { ap in
            let ssid = Data(truncatedUtf8(ap.ssid, maxBytes: 32).utf8)
            var e = Data([UInt8(6 + ssid.count)])
            e.append(ap.attributes)
            e.append(ssid)
            return e
        }
        let budget = max(64, min(maxFrameBytes, 1023) - 13 - 4)
        var groups: [[Data]] = [[]]
        var used = 0
        for e in entries {
            if used + e.count > budget, !groups[groups.count - 1].isEmpty {
                groups.append([])
                used = 0
            }
            groups[groups.count - 1].append(e)
            used += e.count
        }
        if forceSplit, groups.count == 1, entries.count >= 2 {
            let half = (entries.count + 1) / 2
            groups = [Array(entries[..<half]), Array(entries[half...])]
        }
        // 片号只有 4 位
        groups = Array(groups.prefix(15))
        let total = groups.count
        return groups.enumerated().map { index, group in
            var d = Data([0x01, UInt8((total << 4) | (index + 1)), 0x00, 0x00])
            for e in group { d.append(e) }
            return d
        }
    }

    /// 截到不超过 maxBytes 的 UTF-8, 不切断字符。
    static func truncatedUtf8(_ s: String, maxBytes: Int) -> String {
        var out = ""
        var used = 0
        for ch in s {
            let n = String(ch).utf8.count
            if used + n > maxBytes { break }
            out.append(ch)
            used += n
        }
        return out
    }
}

// MARK: - 写入拼帧

/// 把 App 写来的字节片归并成完整 DUML 帧。一帧可能跨多次写入(长写 / 小 MTU), 一次写入也可能带多帧。
/// 规则对齐核心库 FrameAssembler: 1 秒没凑齐或超过 2048 字节就丢掉半截。
/// 额外按帧头 CRC8 重新对齐: 脏字节不会把后面的合法帧一起吞掉。
public struct DumlStreamAssembler {
    public static let timeout: TimeInterval = 1
    public static let maxBytes = 2048

    private var buffer: [UInt8] = []
    private var startedAt: TimeInterval = 0
    public private(set) var droppedBytes = 0
    public private(set) var timeouts = 0

    public init() {}

    public var pendingBytes: Int { buffer.count }

    public mutating func append(_ chunk: Data, now: TimeInterval) -> [Data] {
        if !buffer.isEmpty, now - startedAt > Self.timeout {
            droppedBytes += buffer.count
            timeouts += 1
            buffer.removeAll()
        }
        if buffer.isEmpty { startedAt = now }
        buffer.append(contentsOf: chunk)

        var frames: [Data] = []
        while !buffer.isEmpty {
            if buffer[0] != 0x55 {
                let skip = buffer.firstIndex(of: 0x55) ?? buffer.count
                droppedBytes += skip
                buffer.removeFirst(skip)
                continue
            }
            guard buffer.count >= 4 else { break }
            let declared = Int(buffer[1]) | (Int(buffer[2] & 0x03) << 8)
            if declared < 13 || DJICrc.crc8(buffer[0..<3]) != buffer[3] {
                droppedBytes += 1
                buffer.removeFirst()
                continue
            }
            guard buffer.count >= declared else {
                if buffer.count > Self.maxBytes {
                    droppedBytes += buffer.count
                    buffer.removeAll()
                }
                break
            }
            frames.append(Data(buffer[0..<declared]))
            buffer.removeFirst(declared)
            startedAt = now
        }
        return frames
    }

    public mutating func reset() {
        buffer.removeAll()
    }
}

// MARK: - 状态机

/// 相机这一侧的状态机。不是线程安全的: 由外设在自己的队列上独占使用。
///
/// 用法: App 写来的每一帧交给 `receive`, 再按 `nextDue` 定时调 `poll`; 两者返回要通知给 App 的帧、事件和日志。
/// 回包延迟靠内部计划表实现, 延迟全为 0 时 `receive` 当场就返回回包。
public final class BleCameraProtocol {
    public private(set) var config: BleCameraConfig

    // ── 相机自身的状态: 跨 BLE 连接保留, resetCamera 才清 ──
    private var rememberedPairing = false
    private var wifiRoleIsStation = false
    private var activeStream: BleStreamRequest?
    private var lastSsid: String?
    private var cameraSeq: UInt16 = 0x0100

    // ── 本次 BLE 连接 ──
    private var connected = false
    private var sessionPaired = false
    private var awaitingConfirmation = false
    private var confirmRequestSeq: UInt16?
    private var appAnsweredConfirm = false
    private var livePrepared = false
    private var pendingStart: BleStreamRequest?
    private var nextStatusAt: TimeInterval?
    private var commands = 0
    private var keepalives = 0
    private var statusPushes = 0

    // ── 计划表: 断开即作废(generation 变了的条目不再执行) ──
    private struct Scheduled {
        let due: TimeInterval
        let order: Int
        let generation: Int
        let work: (TimeInterval) -> [BleOutput]
    }
    private var scheduled: [Scheduled] = []
    private var order = 0
    private var generation = 0

    /// App 6 秒内不应答 07/46, 真相机会断开 BLE(iOS 实测)。外设断不了中心, 这里只提示。
    static let confirmAnswerWindowMs = 6000

    public init(config: BleCameraConfig = BleCameraConfig()) {
        self.config = config
    }

    public func update(config: BleCameraConfig) {
        self.config = config
    }

    public var isStreaming: Bool { activeStream != nil }

    public var snapshot: BleCameraSnapshot {
        var s = BleCameraSnapshot()
        s.connected = connected
        s.paired = sessionPaired
        s.awaitingConfirmation = awaitingConfirmation
        s.livePrepared = livePrepared
        s.streaming = activeStream != nil
        s.waitingForConfirm = pendingStart != nil
        s.stream = activeStream
        s.wifiRole = wifiRoleIsStation ? "STA" : "AP"
        s.lastSsid = lastSsid
        s.commands = commands
        s.keepalives = keepalives
        s.statusPushes = statusPushes
        return s
    }

    /// 下一件到点要做的事; nil = 没有。
    public var nextDue: TimeInterval? {
        var due = scheduled.filter { $0.generation == generation }.map(\.due).min()
        if let status = statusDueAt { due = min(due ?? status, status) }
        return due
    }

    // MARK: 连接

    /// App 订阅了通知(= 连上)。
    public func connect(now: TimeInterval) -> [BleOutput] {
        dropSession()
        connected = true
        if activeStream != nil { nextStatusAt = now + config.statusIntervalSeconds }
        return [.log(.session, "App 已连上(订阅了通知)")]
    }

    /// App 断开: 本次连接的会话作废, 相机自身状态(配对记忆、Wi-Fi 角色、是否在推流)保留。
    public func disconnect(now: TimeInterval) -> [BleOutput] {
        let wasConnected = connected
        dropSession()
        guard wasConnected else { return [] }
        let tail = activeStream != nil ? ", 相机仍在推流(下次连上 App 会先发停止清残留)" : ""
        return [.log(.session, "App 断开" + tail)]
    }

    /// 相机复位: 忘掉配对、回到 AP 角色、停止推流。
    public func resetCamera(now: TimeInterval) -> [BleOutput] {
        var out: [BleOutput] = []
        if activeStream != nil { out.append(.event(.stopStreaming)) }
        rememberedPairing = false
        wifiRoleIsStation = false
        activeStream = nil
        lastSsid = nil
        let wasConnected = connected
        dropSession()
        connected = wasConnected
        out.append(.log(.session, "相机复位: 忘掉配对、回到 AP 角色、停止推流"))
        return out
    }

    private func dropSession() {
        generation += 1
        scheduled.removeAll()
        connected = false
        sessionPaired = false
        awaitingConfirmation = false
        confirmRequestSeq = nil
        appAnsweredConfirm = false
        livePrepared = false
        pendingStart = nil
        nextStatusAt = nil
    }

    // MARK: 收帧

    /// App 写来的一整帧。返回当场到点的输出(延迟为 0 的回包、日志)。
    public func receive(_ frame: DumlFrame, now: TimeInterval) -> [BleOutput] {
        var out: [BleOutput] = []
        if frame.isReply {
            handleAppReply(frame, into: &out)
        } else {
            dispatch(frame, now: now, into: &out)
        }
        out += poll(now: now)
        return out
    }

    /// 执行到点的计划与状态推送。
    public func poll(now: TimeInterval) -> [BleOutput] {
        var out: [BleOutput] = []
        while let index = earliestDueIndex(now: now) {
            let item = scheduled.remove(at: index)
            guard item.generation == generation else { continue }
            // 用计划时刻而不是 now 当作"此刻": 链式计划的间隔不受轮询粒度影响
            out += item.work(item.due)
        }
        if let due = statusDueAt, due <= now {
            out.append(.notify(Self.deviceStatusFrame(seq: nextSeq(), battery: config.batteryPercent)))
            statusPushes += 1
            let next = due + config.statusIntervalSeconds
            nextStatusAt = next > now ? next : now + config.statusIntervalSeconds
        }
        return out
    }

    private var statusDueAt: TimeInterval? {
        guard connected, activeStream != nil, config.statusIntervalSeconds > 0 else { return nil }
        return nextStatusAt
    }

    private func earliestDueIndex(now: TimeInterval) -> Int? {
        var best: Int?
        for (i, item) in scheduled.enumerated() where item.due <= now {
            if let b = best, (scheduled[b].due, scheduled[b].order) <= (item.due, item.order) { continue }
            best = i
        }
        return best
    }

    private func after(_ ms: Int, from now: TimeInterval, _ work: @escaping (TimeInterval) -> [BleOutput]) {
        order += 1
        scheduled.append(Scheduled(due: now + Double(max(0, ms)) / 1000, order: order, generation: generation, work: work))
    }

    private func nextSeq() -> UInt16 {
        cameraSeq &+= 1
        return cameraSeq
    }

    /// 回包: 序号原样带回, flags 0xC0, 发送方默认 = 请求的接收方(真机日志)。
    private func reply(_ request: DumlFrame, _ payload: [UInt8], from sender: UInt8? = nil) -> BleOutput {
        .notify(DumlFrame(sender: sender ?? request.receiver, receiver: request.sender, seq: request.seq, flags: 0xC0,
                          cmdSet: request.cmdSet, cmdId: request.cmdId, payload: Data(payload)).encode())
    }

    /// 延迟回包, 可在回包同一时刻追加别的输出。
    private func replyLater(_ request: DumlFrame, _ payload: [UInt8], after ms: Int, now: TimeInterval,
                            from sender: UInt8? = nil, then extra: ((TimeInterval) -> [BleOutput])? = nil) {
        after(ms, from: now) { [unowned self] t in
            [self.reply(request, payload, from: sender)] + (extra?(t) ?? [])
        }
    }

    private static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    /// 推流中的状态包帧: 0x05 → 0x02, flags 00, 0D/02(真机日志)。
    public static func deviceStatusFrame(seq: UInt16, battery: Int) -> Data {
        DumlFrame(sender: 0x05, receiver: DUMLAddress.app, seq: seq, flags: 0x00, cmdSet: 0x0D, cmdId: 0x02,
                  payload: BlePayload.deviceStatus(battery: battery)).encode()
    }

    // MARK: 分发

    private func dispatch(_ frame: DumlFrame, now: TimeInterval, into out: inout [BleOutput]) {
        let isKeepalive = frame.cmdSet == 0x00 && frame.cmdId == 0x2B
        if !isKeepalive { commands += 1 }
        let delays = config.delays
        switch (frame.cmdSet, frame.cmdId) {
        case (0x00, 0x2B):
            // 入网流程每秒一条保活, 真相机不回; 只记数, 第一条打一行
            keepalives += 1
            if keepalives == 1 { out.append(.log(.command, "收 00/2B 保活(之后不再逐条记录)")) }

        case (0x07, 0x45):
            handlePair(frame, now: now, into: &out)

        case (0x02, 0x8E):
            handleSetting(frame, now: now, into: &out)

        case (0x02, 0xE1):
            if frame.payload.first == 0x1A {
                out.append(.log(.command, "收 02/E1 [1A] 准备直播, \(delays.prepareMs)ms 后回 00"))
                after(delays.prepareMs, from: now) { [unowned self] _ in
                    self.livePrepared = true
                    return [self.reply(frame, [0x00])]
                }
            } else {
                let mode = frame.payload.first.map { String(format: "%02x", $0) } ?? "空"
                out.append(.log(.command, "收 02/E1 [\(mode)] 切\(frame.payload.first == 0x01 ? "普通录像" : "未知")模式"))
                replyLater(frame, [0x00], after: delays.videoModeMs, now: now)
            }

        case (0x07, 0x47):
            handleJoin(frame, now: now, into: &out)

        case (0x08, 0x78):
            handleStartStreaming(frame, now: now, into: &out)

        case (0x07, 0xAB):
            out.append(.log(.command, "收 07/AB 扫描周围 Wi-Fi"))
            // 请求发给 0x1B, 真机回包却来自 0x07
            replyLater(frame, [0x00], after: delays.scanReplyMs, now: now, from: DUMLAddress.wifi) { [unowned self] t in
                self.after(self.config.delays.accessPointListMs, from: t) { [unowned self] _ in self.pushAccessPoints() }
                return []
            }

        case (0x07, 0x07):
            out.append(.log(.command, "收 07/07 读身份 → \(config.cameraName)"))
            after(delays.identityMs, from: now) { [unowned self] _ in
                [self.reply(frame, [UInt8](self.config.identityPayload))]
            }

        case (0x07, 0x39):
            // 角色在回包时刻取值: Pocket 4 切 STA 后要过一会儿才读得到 00 01
            after(delays.roleMs, from: now) { [unowned self] _ in
                let role: [UInt8] = self.config.model.reportsWifiRole ? (self.wifiRoleIsStation ? [0x00, 0x01] : [0x00, 0x00]) : [0xE0]
                return [.log(.command, "收 07/39 查 Wi-Fi 角色 → \(Self.hex(role))"), self.reply(frame, role)]
            }

        case (0x07, 0x48):
            let toStation = frame.payload.first == 0x01
            let answer: [UInt8] = config.model.reportsWifiRole ? [0x00, 0x00] : [0x00]
            out.append(.log(.command, "收 07/48 切到 \(toStation ? "STA" : "AP") → \(Self.hex(answer))"))
            replyLater(frame, answer, after: delays.switchStationMs, now: now) { [unowned self] t in
                self.after(self.config.delays.roleSwitchMs, from: t) { [unowned self] _ in
                    self.wifiRoleIsStation = toStation
                    return [.log(.session, "相机 Wi-Fi 角色已切到 \(toStation ? "STA" : "AP")")]
                }
                return []
            }

        default:
            out.append(.log(.command, "收 \(frame.command) 未知命令(发给 0x\(String(format: "%02x", frame.receiver)), "
                + "载荷 \(frame.payload.count) 字节 \(frame.payload.prefix(16).hex)), 不回"))
        }
    }

    // MARK: 配对

    private func handlePair(_ frame: DumlFrame, now: TimeInterval, into out: inout [BleOutput]) {
        let pin = BlePayload.pairPin(frame.payload) ?? "?"
        let delays = config.delays
        let paired = sessionPaired || config.pairing == .alreadyPaired
            || (config.pairing == .confirmOnce && rememberedPairing)
        if paired {
            out.append(.log(.command, "收 07/45 配对 PIN=\(pin) → 已配对 00 01"))
            replyLater(frame, [0x00, 0x01], after: delays.pairMs, now: now) { [unowned self] _ in
                self.sessionPaired = true
                return [.event(.paired(viaConfirmation: false))]
            }
            return
        }

        out.append(.log(.command, "收 07/45 配对 PIN=\(pin) → 00 02, 需在相机上确认"))
        awaitingConfirmation = true
        replyLater(frame, [0x00, 0x02], after: delays.pairMs, now: now) { [unowned self] t in
            guard self.config.pairing != .neverConfirm else {
                return [.log(.session, "按设置一直不在相机上确认配对")]
            }
            self.after(self.config.delays.confirmRequestMs, from: t) { [unowned self] t in self.requestPairConfirmation(at: t) }
            return []
        }
    }

    /// 用户"在相机屏幕上点了确认": 相机发 07/46 请求, App 须原序号回 [00]。
    private func requestPairConfirmation(at now: TimeInterval) -> [BleOutput] {
        let seq = nextSeq()
        confirmRequestSeq = seq
        appAnsweredConfirm = false
        awaitingConfirmation = false
        sessionPaired = true
        rememberedPairing = true
        after(Self.confirmAnswerWindowMs, from: now) { [unowned self] _ in
            guard !self.appAnsweredConfirm else { return [] }
            return [.log(.error, "App 6 秒内没应答 07/46(真相机此时会断开 BLE, 模拟器不断)")]
        }
        let request = DumlFrame(sender: DUMLAddress.wifi, receiver: DUMLAddress.app, seq: seq, flags: 0x40,
                                cmdSet: 0x07, cmdId: 0x46, payload: Data())
        return [.log(.session, "相机上已确认配对, 发 07/46 请求(序号 \(String(format: "%04x", seq)))"),
                .notify(request.encode()),
                .event(.paired(viaConfirmation: true))]
    }

    /// App 发来的回包。相机只关心配对确认 07/46 的应答, 其它(如 Mimo 会回 AP 列表推送)不管。
    private func handleAppReply(_ frame: DumlFrame, into out: inout [BleOutput]) {
        guard frame.cmdSet == 0x07, frame.cmdId == 0x46 else { return }
        if frame.seq == confirmRequestSeq, frame.payload == Data([0x00]) {
            appAnsweredConfirm = true
            out.append(.log(.command, "收 07/46 应答 00: App 已确认配对"))
        } else {
            let expected = confirmRequestSeq.map { String(format: "%04x", $0) } ?? "无"
            out.append(.log(.error, "07/46 应答不对: 序号 \(String(format: "%04x", frame.seq))(应为 \(expected)) "
                + "载荷 \(frame.payload.hex)(应为 00)"))
        }
    }

    // MARK: 02/8E: 停止 / confirm / 图像稳定

    private func handleSetting(_ frame: DumlFrame, now: TimeInterval, into out: inout [BleOutput]) {
        let p = [UInt8](frame.payload)
        let delays = config.delays
        // 三条命令同为 02/8E, 靠接收方区分: 发给 0x01 的是图像稳定, 发给 0x08 的是停止(末字节 02)/ confirm(末字节 01)。
        // 只看载荷分不开: configure 档位 1 / 2 的载荷与 confirm / stop 逐字节相同。
        if frame.receiver == DUMLAddress.camera {
            guard p.count >= 6, p[0] == 0x01, p[1] == 0x01, p[3] == 0x00, p[4] == 0x01 else {
                out.append(.log(.error, "收 02/8E 图像稳定, 载荷格式不对: \(Self.hex(p))"))
                replyLater(frame, [0x00], after: delays.configureMs, now: now)
                return
            }
            let newProtocol = p[2] == 0x1A
            var text = "收 02/8E 图像稳定 档位字节=\(p[5]) 协议字节=\(String(format: "0x%02x", p[2]))"
            if !config.model.expectsConfigure { text += "(\(config.model.title) 的 App 流程不该发 configure)" }
            if config.model == .a5p && !newProtocol { text += "(Action 5 Pro 应为 0x1A)" }
            out.append(.log(config.model.expectsConfigure && (config.model != .a5p || newProtocol) ? .command : .error, text))
            // 真 Action 5 Pro 对 configure 回 E3(App 只认序号, 不看载荷)
            replyLater(frame, config.model == .a5p ? [0xE3] : [0x00], after: delays.configureMs, now: now)
            return
        }

        let isKnownPrefix = p.count == 6 && Array(p[0..<5]) == [0x01, 0x01, 0x1A, 0x00, 0x01]
        switch p.last {
        case 0x02:
            if !isKnownPrefix { out.append(.log(.error, "收 02/8E 停止推流, 载荷与核心库不同: \(Self.hex(p))")) }
            let streaming = activeStream != nil
            out.append(.log(.command, streaming ? "收 02/8E 停止推流" : "收 02/8E 停止推流(清残留, 当前没在推)"))
            pendingStart = nil
            after(streaming ? delays.stopWhileStreamingMs : delays.stopMs, from: now) { [unowned self] _ in
                self.livePrepared = false
                var o = [self.reply(frame, [0x00])]
                if self.activeStream != nil {
                    self.activeStream = nil
                    self.nextStatusAt = nil
                    o += [.event(.stopStreaming), .log(.session, "已停止推流")]
                }
                return o
            }
        case 0x01:
            if !isKnownPrefix { out.append(.log(.error, "收 02/8E confirm, 载荷与核心库不同: \(Self.hex(p))")) }
            out.append(.log(.command, "收 02/8E 推流确认(confirm)"))
            after(delays.confirmMs, from: now) { [unowned self] t in
                var o = [self.reply(frame, [0x00])]
                if let request = self.pendingStart {
                    self.pendingStart = nil
                    o += self.beginStreaming(request, now: t)
                } else if self.config.model.requiresConfirm {
                    o.append(.log(.error, "confirm 之前没有可确认的启动推流, 忽略"))
                } else {
                    o.append(.log(.command, "\(self.config.model.title) 不需要 confirm, 忽略"))
                }
                return o
            }
        default:
            out.append(.log(.error, "收 02/8E 发给 0x\(String(format: "%02x", frame.receiver)), 认不出: \(Self.hex(p))"))
            replyLater(frame, [0x00], after: delays.stopMs, now: now)
        }
    }

    // MARK: 07/47: 配网 / 入网

    private func handleJoin(_ frame: DumlFrame, now: TimeInterval, into out: inout [BleOutput]) {
        guard let (ssid, password) = BlePayload.wifiCredentials(frame.payload) else {
            out.append(.log(.error, "收 07/47 载荷解不开(\(frame.payload.count) 字节), 不回"))
            return
        }
        // 已进直播准备态的是 RTMP 推流链的配网, 否则是低延迟入网
        let rtmpFlow = livePrepared
        let result = config.wifiJoinResult
        lastSsid = ssid
        // 只记密码长度, 不打明文
        out.append(.log(.command, "收 07/47 \(rtmpFlow ? "配网(RTMP 推流链)" : "入网(低延迟)") ssid=\(ssid) "
            + "密码 \(password.utf8.count) 字节 → \(result.title)"))
        guard let payload = result.replyPayload else { return }
        let delays = config.delays
        let delay = result == .alreadyOnNetwork ? delays.alreadyOnNetworkMs
            : (rtmpFlow ? delays.setupWifiMs : delays.stationJoinMs)
        replyLater(frame, [UInt8](payload), after: delay, now: now) { [unowned self] _ in
            if rtmpFlow { return [.event(.wifiSetup(ssid: ssid, password: password, result: result))] }
            guard result.joined else { return [.event(.stationJoinFailed(ssid: ssid, result: result))] }
            self.wifiRoleIsStation = true
            return [.event(.stationJoined(ssid: ssid)), .log(.session, "相机已加入 \(ssid)")]
        }
    }

    // MARK: 08/78: 启动推流

    private func handleStartStreaming(_ frame: DumlFrame, now: TimeInterval, into out: inout [BleOutput]) {
        let delays = config.delays
        guard let (request, warnings) = BlePayload.startStreaming(frame.payload, model: config.model) else {
            out.append(.log(.error, "收 08/78 启动推流, 载荷解不开: \(frame.payload.prefix(24).hex)…, 照回 00 但不推流"))
            replyLater(frame, [0x00], after: delays.startStreamingMs, now: now)
            return
        }
        out.append(.log(.command, "收 08/78 启动推流 \(request.summary)"))
        for w in warnings { out.append(.log(.error, "启动推流载荷: \(w)")) }
        let expected = config.model.startStreamingFormat
        if config.strictPayloadFormat && request.format != expected {
            out.append(.log(.error, "\(config.model.title) 只认 \(expected.rawValue) 载荷, 收到 \(request.format.rawValue): "
                + "照回 00 但不推流"))
            replyLater(frame, [0x00], after: delays.startStreamingMs, now: now)
            return
        }
        if !livePrepared { out.append(.log(.error, "启动推流前没收到准备直播(02/E1 [1A])")) }
        if config.model.requiresConfirm {
            pendingStart = request
            out.append(.log(.command, "\(config.model.title) 等 App 追发 confirm 才推流"))
            replyLater(frame, [0x00], after: delays.startStreamingMs, now: now)
        } else {
            replyLater(frame, [0x00], after: delays.startStreamingMs, now: now) { [unowned self] t in
                self.beginStreaming(request, now: t)
            }
        }
    }

    private func beginStreaming(_ request: BleStreamRequest, now: TimeInterval) -> [BleOutput] {
        activeStream = request
        nextStatusAt = now + config.statusIntervalSeconds
        return [.event(.startStreaming(request)), .log(.session, "开始推流 → \(request.url)")]
    }

    // MARK: 07/AC: AP 列表

    private func pushAccessPoints() -> [BleOutput] {
        let parts = BlePayload.accessPointLists(config.accessPoints, forceSplit: config.splitAccessPointList)
        var out: [BleOutput] = parts.map { payload in
            .notify(DumlFrame(sender: DUMLAddress.wifi, receiver: DUMLAddress.app, seq: nextSeq(), flags: 0x40,
                              cmdSet: 0x07, cmdId: 0xAC, payload: payload).encode())
        }
        out.append(.event(.accessPointsPushed(count: config.accessPoints.count, parts: parts.count)))
        out.append(.log(.command, "推 07/AC AP 列表 \(config.accessPoints.count) 条, 分 \(parts.count) 片"))
        return out
    }
}
