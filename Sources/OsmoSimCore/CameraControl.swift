import Foundation

// MARK: - 控制状态

/// 相机此刻的参数与云台状态: App 经 DUML 发来的控制命令改的就是它。界面、控制口、视频叠字共用。
/// 数值按命令里的原始编码存(便于和真机日志逐字节对照), 展示用的换算在下面的扩展里。
/// 命令与载荷以 2026-12-03 / 12-04 Pocket 3、Pocket 4、Action 5 Pro 真机实测命令表为准。
public struct ControlState: Codable, Equatable {
    public var model: CameraModel
    /// Pro 总开关(02/8E 参数 0x0000)。手动曝光、ISO、快门、对焦模式要先开 Pro, 否则真机回 E3。
    public var pro = false
    /// 白平衡模式(02/2C 第 0 字节): 0 = 自动, 6 = 自定义。
    public var whiteBalanceMode: UInt8 = 0
    /// 自定义色温 K/100(02/2C 第 1 字节)。
    public var whiteBalanceK100: UInt8 = 56
    /// EV 原始值(02/2E): 0x10 = 0, 每级 1/3 EV, 0x19 = +3, 0x07 = -3。
    public var ev: UInt8 = 0x10
    /// 曝光模式(02/1E 第 0 字节): 1 = 自动, 4 = 手动。
    public var exposureMode: UInt8 = 1
    /// ISO 档位(02/2A): 0 = 自动, 2 = 50 … 9 = 6400。切手动时真机沿用上一次手动设的值, 不是当前自动值。
    public var isoIndex: UInt8
    /// 快门分母(1/N 秒), 同样是"上一次手动设的值"。
    public var shutterDenominator = 100
    /// 变焦原始值(02/B8 第 2–3 字节): Pocket 217 = 1×, Action 126 = 1×。
    public var zoomRaw: UInt16
    /// 对焦模式(02/24): 1 = AF-S, 2 = AF-C。
    public var focusMode: UInt8 = 2
    /// 点按对焦的点(0~1), 收到 02/32 才算落定。
    public var focusX: Double?
    public var focusY: Double?
    /// 云台模式(04/4C 第 0 字节): 0 = 方向锁定, 1 = FPV, 2 = 跟随(04/50 参数 04 = 1 时为俯仰锁定)。
    public var gimbalMode: UInt8 = 2
    /// 前后翻转(04/4C FE 09 每发一次切一次); 回中 FE 08 不撤销翻转。
    public var gimbalFlipped = false
    /// 04/50 参数 04: 0 = 跟随, 1 = 俯仰锁定。
    public var tiltLock: UInt8 = 0
    /// 04/50 参数 05: 0 = 快, 1 = 默认, 2 = 慢。
    public var followSpeed: UInt8 = 1
    /// 云台朝向(度), 从机身后方看: 偏航正 = 右转, 俯仰正 = 抬头。已按机型换算过命令里的正负。
    public var yaw: Double = 0
    public var pitch: Double = 0
    /// 最近一帧摇杆 04/01 的两轴值(中位 1024)。
    public var stickTilt: UInt16 = 1024
    public var stickPan: UInt16 = 1024
    /// 其余参数(02/8E、04/50 的非已知参数): "02/8E:0x003b" → 值 hex。
    public var extraParams: [String: String] = [:]

    public init(model: CameraModel = .pocket3) {
        self.model = model
        zoomRaw = model.zoomUnit
        // 57 篇: 切手动沿用的值 Pocket 3 / 4 是 ISO 50、1/100, Action 5 Pro 是 ISO 100、1/100
        isoIndex = model == .action5Pro ? 3 : 2
    }
}

extension ControlState {
    public var exposureText: String {
        switch exposureMode {
        case 1: return "自动"
        case 4: return "手动 \(isoText) 1/\(shutterDenominator)"
        default: return String(format: "模式 0x%02x", exposureMode)
        }
    }

    public var isoText: String {
        switch isoIndex {
        case 0: return "ISO 自动"
        case 2...9: return "ISO \(50 << Int(isoIndex - 2))"
        default: return String(format: "ISO 档位 0x%02x", isoIndex)
        }
    }

    public var evText: String { String(format: "EV %+.1f", Double(Int(ev) - 0x10) / 3) }

