import Foundation

// MARK: - 场景格式

/// 一个场景 = 顺序执行的步骤。判定全部从假相机这一侧观察(App 是否握手、开预览、ACK 是否跟进)。
///
/// 步骤 `do` 取值:
/// - `mark`                 记下当前计数(含 RTMP 的 publish 次数), 之后的 newSession / enableAgain / tcpReconnect / rtmpRepublished 都相对这个点
/// - `wait`     seconds     等待
/// - `waitFor`  condition, timeout   在 timeout 秒内等到条件成立, 否则失败
/// - `hold`     condition, seconds   条件必须持续成立 seconds 秒, 中途不成立即失败
/// - `pulse`    fault, seconds       开关型故障持续 N 秒(不等它结束, 想等就再接 wait)
/// - `set`      faults               改故障(局部字段)
/// - `reset`                         清掉全部故障
/// - `config`   config               改码流 / 机型(局部字段)
/// - `rotate` / `keyframe`
/// - `reboot`   seconds              模拟相机重启
/// - `repeat`   times, steps         重复一组步骤
/// - `chaos`    rounds, seed, maxOutage, recoverWithin   随机故障轮; 每轮故障后 recoverWithin 秒内必须恢复收流
/// - `matrix`   seed, only, recoverWithin   表现矩阵(两两组合, 见 Matrix.swift); only 只跑指定编号; 失败不停, 跑完汇总
/// - `endOutage`                     显式结束一次故障, 按当前恢复条件 / 预热处理(关 TCP、丢包这类故障用)
/// - `moveIp`   address, seconds     相机换 IP: 离网 seconds 秒后只在 address 上监听; 不填 address 就换到同网卡的另一个地址, "*" = 所有地址
/// - `log`      text
/// - `rtmpPulse`   fault, seconds    RTMP 故障持续 N 秒: fault = stall / hold / dropAudio / dropVideo / refuseReconnect(不等它结束)
/// - `rtmpDrop`    abort             RTMP 主动断开 TCP 后按正常节奏重连; abort = true 直接拆(RST), 否则正常关(FIN)
/// - `rtmpBitrate` kbps              RTMP 改码率(编码器即时生效, 不重建会话)
///
/// 条件 condition: streaming / notStreaming / clientAlive / clientGone / newSession / noNewSession / enableAgain / tcpReconnect
///                / rtmpStreaming(RTMP 推流中) / rtmpRepublished(相对 mark, RTMP 又成功 publish 过)
public struct Scenario: Codable {
    public var name: String
    public var description: String?
    public var steps: [ScenarioStep]

    public init(name: String, description: String? = nil, steps: [ScenarioStep]) {
        self.name = name
        self.description = description
        self.steps = steps
    }
}

public struct ConfigPatch: Codable {
    public var name: String?
    public var width: Int?
    public var height: Int?
    public var fps: Double?
    public var bitrateKbps: Int?
    public var keyframeIntervalSeconds: Double?
    public var fragmentPayload: Int?
    public var videoSeqStart: UInt16?
    /// 机型: "pocket3" / "pocket4" / "action5Pro"。
    public var model: CameraModel?

    public func apply(to c: inout CameraConfig) {
        if let v = name { c.name = v }
        if let v = width { c.width = v }
        if let v = height { c.height = v }
        if let v = fps { c.fps = v }
        if let v = bitrateKbps { c.bitrateKbps = v }
        if let v = keyframeIntervalSeconds { c.keyframeIntervalSeconds = v }
        if let v = fragmentPayload { c.fragmentPayload = v }
        if let v = videoSeqStart { c.videoSeqStart = v }
        if let v = model { c.model = v }
    }
}

public struct ScenarioStep: Codable {
    public var `do`: String
    public var seconds: Double?
    public var condition: String?
    public var timeout: Double?
    public var fault: PulseFault?
    public var faults: FaultPatch?
    public var config: ConfigPatch?
    public var text: String?
    public var times: Int?
    public var steps: [ScenarioStep]?
    public var rounds: Int?
    public var seed: UInt64?
    public var maxOutage: Double?
    public var recoverWithin: Double?
    public var address: String?
    public var only: [Int]?
    /// rtmpPulse 的故障。JSON 里与相机故障共用 `fault` 键, 按步骤种类解成哪一种。
    public var rtmpFault: RtmpFault?
    /// rtmpDrop: true = 直接拆 TCP(RST)。
    public var abort: Bool?
    /// rtmpBitrate 的码率。
    public var kbps: Int?

