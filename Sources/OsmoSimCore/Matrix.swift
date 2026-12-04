import Foundation

// MARK: - 表现矩阵
//
// 真相机遇到某个事件(重启、进回放、被别的手机占用、过热……)在网络上具体表现成什么, 不真机测是不知道的。
// 但 App 扛不扛得住只取决于网络上的表现, 所以这里不按事件模拟, 而是把"表现"拆成几个维度, 按两两组合
// (pairwise)生成用例: 任意两个维度的任意取值组合至少出现一次。真相机的事件不管表现成哪样, 都落在测过的格子里。

/// 故障形态: 相机这一侧"哪里停了 / 坏了"。
public enum MatrixOutage: String, CaseIterable, Codable {
    case blackhole        // 全静默(掉网、死机、过热关机)
    case video            // 视频停, 命令照回(进回放、切拍照)
    case videoAndWindow   // 视频和窗口包都停, 命令照回
    case tcpOnly          // 只断 TCP 7001, UDP 照常
    case udpClosed        // UDP 9004 端口关(端口不可达)
    case reboot           // 相机重启(全静默 + 断 TCP + 忘掉会话)
    case occupied         // 被别的手机占用: 断 TCP + 不回握手 + 视频停
    case uplinkDead       // App 发的包全丢(相机收不到 ACK、命令、握手)
    case heavyLoss        // 下行丢 60%
    case garbage          // 夹带畸形包 40%
    case streamChange     // 码流突变: 转屏 + 15fps/2Mbps + 去 SPS/PPS + 坏帧 20%

    public var title: String {
        switch self {
        case .blackhole: return "全静默"
        case .video: return "视频停"
        case .videoAndWindow: return "视频+窗口包停"
        case .tcpOnly: return "只断 TCP"
        case .udpClosed: return "关 UDP"
        case .reboot: return "相机重启"
        case .occupied: return "被占用"
        case .uplinkDead: return "上行全丢"
        case .heavyLoss: return "下行丢 60%"
        case .garbage: return "畸形包 40%"
        case .streamChange: return "码流突变"
        }
    }

    /// 全静默 / 视频停结束时, 假相机自己会按恢复条件处理; 其余形态要场景显式结束一次故障。
    var endsByItself: Bool {
        switch self {
        case .blackhole, .video, .videoAndWindow, .reboot, .occupied: return true
        default: return false
        }
    }
}

/// 故障结束后怎样才能恢复。warmup 表示 UDP 晚 15 秒就绪, 之后自动恢复。
public enum MatrixRecovery: String, CaseIterable, Codable {
    case auto, needsEnable, needsRehandshake, needsTcpRejoin, warmup

    public var title: String {
        switch self {
        case .auto: return "自动恢复"
        case .needsEnable: return "须补发开预览"
        case .needsRehandshake: return "须新握手"
        case .needsTcpRejoin: return "须重连 TCP"
        case .warmup: return "UDP 晚 15s 就绪"
        }
    }

    var patch: FaultPatch {
        switch self {
        case .auto: return FaultPatch(recovery: .auto, warmupSeconds: 0)
        case .needsEnable: return FaultPatch(recovery: .needsEnable, warmupSeconds: 0)
        case .needsRehandshake: return FaultPatch(recovery: .needsRehandshake, warmupSeconds: 0)
        case .needsTcpRejoin: return FaultPatch(recovery: .needsTcpRejoin, warmupSeconds: 0)
        case .warmup: return FaultPatch(recovery: .auto, warmupSeconds: 15)
        }
    }
}

/// 整个用例期间一直存在的背景网络状况。
public enum MatrixBackground: String, CaseIterable, Codable {
    case clean       // 无
    case mildDown    // 下行轻度劣化: 丢 0.3% + 重复 1% + 乱序 0.3% + 抖动 30ms(排队式, 不乱序)
    case lossyUp     // 上行丢 15%

    public var title: String {
        switch self {
        case .clean: return "背景干净"
        case .mildDown: return "下行轻度劣化"
        case .lossyUp: return "上行丢 15%"
        }
    }

    var patch: FaultPatch {
        switch self {
        case .clean: return FaultPatch()
        case .mildDown: return FaultPatch(lossPercent: 0.3, duplicatePercent: 1, reorderPercent: 0.3, jitterMs: 30)
        case .lossyUp: return FaultPatch(uplinkLossPercent: 15)
        }
    }