    public var whiteBalanceText: String {
        switch whiteBalanceMode {
        case 0: return "自动"
        case 6: return "\(Int(whiteBalanceK100) * 100)K"
        default: return String(format: "模式 0x%02x", whiteBalanceMode)
        }
    }

    public var zoomText: String { String(format: "%.1f×", Double(zoomRaw) / Double(model.zoomUnit)) }

    public var focusText: String {
        var text: String
        switch focusMode {
        case 1: text = "AF-S"
        case 2: text = "AF-C"
        default: text = String(format: "模式 0x%02x", focusMode)
        }
        if let x = focusX, let y = focusY { text += String(format: " 点(%.2f,%.2f)", x, y) }
        return text
    }

    public var gimbalModeText: String {
        switch gimbalMode {
        case 0: return "方向锁定"
        case 1: return "FPV"
        case 2: return tiltLock == 1 ? "俯仰锁定" : "跟随"
        default: return String(format: "模式 0x%02x", gimbalMode)
        }
    }

    public var followSpeedText: String {
        switch followSpeed {
        case 0: return "快"
        case 1: return "默认"
        case 2: return "慢"
        default: return String(format: "0x%02x", followSpeed)
        }
    }

    public var poseText: String {
        let yawText = abs(yaw) < 0.05 ? "正前" : String(format: "%@%.1f°", yaw > 0 ? "右" : "左", abs(yaw))
        let pitchText = abs(pitch) < 0.05 ? "水平" : String(format: "%@%.1f°", pitch > 0 ? "抬头" : "低头", abs(pitch))
        return "\(yawText) \(pitchText)"
    }

    public var gimbalText: String {
        guard model.hasGimbal else { return "无云台" }
        var parts = [gimbalModeText, "速度\(followSpeedText)", poseText]
        if gimbalFlipped { parts.append("自拍朝向") }
        if stickTilt != 1024 || stickPan != 1024 { parts.append("摇杆 \(stickTilt)/\(stickPan)") }
        return parts.joined(separator: " · ")
    }

    /// 视频叠字与界面用的三行摘要。
    public var summaryLines: [String] {
        ["\(model.title) · Pro \(pro ? "开" : "关") · 曝光 \(exposureText) · \(evText)",
         "WB \(whiteBalanceText) · 变焦 \(zoomText) · 对焦 \(focusText)",
         "云台 \(gimbalText)"]
    }
}

// MARK: - 收到的控制命令记录

public struct ControlRecord: Codable, Identifiable, Equatable {
    public let id: Int
    /// 最近一次收到的时刻(合并时更新)。
    public var time: Date
    public let receiver: String
    public let command: String
    public var payload: String
    public var meaning: String
    /// 回了什么: 回包 hex, 或 "不回(…)" / "丢弃(…)"。
    public var reply: String
    public var note: String?
    /// 连续相同的命令(App 心跳 02/8E 查询、摇杆 25 Hz 连发)合并成一条, 这里是合并了几条。
    public var count: Int
}

/// GET /control 的响应。
public struct ControlReport: Codable, Equatable {
    public var model: CameraModel
    public var state: ControlState
    public var summary: [String]
    public var commandsReceived: Int
    public var commands: [ControlRecord]
}

// MARK: - 一条命令的处理结果

public struct ControlResult: Equatable {
    /// 解出来的意思(给人看)。
    public var meaning: String
    /// 最终发给 App 的回包载荷; nil = 不回。
    public var reply: Data?
    /// 回包前的延迟(毫秒): 机型固有耗时 + 控制故障延迟。
    public var delayMs: Int
    /// 补充说明: 未开 Pro 被拒、故障注入、接收方不对、与真机差异等。
    public var note: String?
    /// 记录里"回了什么"那一栏。
    public var replyText: String
    /// 这条命令是否改了相机状态。
    public var executed: Bool
}

// MARK: - 控制命令引擎(纯逻辑, 不碰网络)

