import CoreGraphics
import Darwin
import Foundation
import Network

/// 假相机引擎: 在 TCP 7001 / UDP 9004 上扮演 DJI 相机的 DUML 预览链路。
///
/// 行为按真机日志与 OpenCine 对齐(握手回包、34 字节窗口包、0x07/0x07 身份、0x09/0xA8 开预览后出视频、
/// 视频分片 16 字节帧头 + 声明长度)。被测的是手机上的真 App, 这里只扮演相机与网络。
/// 线程: 所有状态只在 `queue` 上读写; 公开方法可在任意线程调用。
public final class FakeCamera: @unchecked Sendable {
    public let events = EventLog()

    private let queue = DispatchQueue(label: "osmosim.camera")
    private let encoder = TestPatternEncoder()
    private var config = CameraConfig()
    private var faults = FaultState()
    private var pulseEnds: [PulseFault: Date] = [:]
    private var pulseWork: [PulseFault: DispatchWorkItem] = [:]

    // ── 监听 ──
    private var tcpListener: NWListener?
    private var udpListener: NWListener?
    private var tcpConnections: [NWConnection] = []
    private var udpFlows: [NWConnection] = []
    private var keepaliveTimer: DispatchSourceTimer?
    private var windowTimer: DispatchSourceTimer?
    private var statsTimer: DispatchSourceTimer?
    private var running = false

    // ── 当前会话 ──
    private struct Session {
        let id: UInt16
        let base: UInt16
        let flow: NWConnection
        let endpoint: String
        var registered = false
        var enabled = false
        /// 握手照回但不出视频(stallSessions / requireRehandshake)。
        var stalled = false
        var replySeq: UInt16
        var replyCounter: UInt8 = 0
        var videoSeq: UInt16
        var lastAppCommandSeq: UInt16
        var frameNo: UInt8 = 0
        var needsKeyframe = true
        var ackedVideoSeq: UInt16?
        /// App 还没 ACK 过视频时, 按 ACK 控速用这个当"已确认"起点。
        let ackBase: UInt16
        /// App 订阅了的状态键(00/99), 以及每个键最近推出去的值(没变就不再推, 同真机)。
        var subscribedKeys: Set<String> = []
        var pushedStatus: [String: Data] = [:]
        var statusPushSeq: UInt32 = 0
    }
    private var session: Session?
    private let startedAt = Date()

    // ── 计数 ──
    private var sessions = 0
    private var handshakes = 0
    private var enables = 0
    private var identityRequests = 0
    private var commands = 0
    private var tcpAccepted = 0
    private var framesSent = 0
    private var droppedByLoss = 0
    private var sendErrors = 0
    private var lastPacketAt: Date?
    private var lastPresenceAt: Date?
    private var lastAckAt: Date?
    /// App 最近一次"恢复动作"(补发 / 首发开预览、重建会话、重连 TCP)的时刻。App 只在收不到帧时才做这些,
    /// 所以它们停下来 6 秒以上, 才说明 App 真的在出帧, 而不只是在 ACK 视频包(包到了、帧拼不出来时 ACK 照发)。
    /// 收不到帧时 App 两次恢复动作最多隔约 4 秒(补发 3s、重建再 3s, 实测最大 4.0s), 门槛取 6 秒留余量。
    private var lastRecoveryActionAt: Date?
    // ── 恢复条件 / 预热 / 控速 / 畸形包 ──
    /// needsTcpRejoin: 非 nil 时新会话一律不出视频, 直到 App 重新连 TCP 7001。
    private var tcpGate: Int?
    /// never: 再也不出视频, 直到复位或把恢复条件改掉。
    private var videoDead = false
    /// warmup: 这之前 UDP 不收不发。
    private var udpMutedUntil: Date?
    private var droppedUplink = 0
    private var flowBlockedFrames = 0
    private var flowBlocked = false
    private var garbageSent = 0
    private var garbageByKind: [GarbageKind: Int] = [:]
    /// 延迟 / 抖动排队中的包: 每个定时回调只发队头, 保证不乱序(乱序只由 reorderPercent 单独制造)。
    private var delayed: [(Data, NWConnection)] = []
    private var lastDelayedDeadline = DispatchTime.now()
    private var windowAcks = 0
    private var windowFrames = 0
    private var windowBytes = 0
    private var acksPerSecond = 0
    private var fps = 0
    private var kbps = 0
    private var wasStreaming = false
    private var wasAlive = false
    private var loggedSubscribe = false
    // ── 控制命令(参数 / 云台) ──
    private var control = CameraControl()
    private var controlLog: [ControlRecord] = []
    private var nextControlId = 1
    private var controlCommands = 0
    private static let controlLogCapacity = 300
    /// 叠在视频上的相机状态行。编码队列读、相机队列写, 用锁隔开(状态里有字典和字符串, 不能像 faults 那样裸读)。
    private let overlayLock = NSLock()
    private var overlayStatus: [String] = []
    /// 配置变了之后在相机队列上回调(SimRig 靠它让蓝牙一侧的机型、相机名跟着走)。
    private var configObserver: ((CameraConfig) -> Void)?

    public init() {
        encoder.onFrame = { [weak self] frame in
            self?.queue.async { self?.sendVideo(frame) }
        }
        encoder.overlayLines = { [weak self] in self?.overlayLines() ?? [] }
        encoder.statusLines = { [weak self] in self?.statusOverlay() ?? [] }
        refreshOverlay()
    }

    // MARK: - 公开接口

    public var preview: CGImage? { encoder.latestPreview }

    public func start() {
        queue.async {
            guard !self.running else { return }
            self.running = true
            self.events.add(.net, "启动 \(self.config.name): TCP \(self.config.tcpPort) / UDP \(self.config.udpPort), 本机地址 \(Self.localIPv4().map { "\($0.0) \($0.1)" }.joined(separator: ", "))")
            self.openTcp()
            self.openUdp()
            self.startTimers()
            self.encoder.start(config: self.config)
        }
    }

    public func stop() {
        queue.async {
            guard self.running else { return }
            self.running = false
            self.encoder.stop()
            self.closeTcp(stopListener: true)
            self.closeUdp()
            [self.keepaliveTimer, self.windowTimer, self.statsTimer].forEach { $0?.cancel() }
            self.keepaliveTimer = nil; self.windowTimer = nil; self.statsTimer = nil
            self.session = nil
            self.events.add(.net, "已停止")
        }
    }

    public var currentConfig: CameraConfig { queue.sync { config } }
    public var currentFaults: FaultState { queue.sync { faults } }

    public func update(config newValue: CameraConfig) {
        queue.async { self.applyConfig(newValue) }
    }

