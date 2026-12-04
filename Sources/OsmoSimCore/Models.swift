import Foundation

// MARK: - 相机配置

public struct CameraConfig: Codable, Equatable {
    /// 相机热点 SSID。App 用 0x07/0x07 读它做身份校验, 回包 = 00 + 长度 + SSID。
    /// App 侧启动参数 -TVUIRLDUMLSimIdentity 必须填同一个值。
    public var name: String = "OsmoSim-0001"
    public var tcpPort: UInt16 = 7001
    public var udpPort: UInt16 = 9004
    public var width: Int = 1280
    public var height: Int = 720
    public var fps: Double = 30
    public var bitrateKbps: Int = 6000
    /// IDR 间隔(秒)。真 Pocket 3 不出 IDR、靠帧内刷新; VideoToolbox 做不到, 用短 GOP 近似。
    public var keyframeIntervalSeconds: Double = 2
    /// 画面里加一块随机噪点, 让实际码率接近设定值(纯色测试图只有 1Mbps 左右, 真机约 6Mbps)。
    public var noise = true
    /// 视频分片的载荷字节数(不含 20 字节包头)。真机约 1400。
    public var fragmentPayload: Int = 1400
    /// 窗口包(34 字节遥测)每秒发几次。真机约 65 次。
    public var windowRateHz: Double = 60
    /// 新会话的视频序号起点; nil 表示从会话基序号起。设成 0xFFF0 附近可以很快测到 u16 回绕。
    public var videoSeqStart: UInt16? = nil
    /// 只在这个本机地址上监听; nil 表示所有地址。"相机换 IP"靠改它: 旧地址上的连接随即被拒。
    public var bindAddress: String? = nil
    /// 模拟的机型: 决定注册后是否不等 09/A8 就自推预览、变焦倍率编码、有没有云台。默认 Pocket 3(与原行为一致)。
    public var model: CameraModel = .pocket3

    public init() {}

    public var identityPayload: Data {
        var d = Data([0x00])
        let ssid = Data(name.utf8)
        d.append(UInt8(min(ssid.count, 255)))
        d.append(ssid.prefix(255))
        return d
    }
}

/// 模拟的相机型号(2026-12-03 / 12-04 真机实测过的三台)。
public enum CameraModel: String, Codable, CaseIterable {
    case pocket3, pocket4, action5Pro

    public var title: String {
        switch self {
        case .pocket3: return "Pocket 3"
        case .pocket4: return "Pocket 4"
        case .action5Pro: return "Action 5 Pro"
        }
    }

    /// 注册后不等 09/A8 就自己推预览: Pocket 4、Action 5 Pro 在只控制链路上也推约 4 Mbps 预览, 停不掉;
    /// Pocket 3 不发开预览就一个视频包都没有。
    public var pushesPreviewWithoutEnable: Bool { self != .pocket3 }

    /// 变焦 1× 对应的 02/B8 原始值, 2× 是两倍: Pocket 3 / 4 是 217, Action 5 Pro 是 126。
    public var zoomUnit: UInt16 { self == .action5Pro ? 126 : 217 }

    /// Action 5 Pro 没有云台。
    public var hasGimbal: Bool { self != .action5Pro }

    /// 云台相对转角 04/14 偏航正值的实际方向(从机身后方看, +1 = 右转): Pocket 3 右转, Pocket 4 左转。
    public var relativeYawSign: Double { self == .pocket4 ? -1 : 1 }
}

// MARK: - 故障

public enum IdentityMode: String, Codable, CaseIterable {
    case normal       // 按 SSID 正常回
    case mismatch     // 冒充另一台相机
    case noReply      // 不回
}

/// 故障结束后, 相机要 App 做什么才重新出视频。真相机遇到不同事件(重启、进回放、被别的手机占用)
/// 具体是哪一种并不知道, 所以矩阵里每种都测, 保证 App 的恢复阶梯能覆盖全部。
public enum RecoveryMode: String, Codable, CaseIterable {
    case auto              // 故障一结束就照常出视频
    case needsEnable       // 停在"未开预览", App 补发 09/A8 才出视频
    case needsRehandshake  // 当前会话作废, App 新握手(重建会话)才出视频
    case needsTcpRejoin    // 所有 UDP 会话都不出视频, 直到 App 重新连 TCP 7001(整场重来)
    case never             // 命令照回但再也不出视频, 直到手动复位(如相机进了回放)