/// 按真机命令表回控制命令、维护相机状态。FakeCamera 在相机队列上调用; 单元测试直接调用。
///
/// 回包规则:
/// - 请求帧(标志带 0x40 / 0x20)才回; 通知帧(标志 0x00)照样执行但不回。云台转角 04/14、摇杆 04/01 一律不回。
/// - 要 Pro 的命令(02/1E 曝光模式、02/2A ISO、02/28 快门、02/24 对焦模式)在 Pro 关时回 E3, 状态不变。
/// - 载荷太短、没模拟的 02/xx · 04/xx 回 E0: 真机对不支持的命令回 E0(07/39、0x53/0x10 实测), 具体到这些命令未实测。
/// - Action 5 Pro 没有云台, 发给云台的命令不回(推测)。
public struct CameraControl {
    public private(set) var state: ControlState

    public static let cameraReceiver: UInt8 = 0x01
    public static let gimbalReceiver: UInt8 = 0x04

    public init(model: CameraModel = .pocket3) {
        state = ControlState(model: model)
    }

    /// 这条帧归控制引擎管吗。02/09(Nano 门控)仍走原来的分支; 02/68 与开预览前的"准备"是同一条命令, 也归这里。
    public static func handles(_ frame: DumlFrame) -> Bool {
        guard !frame.isReply else { return false }
        return (frame.cmdSet == 0x02 && frame.cmdId != 0x09) || frame.cmdSet == 0x04
    }

    /// 处理一条控制命令: 先按控制故障决定是否执行、回什么, 再执行。会消耗 faults.controlDropReplies。
    public mutating func process(_ frame: DumlFrame, faults: inout FaultState) -> ControlResult {
        var next = state
        let o = Self.execute(frame, on: &next)
        let wantsAck = frame.flags & 0x60 != 0
        var notes = [o.note, Self.receiverNote(frame)].compactMap { $0 }
        func result(_ reply: Data?, _ text: String, executed: Bool, delayMs: Int = 0) -> ControlResult {
            ControlResult(meaning: o.meaning, reply: reply, delayMs: delayMs,
                          note: notes.isEmpty ? nil : notes.joined(separator: "; "), replyText: text, executed: executed)
        }

        if faults.controlStuck && frame.receiver == Self.cameraReceiver {
            return result(nil, "不回(相机模块卡住, 未执行)", executed: false)
        }
        if faults.controlErrorCode != 0, o.reply != nil {
            let code = UInt8(truncatingIfNeeded: faults.controlErrorCode)
            notes.append("注入错误码, 未执行")
            return wantsAck ? result(Data([code]), Data([code]).hex, executed: false)
                            : result(nil, "不回(通知帧)", executed: false)
        }
        state = next
        guard let payload = o.reply else { return result(nil, o.silentReason ?? "不回(通知帧)", executed: o.changes) }
        guard wantsAck else { return result(nil, "不回(通知帧)", executed: o.changes) }
        if faults.controlDropReplies > 0 {
            faults.controlDropReplies -= 1
            return result(nil, "丢弃(已执行, 还要丢 \(faults.controlDropReplies) 个)", executed: o.changes)
        }
        let delay = o.latencyMs + max(0, faults.controlReplyDelayMs)
        return result(payload, payload.hex + (delay > 0 ? "(\(delay)ms 后)" : ""), executed: o.changes, delayMs: delay)
    }

    // MARK: 逐条执行

    struct Outcome {
        var meaning: String
        var reply: Data?
        var note: String?
        var latencyMs = 0
        /// reply 为 nil 时, 记录里写的原因。
        var silentReason: String?
        var changes = true
    }

    private static let ok = Data([0x00])
    private static let needsPro = Data([0xE3])
    private static let unsupported = Data([0xE0])

    private static func receiverNote(_ f: DumlFrame) -> String? {
        let expected = f.cmdSet == 0x04 ? gimbalReceiver : cameraReceiver
        guard f.receiver != expected else { return nil }
        return String(format: "接收方 0x%02x, 真机命令表是 0x%02x", f.receiver, expected)
    }