    /// 配置每次变化后回调一次(在相机队列上执行, 回调里不要同步等相机队列)。改配置的入口很多
    /// (界面、控制口、场景、矩阵复位、换 IP), 在这里收口, 跟随方不用逐个入口去接。
    public func setConfigObserver(_ handler: ((CameraConfig) -> Void)?) {
        queue.async { self.configObserver = handler }
    }

    /// 横竖屏互换(Pocket 3 转屏时预览在 1280x720 / 720x1280 之间切)。
    public func rotate() {
        queue.async {
            var c = self.config
            swap(&c.width, &c.height)
            self.applyConfig(c)
        }
    }

    private func applyConfig(_ newValue: CameraConfig) {
        let old = config
        guard old != newValue else { return }
        config = newValue
        if old.width != newValue.width || old.height != newValue.height {
            events.add(.video, "分辨率 \(old.width)x\(old.height) → \(newValue.width)x\(newValue.height)(App 会收到新 SPS)")
        }
        if old.fps != newValue.fps || old.bitrateKbps != newValue.bitrateKbps {
            events.add(.video, String(format: "码流 %.0ffps %dkbps", newValue.fps, newValue.bitrateKbps))
        }
        encoder.update(config: newValue)
        if old.bindAddress != newValue.bindAddress {
            events.add(.net, "监听地址 \(old.bindAddress ?? "全部") → \(newValue.bindAddress ?? "全部")")
        }
        if running && (old.tcpPort != newValue.tcpPort || old.udpPort != newValue.udpPort || old.bindAddress != newValue.bindAddress) {
            closeTcp(stopListener: true); closeUdp()
            openTcp(); openUdp()
        }
        if old.model != newValue.model {
            control = CameraControl(model: newValue.model)
            refreshOverlay()
            events.add(.command, "机型 \(old.model.title) → \(newValue.model.title)(相机控制状态按新机型复位)")
            if session?.registered == true { startSelfPushIfNeeded() }
        }
        configObserver?(newValue)
    }

    public func requestKeyframe() {
        encoder.requestKeyframe()
    }

    public func set(faults newValue: FaultState) {
        queue.async { self.applyFaults(newValue, reason: "手动") }
    }

    public func patch(_ patch: FaultPatch) {
        queue.async {
            var f = self.faults
            patch.apply(to: &f)
            self.applyFaults(f, reason: "控制口")
        }
    }

    public func resetFaults() {
        queue.async {
            self.pulseWork.values.forEach { $0.cancel() }
            self.pulseWork.removeAll(); self.pulseEnds.removeAll()
            self.applyFaults(FaultState(), reason: "复位")
            self.clearRecoveryGates()
        }
    }