    public var title: String {
        switch self {
        case .auto: return "自动恢复"
        case .needsEnable: return "须补发开预览"
        case .needsRehandshake: return "须新握手"
        case .needsTcpRejoin: return "须重连 TCP"
        case .never: return "不再出视频"
        }
    }
}

/// 畸形包种类: 混在正常视频里发, 看 App 会不会崩、会不会被带偏。
public enum GarbageKind: String, Codable, CaseIterable {
    case hugeDeclaredSize     // 帧头声明长度远超上限
    case maxDeclaredSize      // 帧头声明长度刚好卡在 4MB 上限内, 实际只有几十字节
    case truncated            // 不足 20 字节的残包
    case unknownType          // 未知包类型
    case lyingLength          // 传输头长度字段与实际长度不符
    case badPosition          // 分片位置越界
    case foreignSession       // 别的会话号的视频包(App 收包不查会话号)
    case staleSeq             // 视频序号回跳到很久以前
    case badReply             // 回包里的 DUML 帧 CRC 错、长度字段越界
    case oddWindow            // 长度不是 34 的窗口包
    case randomBytes          // 整包随机字节
}

/// 持续生效的故障开关。界面与控制口改的都是它; 定时故障到点后把对应字段改回默认。
public struct FaultState: Codable, Equatable {
    /// 全静默: 不收也不发(相机死机 / 掉出网络)。
    public var blackhole = false
    /// 视频停, 但命令照回、窗口包照发(相机还在, 预览卡住)。
    public var videoPaused = false
    /// 窗口包(34 字节遥测)停发, 视频照发。
    public var windowPaused = false
    /// 不回握手。
    public var ignoreHandshake = false
    public var identity: IdentityMode = .normal
    /// 接下来 N 次开预览(0x09/0xA8)既不回包也不出视频。
    public var ignoreEnables = 0
    /// 接下来 N 个新会话(App 重建 UDP 会话)握手照回, 但开预览后不出视频。
    public var stallSessions = 0
    /// 命令回包延迟(毫秒)。
    public var replyDelayMs = 0
    /// 关闭 TCP 7001: 断开现有连接并拒绝新连接。
    public var tcpClosed = false
    /// 关闭 UDP 9004 端口: 对方会收到端口不可达。
    public var udpClosed = false
    /// 全静默 / 视频停 结束后, 当前会话作废: 命令照回但不再出视频, 只有新握手(App 重建会话)才恢复。
    /// 对应 OpenCine 的实测"同一会话上重发开预览不恢复, 新握手能恢复"。
    public var requireRehandshake = false
    /// 故障(全静默 / 视频停 / 关 UDP, 或场景显式结束一次故障)结束后要 App 做什么才出视频。
    public var recovery: RecoveryMode = .auto
    /// 故障结束后 UDP 晚这么多秒才就绪(TCP 照常保活): 相机网络先起来、预览服务后起来。
    public var warmupSeconds: Double = 0
    /// 按 ACK 控速: 已发未确认的视频包超过这个数就停发, 等 App 的 ACK 追上。0 = 不看 ACK 照发。
    public var ackWindowPackets = 0

    // ── 网络劣化 ──
    /// 以下五项只作用于相机发出的 UDP。
    public var lossPercent: Double = 0
    public var duplicatePercent: Double = 0
    public var reorderPercent: Double = 0
    public var delayMs = 0
    public var jitterMs = 0
    /// 上行丢包: App 发来的 UDP(握手、命令、ACK)按这个比例当作没收到。
    public var uplinkLossPercent: Double = 0

    // ── 码流 ──
    /// 视频载荷随机翻转字节的帧比例。
    public var corruptPercent: Double = 0
    /// 去掉 SPS/PPS(App 拿不到参数集)。
    public var dropParameterSets = false
    /// 每发一帧, 按这个比例额外夹带一个畸形包(种类随机)。
    public var garbagePercent: Double = 0

    // ── 控制命令(参数 / 云台, 见 CameraControl) ──
    /// 控制命令回包再晚这么多毫秒(叠加在 replyDelayMs 之上)。
    public var controlReplyDelayMs = 0
    /// 接下来 N 个控制命令照常执行, 但回包丢掉(App 看到的是超时)。
    public var controlDropReplies = 0
    /// 非 0 时控制命令一律不执行, 回这个错误码(如 0xE0、0xE3)。
    public var controlErrorCode = 0
    /// 相机模块卡住: 发给 0x01 的命令不执行也不回, APP 声明 00/88 照回; App 重建会话(新握手)后自动解除。
    /// 对应真机 Pocket 3 / Pocket 4 各出现过一次的"命令通道单独卡住"。
    public var controlStuck = false