    static func execute(_ f: DumlFrame, on s: inout ControlState) -> Outcome {
        let p = [UInt8](f.payload)
        func malformed(_ what: String) -> Outcome {
            Outcome(meaning: "\(what)(载荷 \(p.count) 字节, 太短)", reply: unsupported,
                    note: "真机对残缺载荷回什么未知, 这里回 E0", changes: false)
        }
        func gated(_ meaning: String) -> Outcome? {
            guard !s.pro else { return nil }
            return Outcome(meaning: meaning, reply: needsPro, note: "未开 Pro, 真机回 E3", changes: false)
        }

        switch (f.cmdSet, f.cmdId) {
        case (0x02, 0x2C):
            guard let mode = p.first else { return malformed("白平衡") }
            if mode == 6 {
                guard p.count >= 2 else { return malformed("白平衡 自定义") }
                s.whiteBalanceMode = 6
                s.whiteBalanceK100 = p[1]
                return Outcome(meaning: "白平衡 自定义 \(Int(p[1]) * 100)K", reply: ok)
            }
            s.whiteBalanceMode = mode
            return Outcome(meaning: mode == 0 ? "白平衡 自动" : String(format: "白平衡 模式 0x%02x", mode), reply: ok,
                           note: mode == 0 ? nil : "只实测过 00 自动 / 06 自定义")

        case (0x02, 0x2E):
            guard let v = p.first else { return malformed("EV") }
            s.ev = v
            let text = String(format: "EV %+.1f(0x%02x)", Double(Int(v) - 0x10) / 3, v)
            return Outcome(meaning: text, reply: ok, note: (0x07...0x19).contains(v) ? nil : "超出实测的 ±3 EV")

        case (0x02, 0x8E):
            return proParams(p, &s)

        case (0x02, 0x1E):
            guard let mode = p.first else { return malformed("曝光模式") }
            let name = mode == 4 ? "手动" : (mode == 1 ? "自动" : String(format: "0x%02x", mode))
            if let rejected = gated("曝光模式 \(name)") { return rejected }
            s.exposureMode = mode
            let memo = mode == 4 ? "(沿用上次手动的 \(s.isoText) 1/\(s.shutterDenominator))" : ""
            return Outcome(meaning: "曝光模式 \(name)\(memo)", reply: ok)

        case (0x02, 0x2A):
            guard let index = p.first else { return malformed("ISO") }
            var probe = s
            probe.isoIndex = index
            if let rejected = gated(probe.isoText) { return rejected }
            s.isoIndex = index
            return Outcome(meaning: s.isoText, reply: ok, note: index == 0 || (2...9).contains(index) ? nil : "档位未实测")

        case (0x02, 0x28):
            guard p.count >= 3 else { return malformed("快门") }
            let raw = UInt16(p[1]) | UInt16(p[2]) << 8
            let flagged = raw & 0x8000 != 0
            let denominator = Int(raw & 0x7FFF)
            if let rejected = gated("快门 1/\(denominator)") { return rejected }
            guard flagged else {
                // 56 篇坑 1: Pocket 3 上漏了 0x8000 照样回 00, 实际快门落到 1/30
                s.shutterDenominator = 30
                return Outcome(meaning: String(format: "快门 原始值 0x%04x(漏了 0x8000)", raw), reply: ok,
                               note: "真机照回 00, 实际落到 1/30")
            }
            s.shutterDenominator = denominator
            return Outcome(meaning: "快门 1/\(denominator)", reply: ok)

        case (0x02, 0xB8):
            guard p.count >= 4 else { return malformed("变焦") }
            let raw = UInt16(p[2]) | UInt16(p[3]) << 8
            s.zoomRaw = raw
            let factor = Double(raw) / Double(s.model.zoomUnit)
            let head = p[0] == 0x0A && p[1] == 0x4E ? nil : String(format: "前两字节 %02x %02x, 命令表是 0a 4e", p[0], p[1])
            return Outcome(meaning: String(format: "变焦 %.2f×(%d, %@ 1× = %d)", factor, raw, s.model.title, s.model.zoomUnit),
                           reply: ok, note: head)

        case (0x02, 0x24):
            guard let mode = p.first else { return malformed("对焦模式") }
            let name = mode == 1 ? "AF-S" : (mode == 2 ? "AF-C" : String(format: "0x%02x", mode))
            if let rejected = gated("对焦模式 \(name)") { return rejected }
            s.focusMode = mode
            return Outcome(meaning: "对焦模式 \(name)", reply: ok,
                           note: s.model == .action5Pro ? "Action 5 Pro 是定焦镜头, 真机未测" : nil)

        case (0x02, 0x22):
            return Outcome(meaning: "点按对焦 1/4(02/22 \(f.payload.hex))", reply: ok, changes: false)

        case (0x02, 0x30):
            guard p.count >= 8 else { return malformed("点按对焦 2/4") }
            let (x, y) = (float32(p, 0), float32(p, 4))
            return Outcome(meaning: String(format: "点按对焦 2/4 点(%.2f,%.2f)", x, y), reply: ok, changes: false)

        case (0x02, 0x68):
            return Outcome(meaning: "准备 02/68(开预览前发; 也是点按对焦 3/4)", reply: ok, changes: false)

        case (0x02, 0x32):
            guard p.count >= 12 else { return malformed("点按对焦 4/4") }
            let (x, y) = (float32(p, 4), float32(p, 8))
            s.focusX = min(1, max(0, x))
            s.focusY = min(1, max(0, y))
            let note = (0...1).contains(x) && (0...1).contains(y) ? nil : "坐标超出 0~1, 已夹到边上"
            return Outcome(meaning: String(format: "点按对焦 4/4 落定 点(%.2f,%.2f)", x, y), reply: ok, note: note)

        case (0x04, _):
            guard s.model.hasGimbal else {
                return Outcome(meaning: "云台 \(f.command)", reply: nil, silentReason: "不回(Action 5 Pro 无云台, 推测)", changes: false)
            }
            return gimbal(f, p, &s)

        default:
            return Outcome(meaning: "未模拟的命令 \(f.command)", reply: unsupported, note: "按真机对不支持命令回 E0 推测", changes: false)
        }
    }