    var uplinkLoss: Double { self == .lossyUp ? 15 : 0 }
    var downlinkLoss: Double { self == .mildDown ? 0.3 : 0 }
}

public struct MatrixCase: Codable, Equatable {
    public let index: Int
    public let outage: MatrixOutage
    public let seconds: Double
    public let recovery: MatrixRecovery
    /// 时断时通: 6 轮"故障 min(seconds,4) 秒 + 正常 2 秒"。
    public let flapping: Bool
    /// 相机按 ACK 控速(未确认超过 200 包停发)。
    public let ackFlowControl: Bool
    public let background: MatrixBackground

    public var title: String {
        let rhythm = flapping ? String(format: "时断时通(%.0fs×6)", min(seconds, 4)) : String(format: "%.0fs", seconds)
        return "\(outage.title) \(rhythm) · \(recovery.title) · \(ackFlowControl ? "按 ACK 控速" : "不看 ACK") · \(background.title)"
    }
}

public enum Matrix {
    public static let durations: [Double] = [2, 8, 25]
    public static let ackWindowPackets = 200

    /// 维度大小, 顺序与 MatrixCase 字段一致: 形态、时长、恢复条件、节奏、ACK 控速、背景。
    static var sizes: [Int] {
        [MatrixOutage.allCases.count, durations.count, MatrixRecovery.allCases.count, 2, 2, MatrixBackground.allCases.count]
    }

    public static func cases(seed: UInt64) -> [MatrixCase] {
        var rng = SplitMix64(seed: seed)
        return Pairwise.generate(sizes: sizes, rng: &rng).enumerated().map { n, row in
            MatrixCase(index: n + 1,
                       outage: MatrixOutage.allCases[row[0]],
                       seconds: durations[row[1]],
                       recovery: MatrixRecovery.allCases[row[2]],
                       flapping: row[3] == 1,
                       ackFlowControl: row[4] == 1,
                       background: MatrixBackground.allCases[row[5]])
        }
    }
}

// MARK: - 两两组合生成

enum Pairwise {
    struct Pair: Hashable, Comparable {
        let i: Int, a: Int, j: Int, b: Int
        static func < (l: Pair, r: Pair) -> Bool { (l.i, l.a, l.j, l.b) < (r.i, r.a, r.j, r.b) }
    }

    static func pairs(of row: [Int]) -> [Pair] {
        var out: [Pair] = []
        for i in 0..<row.count {
            for j in (i + 1)..<row.count { out.append(Pair(i: i, a: row[i], j: j, b: row[j])) }
        }
        return out
    }

    /// 贪心(AETG 思路): 每次从最小的未覆盖组合出发, 随机生成若干候选并逐维挑覆盖最多新组合的取值, 取最好的一条。
    /// 同一个 seed 结果固定; 遍历用排好序的数组, 不依赖 Set 的随机顺序。
    static func generate(sizes: [Int], rng: inout SplitMix64, candidates: Int = 40) -> [[Int]] {
        var uncovered = Set<Pair>()
        for i in 0..<sizes.count {
            for j in (i + 1)..<sizes.count {
                for a in 0..<sizes[i] { for b in 0..<sizes[j] { uncovered.insert(Pair(i: i, a: a, j: j, b: b)) } }
            }
        }
        var rows: [[Int]] = []
        while let anchor = uncovered.min() {
            var best: [Int] = []
            var bestScore = -1
            for _ in 0..<candidates {
                var row = sizes.map { Int(rng.next() % UInt64($0)) }
                row[anchor.i] = anchor.a
                row[anchor.j] = anchor.b
                var order = Array(0..<sizes.count).filter { $0 != anchor.i && $0 != anchor.j }
                for k in stride(from: order.count - 1, to: 0, by: -1) {
                    order.swapAt(k, Int(rng.next() % UInt64(k + 1)))
                }
                for dim in order {
                    var bestValue = row[dim]
                    var bestGain = -1
                    for v in 0..<sizes[dim] {
                        row[dim] = v
                        let gain = pairs(of: row).filter { ($0.i == dim || $0.j == dim) && uncovered.contains($0) }.count
                        if gain > bestGain { bestGain = gain; bestValue = v }
                    }
                    row[dim] = bestValue
                }
                let score = pairs(of: row).filter { uncovered.contains($0) }.count
                if score > bestScore { bestScore = score; best = row }
            }
            rows.append(best)
            for p in pairs(of: best) { uncovered.remove(p) }
        }
        return rows
    }
}