    /// 开关型故障持续 seconds 秒后自动恢复。
    public func pulse(_ fault: PulseFault, seconds: Double) {
        queue.async {
            var f = self.faults
            fault.set(true, in: &f)
            self.applyFaults(f, reason: String(format: "%@ %.1fs", fault.title, seconds))
            self.pulseWork[fault]?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                var f = self.faults
                fault.set(false, in: &f)
                self.pulseEnds[fault] = nil
                self.pulseWork[fault] = nil
                self.applyFaults(f, reason: "\(fault.title) 到时恢复")
            }
            self.pulseWork[fault] = work
            self.pulseEnds[fault] = Date().addingTimeInterval(seconds)
            self.queue.asyncAfter(deadline: .now() + seconds, execute: work)
        }
    }

    /// 数值型故障(丢包、抖动等)持续 seconds 秒后用 revert 改回。
    public func pulse(patch: FaultPatch, revert: FaultPatch, seconds: Double) {
        queue.async {
            var f = self.faults
            patch.apply(to: &f)
            self.applyFaults(f, reason: String(format: "定时 %.1fs", seconds))
            self.queue.asyncAfter(deadline: .now() + seconds) {
                var f = self.faults
                revert.apply(to: &f)
                self.applyFaults(f, reason: "定时到点恢复")
            }
        }
    }

    /// 相机重启: 全静默 + 断 TCP + 忘掉会话, seconds 后恢复。App 只能重新握手才能接上。
    public func reboot(seconds: Double) {
        queue.async {
            self.events.add(.fault, String(format: "模拟相机重启 %.1fs(忘掉当前会话)", seconds))
            self.session = nil
            self.queue.async {
                self.pulse(.blackhole, seconds: seconds)
                self.pulse(.tcpClosed, seconds: seconds)
            }
        }
    }

    /// 显式结束一次故障: 按当前的恢复条件 / 预热设置处理。全静默、视频停结束时会自动调用;
    /// 关 TCP、丢包、畸形包这类故障结束时由场景调用, 让"怎样才能恢复"这一维对所有故障形态都生效。
    public func endOutage(reason: String = "故障结束") {
        queue.async { self.finishOutage(reason) }
    }

    /// 相机换 IP: 先离网 outage 秒(全静默 + 断 TCP + 忘掉会话), 再只在新地址上监听, 旧地址上的连接随即被拒。
    /// address 为 nil 表示回到"所有地址"。
    public func moveAddress(to address: String?, outage: Double) {
        queue.async {
            let from = self.config.bindAddress ?? "全部地址"
            self.events.add(.fault, String(format: "模拟相机换 IP: %@ → %@, 先离网 %.1fs", from, address ?? "全部地址", outage))
            self.session = nil
            self.queue.async {
                self.pulse(.blackhole, seconds: outage)
                self.pulse(.tcpClosed, seconds: outage)
            }
            self.queue.asyncAfter(deadline: .now() + max(0, outage - 0.2)) {
                var c = self.config
                c.bindAddress = address
                self.applyConfig(c)
            }
        }
    }

    /// App 当前连的是本机哪个地址(最近一条 TCP 7001 的本端地址)。
    public func servingAddress() -> String? {
        queue.sync {
            for conn in tcpConnections.reversed() {
                if case let .hostPort(host, _)? = conn.currentPath?.localEndpoint {
                    var h = "\(host)"
                    if let pct = h.firstIndex(of: "%") { h = String(h[..<pct]) }
                    return h
                }
            }
            return config.bindAddress
        }
    }

    /// 与 App 当前所连地址同一块网卡上的另一个 IPv4 地址; 没有别名地址时返回 nil。
    public func alternateAddress() -> String? {
        let all = Self.localIPv4()
        guard let current = servingAddress() ?? all.first(where: { $0.0.hasPrefix("en") })?.1,
              let iface = all.first(where: { $0.1 == current })?.0 else { return nil }
        return all.first(where: { $0.0 == iface && $0.1 != current })?.1
    }

    public func snapshot() -> SimSnapshot {
        queue.sync { makeSnapshot() }
    }

    /// 相机控制状态与收到的控制命令(id > since 的; 合并过的记录 id 不变, 想看最新的合并计数就传 0)。
    public func controlReport(since: Int = 0) -> ControlReport {
        queue.sync {
            ControlReport(model: config.model, state: control.state, summary: control.state.summaryLines,
                          commandsReceived: controlCommands, commands: controlLog.filter { $0.id > since })
        }
    }

    /// 相机参数与云台回到当前机型的默认值(Pro 关、自动曝光、自动白平衡、1×、跟随、朝前)。
    public func resetControl() {
        queue.async {
            self.control = CameraControl(model: self.config.model)
            self.refreshOverlay()
            self.events.add(.command, "相机控制状态复位(\(self.config.model.title) 默认值)")
            self.pushStatus()
        }
    }

    /// 在相机上直接调 EV / 白平衡 / 变焦(不经 App), 订阅了的状态随之推给 App。
    public func adjustOnCamera(_ a: CameraAdjustment) {
        queue.async {
            guard let text = self.control.adjustOnCamera(a) else { return }
            self.refreshOverlay()
            self.events.add(.command, "在相机上调整: \(text)")
            self.pushStatus()
        }
    }

    // MARK: - 故障生效

    private func applyFaults(_ newValue: FaultState, reason: String) {
        let old = faults
        guard old != newValue else { return }
        faults = newValue
        events.add(.fault, "\(reason): \(Self.describe(newValue))")
        if old.tcpClosed != newValue.tcpClosed {
            if newValue.tcpClosed { closeTcp(stopListener: false) }
        }
        if old.udpClosed != newValue.udpClosed {
            if newValue.udpClosed { closeUdp() } else if running { openUdp() }
        }
        let outageEnded = (old.blackhole && !newValue.blackhole) || (old.videoPaused && !newValue.videoPaused)
        if outageEnded { finishOutage("故障结束") }
        if old.recovery == .never, newValue.recovery != .never, videoDead {
            videoDead = false
            session?.needsKeyframe = true
            events.add(.session, "恢复条件已改: 相机重新出视频")
        }
        if old.blackhole != newValue.blackhole || old.videoPaused != newValue.videoPaused {
            session?.needsKeyframe = true
        }
    }

    static func describe(_ f: FaultState) -> String {
        var parts: [String] = []
        if f.blackhole { parts.append("全静默") }
        if f.videoPaused { parts.append("视频停") }
        if f.windowPaused { parts.append("窗口包停") }
        if f.ignoreHandshake { parts.append("不回握手") }
        if f.identity != .normal { parts.append("身份=\(f.identity.rawValue)") }
        if f.ignoreEnables > 0 { parts.append("忽略开预览×\(f.ignoreEnables)") }
        if f.stallSessions > 0 { parts.append("新会话不出流×\(f.stallSessions)") }
        if f.requireRehandshake { parts.append("故障后须重握手") }
        if f.replyDelayMs > 0 { parts.append("回包延迟\(f.replyDelayMs)ms") }
        if f.tcpClosed { parts.append("TCP 关") }
        if f.udpClosed { parts.append("UDP 关") }
        if f.lossPercent > 0 { parts.append(String(format: "丢包%.0f%%", f.lossPercent)) }
        if f.duplicatePercent > 0 { parts.append(String(format: "重复%.0f%%", f.duplicatePercent)) }
        if f.reorderPercent > 0 { parts.append(String(format: "乱序%.0f%%", f.reorderPercent)) }
        if f.delayMs > 0 || f.jitterMs > 0 { parts.append("延迟\(f.delayMs)±\(f.jitterMs)ms") }
        if f.corruptPercent > 0 { parts.append(String(format: "坏帧%.0f%%", f.corruptPercent)) }
        if f.dropParameterSets { parts.append("去 SPS/PPS") }
        if f.recovery != .auto { parts.append("故障后\(f.recovery.title)") }
        if f.warmupSeconds > 0 { parts.append(String(format: "UDP 晚 %.0fs 就绪", f.warmupSeconds)) }
        if f.ackWindowPackets > 0 { parts.append("按 ACK 控速 \(f.ackWindowPackets) 包") }
        if f.uplinkLossPercent > 0 { parts.append(String(format: "上行丢包%.0f%%", f.uplinkLossPercent)) }
        if f.garbagePercent > 0 { parts.append(String(format: "畸形包%.0f%%", f.garbagePercent)) }
        if f.controlReplyDelayMs > 0 { parts.append("控制回包延迟\(f.controlReplyDelayMs)ms") }
        if f.controlDropReplies > 0 { parts.append("丢控制回包×\(f.controlDropReplies)") }
        if f.controlErrorCode != 0 { parts.append(String(format: "控制回错误码 %02X", f.controlErrorCode & 0xFF)) }
        if f.controlStuck { parts.append("相机模块卡住") }
        return parts.isEmpty ? "无故障" : parts.joined(separator: " · ")
    }

    private func finishOutage(_ reason: String) {
        guard faults.warmupSeconds > 0 else {
            applyRecovery()
            return
        }
        let warmup = faults.warmupSeconds
        let until = Date().addingTimeInterval(warmup)
        udpMutedUntil = until
        events.add(.fault, String(format: "%@: UDP 还要 %.0fs 才就绪(TCP 照常)", reason, warmup))
        queue.asyncAfter(deadline: .now() + warmup) { [weak self] in
            // 预热期间又结束了一次故障会把期限推后, 只认最后那一次
            guard let self, self.udpMutedUntil == until else { return }
            self.udpMutedUntil = nil
            self.events.add(.fault, "UDP 就绪")
            self.applyRecovery()
        }
    }

    private func applyRecovery() {
        var mode = faults.recovery
        if mode == .auto && faults.requireRehandshake { mode = .needsRehandshake }
        switch mode {
        case .auto:
            return
        case .needsEnable:
            guard session?.enabled == true else { return }
            session?.enabled = false
            events.add(.session, "故障结束: 停在未开预览, 等 App 补发 09/A8")
        case .needsRehandshake:
            guard session != nil else { return }
            session?.stalled = true
            events.add(.session, "故障结束: 当前会话作废, 等 App 重新握手")
        case .needsTcpRejoin:
            session?.stalled = true
            tcpGate = tcpAccepted
            events.add(.session, "故障结束: 所有 UDP 会话都不出视频, 等 App 重连 TCP 7001")
        case .never:
            videoDead = true
            events.add(.session, "故障结束: 命令照回但不再出视频, 等手动复位")
        }
    }

    private func clearRecoveryGates() {
        tcpGate = nil
        videoDead = false
        udpMutedUntil = nil
        flowBlocked = false
    }

    private var udpMuted: Bool {
        guard let until = udpMutedUntil else { return false }
        return Date() < until
    }

    private func overlayLines() -> [String] {
        // 在编码队列上调用; 读 faults 只做展示, 不加锁的竞态可接受
        let text = Self.describe(faults)
        return text == "无故障" ? [] : [text]
    }

    /// 在编码队列上调用。
    private func statusOverlay() -> [String] {
        overlayLock.lock(); defer { overlayLock.unlock() }
        return overlayStatus
    }

    /// 相机状态或控制记录变了就重算叠字: 三行状态 + 最近一条控制命令, 手机上看画面就知道命令生效没有。
    private func refreshOverlay() {
        var lines = control.state.summaryLines
        if let last = controlLog.last {
            lines.append("最近 \(last.command) \(last.meaning) → \(last.reply)")
        }
        overlayLock.lock(); overlayStatus = lines; overlayLock.unlock()
    }

    // MARK: - TCP 7001

    private func openTcp() {
        guard tcpListener == nil else { return }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let port = NWEndpoint.Port(rawValue: config.tcpPort), let listener = makeListener(params, port: port) else {
            events.add(.error, "TCP \(config.tcpPort) 监听失败\(config.bindAddress.map { "(地址 \($0))" } ?? "")")
            return
        }
        listener.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state { self?.events.add(.error, "TCP 监听出错: \(error)") }
        }
        listener.newConnectionHandler = { [weak self] conn in self?.acceptTcp(conn) }
        listener.start(queue: queue)
        tcpListener = listener
    }

    /// 设了 bindAddress 就只在该地址上监听(模拟相机换 IP), 否则监听所有地址。
    private func makeListener(_ params: NWParameters, port: NWEndpoint.Port) -> NWListener? {
        guard let address = config.bindAddress, !address.isEmpty else {
            return try? NWListener(using: params, on: port)
        }
        params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(address), port: port)
        return try? NWListener(using: params)
    }

    private func acceptTcp(_ conn: NWConnection) {
        if faults.tcpClosed || faults.blackhole {
            conn.cancel()
            return
        }
        tcpAccepted += 1
        lastRecoveryActionAt = Date()
        tcpConnections.append(conn)
        events.add(.net, "TCP 7001 连入 \(Self.describe(conn.endpoint))(第 \(tcpAccepted) 条)")
        if tcpGate != nil {
            tcpGate = nil
            events.add(.session, "App 重连了 TCP 7001: 解除封锁, 之后的新会话照常出视频")
        }
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn else { return }
            switch state {
            case .failed, .cancelled:
                self.tcpConnections.removeAll { $0 === conn }
            default: break
            }
        }
        conn.start(queue: queue)
        receiveTcp(conn)
    }

    private func receiveTcp(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self, weak conn] data, _, isComplete, error in
            guard let self, let conn else { return }
            if let data, !data.isEmpty, !self.faults.blackhole {
                for frame in DumlFrame.scan(data, from: 0) {
                    if frame.cmdSet == 0x07 && frame.cmdId == 0x45 {
                        self.events.add(.command, "TCP 配对帧 07/45(\(frame.payload.count) 字节)")
                    } else {
                        self.events.add(.command, "TCP 收到 \(frame.command)")
                    }
                }
            }
            if isComplete || error != nil {
                self.events.add(.net, "TCP 7001 \(Self.describe(conn.endpoint)) 已断开")
                conn.cancel()
                return
            }
            self.receiveTcp(conn)
        }
    }

    private func closeTcp(stopListener: Bool) {
        if !tcpConnections.isEmpty { events.add(.net, "关闭 \(tcpConnections.count) 条 TCP 7001 连接") }
        tcpConnections.forEach { $0.cancel() }
        tcpConnections.removeAll()
        if stopListener {
            tcpListener?.cancel()
            tcpListener = nil
        }
    }

    // MARK: - UDP 9004

    private func openUdp() {
        guard udpListener == nil else { return }
        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true
        guard let port = NWEndpoint.Port(rawValue: config.udpPort), let listener = makeListener(params, port: port) else {
            events.add(.error, "UDP \(config.udpPort) 监听失败\(config.bindAddress.map { "(地址 \($0))" } ?? "")")
            return
        }
        listener.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state { self?.events.add(.error, "UDP 监听出错: \(error)") }
        }
        listener.newConnectionHandler = { [weak self] flow in self?.acceptUdp(flow) }
        listener.start(queue: queue)
        udpListener = listener
    }

    private func acceptUdp(_ flow: NWConnection) {
        if faults.udpClosed {
            flow.cancel()
            return
        }
        udpFlows.append(flow)
        flow.stateUpdateHandler = { [weak self, weak flow] state in
            guard let self, let flow else { return }
            switch state {
            case .failed, .cancelled: self.udpFlows.removeAll { $0 === flow }
            default: break
            }
        }
        flow.start(queue: queue)
        receiveUdp(flow)
    }

    private func receiveUdp(_ flow: NWConnection) {
        flow.receiveMessage { [weak self, weak flow] data, _, _, error in
            guard let self, let flow else { return }
            if let data, !data.isEmpty { self.handleDatagram(data, from: flow) }
            if error != nil { return }
            self.receiveUdp(flow)
        }
    }

    private func closeUdp() {
        if udpListener != nil { events.add(.net, "关闭 UDP \(config.udpPort)(对方会收到端口不可达)") }
        udpFlows.forEach { $0.cancel() }
        udpFlows.removeAll()
        udpListener?.cancel()
        udpListener = nil
        session = nil
    }

    // MARK: - 收包

    private func handleDatagram(_ data: Data, from flow: NWConnection) {
        if faults.uplinkLossPercent > 0, Double.random(in: 0..<100) < faults.uplinkLossPercent {
            droppedUplink += 1
            return
        }
        lastPacketAt = Date()
        if faults.blackhole || udpMuted { return }
        guard let p = Transport.parse(data) else { return }
        switch p.type {
        case PacketType.handshake.rawValue:
            handleHandshake(p, from: flow)
        case PacketType.command.rawValue:
            guard var s = session, s.id == p.session, s.flow === flow else { return }
            commands += 1
            if Self.isForward(p.seq, s.lastAppCommandSeq) { s.lastAppCommandSeq = p.seq }
            session = s
            for frame in DumlFrame.scan(data, from: 20) { handleCommand(frame) }
        case PacketType.ack.rawValue:
            guard var s = session, s.id == p.session, s.flow === flow, data.count >= 10 else { return }
            windowAcks += 1
            lastAckAt = Date()
            s.ackedVideoSeq = data.u16LE(8)
            session = s
        default:
            break
        }
    }

    private func handleHandshake(_ p: Transport.Parsed, from flow: NWConnection) {
        handshakes += 1
        if faults.ignoreHandshake { return }
        let base = p.data.count >= 10 ? p.data.u16LE(8) : 0
        if session == nil || session!.id != p.session || session!.flow !== flow {
            startSession(id: p.session, base: base, flow: flow)
        }
        guard let s = session else { return }
        // 15 字节握手回包(内容 App 不看), 紧跟初始窗口: 三组游标都 = 基序号
        rawSend(Transport.packet(type: .handshake, session: s.id, seq: 0, payload: Data(count: 7)), flow: s.flow)
        sendWindow()
    }

    private func startSession(id: UInt16, base: UInt16, flow: NWConnection) {
        let replaced = session
        sessions += 1
        lastRecoveryActionAt = Date()
        let videoStart = config.videoSeqStart ?? base
        var s = Session(id: id, base: base, flow: flow, endpoint: Self.describe(flow.endpoint),
                        replySeq: base, videoSeq: videoStart, lastAppCommandSeq: base, ackBase: videoStart)
        if tcpGate != nil {
            s.stalled = true
            events.add(.fault, "本会话不出视频: App 还没重连 TCP 7001")
        } else if faults.stallSessions > 0 {
            faults.stallSessions -= 1
            s.stalled = true
            events.add(.fault, "本会话握手照回但不出视频(还剩 \(faults.stallSessions) 个)")
        }
        session = s
        let detail = String(format: "会话 0x%04x 基序号 0x%04x 来自 %@", id, base, s.endpoint)
        events.add(.session, replaced == nil ? "新会话 #\(sessions): \(detail)" : "App 重建会话 #\(sessions): \(detail)")
        for other in udpFlows where other !== flow { other.cancel() }
        if faults.controlStuck {
            // 真机两次卡住都是重开会话后恢复(Pocket 4 靠 App 的相机模块心跳自动重建, Pocket 3 手动重开)
            faults.controlStuck = false
            events.add(.fault, "新会话: 相机模块恢复处理命令")
        }
    }

    /// Pocket 4 / Action 5 Pro 注册后不等 09/A8 就推预览(只控制链路上也停不掉); Pocket 3 不发开预览就没有视频。
    private func startSelfPushIfNeeded() {
        guard config.model.pushesPreviewWithoutEnable, var s = session, s.registered, !s.enabled else { return }
        s.enabled = true
        s.needsKeyframe = true
        session = s
        encoder.requestKeyframe()
        events.add(.session, "\(config.model.title) 注册后不等 09/A8 自己推预览")
    }

    private func markRegistered() {
        guard session?.registered == false else { return }
        session?.registered = true
        startSelfPushIfNeeded()
    }

    private func handleCommand(_ frame: DumlFrame) {
        guard session != nil else { return }
        if CameraControl.handles(frame) {
            handleControl(frame)
            return
        }
        switch (frame.cmdSet, frame.cmdId) {
        case (0x07, 0x07):
            identityRequests += 1
            switch faults.identity {
            case .normal:
                reply(to: frame, payload: config.identityPayload)
                events.add(.command, "身份校验 07/07 → \(config.name)")
            case .mismatch:
                var c = config
                c.name = "OsmoPocket3-OTHER"
                reply(to: frame, payload: c.identityPayload)
                events.add(.fault, "身份校验 07/07 → 冒充 \(c.name)")
            case .noReply:
                events.add(.fault, "身份校验 07/07 → 不回")
            }
        case (0x00, 0x81):
            events.add(.command, "App 注册 00/81")
            markRegistered()
        case (0x00, 0x88):
            markRegistered()
            lastPresenceAt = Date()
            reply(to: frame, payload: Data([0x18, 0x00, 0x00, 0x00]))
        case (0x00, 0x99):
            if !loggedSubscribe {
                loggedSubscribe = true
                events.add(.command, "App 订阅状态键 00/99")
            }
            // 真机注册后把订阅的键全推一遍: 记下键名, 模拟了的立刻推当前值
            if let key = Self.subscribedKey(frame.payload), var s = session {
                s.subscribedKeys.insert(key)
                session = s
                pushStatus()
            }
        case (0x03, 0xDA):
            break
        case (0x02, 0x09):
            reply(to: frame, payload: Data([0x00]))
        case (0x09, 0xA8):
            enables += 1
            lastRecoveryActionAt = Date()
            if faults.ignoreEnables > 0 {
                faults.ignoreEnables -= 1
                events.add(.fault, "忽略开预览 09/A8(还剩 \(faults.ignoreEnables) 次)")
                return
            }
            reply(to: frame, payload: Data([0xE0]))
            let wasEnabled = session?.enabled ?? false
            session?.enabled = true
            session?.needsKeyframe = true
            encoder.requestKeyframe()
            events.add(.command, wasEnabled ? "App 补发开预览 09/A8(第 \(enables) 次)" : "App 开预览 09/A8 → 开始出视频")
        default:
            events.add(.command, "未处理命令 \(frame.command) → 0x\(String(format: "%02x", frame.receiver))")
        }
    }

    /// 参数 / 云台命令: 交给 CameraControl 决定执行与否、回什么, 再记下来给界面和控制口看。
    private func handleControl(_ frame: DumlFrame) {
        controlCommands += 1
        let result = control.process(frame, faults: &faults)
        recordControl(frame, result)
        refreshOverlay()
        if let payload = result.reply { reply(to: frame, payload: payload, extraDelayMs: result.delayMs) }
        pushStatus()
    }

    /// 订阅请求 00/99 里的键名: 02 02 00 00 | u32 订阅号 | 00×3 | u16 总长 | u16 键名长 | 键名 | 00×4。
    static func subscribedKey(_ payload: Data) -> String? {
        let p = [UInt8](payload)
        guard p.count >= 16, p[0] == 0x02, p[1] == 0x02 else { return nil }
        let length = Int(p[13]) | Int(p[14]) << 8
        guard length > 0, length < 80, 15 + length <= p.count else { return nil }
        return String(bytes: p[15..<(15 + length)], encoding: .utf8)
    }

    /// 订阅了、模拟了、值和上次推的不一样的状态键, 各推一条(App 订阅时、控制命令改了参数、在相机上调了之后)。
    /// 走 0x01 数据包: 26 字节前缀 + u16 帧长 + DUML 帧(相机 0x28 → App, 00/99 请求帧), 与 App 的解析一致。
    private func pushStatus() {
        guard var s = session, s.registered else { return }
        var pushed: [String] = []
        for key in ControlState.simulatedStatusKeys where s.subscribedKeys.contains(key) {
            guard let value = control.state.statusValue(for: key), s.pushedStatus[key] != value else { continue }
            s.pushedStatus[key] = value
            s.statusPushSeq &+= 1
            var payload = Data([0x02, 0x06, 0x00, 0x00])
            payload.appendU32LE(s.statusPushSeq)
            payload.append(contentsOf: [0x00, 0x00, 0x00])
            let name = Data(key.utf8)
            payload.appendU16LE(UInt16(2 + name.count + 6 + 2 + value.count))
            payload.appendU16LE(UInt16(name.count))
            payload.append(name)
            payload.append(Data(count: 6))
            payload.appendU16LE(UInt16(value.count))
            payload.append(value)
            let frame = DumlFrame(sender: DUMLAddress.dm368Id1, receiver: DUMLAddress.app, seq: UInt16(truncatingIfNeeded: s.statusPushSeq),
                                  flags: 0x40, cmdSet: 0x00, cmdId: 0x99, payload: payload).encode()
            var body = Data(count: 26)
            body.appendU16LE(UInt16(frame.count))
            body.append(frame)
            send(Transport.packet(type: .telemetry, session: s.id, seq: 0x0100, payload: body), flow: s.flow)
            pushed.append(key)
        }
        session = s
        if !pushed.isEmpty {
            events.add(.command, "推送状态 \(pushed.joined(separator: ", ")): \(control.state.evText) · WB \(control.state.whiteBalanceText) · 变焦 \(control.state.zoomText)")
        }
    }

    /// 连续相同的命令(App 心跳查询)和摇杆 25 Hz 连发合并成一条, 免得刷掉别的记录; 只有新起一条时才写事件。
    private func recordControl(_ frame: DumlFrame, _ r: ControlResult) {
        let receiver = String(format: "0x%02x", frame.receiver)
        let payload = frame.payload.hex
        let isStick = frame.cmdSet == 0x04 && frame.cmdId == 0x01
        if var last = controlLog.last, last.receiver == receiver, last.command == frame.command,
           isStick || (last.payload == payload && last.reply == r.replyText) {
            last.time = Date()
            last.count += 1
            last.payload = payload
            last.meaning = r.meaning
            last.reply = r.replyText
            last.note = r.note
            controlLog[controlLog.count - 1] = last
            return
        }
        controlLog.append(ControlRecord(id: nextControlId, time: Date(), receiver: receiver, command: frame.command,
                                        payload: payload, meaning: r.meaning, reply: r.replyText, note: r.note, count: 1))
        nextControlId += 1
        if controlLog.count > Self.controlLogCapacity { controlLog.removeFirst(controlLog.count - Self.controlLogCapacity) }
        let injected = r.replyText.hasPrefix("丢弃") || r.replyText.contains("卡住") || r.note?.contains("注入错误码") == true
        events.add(injected ? .fault : .command,
                   "控制 \(frame.command) → \(receiver) \(payload): \(r.meaning) → \(r.replyText)\(r.note.map { "(\($0))" } ?? "")")
    }

    /// 回包 DUML 帧: 收发方对调、序号照抄、标志 0x80。
    static func replyFrame(to frame: DumlFrame, payload: Data) -> DumlFrame {
        DumlFrame(sender: frame.receiver, receiver: frame.sender, seq: frame.seq, flags: 0x80,
                  cmdSet: frame.cmdSet, cmdId: frame.cmdId, payload: payload)
    }

    private func reply(to frame: DumlFrame, payload: Data, extraDelayMs: Int = 0) {
        let delay = faults.replyDelayMs + max(0, extraDelayMs)
        let sessionId = session?.id
        let send = { [weak self] in
            guard let self, var s = self.session, s.id == sessionId else { return }
            let out = Self.replyFrame(to: frame, payload: payload)
            s.replySeq &+= 8
            s.replyCounter &+= 1
            var body = Data(capacity: 12 + 13 + payload.count)
            body.appendU16LE(s.replySeq &- 8)
            body.appendU16LE(s.replySeq)
            body.append(contentsOf: [0, 0, 0, 0, s.replyCounter, 0x01, 0, 0])
            body.append(out.encode())
            self.session = s
            self.send(Transport.packet(type: .reply, session: s.id, seq: s.replySeq, payload: body), flow: s.flow)
        }
        if delay > 0 {
            queue.asyncAfter(deadline: .now() + .milliseconds(delay), execute: send)
        } else {
            send()
        }
    }

    // MARK: - 发包

    /// 34 字节窗口包: 三组 [游标 游标 00000000] + 0000, 传输序号 0。
    /// App 用第一个窗口的第 1 组算命令起始序号(+8), 之后读第 2 组、第 3 组做 ACK 回显。
    private func sendWindow() {
        guard let s = session, !faults.windowPaused else { return }
        var body = Data(capacity: 26)
        for cursor in [s.lastAppCommandSeq, s.replySeq, s.lastAppCommandSeq] {
            body.appendU16LE(cursor)
            body.appendU16LE(cursor)
            body.appendU32LE(0)
        }
        body.appendU16LE(0)
        send(Transport.packet(type: .telemetry, session: s.id, seq: 0, payload: body), flow: s.flow)
    }

    private func sendVideo(_ frame: TestPatternEncoder.Frame) {
        guard var s = session, s.enabled, !s.stalled, !videoDead, !udpMuted,
              !faults.videoPaused, !faults.blackhole, !faults.udpClosed else { return }
        if faults.ackWindowPackets > 0 {
            // 有符号距离: App 的 ACK 回显的是它最后收到的视频序号, 被畸形包带回旧序号时距离会很大
            let distance = max(0, Int(Int16(bitPattern: s.videoSeq &- (s.ackedVideoSeq ?? s.ackBase))))
            let inFlight = distance / 8
            if inFlight > faults.ackWindowPackets {
                flowBlockedFrames += 1
                if !flowBlocked {
                    flowBlocked = true
                    events.add(.video, "未确认 \(inFlight) 包超过控速窗口 \(faults.ackWindowPackets), 停发等 ACK")
                }
                s.needsKeyframe = true
                session = s
                return
            }
            if flowBlocked {
                flowBlocked = false
                events.add(.video, "ACK 追上, 恢复发视频")
            }
        }
        if s.needsKeyframe && !frame.isKeyframe {
            encoder.requestKeyframe()
            return
        }
        s.needsKeyframe = false
        var au = frame.annexB
        if faults.dropParameterSets { au = Self.removeParameterSets(au) }
        if faults.corruptPercent > 0, Double.random(in: 0..<100) < faults.corruptPercent, au.count > 64 {
            for _ in 0..<max(1, au.count / 200) {
                let i = Int.random(in: 48..<au.count)
                au[au.startIndex + i] ^= UInt8.random(in: 1...255)
            }
        }
        // 16 字节 DJI 帧头: 00 00 01 FF | u32 载荷长度 | 8 字节元数据(真机为 90 11 xx 00 + 毫秒时间戳)
        var body = Data(capacity: 16 + au.count)
        body.append(contentsOf: [0x00, 0x00, 0x01, 0xFF])
        body.appendU32LE(UInt32(au.count))
        body.append(contentsOf: [0x90, 0x11, UInt8.random(in: 0...255), 0x00])
        body.appendU32LE(UInt32(truncatingIfNeeded: Int(Date().timeIntervalSince(startedAt) * 1000)))
        body.append(au)

        let chunk = max(200, config.fragmentPayload)
        var position = 0
        var offset = 0
        while offset < body.count {
            let end = min(body.count, offset + chunk)
            var payload = Data(capacity: 12 + end - offset)
            // 12 字节分片头: [8..15] 未解析填 0, [16] 帧号, [17] bit7 = 位置低位, [18] 位置 >> 1, [19] 0
            payload.append(Data(count: 8))
            payload.append(s.frameNo)
            payload.append(UInt8((position & 1) << 7))
            payload.append(UInt8(truncatingIfNeeded: position >> 1))
            payload.append(0)
            payload.append(body[(body.startIndex + offset)..<(body.startIndex + end)])
            send(Transport.packet(type: .video, session: s.id, seq: s.videoSeq, payload: payload), flow: s.flow)
            s.videoSeq &+= 8
            position += 1
            offset = end
        }
        s.frameNo &+= 1
        session = s
        if faults.garbagePercent > 0, Double.random(in: 0..<100) < faults.garbagePercent {
            let kind = GarbageKind.allCases.randomElement()!
            garbageSent += 1
            garbageByKind[kind, default: 0] += 1
            if garbageByKind[kind] == 1 { events.add(.fault, "首次夹带畸形包: \(kind.rawValue)") }
            send(Self.garbagePacket(kind, session: s.id, videoSeq: s.videoSeq, frameNo: s.frameNo), flow: s.flow)
        }
        framesSent += 1
        windowFrames += 1
        windowBytes += body.count
    }

    /// 经网络劣化发出: 丢包 / 重复 / 乱序 / 延迟抖动。
    /// 抖动按排队建模: 每个包的送达时刻不早于前一个包, 只造成扎堆和延迟, 不改变顺序。
    /// 早先给每个包独立随机延迟, 等于把一帧的分片全部打乱, 比真实 Wi-Fi 严重得多(矩阵 #11 因此误报)。
    private func send(_ data: Data, flow: NWConnection) {
        if faults.blackhole || faults.udpClosed || udpMuted { return }
        if faults.lossPercent > 0, Double.random(in: 0..<100) < faults.lossPercent {
            droppedByLoss += 1
            return
        }
        var delay = faults.delayMs
        if faults.jitterMs > 0 { delay += Int.random(in: 0...faults.jitterMs) }
        let copies = faults.duplicatePercent > 0 && Double.random(in: 0..<100) < faults.duplicatePercent ? 2 : 1
        if faults.reorderPercent > 0, Double.random(in: 0..<100) < faults.reorderPercent {
            // 只有这一个包晚到, 落在后面几个包之后
            queue.asyncAfter(deadline: .now() + .milliseconds(delay + Int.random(in: 5...40))) { [weak self] in
                guard let self, !self.faults.blackhole, !self.faults.udpClosed, !self.udpMuted else { return }
                for _ in 0..<copies { self.rawSend(data, flow: flow) }
            }
            return
        }
        for _ in 0..<copies {
            if delay <= 0 && delayed.isEmpty {
                rawSend(data, flow: flow)
                continue
            }
            let deadline = max(DispatchTime.now() + .milliseconds(max(0, delay)), lastDelayedDeadline)
            lastDelayedDeadline = deadline
            delayed.append((data, flow))
            queue.asyncAfter(deadline: deadline) { [weak self] in
                guard let self, !self.delayed.isEmpty else { return }
                let (head, headFlow) = self.delayed.removeFirst()
                guard !self.faults.blackhole, !self.faults.udpClosed, !self.udpMuted else { return }
                self.rawSend(head, flow: headFlow)
            }
        }
    }

    private func rawSend(_ data: Data, flow: NWConnection) {
        flow.send(content: data, completion: .contentProcessed { [weak self] error in
            guard error != nil, let self else { return }
            self.sendErrors += 1
            if self.sendErrors == 1 || self.sendErrors % 100 == 0 {
                self.events.add(.error, "UDP 发送失败 \(error!)(累计 \(self.sendErrors))")
            }
        })
    }

    // MARK: - 计时器

    private func startTimers() {
        let window = DispatchSource.makeTimerSource(queue: queue)
        window.schedule(deadline: .now(), repeating: 1.0 / max(1, config.windowRateHz))
        window.setEventHandler { [weak self] in
            guard let self, !self.faults.blackhole, self.session != nil else { return }
            self.sendWindow()
        }
        window.resume()
        windowTimer = window

        // TCP 7001 上每秒 1 字节保活(App 读掉即可)
        let keepalive = DispatchSource.makeTimerSource(queue: queue)
        keepalive.schedule(deadline: .now() + 1, repeating: 1)
        keepalive.setEventHandler { [weak self] in
            guard let self, !self.faults.blackhole, !self.faults.tcpClosed else { return }
            for conn in self.tcpConnections { conn.send(content: Data([0x00]), completion: .idempotent) }
        }
        keepalive.resume()
        keepaliveTimer = keepalive

        let stats = DispatchSource.makeTimerSource(queue: queue)
        stats.schedule(deadline: .now() + 1, repeating: 1)
        stats.setEventHandler { [weak self] in self?.statsTick() }
        stats.resume()
        statsTimer = stats
    }

    private func statsTick() {
        fps = windowFrames
        kbps = windowBytes * 8 / 1000
        acksPerSecond = windowAcks
        windowFrames = 0; windowBytes = 0; windowAcks = 0
        let snap = makeSnapshot()
        if snap.clientAlive != wasAlive {
            wasAlive = snap.clientAlive
            events.add(.session, snap.clientAlive ? "App 有包到达" : "App 1.5s 没有包到达")
        }
        if snap.streaming != wasStreaming {
            wasStreaming = snap.streaming
            events.add(.video, snap.streaming ? "App 收流中(视频在发、ACK 在跟、6 秒内没有恢复动作)" : "App 收流中断")
        }
    }

    private func makeSnapshot() -> SimSnapshot {
        var snap = SimSnapshot()
        let now = Date()
        snap.listening = udpListener != nil || tcpListener != nil
        snap.localAddresses = Self.localIPv4().map { "\($0.1) (\($0.0))" }
        snap.sessions = sessions
        snap.handshakes = handshakes
        snap.enables = enables
        snap.identityRequests = identityRequests
        snap.commands = commands
        snap.tcpConnections = tcpAccepted
        snap.acksPerSecond = acksPerSecond
        snap.framesSent = framesSent
        snap.fps = fps
        snap.kbps = kbps
        snap.droppedByLoss = droppedByLoss
        snap.droppedUplink = droppedUplink
        snap.flowBlockedFrames = flowBlockedFrames
        snap.garbageSent = garbageSent
        snap.bindAddress = config.bindAddress
        snap.resolution = "\(config.width)x\(config.height)"
        snap.faults = faults
        snap.model = config.model
        snap.control = control.state
        snap.controlCommands = controlCommands
        snap.recentControl = Array(controlLog.suffix(50))
        snap.activePulses = pulseEnds.map { String(format: "%@ 剩 %.0fs", $0.key.title, max(0, $0.value.timeIntervalSince(now))) }
        snap.lastPacketAgo = lastPacketAt.map { now.timeIntervalSince($0) }
        snap.lastPresenceAgo = lastPresenceAt.map { now.timeIntervalSince($0) }
        snap.clientAlive = (snap.lastPacketAgo ?? 99) < 1.5 && !faults.blackhole
        if let s = session {
            snap.client = s.endpoint
            snap.sessionId = String(format: "0x%04x", s.id)
            snap.baseSeq = String(format: "0x%04x", s.base)
            snap.established = true
            snap.registered = s.registered
            snap.enabled = s.enabled
            snap.sendingVideo = s.enabled && !s.stalled && !videoDead && !udpMuted && !flowBlocked
                && !faults.videoPaused && !faults.blackhole && !faults.udpClosed
            if let acked = s.ackedVideoSeq {
                snap.ackLagPackets = Int(UInt16(truncatingIfNeeded: s.videoSeq &- acked)) / 8
            }
            let ackFresh = lastAckAt.map { now.timeIntervalSince($0) < 1.0 } ?? false
            let settled = lastRecoveryActionAt.map { now.timeIntervalSince($0) > Self.settleSeconds } ?? true
            snap.streaming = snap.sendingVideo && ackFresh && fps > 0 && settled
        }
        return snap
    }

    // MARK: - 工具

    /// 见 lastRecoveryActionAt 的说明。
    public static let settleSeconds: Double = 6.0

    static func isForward(_ candidate: UInt16, _ current: UInt16) -> Bool {
        let delta = candidate &- current
        return delta != 0 && delta < 0x8000
    }

    static func describe(_ endpoint: NWEndpoint) -> String {
        if case let .hostPort(host, port) = endpoint {
            var h = "\(host)"
            if let pct = h.firstIndex(of: "%") { h = String(h[..<pct]) }
            return "\(h):\(port)"
        }
        return "\(endpoint)"
    }

    /// 造一个畸形包。videoSeq / frameNo 取当前会话的值, 让包看起来"差一点就对"——全错的包 App 一眼就扔了, 测不出东西。
    public static func garbagePacket(_ kind: GarbageKind, session: UInt16, videoSeq: UInt16, frameNo: UInt8) -> Data {
        func random(_ n: Int) -> Data { Data((0..<max(0, n)).map { _ in UInt8.random(in: 0...255) }) }
        func fragment(position: Int, frame: UInt8 = frameNo) -> Data {
            var d = Data(count: 8)
            d.append(frame)
            d.append(UInt8((position & 1) << 7))
            d.append(UInt8(truncatingIfNeeded: position >> 1))
            d.append(0)
            return d
        }
        func frameHeader(count: UInt32) -> Data {
            var d = Data([0x00, 0x00, 0x01, 0xFF])
            d.appendU32LE(count)
            d.append(contentsOf: [0x90, 0x11, 0x00, 0x00, 0, 0, 0, 0])
            return d
        }
        let prev = videoSeq &- 8
        switch kind {
        case .hugeDeclaredSize:
            return Transport.packet(type: .video, session: session, seq: prev,
                                    payload: fragment(position: 0) + frameHeader(count: 0xFFFF_FFF0) + random(300))
        case .maxDeclaredSize:
            return Transport.packet(type: .video, session: session, seq: prev,
                                    payload: fragment(position: 0) + frameHeader(count: 4 * 1024 * 1024 - 1) + random(64))
        case .truncated:
            let full = Transport.packet(type: .video, session: session, seq: prev, payload: fragment(position: 0) + random(40))
            return full.prefix(Int.random(in: 1...19))
        case .unknownType:
            var d = Transport.header(type: UInt8.random(in: 6...0xFF), payloadLength: 120, session: session, seq: prev)
            d.append(random(120))
            return d
        case .lyingLength:
            var d = Transport.packet(type: .video, session: session, seq: prev, payload: fragment(position: 1) + random(60))
            let claimed: UInt16 = Bool.random() ? 1400 : 9
            d[d.startIndex] = UInt8(claimed & 0xFF)
            d[d.startIndex + 1] = UInt8(0x80 | (claimed >> 8))
            return d
        case .badPosition:
            var frag = Data(count: 8)
            frag.append(contentsOf: [frameNo, 0x80, 0xFF, 0xFF])
            return Transport.packet(type: .video, session: session, seq: prev, payload: frag + random(800))
        case .foreignSession:
            let other = session &+ UInt16.random(in: 1...0xFFFE)
            return Transport.packet(type: .video, session: other, seq: videoSeq &+ 0x200,
                                    payload: fragment(position: 0, frame: frameNo &+ 7) + frameHeader(count: 5000) + random(1000))
        case .staleSeq:
            return Transport.packet(type: .video, session: session, seq: videoSeq &- 0x4000,
                                    payload: fragment(position: 3, frame: frameNo &- 40) + random(900))
        case .badReply:
            var body = Data(count: 12)
            // 55 | 长度声明 1000(远超实际) | 错 CRC8 | 其余随机
            body.append(contentsOf: [0x55, 0xE8, 0x07, 0x00])
            body.append(random(30))
            return Transport.packet(type: .reply, session: session, seq: prev, payload: body)
        case .oddWindow:
            let lengths = [0, 10, 25, 27, 33, 120]
            return Transport.packet(type: .telemetry, session: session, seq: 0, payload: random(lengths.randomElement()!))
        case .randomBytes:
            return random(Int.random(in: 1...1500))
        }
    }

    /// 去掉 SPS(7) / PPS(8) NAL。
    static func removeParameterSets(_ annexB: Data) -> Data {
        let b = [UInt8](annexB)
        // (起始码开头位置, NAL 头位置); 4 字节起始码把前导 0 算进本单元
        var units: [(start: Int, header: Int)] = []
        var i = 0
        while i + 3 < b.count {
            if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
                let start = (i > 0 && b[i - 1] == 0) ? i - 1 : i
                units.append((start, i + 3))
                i += 3
            } else {
                i += 1
            }
        }
        guard !units.isEmpty else { return annexB }
        var out = Data()
        for (n, unit) in units.enumerated() {
            let end = n + 1 < units.count ? units[n + 1].start : b.count
            let type = b[unit.header] & 0x1F
            if type == 7 || type == 8 { continue }
            out.append(contentsOf: b[unit.start..<end])
        }
        return out
    }

    /// 本机 IPv4 地址: (网卡名, 地址)。
    public static func localIPv4() -> [(String, String)] {
        var result: [(String, String)] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let p = ptr {
            let flags = Int32(p.pointee.ifa_flags)
            if let addr = p.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
               flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
                result.append((String(cString: p.pointee.ifa_name), String(cString: host)))
            }
            ptr = p.pointee.ifa_next
        }
        return result
    }
}