    /// 02/8E 参数读写。SET: 01 <个数> (<参数 u16> <长度> <值>)×n → 00; GET: 00 <个数> <参数 u16>×n → 00 00 <个数> (<参数> 01 <值>)×n。
    /// 参数 0x0000 是 Pro 开关(真机实测); 其余参数(如 0x003B AF-C 子模式)只存不解释, 读回格式按 0x0000 推测。
    private static func proParams(_ p: [UInt8], _ s: inout ControlState) -> Outcome {
        guard p.count >= 4 else {
            return Outcome(meaning: "参数读写 02/8E(载荷 \(p.count) 字节, 太短)", reply: unsupported,
                           note: "真机对残缺载荷回什么未知, 这里回 E0", changes: false)
        }
        let op = p[0]
        let count = Int(p[1])
        if op == 0x01 {
            var i = 2
            var parts: [String] = []
            var proChanged = false
            for _ in 0..<count {
                guard i + 3 <= p.count else { break }
                let param = UInt16(p[i]) | UInt16(p[i + 1]) << 8
                let length = Int(p[i + 2])
                guard i + 3 + length <= p.count else { break }
                let value = Array(p[(i + 3)..<(i + 3 + length)])
                if param == 0x0000, let v = value.first {
                    s.pro = v != 0
                    proChanged = true
                    parts.append("Pro \(s.pro ? "开" : "关")")
                } else {
                    s.extraParams[String(format: "02/8E:0x%04x", param)] = Data(value).hex
                    parts.append(String(format: "参数 0x%04x = %@", param, Data(value).hex))
                }
                i += 3 + length
            }
            // 57 篇: 开关 Pro 的回包 Pocket 3 约 0.35~0.4s, Action 5 Pro / Pocket 4 约 0.02~0.05s
            let latency = proChanged && s.model == .pocket3 ? 400 : 0
            return Outcome(meaning: "设置 " + (parts.isEmpty ? "(没有参数)" : parts.joined(separator: ", ")), reply: ok,
                           latencyMs: latency)
        }
        if op == 0x00 {
            var reply = Data([0x00, 0x00, UInt8(count)])
            var parts: [String] = []
            var i = 2
            for _ in 0..<count {
                guard i + 2 <= p.count else { break }
                let param = UInt16(p[i]) | UInt16(p[i + 1]) << 8
                let value: Data
                if param == 0x0000 {
                    value = Data([s.pro ? 1 : 0])
                    parts.append("Pro(\(s.pro ? "开" : "关"))")
                } else {
                    value = s.extraParams[String(format: "02/8E:0x%04x", param)].flatMap(Data.init(hexString:)) ?? Data([0])
                    parts.append(String(format: "参数 0x%04x", param))
                }
                reply.appendU16LE(param)
                reply.append(UInt8(value.count))
                reply.append(value)
                i += 2
            }
            return Outcome(meaning: "查询 " + parts.joined(separator: ", "), reply: reply, changes: false)
        }
        return Outcome(meaning: String(format: "参数读写 02/8E 操作 0x%02x", op), reply: unsupported,
                       note: "只认 00 查询 / 01 设置", changes: false)
    }