    public init(_ action: String, seconds: Double? = nil, condition: String? = nil, timeout: Double? = nil,
                fault: PulseFault? = nil, faults: FaultPatch? = nil, config: ConfigPatch? = nil, text: String? = nil,
                times: Int? = nil, steps: [ScenarioStep]? = nil, rounds: Int? = nil, seed: UInt64? = nil,
                maxOutage: Double? = nil, recoverWithin: Double? = nil, address: String? = nil, only: [Int]? = nil,
                rtmpFault: RtmpFault? = nil, abort: Bool? = nil, kbps: Int? = nil) {
        self.do = action
        self.seconds = seconds
        self.condition = condition
        self.timeout = timeout
        self.fault = fault
        self.faults = faults
        self.config = config
        self.text = text
        self.times = times
        self.steps = steps
        self.rounds = rounds
        self.seed = seed
        self.maxOutage = maxOutage
        self.recoverWithin = recoverWithin
        self.address = address
        self.only = only
        self.rtmpFault = rtmpFault
        self.abort = abort
        self.kbps = kbps
    }

    private enum CodingKeys: String, CodingKey {
        case `do`, seconds, condition, timeout, fault, faults, config, text, times, steps, rounds, seed, maxOutage,
             recoverWithin, address, only, abort, kbps
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.do = try c.decode(String.self, forKey: .do)
        seconds = try c.decodeIfPresent(Double.self, forKey: .seconds)
        condition = try c.decodeIfPresent(String.self, forKey: .condition)
        timeout = try c.decodeIfPresent(Double.self, forKey: .timeout)
        faults = try c.decodeIfPresent(FaultPatch.self, forKey: .faults)
        config = try c.decodeIfPresent(ConfigPatch.self, forKey: .config)
        text = try c.decodeIfPresent(String.self, forKey: .text)
        times = try c.decodeIfPresent(Int.self, forKey: .times)
        steps = try c.decodeIfPresent([ScenarioStep].self, forKey: .steps)
        rounds = try c.decodeIfPresent(Int.self, forKey: .rounds)
        seed = try c.decodeIfPresent(UInt64.self, forKey: .seed)
        maxOutage = try c.decodeIfPresent(Double.self, forKey: .maxOutage)
        recoverWithin = try c.decodeIfPresent(Double.self, forKey: .recoverWithin)
        address = try c.decodeIfPresent(String.self, forKey: .address)
        only = try c.decodeIfPresent([Int].self, forKey: .only)
        abort = try c.decodeIfPresent(Bool.self, forKey: .abort)
        kbps = try c.decodeIfPresent(Int.self, forKey: .kbps)
        // 同一个 fault 键: rtmpPulse 解成 RTMP 故障, 其它步骤解成相机故障; 认不出的名字照旧报解析失败
        if self.do == "rtmpPulse" {
            rtmpFault = try c.decodeIfPresent(RtmpFault.self, forKey: .fault)
        } else {
            fault = try c.decodeIfPresent(PulseFault.self, forKey: .fault)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(self.do, forKey: .do)
        try c.encodeIfPresent(seconds, forKey: .seconds)
        try c.encodeIfPresent(condition, forKey: .condition)
        try c.encodeIfPresent(timeout, forKey: .timeout)
        try c.encodeIfPresent(fault?.rawValue ?? rtmpFault?.rawValue, forKey: .fault)
        try c.encodeIfPresent(faults, forKey: .faults)
        try c.encodeIfPresent(config, forKey: .config)
        try c.encodeIfPresent(text, forKey: .text)
        try c.encodeIfPresent(times, forKey: .times)
        try c.encodeIfPresent(steps, forKey: .steps)
        try c.encodeIfPresent(rounds, forKey: .rounds)
        try c.encodeIfPresent(seed, forKey: .seed)
        try c.encodeIfPresent(maxOutage, forKey: .maxOutage)
        try c.encodeIfPresent(recoverWithin, forKey: .recoverWithin)
        try c.encodeIfPresent(address, forKey: .address)
        try c.encodeIfPresent(only, forKey: .only)
        try c.encodeIfPresent(abort, forKey: .abort)
        try c.encodeIfPresent(kbps, forKey: .kbps)
    }
}

// MARK: - 结果

public struct StepResult: Codable, Identifiable, Equatable {
    public let id: Int
    public let title: String
    public let passed: Bool
    public let detail: String
    public let elapsed: Double
}

public struct ScenarioState: Codable, Equatable {
    public var name: String?
    public var running = false
    public var finished = false
    public var passed: Bool?
    public var current: String?
    public var results: [StepResult] = []
    public var startedAt: Date?