    public init() {}
}

/// 控制口 / 场景里用的局部修改: 只改带了的字段。
public struct FaultPatch: Codable {
    public var blackhole: Bool?
    public var videoPaused: Bool?
    public var windowPaused: Bool?
    public var ignoreHandshake: Bool?
    public var identity: IdentityMode?
    public var ignoreEnables: Int?
    public var stallSessions: Int?
    public var replyDelayMs: Int?
    public var tcpClosed: Bool?
    public var udpClosed: Bool?
    public var requireRehandshake: Bool?
    public var lossPercent: Double?
    public var duplicatePercent: Double?
    public var reorderPercent: Double?
    public var delayMs: Int?
    public var jitterMs: Int?
    public var corruptPercent: Double?
    public var dropParameterSets: Bool?
    public var recovery: RecoveryMode?
    public var warmupSeconds: Double?
    public var ackWindowPackets: Int?
    public var uplinkLossPercent: Double?
    public var garbagePercent: Double?
    public var controlReplyDelayMs: Int?
    public var controlDropReplies: Int?
    public var controlErrorCode: Int?
    public var controlStuck: Bool?

    public init(blackhole: Bool? = nil, videoPaused: Bool? = nil, windowPaused: Bool? = nil, ignoreHandshake: Bool? = nil,
                identity: IdentityMode? = nil, ignoreEnables: Int? = nil, stallSessions: Int? = nil, replyDelayMs: Int? = nil,
                tcpClosed: Bool? = nil, udpClosed: Bool? = nil, requireRehandshake: Bool? = nil, lossPercent: Double? = nil,
                duplicatePercent: Double? = nil, reorderPercent: Double? = nil, delayMs: Int? = nil, jitterMs: Int? = nil,
                corruptPercent: Double? = nil, dropParameterSets: Bool? = nil, recovery: RecoveryMode? = nil,
                warmupSeconds: Double? = nil, ackWindowPackets: Int? = nil, uplinkLossPercent: Double? = nil,
                garbagePercent: Double? = nil, controlReplyDelayMs: Int? = nil, controlDropReplies: Int? = nil,
                controlErrorCode: Int? = nil, controlStuck: Bool? = nil) {
        self.blackhole = blackhole
        self.videoPaused = videoPaused
        self.windowPaused = windowPaused
        self.ignoreHandshake = ignoreHandshake
        self.identity = identity
        self.ignoreEnables = ignoreEnables
        self.stallSessions = stallSessions
        self.replyDelayMs = replyDelayMs
        self.tcpClosed = tcpClosed
        self.udpClosed = udpClosed
        self.requireRehandshake = requireRehandshake
        self.lossPercent = lossPercent
        self.duplicatePercent = duplicatePercent
        self.reorderPercent = reorderPercent
        self.delayMs = delayMs
        self.jitterMs = jitterMs
        self.corruptPercent = corruptPercent
        self.dropParameterSets = dropParameterSets
        self.recovery = recovery
        self.warmupSeconds = warmupSeconds
        self.ackWindowPackets = ackWindowPackets
        self.uplinkLossPercent = uplinkLossPercent
        self.garbagePercent = garbagePercent
        self.controlReplyDelayMs = controlReplyDelayMs
        self.controlDropReplies = controlDropReplies
        self.controlErrorCode = controlErrorCode
        self.controlStuck = controlStuck
    }