    private static func gimbal(_ f: DumlFrame, _ p: [UInt8], _ s: inout ControlState) -> Outcome {
        switch f.cmdId {
        case 0x4C:
            guard p.count >= 2 else {
                return Outcome(meaning: "云台模式(载荷 \(p.count) 字节, 太短)", reply: unsupported, changes: false)
            }
            switch (p[0], p[1]) {
            case (0xFE, 0x09):
                s.gimbalFlipped.toggle()
                return Outcome(meaning: s.gimbalFlipped ? "云台 翻转 → 自拍朝向" : "云台 翻转 → 转回正常朝向", reply: ok)
            case (0xFE, 0x08):
                s.yaw = 0
                s.pitch = 0
                return Outcome(meaning: "云台 回中", reply: ok, note: s.gimbalFlipped ? "回中不撤销翻转, 仍是自拍朝向" : nil)
            case (0x00...0x02, _):
                s.gimbalMode = p[0]
                let note = p[1] == 0x08 ? nil : String(format: "第 2 字节 0x%02x, 命令表是 08", p[1])
                let lock = p[0] == 2 && s.tiltLock == 1 ? "(04/50 参数 04 = 1, 实际是俯仰锁定)" : ""
                return Outcome(meaning: "云台模式 \(s.gimbalModeText)\(lock)", reply: ok, note: note)
            default:
                return Outcome(meaning: String(format: "云台模式 %02x %02x", p[0], p[1]), reply: unsupported,
                               note: "未模拟, 按真机对不支持命令回 E0 推测", changes: false)
            }

        case 0x50:
            return gimbalParams(p, &s)

        case 0x14:
            guard p.count >= 8 else {
                return Outcome(meaning: "云台转角(载荷 \(p.count) 字节, 太短)", reply: nil, silentReason: "不回(通知帧)", changes: false)
            }
            let yaw = Double(Int16(bitPattern: UInt16(p[0]) | UInt16(p[1]) << 8)) / 10
            let pitch = Double(Int16(bitPattern: UInt16(p[4]) | UInt16(p[5]) << 8)) / 10
            let seconds = Double(p[7]) / 10
            switch p[6] {
            case 0x04:
                let physical = yaw * s.model.relativeYawSign
                s.yaw += physical
                s.pitch += pitch
                let turn = physical == 0 ? "偏航不变" : String(format: "%@转 %.1f°", physical > 0 ? "右" : "左", abs(physical))
                return Outcome(meaning: String(format: "云台 相对转角 偏航 %+.1f 俯仰 %+.1f 用时 %.1fs → %@", yaw, pitch, seconds, turn),
                               reply: nil, note: s.model == .pocket3 ? nil : "同为偏航正值, Pocket 3 右转、Pocket 4 左转",
                               silentReason: "不回(通知帧)")
            case 0x05:
                // 绝对模式的俯仰是云台自身坐标: 水平 = 180°, 抬头时变小(Pocket 4 实测)
                s.yaw = yaw
                s.pitch = 180 - pitch
                return Outcome(meaning: String(format: "云台 绝对转角 偏航 %+.1f 俯仰 %.1f(水平 = 180) 用时 %.1fs → %@",
                                               yaw, pitch, seconds, s.poseText),
                               reply: nil, note: s.model == .pocket3 ? "Pocket 3 绝对模式偏航正负未实测, 按 Pocket 4 处理" : nil,
                               silentReason: "不回(通知帧)")
            default:
                return Outcome(meaning: String(format: "云台转角 模式 0x%02x(未知)", p[6]), reply: nil,
                               silentReason: "不回(通知帧)", changes: false)
            }

        case 0x01:
            guard p.count >= 6 else {
                return Outcome(meaning: "云台摇杆(载荷 \(p.count) 字节, 太短)", reply: nil, silentReason: "不回(通知帧)", changes: false)
            }
            let tilt = UInt16(p[0]) | UInt16(p[1]) << 8
            let pan = UInt16(p[4]) | UInt16(p[5]) << 8
            let valid = 474...1574
            guard valid.contains(Int(tilt)), valid.contains(Int(pan)) else {
                return Outcome(meaning: "云台摇杆 俯仰 \(tilt) 水平 \(pan)", reply: nil, note: "超出 474~1574, 真机丢弃",
                               silentReason: "不回(通知帧)", changes: false)
            }
            s.stickTilt = tilt
            s.stickPan = pan
            // 25 Hz 连发, 每帧按 40ms 积分; 满杆转速真机没量过, 这里假设 60°/s, 只为让画面上的朝向跟着动
            s.yaw += Double(Int(pan) - 1024) / 550 * Self.stickDegreesPerSecond * 0.04
            s.pitch += Double(Int(tilt) - 1024) / 550 * Self.stickDegreesPerSecond * 0.04
            let center = tilt == 1024 && pan == 1024
            return Outcome(meaning: center ? "云台摇杆 中位(松手)" : "云台摇杆 俯仰 \(tilt) 水平 \(pan)", reply: nil,
                           silentReason: "不回(通知帧)")

        default:
            return Outcome(meaning: "未模拟的云台命令 \(f.command)", reply: unsupported,
                           note: "按真机对不支持命令回 E0 推测", changes: false)
        }
    }