    public init(name: String? = nil, running: Bool = false, startedAt: Date? = nil) {
        self.name = name
        self.running = running
        self.startedAt = startedAt
    }
}

// MARK: - 执行器

public final class ScenarioRunner: @unchecked Sendable {
    private let camera: FakeCamera
    /// RTMP 步骤与条件用; nil 时那些步骤判失败。
    private let rtmp: RtmpPublisher?
    private let queue = DispatchQueue(label: "osmosim.scenario")
    private let lock = NSLock()
    private var state = ScenarioState()
    private var cancelled = false
    private var mark = SimSnapshot()
    private var rtmpMark = RtmpPublisherStatus()
    private var nextResultId = 1

    public init(camera: FakeCamera, rtmp: RtmpPublisher? = nil) {
        self.camera = camera
        self.rtmp = rtmp
    }

    public convenience init(rig: SimRig) {
        self.init(camera: rig.camera, rtmp: rig.rtmp)
    }

    public var currentState: ScenarioState {
        lock.lock(); defer { lock.unlock() }
        return state
    }

    /// 开跑; 已有场景在跑时先停掉它。completion 在执行器队列上回调。
    public func run(_ scenario: Scenario, completion: ((ScenarioState) -> Void)? = nil) {
        stop()
        queue.async {
            self.lock.lock()
            self.cancelled = false
            self.state = ScenarioState(name: scenario.name, running: true, startedAt: Date())
            self.nextResultId = 1
            self.lock.unlock()
            self.camera.events.add(.scenario, "▶ 场景开始: \(scenario.name)")
            self.takeMark()
            let ok = self.runSteps(scenario.steps, depth: 0)
            self.lock.lock()
            self.state.running = false
            self.state.finished = true
            self.state.passed = ok && !self.cancelled
            self.state.current = nil
            let final = self.state
            self.lock.unlock()
            self.camera.events.add(.scenario, final.passed == true ? "✅ 场景通过: \(scenario.name)"
                                   : (self.cancelled ? "⏹ 场景已停止: \(scenario.name)" : "❌ 场景失败: \(scenario.name)"))
            completion?(final)
        }
    }

    public func stop() {
        lock.lock(); cancelled = true; lock.unlock()
    }

    private var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    private func setCurrent(_ text: String) {
        lock.lock(); state.current = text; lock.unlock()
    }

    private func record(_ title: String, passed: Bool, detail: String, started: Date) {
        lock.lock()
        let result = StepResult(id: nextResultId, title: title, passed: passed, detail: detail,
                                elapsed: Date().timeIntervalSince(started))
        nextResultId += 1
        state.results.append(result)
        lock.unlock()
        camera.events.add(.scenario, "\(passed ? "✓" : "✗") \(title)\(detail.isEmpty ? "" : " — \(detail)")")
    }

    /// 返回 false 表示有步骤失败(失败即停)。
    private func runSteps(_ steps: [ScenarioStep], depth: Int) -> Bool {
        for step in steps {
            if isCancelled { return false }
            if !runStep(step, depth: depth) { return false }
        }
        return true
    }