    public func apply(to s: inout FaultState) {
        if let v = blackhole { s.blackhole = v }
        if let v = videoPaused { s.videoPaused = v }
        if let v = windowPaused { s.windowPaused = v }
        if let v = ignoreHandshake { s.ignoreHandshake = v }
        if let v = identity { s.identity = v }
        if let v = ignoreEnables { s.ignoreEnables = v }
        if let v = stallSessions { s.stallSessions = v }
        if let v = replyDelayMs { s.replyDelayMs = v }
        if let v = tcpClosed { s.tcpClosed = v }
        if let v = udpClosed { s.udpClosed = v }
        if let v = requireRehandshake { s.requireRehandshake = v }
        if let v = lossPercent { s.lossPercent = v }
        if let v = duplicatePercent { s.duplicatePercent = v }
        if let v = reorderPercent { s.reorderPercent = v }
        if let v = delayMs { s.delayMs = v }
        if let v = jitterMs { s.jitterMs = v }
        if let v = corruptPercent { s.corruptPercent = v }
        if let v = dropParameterSets { s.dropParameterSets = v }
        if let v = recovery { s.recovery = v }
        if let v = warmupSeconds { s.warmupSeconds = v }
        if let v = ackWindowPackets { s.ackWindowPackets = v }
        if let v = uplinkLossPercent { s.uplinkLossPercent = v }
        if let v = garbagePercent { s.garbagePercent = v }
        if let v = controlReplyDelayMs { s.controlReplyDelayMs = v }
        if let v = controlDropReplies { s.controlDropReplies = v }
        if let v = controlErrorCode { s.controlErrorCode = v }
        if let v = controlStuck { s.controlStuck = v }
    }
}

/// 可以"持续 N 秒"的开关型故障。
public enum PulseFault: String, Codable, CaseIterable {
    case blackhole, videoPaused, windowPaused, tcpClosed, udpClosed, ignoreHandshake

    public var title: String {
        switch self {
        case .blackhole: return "全静默"
        case .videoPaused: return "视频停(命令照回)"
        case .windowPaused: return "窗口包停"
        case .tcpClosed: return "关 TCP 7001"
        case .udpClosed: return "关 UDP 9004"
        case .ignoreHandshake: return "不回握手"
        }
    }

    func set(_ on: Bool, in s: inout FaultState) {
        switch self {
        case .blackhole: s.blackhole = on
        case .videoPaused: s.videoPaused = on
        case .windowPaused: s.windowPaused = on
        case .tcpClosed: s.tcpClosed = on
        case .udpClosed: s.udpClosed = on
        case .ignoreHandshake: s.ignoreHandshake = on
        }
    }
}

// MARK: - 事件

public enum EventKind: String, Codable {
    case net, session, command, video, fault, scenario, error
}

public struct SimEvent: Codable, Identifiable, Equatable {
    public let id: Int
    public let time: Date
    public let kind: EventKind
    public let text: String
}

// MARK: - 状态快照(界面与控制口共用)

public struct SimSnapshot: Codable, Equatable {
    public var listening = false
    public var localAddresses: [String] = []
    public var client: String?
    public var sessionId: String?
    public var baseSeq: String?
    public var established = false
    public var registered = false
    public var enabled = false
    /// 正在向 App 送视频(已开预览、未被故障挡住)。
    public var sendingVideo = false
    /// App 还活着: 1.5 秒内收到过它的包。
    public var clientAlive = false
    /// App 端判定为"收流中": 正在送视频, App 的 ACK 在跟进, 且 6 秒内没有恢复动作。
    public var streaming = false

    public var sessions = 0
    public var handshakes = 0
    public var enables = 0
    public var identityRequests = 0
    public var commands = 0
    public var tcpConnections = 0
    public var acksPerSecond = 0
    public var lastPacketAgo: Double?
    public var lastPresenceAgo: Double?
    /// 已发出但 App 还没 ACK 的视频包数。
    public var ackLagPackets: Int?

    public var framesSent = 0
    public var fps = 0
    public var kbps = 0
    public var droppedByLoss = 0
    /// 上行丢包丢掉的 App 包。
    public var droppedUplink = 0
    /// 按 ACK 控速时没发出去的帧。
    public var flowBlockedFrames = 0
    /// 已夹带的畸形包。
    public var garbageSent = 0
    /// 当前监听的地址(nil = 全部)。
    public var bindAddress: String?
    public var resolution = ""
    public var faults = FaultState()
    public var activePulses: [String] = []

    // ── 控制命令 ──
    public var model: CameraModel = .pocket3
    /// 相机当前参数与云台状态。
    public var control = ControlState()
    /// 收到的控制命令条数(含合并掉的)。
    public var controlCommands = 0
    /// 最近的控制命令(最多 50 条, 连续相同的合并); 完整列表见 GET /control。
    public var recentControl: [ControlRecord] = []

    // ── 蓝牙 / RTMP 摘要(SimRig.snapshot 填, 相机自己的快照里为 nil) ──
    public var ble: BleSummary?
    public var rtmp: RtmpSummary?

    public init() {}
}