    /// 摇杆满杆转速(度/秒), 假设值。
    static let stickDegreesPerSecond = 60.0

    /// 04/50 云台参数。设: 00 (<参数> <长度> <值>)×n → 00 00; 读: 01 <参数>×n → 00 01 (<参数> 01 <值>)×n。
    /// 参数 04 = 俯仰锁定, 05 = 跟随速度(Pocket 4 实测)。
    private static func gimbalParams(_ p: [UInt8], _ s: inout ControlState) -> Outcome {
        guard let op = p.first else {
            return Outcome(meaning: "云台参数(空载荷)", reply: unsupported, changes: false)
        }
        if op == 0x00 {
            var parts: [String] = []
            var i = 1
            while i + 2 < p.count {
                let param = p[i]
                let length = Int(p[i + 1])
                guard length > 0, i + 2 + length <= p.count else { break }
                let value = p[i + 2]
                switch param {
                case 0x04:
                    s.tiltLock = value
                    parts.append(value == 1 ? "俯仰锁定 开" : "俯仰锁定 关")
                case 0x05:
                    s.followSpeed = value
                    parts.append("跟随速度 \(s.followSpeedText)")
                default:
                    s.extraParams[String(format: "04/50:0x%02x", param)] = Data(p[(i + 2)..<(i + 2 + length)]).hex
                    parts.append(String(format: "参数 0x%02x = %@", param, Data(p[(i + 2)..<(i + 2 + length)]).hex))
                }
                i += 2 + length
            }
            return Outcome(meaning: "云台参数 设置 " + (parts.isEmpty ? "(没有参数)" : parts.joined(separator: ", ")),
                           reply: Data([0x00, 0x00]))
        }
        if op == 0x01 {
            var reply = Data([0x00, 0x01])
            var parts: [String] = []
            for param in p.dropFirst() {
                let value: UInt8
                switch param {
                case 0x04: value = s.tiltLock; parts.append("俯仰锁定")
                case 0x05: value = s.followSpeed; parts.append("跟随速度")
                default:
                    value = s.extraParams[String(format: "04/50:0x%02x", param)].flatMap(Data.init(hexString:))?.first ?? 0
                    parts.append(String(format: "参数 0x%02x", param))
                }
                reply.append(contentsOf: [param, 0x01, value])
            }
            return Outcome(meaning: "云台参数 查询 " + parts.joined(separator: ", "), reply: reply, changes: false)
        }
        return Outcome(meaning: String(format: "云台参数 04/50 操作 0x%02x", op), reply: unsupported,
                       note: "只认 00 设置 / 01 查询", changes: false)
    }