    private func runStep(_ step: ScenarioStep, depth: Int) -> Bool {
        let started = Date()
        switch step.do {
        case "mark":
            takeMark()
            return true
        case "log":
            camera.events.add(.scenario, step.text ?? "")
            return true
        case "wait":
            let s = step.seconds ?? 1
            setCurrent(String(format: "等待 %.1fs", s))
            sleep(s)
            return true
        case "waitFor":
            let cond = step.condition ?? "streaming"
            let timeout = step.timeout ?? 30
            let title = String(format: "%.0fs 内 %@", timeout, Self.conditionTitle(cond))
            setCurrent(title)
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if isCancelled { return false }
                if evaluate(cond) {
                    record(title, passed: true, detail: String(format: "用时 %.1fs", Date().timeIntervalSince(started)), started: started)
                    return true
                }
                sleep(0.1)
            }
            record(title, passed: false, detail: "超时; " + summary(), started: started)
            return false
        case "hold":
            let cond = step.condition ?? "streaming"
            let seconds = step.seconds ?? 10
            let title = String(format: "%@ 持续 %.0fs", Self.conditionTitle(cond), seconds)
            setCurrent(title)
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                if isCancelled { return false }
                if !evaluate(cond) {
                    record(title, passed: false, detail: String(format: "第 %.1fs 不成立; %@", Date().timeIntervalSince(started), summary()), started: started)
                    return false
                }
                sleep(0.2)
            }
            record(title, passed: true, detail: "", started: started)
            return true
        case "pulse":
            guard let fault = step.fault else { return true }
            camera.pulse(fault, seconds: step.seconds ?? 5)
            return true
        case "set":
            if let patch = step.faults { camera.patch(patch) }
            return true
        case "reset":
            camera.resetFaults()
            return true
        case "config":
            if let patch = step.config {
                var c = camera.currentConfig
                patch.apply(to: &c)
                camera.update(config: c)
            }
            return true
        case "rotate":
            camera.rotate()
            return true
        case "keyframe":
            camera.requestKeyframe()
            return true
        case "reboot":
            camera.reboot(seconds: step.seconds ?? 10)
            return true
        case "repeat":
            for i in 0..<(step.times ?? 1) {
                if isCancelled { return false }
                camera.events.add(.scenario, "第 \(i + 1)/\(step.times ?? 1) 轮")
                if !runSteps(step.steps ?? [], depth: depth + 1) { return false }
            }
            return true
        case "chaos":
            return runChaos(step)
        case "matrix":
            return runMatrix(step)
        case "endOutage":
            camera.endOutage(reason: "场景结束故障")
            return true
        case "moveIp":
            let target: String?
            if step.address == "*" {
                target = nil
            } else if let a = step.address {
                target = a
            } else {
                guard let alt = camera.alternateAddress() else {
                    record("相机换 IP", passed: false,
                           detail: "Mac 同一块网卡上只有一个地址: 先加一个同网段的空闲地址, 如 sudo ifconfig en0 alias <IP> 255.255.255.255",
                           started: started)
                    return false
                }
                target = alt
            }
            camera.moveAddress(to: target, outage: step.seconds ?? 5)
            return true
        case "rtmpPulse", "rtmpDrop", "rtmpBitrate":
            return runRtmpStep(step, started: started)
        default:
            record("未知步骤 \(step.do)", passed: false, detail: "", started: started)
            return false
        }
    }

    private func takeMark() {
        mark = camera.snapshot()
        if let rtmp { rtmpMark = rtmp.status() }
    }

    private func runRtmpStep(_ step: ScenarioStep, started: Date) -> Bool {
        guard let rtmp else {
            record(step.do, passed: false, detail: "没有 RTMP 推流端", started: started)
            return false
        }
        switch step.do {
        case "rtmpPulse":
            guard let fault = step.rtmpFault else {
                record("rtmpPulse", passed: false, detail: "缺 fault(\(RtmpFault.allCases.map(\.rawValue)))", started: started)
                return false
            }
            rtmp.pulse(fault, seconds: step.seconds ?? 5)
        case "rtmpDrop":
            rtmp.dropConnection(abort: step.abort ?? false)
        default:
            guard let kbps = step.kbps else {
                record("rtmpBitrate", passed: false, detail: "缺 kbps", started: started)
                return false
            }
            rtmp.setBitrate(kbps: kbps)
        }
        return true
    }

    // MARK: - 混沌

    private func runChaos(_ step: ScenarioStep) -> Bool {
        let rounds = step.rounds ?? 10
        let seed = step.seed ?? UInt64(Date().timeIntervalSince1970)
        let maxOutage = step.maxOutage ?? 30
        var rng = SplitMix64(seed: seed)
        camera.events.add(.scenario, "混沌 \(rounds) 轮, seed=\(seed)(同一 seed 可重放)")
        for round in 1...max(1, rounds) {
            if isCancelled { return false }
            // 每轮先确认在收流, 再施加一个随机故障, 然后等恢复
            if !runStep(ScenarioStep("waitFor", condition: "streaming", timeout: 90), depth: 1) { return false }
            let outage = 1 + rng.nextDouble() * (maxOutage - 1)
            let kind = Int(rng.next() % 6)
            let label: String
            switch kind {
            case 0: camera.pulse(.blackhole, seconds: outage); label = "全静默"
            case 1: camera.pulse(.videoPaused, seconds: outage); label = "视频停"
            case 2: camera.pulse(.udpClosed, seconds: outage); label = "关 UDP"
            case 3: camera.reboot(seconds: outage); label = "相机重启"
            case 4:
                let loss = 20 + rng.nextDouble() * 60
                // 恢复必须排在相机队列上: 本执行器队列在场景跑完前一直被占着, 排在这里的恢复要等整个场景结束才执行
                camera.pulse(patch: FaultPatch(lossPercent: loss), revert: FaultPatch(lossPercent: 0), seconds: outage)
                label = String(format: "丢包 %.0f%%", loss)
            default:
                camera.rotate()
                camera.pulse(.videoPaused, seconds: outage)
                label = "转屏 + 视频停"
            }
            let title = String(format: "混沌第 %d 轮: %@ %.1fs", round, label, outage)
            camera.events.add(.scenario, title)
            sleep(outage)
            let within = step.recoverWithin ?? (outage + 60)
            let started = Date()
            let deadline = Date().addingTimeInterval(within)
            var recovered = false
            while Date() < deadline {
                if isCancelled { return false }
                if evaluate("streaming") { recovered = true; break }
                sleep(0.2)
            }
            record(title, passed: recovered,
                   detail: recovered ? String(format: "故障结束后 %.1fs 恢复", Date().timeIntervalSince(started))
                                     : String(format: "%.0fs 内没恢复; %@", within, summary()),
                   started: started)
            if !recovered { return false }
        }
        return true
    }

    // MARK: - 表现矩阵

    private func runMatrix(_ step: ScenarioStep) -> Bool {
        let seed = step.seed ?? 1
        let all = Matrix.cases(seed: seed)
        let only = Set(step.only ?? [])
        let cases = only.isEmpty ? all : all.filter { only.contains($0.index) }
        let recoverWithin = step.recoverWithin ?? 120
        let baseline = camera.currentConfig
        camera.events.add(.scenario, "表现矩阵 seed=\(seed): 共 \(all.count) 个两两组合用例, 本次跑 \(cases.count) 个")
        for c in cases { camera.events.add(.scenario, "  #\(c.index) \(c.title)") }
        var failed: [Int] = []
        var baselineMisses = 0
        var ran = 0
        for c in cases {
            if isCancelled { break }
            ran += 1
            if !runMatrixCase(c, total: all.count, baseline: baseline, recoverWithin: recoverWithin, baselineMisses: &baselineMisses) {
                failed.append(c.index)
            }
            // 连续两个用例连基线都收不到流, App 多半已经挂了, 再跑没有意义
            if baselineMisses >= 2 {
                camera.events.add(.scenario, "连续 2 个用例基线都收不到流, 矩阵中止")
                break
            }
        }
        camera.resetFaults()
        camera.update(config: baseline)
        camera.events.add(.scenario, failed.isEmpty ? "表现矩阵: 跑了 \(ran) 个, 全部通过"
                          : "表现矩阵: 跑了 \(ran) 个, 失败 \(failed.count) 个: \(failed.map { "#\($0)" }.joined(separator: " "))")
        return failed.isEmpty && !isCancelled
    }

    private func runMatrixCase(_ c: MatrixCase, total: Int, baseline: CameraConfig, recoverWithin: Double,
                               baselineMisses: inout Int) -> Bool {
        let title = "矩阵 #\(c.index)/\(total): \(c.title)"
        setCurrent(title)
        camera.resetFaults()
        camera.update(config: baseline)
        camera.patch(c.background.patch)
        camera.patch(c.recovery.patch)
        if c.ackFlowControl { camera.patch(FaultPatch(ackWindowPackets: Matrix.ackWindowPackets)) }
        camera.events.add(.scenario, "▶ \(title)")

        let baselineStarted = Date()
        if waitStable(timeout: 150) == nil {
            if isCancelled { return false }
            baselineMisses += 1
            record(title, passed: false, detail: "基线: 150s 内没收到流; " + summary(), started: baselineStarted)
            return false
        }
        baselineMisses = 0
        takeMark()

        let cycles = c.flapping ? 6 : 1
        let on = c.flapping ? min(c.seconds, 4) : c.seconds
        for k in 0..<cycles {
            if isCancelled { return false }
            startOutage(c, seconds: on, baseline: baseline)
            sleep(on)
            if c.outage == .streamChange { camera.update(config: baseline) }
            if !c.outage.endsByItself { camera.endOutage(reason: "\(c.outage.title) 结束") }
            if k + 1 < cycles { sleep(2) }
        }

        let started = Date()
        let stableFrom = waitStable(timeout: recoverWithin)
        if isCancelled { return false }   // 手动停止不算失败, 不记录
        record(title, passed: stableFrom != nil,
               detail: stableFrom.map { String(format: "故障结束后 %.1fs 恢复(其后稳定 %.0fs)", $0.timeIntervalSince(started), Self.stableHold) }
                   ?? String(format: "故障结束后 %.0fs 内没稳定恢复; %@", recoverWithin, summary()),
               started: started)
        return stableFrom != nil
    }

    private func startOutage(_ c: MatrixCase, seconds s: Double, baseline: CameraConfig) {
        switch c.outage {
        case .blackhole:
            camera.pulse(.blackhole, seconds: s)
        case .video:
            camera.pulse(.videoPaused, seconds: s)
        case .videoAndWindow:
            camera.pulse(.windowPaused, seconds: s)
            camera.pulse(.videoPaused, seconds: s)
        case .tcpOnly:
            camera.pulse(.tcpClosed, seconds: s)
        case .udpClosed:
            camera.pulse(.udpClosed, seconds: s)
        case .reboot:
            camera.reboot(seconds: s)
        case .occupied:
            camera.pulse(.tcpClosed, seconds: s)
            camera.pulse(.ignoreHandshake, seconds: s)
            camera.pulse(.videoPaused, seconds: s)
        case .uplinkDead:
            camera.pulse(patch: FaultPatch(uplinkLossPercent: 100),
                         revert: FaultPatch(uplinkLossPercent: c.background.uplinkLoss), seconds: s)
        case .heavyLoss:
            camera.pulse(patch: FaultPatch(lossPercent: 60), revert: FaultPatch(lossPercent: c.background.downlinkLoss), seconds: s)
        case .garbage:
            camera.pulse(patch: FaultPatch(garbagePercent: 40), revert: FaultPatch(garbagePercent: 0), seconds: s)
        case .streamChange:
            var changed = baseline
            swap(&changed.width, &changed.height)
            changed.fps = 15
            changed.bitrateKbps = 2000
            camera.update(config: changed)
            camera.pulse(patch: FaultPatch(corruptPercent: 20, dropParameterSets: true),
                         revert: FaultPatch(corruptPercent: 0, dropParameterSets: false), seconds: s)
        }
    }

    /// 矩阵判定恢复: "收流中"成立后还要连续保持这么久, 防止恰好落在 App 两次恢复动作之间的空档被误判。
    static let stableHold: Double = 5

    /// 在 timeout 内等到"收流中"并连续保持 stableHold 秒; 返回稳定期开始的时刻, 等不到返回 nil。
    private func waitStable(timeout: Double) -> Date? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if isCancelled { return nil }
            guard evaluate("streaming") else { sleep(0.2); continue }
            let from = Date()
            var held = true
            while Date().timeIntervalSince(from) < Self.stableHold {
                if isCancelled { return nil }
                if !evaluate("streaming") { held = false; break }
                sleep(0.2)
            }
            if held { return from }
        }
        return nil
    }

    private func waitUntil(_ condition: String, timeout: Double) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if isCancelled { return false }
            if evaluate(condition) { return true }
            sleep(0.2)
        }
        return false
    }

    // MARK: - 条件

    static func conditionTitle(_ c: String) -> String {
        switch c {
        case "streaming": return "App 收流中"
        case "notStreaming": return "App 不在收流"
        case "clientAlive": return "App 有包到达"
        case "clientGone": return "App 没有包到达"
        case "newSession": return "App 重建会话"
        case "noNewSession": return "App 没有重建会话"
        case "enableAgain": return "App 补发开预览"
        case "tcpReconnect": return "App 重连 TCP 7001(整场重来)"
        case "rtmpStreaming": return "RTMP 推流中"
        case "rtmpRepublished": return "RTMP 重新 publish"
        default: return c
        }
    }

    private func evaluate(_ c: String) -> Bool {
        switch c {
        case "rtmpStreaming": return rtmp?.status().state == .streaming
        case "rtmpRepublished": return (rtmp?.status().totalPublishes ?? 0) > rtmpMark.totalPublishes
        default: break
        }
        let s = camera.snapshot()
        switch c {
        case "streaming": return s.streaming
        case "notStreaming": return !s.streaming
        case "clientAlive": return s.clientAlive
        case "clientGone": return !s.clientAlive
        case "newSession": return s.sessions > mark.sessions
        case "noNewSession": return s.sessions == mark.sessions
        case "enableAgain": return s.enables > mark.enables
        case "tcpReconnect": return s.tcpConnections > mark.tcpConnections
        default: return false
        }
    }

    private func summary() -> String {
        let s = camera.snapshot()
        var text = "会话=\(s.sessions) 开预览=\(s.enables) TCP=\(s.tcpConnections) 在发视频=\(s.sendingVideo) ACK/s=\(s.acksPerSecond) 最近来包=\(s.lastPacketAgo.map { String(format: "%.1fs前", $0) } ?? "无") 控速停发帧=\(s.flowBlockedFrames)"
        if let r = rtmp?.status(), r.state != .idle {
            text += " RTMP=\(r.state.title) publish=\(r.publishes) 重连=\(r.reconnects)\(r.lastError.map { " 最近错误=\($0)" } ?? "")"
        }
        return text
    }

    private func sleep(_ seconds: Double) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline && !isCancelled {
            Thread.sleep(forTimeInterval: min(0.1, max(0, deadline.timeIntervalSinceNow)))
        }
    }
}