    private static func float32(_ p: [UInt8], _ i: Int) -> Double {
        let bits = UInt32(p[i]) | UInt32(p[i + 1]) << 8 | UInt32(p[i + 2]) << 16 | UInt32(p[i + 3]) << 24
        return Double(Float(bitPattern: bits))
    }
}

extension Data {
    /// "0a4e" → [0x0a, 0x4e]; 奇数长度或非十六进制字符返回 nil。
    init?(hexString: String) {
        let chars = Array(hexString.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let b = UInt8(String(bytes: chars[i..<(i + 2)], encoding: .ascii) ?? "", radix: 16) else { return nil }
            bytes.append(b)
            i += 2
        }
        self.init(bytes)
    }
}

// MARK: - 状态推送(00/99)

/// 相机按订阅推给 App 的状态值。真机注册后会把订阅的键全推一遍, 之后值变了再推; App 据此读回变焦、EV、白平衡。
/// 字节布局取自 OpenCine(cam_expo_param / cam_image_effect)与 Osmosis(cam_lens_state 66 字节), 没有我们自己的抓包:
/// - cam_lens_state: 偏移 14 是变焦原始值(u16, 与 02/B8 同单位)。
/// - cam_expo_param: 偏移 6 是 EV(与 02/2E 同编码), 7 是曝光模式(1 自动 / 4 手动)。
/// - cam_image_effect: 偏移 4 是白平衡模式(0 自动 / 6 自定义), 自定义时 5~6 是 K/100(u16); 自动时 5 是相机实测色温 K/100。
extension ControlState {
    public static let statusLensState = "cam_lens_state"
    public static let statusExpoParam = "cam_expo_param"
    public static let statusImageEffect = "cam_image_effect"
    public static let simulatedStatusKeys = [statusLensState, statusExpoParam, statusImageEffect]

    /// 这个键现在该推的值; 不模拟的键返回 nil。
    public func statusValue(for key: String) -> Data? {
        switch key {
        case Self.statusLensState:
            var v = Data(count: 66)
            v[14] = UInt8(zoomRaw & 0xFF)
            v[15] = UInt8(zoomRaw >> 8)
            return v
        case Self.statusExpoParam:
            var v = Data(count: 46)
            v[6] = ev
            v[7] = exposureMode
            return v
        case Self.statusImageEffect:
            var v = Data(count: 16)
            v[4] = whiteBalanceMode
            v[5] = whiteBalanceMode == 6 ? whiteBalanceK100 : 55   // 自动: 实测约 5500K
            v[6] = 0
            return v
        default:
            return nil
        }
    }
}

/// 在相机上直接调(用户按相机自己的按键 / 触屏), 不经 App。用来测 App 的读回是否跟上。
public struct CameraAdjustment: Codable, Equatable {
    /// EV, 1/3 档(-9~+9)。
    public var evThirds: Int?
    /// 白平衡: 0 = 自动, 否则色温 K(2000~10000, 取整到 100)。
    public var whiteBalanceKelvin: Int?
    /// 变焦倍率(1 = 1×)。
    public var zoom: Double?

    public init(evThirds: Int? = nil, whiteBalanceKelvin: Int? = nil, zoom: Double? = nil) {
        self.evThirds = evThirds
        self.whiteBalanceKelvin = whiteBalanceKelvin
        self.zoom = zoom
    }
}

extension CameraControl {
    /// 按相机上的操作改状态, 返回一句说明; 什么都没带返回 nil。
    public mutating func adjustOnCamera(_ a: CameraAdjustment) -> String? {
        var parts: [String] = []
        if let thirds = a.evThirds {
            let clamped = max(-9, min(9, thirds))
            state.ev = UInt8(0x10 + clamped)
            parts.append(state.evText)
        }
        if let kelvin = a.whiteBalanceKelvin {
            if kelvin <= 0 {
                state.whiteBalanceMode = 0
            } else {
                state.whiteBalanceMode = 6
                state.whiteBalanceK100 = UInt8(max(20, min(100, (kelvin + 50) / 100)))
            }
            parts.append("WB \(state.whiteBalanceText)")
        }
        if let zoom = a.zoom {
            let raw = (Double(state.model.zoomUnit) * max(1, zoom)).rounded()
            state.zoomRaw = UInt16(min(3000, raw))
            parts.append("变焦 \(state.zoomText)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