/// 可重放的伪随机数(同 seed 同序列)。
struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func nextDouble() -> Double { Double(next() >> 11) / Double(1 << 53) }
}

// MARK: - 内置场景

public enum BuiltinScenarios {
    public static let all: [Scenario] = [
        Scenario(name: "冒烟: 能收流 10 秒", description: "App 连上后持续收流 10 秒", steps: [
            ScenarioStep("waitFor", condition: "streaming", timeout: 90),
            ScenarioStep("hold", seconds: 10, condition: "streaming"),
        ]),
        Scenario(name: "短断 2 秒: 不应重建会话", description: "2 秒全静默, App 应原会话恢复", steps: [
            ScenarioStep("waitFor", condition: "streaming", timeout: 90),
            ScenarioStep("mark"),
            ScenarioStep("pulse", seconds: 2, fault: .blackhole),
            ScenarioStep("wait", seconds: 2.2),
            ScenarioStep("waitFor", condition: "streaming", timeout: 8),
            ScenarioStep("hold", seconds: 3, condition: "noNewSession"),
        ]),
        Scenario(name: "视频停 8 秒: 补发开预览 → 重建", description: "命令照回、视频停; App 应 3s 补发开预览, 再 3s 重建会话", steps: [
            ScenarioStep("waitFor", condition: "streaming", timeout: 90),
            ScenarioStep("mark"),
            ScenarioStep("pulse", seconds: 8, fault: .videoPaused),
            ScenarioStep("waitFor", condition: "enableAgain", timeout: 6),
            ScenarioStep("waitFor", condition: "newSession", timeout: 6),
            ScenarioStep("waitFor", condition: "streaming", timeout: 20),
        ]),
        Scenario(name: "只认新握手: 视频停 5 秒后须重建", description: "故障结束后旧会话作废, 只有 App 重建会话才恢复", steps: [
            ScenarioStep("set", faults: FaultPatch(requireRehandshake: true)),
            ScenarioStep("waitFor", condition: "streaming", timeout: 90),
            ScenarioStep("mark"),
            ScenarioStep("pulse", seconds: 5, fault: .videoPaused),
            ScenarioStep("waitFor", condition: "newSession", timeout: 15),
            ScenarioStep("waitFor", condition: "streaming", timeout: 20),
            ScenarioStep("set", faults: FaultPatch(requireRehandshake: false)),
        ]),
        Scenario(name: "长断 25 秒: 整场重来", description: "超过会话 20s 看门狗, App 应重新连 TCP 7001 整场重来并恢复", steps: [
            ScenarioStep("waitFor", condition: "streaming", timeout: 90),
            ScenarioStep("mark"),
            ScenarioStep("pulse", seconds: 25, fault: .blackhole),
            ScenarioStep("wait", seconds: 25),
            ScenarioStep("waitFor", condition: "tcpReconnect", timeout: 30),
            ScenarioStep("waitFor", condition: "streaming", timeout: 60),
        ]),
        Scenario(name: "长断 4.5 分钟: 放弃后慢速重试接回", description: "超过整场重来 3 次的总时长, App 放弃后应在 60s 慢速重试时接回", steps: [
            ScenarioStep("waitFor", condition: "streaming", timeout: 90),
            ScenarioStep("mark"),
            ScenarioStep("pulse", seconds: 270, fault: .blackhole),
            ScenarioStep("wait", seconds: 270),
            ScenarioStep("waitFor", condition: "streaming", timeout: 180),
        ]),
        Scenario(name: "相机重启 10 秒", description: "全静默 + 断 TCP + 忘掉会话", steps: [
            ScenarioStep("waitFor", condition: "streaming", timeout: 90),
            ScenarioStep("reboot", seconds: 10),
            ScenarioStep("wait", seconds: 10),
            ScenarioStep("waitFor", condition: "streaming", timeout: 60),
        ]),
        Scenario(name: "关 UDP 端口 5 秒", description: "App 收到端口不可达", steps: [
            ScenarioStep("waitFor", condition: "streaming", timeout: 90),
            ScenarioStep("pulse", seconds: 5, fault: .udpClosed),
            ScenarioStep("wait", seconds: 5),
            ScenarioStep("waitFor", condition: "streaming", timeout: 60),
        ]),
        Scenario(name: "连续转屏 6 次", description: "每 3 秒横竖屏互换, 收流不能断", steps: [
            ScenarioStep("waitFor", condition: "streaming", timeout: 90),
            ScenarioStep("repeat", times: 6, steps: [
                ScenarioStep("rotate"),
                ScenarioStep("hold", seconds: 3, condition: "streaming"),
            ]),
        ]),
        Scenario(name: "劣化网络 30 秒", description: "丢包 3% + 抖动 40ms + 重复 2%", steps: [
            ScenarioStep("waitFor", condition: "streaming", timeout: 90),
            ScenarioStep("set", faults: FaultPatch(lossPercent: 3, duplicatePercent: 2, jitterMs: 40)),
            ScenarioStep("hold", seconds: 30, condition: "clientAlive"),
            ScenarioStep("reset"),
            ScenarioStep("waitFor", condition: "streaming", timeout: 20),
        ]),
        Scenario(name: "序号回绕", description: "视频序号从 0xFFC0 起跳, 几秒内跨过 u16 回绕", steps: [
            ScenarioStep("config", config: ConfigPatch(videoSeqStart: 0xFFC0)),
            ScenarioStep("waitFor", condition: "streaming", timeout: 90),
            ScenarioStep("mark"),
            ScenarioStep("pulse", seconds: 8, fault: .videoPaused),
            ScenarioStep("waitFor", condition: "newSession", timeout: 15),
            // 重建会话可能发生在视频还停着的最后一刻(真机 App 第 7.9 秒重建、视频第 8 秒才恢复), 新会话开预览后
            // 视频才出来; 先等收流恢复再判"持续收流", 否则在重建那一刻就判失败, 测的是时序而不是序号回绕。
            ScenarioStep("waitFor", condition: "streaming", timeout: 15),
            ScenarioStep("hold", seconds: 10, condition: "streaming"),
        ]),
        Scenario(name: "混沌 20 轮", description: "随机故障与时长, 每轮故障结束后 60 秒内必须恢复", steps: [
            ScenarioStep("chaos", rounds: 20, maxOutage: 30),
        ]),
        Scenario(name: "表现矩阵: 两两组合", description: "形态×时长×恢复条件×节奏×ACK 控速×背景, 任意两维的组合都覆盖; 每例故障结束后 120 秒内须恢复", steps: [
            ScenarioStep("matrix", seed: 1),
        ]),
        Scenario(name: "相机换 IP", description: "离网 5 秒后换到 Mac 的另一个地址, 再换回来; 需要 App 用 -TVUIRLDUMLSimHost scan 走正常扫描, Mac 需先加别名地址", steps: [
            ScenarioStep("waitFor", condition: "streaming", timeout: 90),
            ScenarioStep("mark"),
            ScenarioStep("moveIp", seconds: 5),
            ScenarioStep("wait", seconds: 5),
            ScenarioStep("waitFor", condition: "tcpReconnect", timeout: 90),
            ScenarioStep("waitFor", condition: "streaming", timeout: 120),
            ScenarioStep("mark"),
            ScenarioStep("moveIp", seconds: 5),
            ScenarioStep("wait", seconds: 5),
            ScenarioStep("waitFor", condition: "tcpReconnect", timeout: 90),
            ScenarioStep("waitFor", condition: "streaming", timeout: 120),
            ScenarioStep("moveIp", seconds: 1, address: "*"),
        ]),
        Scenario(name: "不再出视频: 放弃后复位接回", description: "相机命令照回但再也不出视频(如进回放) 4 分钟, 复位后 App 应在慢速重试时接回", steps: [
            ScenarioStep("set", faults: FaultPatch(recovery: .never)),
            ScenarioStep("waitFor", condition: "streaming", timeout: 90),
            ScenarioStep("pulse", seconds: 2, fault: .videoPaused),
            ScenarioStep("wait", seconds: 240),
            ScenarioStep("set", faults: FaultPatch(recovery: .auto)),
            ScenarioStep("waitFor", condition: "streaming", timeout: 180),
        ]),
    ]
}
