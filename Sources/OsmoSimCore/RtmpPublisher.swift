import CoreGraphics
import Foundation
import Network

// MARK: - 配置

/// RTMP 推流参数。默认 1080p30 H.264 + AAC-LC 48k 立体声, 与 Osmo 直播推流的常用档位一致。
public struct RtmpStreamConfig: Codable, Equatable {
    public var width = 1920
    public var height = 1080
    public var fps: Double = 30
    public var bitrateKbps = 6000
    /// IDR 间隔(秒)。
    public var keyframeIntervalSeconds: Double = 2
    /// 画面里加一块随机噪点, 让实际码率接近设定值(纯色测试图压得太小)。
    public var noise = true
    /// 关掉就只推视频(模拟没开收音的相机)。改了下次开始推流生效。
    public var audioEnabled = true
    public var audioBitrateKbps = 128
    /// 握手后用 SetChunkSize 通知服务端的 chunk 大小。改了下次连接生效。
    public var chunkSize = 4096
    /// 断线后多久重连。真 Osmo 约 3 秒。
    public var reconnectDelaySeconds: Double = 3
    /// TCP 连上后这么久还没进入推流(握手 / connect / publish 卡住)就断开重来。
    public var setupTimeoutSeconds: Double = 10
    /// 已交给 TCP 但还没发出去的字节超过这个数就开始丢帧: 真相机拥塞时丢帧, 不会无限攒延迟。
    public var congestionLimitBytes = 4 << 20
    /// 关键帧里是否另外带一份 SPS/PPS(序列头之外)。真机带不带未知, 默认与 VideoToolbox 的 AVCC 一样不带。
    public var inlineParameterSets = false
    /// 画面上的标签("OsmoSim · <label>")。
    public var label = "RTMP 推流"

    public init() {}
}

// MARK: - 状态

public enum RtmpPublisherState: String, Codable {
    case idle                   // 没在推
    case connecting             // TCP 建连中
    case handshaking            // 已发 C0/C1, 等 S0/S1/S2
    case negotiating            // connect / createStream / publish 往返中
    case streaming              // 收到 NetStream.Publish.Start, 正在发音视频
    case waitingToReconnect     // 断了, 等重连

    public var title: String {
        switch self {
        case .idle: return "未推流"
        case .connecting: return "建连中"
        case .handshaking: return "握手中"
        case .negotiating: return "协商中"
        case .streaming: return "推流中"
        case .waitingToReconnect: return "等待重连"
        }
    }
}

/// 可以"持续 N 秒"或"一直开着"的故障。
public enum RtmpFault: String, Codable, CaseIterable {
    /// 停发音视频, TCP 保持不断。期间的帧丢掉; 结束后视频从关键帧接上。超过 15 秒 App 会判接收超时断开。
    case stall
    /// 音视频照常产生但扣住不发, 到点一次性放出(突发)。时间戳是产生时的, 不改。
    case hold
    case dropAudio
    case dropVideo
    /// 断线后不重连(到点前每次重连都放弃, 到点后下一次按原节奏重连)。
    case refuseReconnect

    public var title: String {
        switch self {
        case .stall: return "卡住(TCP 不断)"
        case .hold: return "扣住后突发"
        case .dropAudio: return "只丢音频"
        case .dropVideo: return "只丢视频"
        case .refuseReconnect: return "拒绝重连"
        }
    }
}

/// 状态快照(界面与控制口共用)。计数从本次 start 起算。
public struct RtmpPublisherStatus: Codable, Equatable {
    public var state: RtmpPublisherState = .idle
    public var url: String?
    /// TCP 建连次数(含首次)。
    public var connections = 0
    /// 其中断线后的重连次数。
    public var reconnects = 0
    /// 成功进入推流(收到 Publish.Start)的次数。
    public var publishes = 0
    /// 同上, 但从进程启动起累计、不随 start 清零: 场景的 rtmpRepublished 用它, App 停了再开推也数得到。
    public var totalPublishes = 0
    /// 已写进 TCP 的字节。
    public var bytesSent: Int64 = 0
    public var videoFramesSent = 0
    public var audioFramesSent = 0
    /// 因故障或拥塞没发的帧。
    public var videoFramesDropped = 0
    public var audioFramesDropped = 0
    public var fps = 0
    public var kbps = 0
    /// 已交给 TCP 还没发出去的字节。
    public var pendingSendBytes = 0
    /// 扣住 / 抖动排队中的消息数。
    public var queuedMessages = 0
    public var lastVideoTimestampMs: UInt32?
    public var lastAudioTimestampMs: UInt32?
    public var lastError: String?
    public var config = RtmpStreamConfig()
    /// 生效中的故障与剩余秒数; -1 表示一直开着直到手动结束。
    public var activeFaults: [String: Double] = [:]
    public var jitterMs = 0

    public init() {}
}

/// 推流地址 `rtmp://主机[:端口]/应用/流密钥`。应用名取路径第一段, 其余整段是流密钥。
public struct RtmpURL: Equatable, CustomStringConvertible {
    public let host: String
    public let port: UInt16
    public let app: String
    public let streamKey: String
    /// scheme 之后、路径之前的原文(含端口)。tcUrl 照抄它, 与 ffmpeg / OBS 一致。
    public let authority: String

    public var tcUrl: String { "rtmp://\(authority)/\(app)" }
    public var description: String { "\(tcUrl)/\(streamKey)" }

    public init?(_ string: String) {
        let text = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let schemeEnd = text.range(of: "://"), text[..<schemeEnd.lowerBound].lowercased() == "rtmp" else { return nil }
        let rest = text[schemeEnd.upperBound...]
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        let authority = String(rest[..<slash])
        var host = authority
        var port: UInt16 = 1935
        if authority.hasPrefix("[") {
            // IPv6 字面量: [fe80::1]:1935
            guard let close = authority.firstIndex(of: "]") else { return nil }
            host = String(authority[authority.index(after: authority.startIndex)..<close])
            let tail = authority[authority.index(after: close)...]
            if tail.hasPrefix(":") {
                guard let p = UInt16(tail.dropFirst()) else { return nil }
                port = p
            } else if !tail.isEmpty {
                return nil
            }
        } else if authority.filter({ $0 == ":" }).count == 1, let colon = authority.firstIndex(of: ":") {
            host = String(authority[..<colon])
            guard let p = UInt16(authority[authority.index(after: colon)...]) else { return nil }
            port = p
        }
        let parts = rest[rest.index(after: slash)...].split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard !host.isEmpty, port > 0, parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        self.host = host
        self.port = port
        self.authority = authority
        app = String(parts[0])
        streamKey = String(parts[1])
    }
}

// MARK: - 推流端

/// 扮演 Osmo 相机的 RTMP 推流端: App 经蓝牙下发 `rtmp://<手机IP>:<端口>/live/<key>` 后, 往这个地址推
/// 一路带毫秒时钟的测试画面(H.264)和每秒一响的测试音(AAC)。
///
/// 时序按 Moblin / ffmpeg 的推流端: 握手 → SetChunkSize → connect → releaseStream / FCPublish / createStream
/// → publish → 收到 Publish.Start 后 @setDataFrame onMetaData、AVC / AAC 序列头, 再发音视频。
/// 断线(对端关、超时、主动断)后约 3 秒重连, 新握手、新 publish、重发序列头, 时间戳从 0 重新起算。
///
/// 时间戳: 视频取画面绘制时刻, 音频取样点时刻, 都相对同一个媒体时钟起点, 所以画面时钟跳整秒时正好响"嘀"。
/// 线程: 所有状态只在 `queue` 上读写; 公开方法可在任意线程调用(`status()` 不要在回调里同步调用)。
public final class RtmpPublisher: @unchecked Sendable {
    public let events: EventLog

    /// chunk stream id 按 Moblin(HaishinKit)的分配: 控制 2、命令 3、音频 4、视频 5、数据 8。
    /// App 的解析器只认单字节 basic header(2~63), 不能超出这个范围。
    enum Csid {
        static let control: UInt32 = 2
        static let command: UInt32 = 3
        static let audio: UInt32 = 4
        static let video: UInt32 = 5
        static let data: UInt32 = 8
    }

    private let queue = DispatchQueue(label: "osmosim.rtmp")
    private let encoder = TestPatternEncoder()
    private var config: RtmpStreamConfig
    private var target: RtmpURL?
    private var running = false

    // ── 连接 ──
    private var connection: NWConnection?
    /// 每建一条连接 +1; 回调里比对它, 丢掉已拆连接的迟到回调。
    private var connectionId = 0
    private var state: RtmpPublisherState = .idle
    private var handshakeBuffer = Data()
    private var reader = RtmpChunkReader()
    private var writer = RtmpChunkWriter()
    private var serverWindowAck: UInt32 = 0
    private var bytesReceived: UInt64 = 0
    private var bytesAcked: UInt64 = 0
    private var transactions: [Int: String] = [:]
    private var nextTransaction = 1
    private var messageStreamId: UInt32 = 0
    private var setupWork: DispatchWorkItem?
    private var reconnectWork: DispatchWorkItem?
    private var pendingSendBytes = 0
    private var congested = false

    // ── 媒体时钟 ──
    private var epochUptime: UInt64 = 0
    private var epochWall: Double = 0
    /// 本连接时间戳 0 对应的媒体时刻(毫秒)。
    private var baseMs: Double = 0
    private var lastFrameIndex = -1
    private var sps: Data?
    private var pps: Data?
    private var sentParameterSets: (sps: Data, pps: Data)?
    private var videoNeedsKeyframe = true
    private var lastVideoTs: UInt32?
    private var lastAudioTs: UInt32?
    private var audioTimer: DispatchSourceTimer?
    private var statsTimer: DispatchSourceTimer?
    private var aac: AacToneEncoder?
    private var tone = BeepTone(wallStart: 0)
    private var samplesRendered: Int64 = 0
    /// 跳过的样点数(机器睡眠后追不上时整段跳过)。
    private var samplesSkipped: Int64 = 0
    private var aacPacketsOut: Int64 = 0

    // ── 画面绘制时刻(编码队列写, 本队列读) ──
    /// 画面上的时钟是绘制那一刻的墙上时间, 视频时间戳也要取这一刻, 而不是编码完成时(差几十毫秒且抖)。
    /// TestPatternEncoder 每画一帧调一次 overlayLines, 且帧号逐次 +1, 所以第 k 次调用就是起始帧号 + k 那一帧。
    private let drawLock = NSLock()
    private var drawTimes: [Int: UInt64] = [:]
    private var drawCount = 0
    private var firstFrameIndex: Int?
    private var overlay: [String] = []

    // ── 发送队列(扣住 / 抖动) ──
    private enum Kind { case header, video, audio }
    private struct Outgoing {
        let csid: UInt32
        let type: RtmpMessageType
        let timestamp: UInt32
        let body: Data
        let releaseAt: UInt64
        let kind: Kind
    }
    private var outbox: [Outgoing] = []
    private var lastRelease: UInt64 = 0
    private var flushScheduled = false

    // ── 故障 ──
    private var faultUntil: [RtmpFault: DispatchTime] = [:]
    private var faultWork: [RtmpFault: DispatchWorkItem] = [:]
    private var jitterMs = 0

    // ── 计数 ──
    private var connections = 0
    private var reconnects = 0
    private var publishes = 0
    private var totalPublishes = 0
    private var bytesSent: Int64 = 0
    private var videoFramesSent = 0
    private var audioFramesSent = 0
    private var videoFramesDropped = 0
    private var audioFramesDropped = 0
    private var lastVideoTsSent: UInt32?
    private var lastAudioTsSent: UInt32?
    private var windowFrames = 0
    private var windowBytes = 0
    private var fps = 0
    private var kbps = 0
    private var lastError: String?

    public init(events: EventLog = EventLog(), config: RtmpStreamConfig = RtmpStreamConfig()) {
        self.events = events
        self.config = config
        encoder.onFrame = { [weak self] frame in
            self?.queue.async { self?.handleVideo(frame) }
        }
        encoder.overlayLines = { [weak self] in self?.noteDraw() ?? [] }
    }

    // MARK: - 公开接口

    /// 推流画面的最近一帧(界面预览用)。
    public var preview: CGImage? { encoder.latestPreview }

    public var currentConfig: RtmpStreamConfig { queue.sync { config } }

    /// 开始往 url 推流。地址不合法返回 false; 已在推同一地址则忽略; 换了地址就断开旧连接改推新地址。
    @discardableResult
    public func start(url: String) -> Bool {
        guard let parsed = RtmpURL(url) else {
            events.add(.error, "RTMP 地址无效: \(url)(应为 rtmp://主机[:端口]/应用/流密钥)")
            queue.async { self.lastError = "地址无效: \(url)" }
            return false
        }
        queue.async { self.startInternal(parsed) }
        return true
    }

    /// 停止推流: 推流中会先发 FCUnpublish / deleteStream 再关 TCP。
    public func stop() {
        queue.async { self.stopInternal() }
    }

    public func status() -> RtmpPublisherStatus {
        queue.sync { makeStatus() }
    }

    /// 改推流参数。分辨率 / 帧率 / 码率 / GOP 立即生效(分辨率变了会重发序列头); 音频与 chunk size 下次连接生效。
    public func update(config newValue: RtmpStreamConfig) {
        queue.async { self.applyConfig(newValue) }
    }

    // MARK: 故障

    /// 故障持续 seconds 秒; seconds <= 0 表示立即结束这个故障。
    public func pulse(_ fault: RtmpFault, seconds: Double) {
        queue.async { self.setFault(fault, until: seconds > 0 ? .now() + seconds : nil) }
    }

    /// 开 / 关一个故障。开了就一直生效, 直到再关或 resetFaults。
    public func set(_ fault: RtmpFault, active: Bool) {
        queue.async { self.setFault(fault, until: active ? .distantFuture : nil) }
    }

    public func stall(seconds: Double) { pulse(.stall, seconds: seconds) }
    public func hold(seconds: Double) { pulse(.hold, seconds: seconds) }
    public func dropAudio(seconds: Double) { pulse(.dropAudio, seconds: seconds) }
    public func dropVideo(seconds: Double) { pulse(.dropVideo, seconds: seconds) }
    public func refuseReconnect(seconds: Double) { pulse(.refuseReconnect, seconds: seconds) }

    /// 主动断开 TCP, 之后按正常节奏重连。abort = true 时不等发送缓冲清空直接拆。
    public func dropConnection(abort: Bool = false) {
        queue.async {
            guard self.connection != nil else {
                self.events.add(.fault, "RTMP 断开连接: 当前没有连接")
                return
            }
            self.events.add(.fault, abort ? "RTMP 故障: 直接拆掉 TCP" : "RTMP 故障: 关闭 TCP")
            self.connectionLost(abort ? "主动拆掉 TCP" : "主动关闭 TCP", abort: abort)
        }
    }

    /// 持续抖动: 每条音视频消息随机晚 0~ms 毫秒发出, 但保持顺序(后面的不会越过前面的, 所以表现为一阵一阵的突发)。0 = 关。
    public func setJitter(ms: Int) {
        queue.async {
            self.jitterMs = max(0, ms)
            self.events.add(.fault, ms > 0 ? "RTMP 发送抖动 0~\(ms)ms" : "RTMP 关闭发送抖动")
            self.updateOverlay()
        }
    }

    /// 改码率(编码器即时生效, 不重建会话)。
    public func setBitrate(kbps: Int) {
        queue.async {
            var c = self.config
            c.bitrateKbps = max(100, kbps)
            self.events.add(.fault, "RTMP 码率 \(self.config.bitrateKbps) → \(c.bitrateKbps) kbps")
            if c.noise, c.bitrateKbps < 5000, c.width * c.height >= 1920 * 1080 {
                // 实测 1080p30 开噪点时编码器压不到 5Mbps 以下(噪点块不可压缩), 调低码率看不出变化
                self.events.add(.fault, "RTMP 提示: 1080p 开着噪点时实际码率下限约 5Mbps, 要更低请关掉 noise")
            }
            self.applyConfig(c)
        }
    }

    public func resetFaults() {
        queue.async {
            for fault in Array(self.faultUntil.keys) { self.endFault(fault, reason: "复位") }
            if self.jitterMs > 0 {
                self.jitterMs = 0
                self.events.add(.fault, "RTMP 关闭发送抖动")
            }
            self.updateOverlay()
        }
    }

    // MARK: - 启停

    private func startInternal(_ url: RtmpURL) {
        if running {
            guard url != target else {
                events.add(.session, "RTMP 已在推 \(url), 忽略重复的开始")
                return
            }
            events.add(.session, "RTMP 推流地址改为 \(url), 断开旧连接")
            reconnectWork?.cancel()
            reconnectWork = nil
            closeConnection(graceful: true)
            target = url
            connect(isReconnect: false)
            return
        }
        running = true
        target = url
        resetCounters()
        startMedia()
        let audio = aac != nil ? " + AAC-LC 48k 立体声 \(config.audioBitrateKbps)kbps" : "(无音频)"
        events.add(.session, "RTMP 开始推流 → \(url): \(config.width)x\(config.height) \(Int(config.fps))fps H.264 \(config.bitrateKbps)kbps\(audio)")
        connect(isReconnect: false)
    }

    private func stopInternal() {
        guard running else { return }
        running = false
        reconnectWork?.cancel()
        reconnectWork = nil
        closeConnection(graceful: true)
        stopMedia()
        state = .idle
        updateOverlay()
        events.add(.session, "RTMP 停止推流: 共发视频 \(videoFramesSent) 帧 / 音频 \(audioFramesSent) 帧 / \(bytesSent) 字节, 重连 \(reconnects) 次")
    }

    private func resetCounters() {
        connections = 0
        reconnects = 0
        publishes = 0
        bytesSent = 0
        videoFramesSent = 0
        audioFramesSent = 0
        videoFramesDropped = 0
        audioFramesDropped = 0
        lastVideoTsSent = nil
        lastAudioTsSent = nil
        windowFrames = 0
        windowBytes = 0
        fps = 0
        kbps = 0
        lastError = nil
    }

    private func startMedia() {
        epochUptime = DispatchTime.now().uptimeNanoseconds
        epochWall = Date().timeIntervalSince1970
        lastFrameIndex = -1
        sps = nil
        pps = nil
        drawLock.lock()
        drawTimes.removeAll()
        drawCount = 0
        firstFrameIndex = nil
        drawLock.unlock()
        updateOverlay()
        encoder.start(config: encoderConfig())

        aac = nil
        if config.audioEnabled {
            do {
                aac = try AacToneEncoder(bitrate: config.audioBitrateKbps * 1000)
            } catch {
                events.add(.error, "RTMP AAC 编码器建不起来(\(error)), 只推视频")
            }
        }
        tone = BeepTone(wallStart: epochWall)
        samplesRendered = 0
        samplesSkipped = 0
        aacPacketsOut = 0
        if aac != nil {
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(2))
            t.setEventHandler { [weak self] in self?.audioTick() }
            t.resume()
            audioTimer = t
        }
        let s = DispatchSource.makeTimerSource(queue: queue)
        s.schedule(deadline: .now() + 1, repeating: 1)
        s.setEventHandler { [weak self] in self?.statsTick() }
        s.resume()
        statsTimer = s
    }

    private func stopMedia() {
        encoder.stop()
        audioTimer?.cancel()
        audioTimer = nil
        statsTimer?.cancel()
        statsTimer = nil
        aac = nil
    }

    private func encoderConfig() -> CameraConfig {
        var c = CameraConfig()
        c.name = config.label
        c.width = config.width
        c.height = config.height
        c.fps = config.fps
        c.bitrateKbps = config.bitrateKbps
        c.keyframeIntervalSeconds = config.keyframeIntervalSeconds
        c.noise = config.noise
        return c
    }

    private func applyConfig(_ newValue: RtmpStreamConfig) {
        let old = config
        config = newValue
        guard running else { return }
        let encoderChanged = old.width != newValue.width || old.height != newValue.height || old.fps != newValue.fps
            || old.bitrateKbps != newValue.bitrateKbps || old.keyframeIntervalSeconds != newValue.keyframeIntervalSeconds
            || old.noise != newValue.noise || old.label != newValue.label
        if encoderChanged { encoder.update(config: encoderConfig()) }
        if old.audioEnabled != newValue.audioEnabled || old.audioBitrateKbps != newValue.audioBitrateKbps {
            events.add(.session, "RTMP 音频设置下次开始推流生效")
        }
        updateOverlay()
    }

    // MARK: - 连接

    private func connect(isReconnect: Bool) {
        guard running, connection == nil, let target else { return }
        if isActive(.refuseReconnect) {
            // 相机这一轮不连, 按原节奏过一会再试; 故障到点后的下一轮就会连上
            state = .waitingToReconnect
            events.add(.fault, String(format: "RTMP 拒绝重连: 本轮不连, %.1f 秒后再试", config.reconnectDelaySeconds))
            scheduleReconnect(log: false)
            return
        }
        guard let port = NWEndpoint.Port(rawValue: target.port) else { return }
        connectionId += 1
        let id = connectionId
        connections += 1
        if isReconnect { reconnects += 1 }

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 5
        let conn = NWConnection(host: NWEndpoint.Host(target.host), port: port, using: NWParameters(tls: nil, tcp: tcp))
        connection = conn
        state = .connecting
        conn.stateUpdateHandler = { [weak self] newState in
            guard let self, id == self.connectionId else { return }
            switch newState {
            case .ready:
                self.connectionReady(conn, id: id)
            case .waiting(let error):
                // TCP 被拒(端口没开)走这里。Network.framework 会自己等网络变化再试, 但相机是按固定节奏重连, 所以这里就当失败
                self.connectionLost("连不上 \(target.host):\(target.port): \(error)")
            case .failed(let error):
                self.connectionLost("连接出错: \(error)")
            default:
                break
            }
        }
        conn.start(queue: queue)

        let work = DispatchWorkItem { [weak self] in
            guard let self, id == self.connectionId, self.state != .streaming else { return }
            self.connectionLost(String(format: "%.0f 秒内没进入推流(卡在%@)", self.config.setupTimeoutSeconds, self.state.title))
        }
        setupWork = work
        queue.asyncAfter(deadline: .now() + config.setupTimeoutSeconds, execute: work)
        events.add(.net, "RTMP \(isReconnect ? "重连" : "连接") \(target.host):\(target.port)(第 \(connections) 次)")
        updateOverlay()
    }

    private func connectionReady(_ conn: NWConnection, id: Int) {
        guard state == .connecting else { return }
        state = .handshaking
        handshakeBuffer = Data()
        events.add(.net, "RTMP TCP 已连上, 发 C0/C1")
        sendNow(RtmpHandshake.c0c1())
        receive(on: conn, id: id)
        updateOverlay()
    }

    private func receive(on conn: NWConnection, id: Int) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, isComplete, error in
            guard let self, id == self.connectionId else { return }
            if let data, !data.isEmpty { self.handleIncoming(data, id: id) }
            guard id == self.connectionId else { return }
            if let error {
                self.connectionLost("接收出错: \(error)")
            } else if isComplete {
                self.connectionLost(self.state == .streaming ? "服务端关闭了连接" : "服务端在\(self.state.title)阶段关闭了连接")
            } else {
                self.receive(on: conn, id: id)
            }
        }
    }

    /// 连接出了问题(或主动断开): 拆掉, 仍在推流就按节奏重连。
    private func connectionLost(_ reason: String, abort: Bool = false) {
        guard connection != nil else { return }
        lastError = reason
        events.add(state == .streaming ? .net : .error, "RTMP 连接断开: \(reason)")
        closeConnection(graceful: false, abort: abort)
        guard running else {
            state = .idle
            return
        }
        state = .waitingToReconnect
        scheduleReconnect(log: true)
    }

    private func scheduleReconnect(log: Bool) {
        reconnectWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.reconnectWork = nil
            self.connect(isReconnect: true)
        }
        reconnectWork = work
        queue.asyncAfter(deadline: .now() + max(0, config.reconnectDelaySeconds), execute: work)
        if log { events.add(.net, String(format: "RTMP %.1f 秒后重连", config.reconnectDelaySeconds)) }
        updateOverlay()
    }

    /// 拆掉当前连接并清空本连接的协议状态。graceful: 推流中先发 FCUnpublish / deleteStream 再关。
    private func closeConnection(graceful: Bool, abort: Bool = false) {
        guard let conn = connection else { return }
        if graceful, state == .streaming, let target {
            var bytes = command("FCUnpublish", args: [.string(target.streamKey)])
            bytes.append(command("deleteStream", args: [.number(Double(messageStreamId))]))
            conn.send(content: bytes, completion: .contentProcessed { _ in conn.cancel() })
        } else if abort {
            conn.forceCancel()
        } else {
            conn.cancel()
        }
        connection = nil
        connectionId += 1
        setupWork?.cancel()
        setupWork = nil
        outbox.removeAll()
        lastRelease = 0
        pendingSendBytes = 0
        congested = false
        reader = RtmpChunkReader()
        writer = RtmpChunkWriter()
        handshakeBuffer = Data()
        transactions.removeAll()
        nextTransaction = 1
        messageStreamId = 0
        serverWindowAck = 0
        bytesReceived = 0
        bytesAcked = 0
        sentParameterSets = nil
        lastVideoTs = nil
        lastAudioTs = nil
        updateOverlay()
    }

    // MARK: - 收: 握手与命令

    private func handleIncoming(_ data: Data, id: Int) {
        bytesReceived += UInt64(data.count)
        var payload = data
        if state == .handshaking {
            handshakeBuffer.append(data)
            let need = 1 + 2 * RtmpHandshake.packetLength
            guard handshakeBuffer.count >= need else { return }
            let bytes = [UInt8](handshakeBuffer)
            guard bytes[0] == RtmpHandshake.version else {
                connectionLost("握手版本不对: S0=\(bytes[0])")
                return
            }
            payload = Data(bytes[need...])
            handshakeBuffer = Data()
            state = .negotiating
            // C2 = S1 原样回声; 紧跟 SetChunkSize(仍按默认 128 切, 4 字节体用不着切)与 connect
            var out = Data(bytes[1..<(1 + RtmpHandshake.packetLength)])
            out.append(writer.encode(csid: Csid.control, typeId: RtmpMessageType.setChunkSize.rawValue, streamId: 0,
                                     timestamp: 0, body: RtmpControl.u32Body(UInt32(max(1, config.chunkSize)))))
            writer.chunkSize = max(1, config.chunkSize)
            out.append(connectCommand())
            sendNow(out)
            events.add(.command, "RTMP 握手完成; 发 SetChunkSize \(writer.chunkSize) + connect(tcUrl=\(target?.tcUrl ?? ""))")
            updateOverlay()
            if payload.isEmpty { return }
        }
        guard state == .negotiating || state == .streaming else { return }
        do {
            for message in try reader.push(payload) {
                handleMessage(message)
                guard id == connectionId else { return }
            }
        } catch {
            connectionLost("服务端数据解不开: \(error)")
            return
        }
        maybeSendAck()
    }

    private func handleMessage(_ m: RtmpMessage) {
        guard let type = RtmpMessageType(rawValue: m.typeId) else { return }
        let b = [UInt8](m.body)
        func be32(_ at: Int) -> UInt32 {
            guard b.count >= at + 4 else { return 0 }
            return UInt32(b[at]) << 24 | UInt32(b[at + 1]) << 16 | UInt32(b[at + 2]) << 8 | UInt32(b[at + 3])
        }
        switch type {
        case .setChunkSize:
            events.add(.command, "RTMP 服务端 SetChunkSize \(reader.chunkSize)")
        case .windowAckSize:
            serverWindowAck = be32(0)
            events.add(.command, "RTMP 服务端 WindowAckSize \(serverWindowAck)")
        case .setPeerBandwidth:
            events.add(.command, "RTMP 服务端 SetPeerBandwidth \(be32(0))")
        case .userControl:
            // PingRequest(6) 要回 PingResponse(7), 否则有的服务端会判推流端已死
            if b.count >= 6, b[0] == 0, b[1] == 6 {
                sendNow(writer.encode(csid: Csid.control, typeId: RtmpMessageType.userControl.rawValue, streamId: 0,
                                      timestamp: 0, body: RtmpControl.userControl(event: 7, value: be32(2))))
            }
        case .amf0Command:
            handleCommand(m)
        default:
            break
        }
    }

    private func handleCommand(_ m: RtmpMessage) {
        guard let values = try? Amf0.decode(m.body), let name = values.first?.stringValue else {
            events.add(.error, "RTMP 服务端命令解不开(\(m.body.count) 字节)")
            return
        }
        let transaction = Int(values.count > 1 ? values[1].numberValue ?? 0 : 0)
        let info = values.count > 3 ? values[3] : nil
        guard let target else { return }
        switch name {
        case "_result":
            switch transactions.removeValue(forKey: transaction) {
            case "connect":
                events.add(.command, "RTMP connect 成功(\(info?["code"]?.stringValue ?? "-")); 发 releaseStream / FCPublish / createStream")
                var out = command("releaseStream", args: [.string(target.streamKey)])
                out.append(command("FCPublish", args: [.string(target.streamKey)]))
                out.append(command("createStream"))
                sendNow(out)
            case "createStream":
                messageStreamId = UInt32(info?.numberValue ?? 1)
                events.add(.command, "RTMP createStream → stream \(messageStreamId); 发 publish(\(target.streamKey))")
                sendNow(command("publish", args: [.string(target.streamKey), .string("live")], streamId: messageStreamId))
            default:
                break
            }
        case "_error":
            let request = transactions.removeValue(forKey: transaction) ?? "?"
            connectionLost("服务端拒绝 \(request): \(Self.describe(info))")
        case "onStatus":
            let code = info?["code"]?.stringValue ?? ""
            if code == "NetStream.Publish.Start" {
                beginStreaming()
            } else if info?["level"]?.stringValue == "error" || code.hasSuffix("Failed") || code.hasSuffix("BadName") {
                connectionLost("publish 被拒: \(Self.describe(info))")
            } else {
                events.add(.command, "RTMP onStatus \(code)")
            }
        case "close":
            connectionLost("服务端发来 close")
        default:
            events.add(.command, "RTMP 忽略服务端命令 \(name)")
        }
    }

    private static func describe(_ info: Amf0Value?) -> String {
        guard let info else { return "-" }
        let parts = ["code", "description", "level"].compactMap { info[$0]?.stringValue }
        return parts.isEmpty ? "\(info)" : parts.joined(separator: " / ")
    }

    private func connectCommand() -> Data {
        guard let target else { return Data() }
        // 字段与 Moblin / OBS 的 connect 一致。App 服务端只看 tcUrl 的路径必须是 /live。
        let object = Amf0Value.object([
            Amf0Property("app", .string(target.app)),
            Amf0Property("flashVer", .string("FMLE/3.0 (compatible; FMSc/1.0)")),
            Amf0Property("tcUrl", .string(target.tcUrl)),
            Amf0Property("fpad", .boolean(false)),
            Amf0Property("capabilities", .number(239)),
            Amf0Property("audioCodecs", .number(0x0400)),   // AAC
            Amf0Property("videoCodecs", .number(0x0080)),   // H.264
            Amf0Property("videoFunction", .number(1)),
            Amf0Property("objectEncoding", .number(0)),
        ])
        return command("connect", object: object)
    }

    /// 编一条 AMF0 命令(命令名 + 事务号 + 命令对象 + 参数)。
    private func command(_ name: String, object: Amf0Value = .null, args: [Amf0Value] = [], streamId: UInt32 = 0) -> Data {
        let transaction = nextTransaction
        nextTransaction += 1
        transactions[transaction] = name
        let body = Amf0.encode([.string(name), .number(Double(transaction)), object] + args)
        return writer.encode(csid: Csid.command, typeId: RtmpMessageType.amf0Command.rawValue, streamId: streamId,
                             timestamp: 0, body: body)
    }

    private func maybeSendAck() {
        guard serverWindowAck > 0, bytesReceived - bytesAcked >= UInt64(serverWindowAck) else { return }
        bytesAcked = bytesReceived
        sendNow(writer.encode(csid: Csid.control, typeId: RtmpMessageType.acknowledgement.rawValue, streamId: 0,
                              timestamp: 0, body: RtmpControl.u32Body(UInt32(truncatingIfNeeded: bytesReceived))))
    }

    // MARK: - 开始推流

    private func beginStreaming() {
        guard state == .negotiating else { return }
        state = .streaming
        publishes += 1
        totalPublishes += 1
        setupWork?.cancel()
        setupWork = nil
        baseMs = mediaNowMs()
        lastVideoTs = nil
        lastAudioTs = nil
        sentParameterSets = nil
        // 序列头都打时间戳 0: App 的解析器按每条 chunk stream 的第一条消息定零点, 音视频都从 0 起才不会被它错开
        enqueue(Csid.data, .amf0Data, 0, Flv.onMetaData(metadata()), .header)
        if let sps, let pps {
            enqueue(Csid.video, .video, 0, Flv.avcSequenceHeader(sps: sps, pps: pps), .header)
            sentParameterSets = (sps, pps)
        }
        if let aac {
            enqueue(Csid.audio, .audio, 0, Flv.aacSequenceHeader(audioSpecificConfig: aac.audioSpecificConfig), .header)
        }
        videoNeedsKeyframe = true
        encoder.requestKeyframe()
        events.add(.session, "RTMP 开始推流(第 \(publishes) 次 publish): 已发 onMetaData\(sentParameterSets != nil ? " + AVC 序列头" : "")\(aac != nil ? " + AAC 序列头" : ""), 等关键帧")
        updateOverlay()
    }

    private func metadata() -> [Amf0Property] {
        var p = [
            Amf0Property("duration", .number(0)),
            Amf0Property("width", .number(Double(config.width))),
            Amf0Property("height", .number(Double(config.height))),
            Amf0Property("videodatarate", .number(Double(config.bitrateKbps))),
            Amf0Property("framerate", .number(config.fps)),
            Amf0Property("videocodecid", .number(Double(Flv.videoCodecAvc))),
        ]
        if let aac {
            p += [
                Amf0Property("audiodatarate", .number(Double(config.audioBitrateKbps))),
                Amf0Property("audiosamplerate", .number(Double(aac.sampleRate))),
                Amf0Property("audiosamplesize", .number(16)),
                Amf0Property("stereo", .boolean(aac.channels == 2)),
                Amf0Property("audiocodecid", .number(Double(Flv.audioCodecAac))),
            ]
        }
        p += [Amf0Property("encoder", .string("OsmoSim")), Amf0Property("filesize", .number(0))]
        return p
    }

    // MARK: - 媒体

    private func mediaNowMs() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds &- epochUptime) / 1_000_000
    }

    /// 编码队列每画一帧调一次: 记下绘制时刻, 顺便把要叠加的文字交给它。
    private func noteDraw() -> [String] {
        let now = DispatchTime.now().uptimeNanoseconds
        drawLock.lock()
        defer { drawLock.unlock() }
        drawTimes[drawCount] = now
        drawCount += 1
        if drawTimes.count > 300 {
            // 编码器吐帧比画帧晚不了几帧, 太旧的记录不会再用到
            let floor = drawCount - 150
            drawTimes = drawTimes.filter { $0.key >= floor }
        }
        return overlay
    }

    private func drawUptime(forFrame index: Int) -> UInt64? {
        drawLock.lock()
        defer { drawLock.unlock() }
        if firstFrameIndex == nil { firstFrameIndex = index }
        let ordinal = index - firstFrameIndex!
        let value = drawTimes.removeValue(forKey: ordinal)
        if drawTimes.count > 32 { drawTimes = drawTimes.filter { $0.key > ordinal } }
        return value
    }

    private func handleVideo(_ frame: TestPatternEncoder.Frame) {
        guard running, frame.index > lastFrameIndex else { return }
        lastFrameIndex = frame.index
        let drawn = drawUptime(forFrame: frame.index) ?? DispatchTime.now().uptimeNanoseconds
        let mediaMs = Double(drawn &- epochUptime) / 1_000_000

        var payload: [Data] = []
        var frameSps: Data?
        var framePps: Data?
        for nal in Flv.nalUnits(fromAnnexB: frame.annexB) {
            switch Flv.nalType(nal) {
            case Flv.NalType.sps: frameSps = nal
            case Flv.NalType.pps: framePps = nal
            case Flv.NalType.aud: continue          // FLV 里不带访问单元分隔符
            default: payload.append(nal)
            }
        }
        if let frameSps, let framePps {
            sps = frameSps
            pps = framePps
        }
        guard state == .streaming, !payload.isEmpty else { return }
        let relative = mediaMs - baseMs
        guard relative >= 0 else { return }         // publish 之前画的帧
        if isActive(.stall) || isActive(.dropVideo) {
            videoFramesDropped += 1
            videoNeedsKeyframe = true
            return
        }
        if videoNeedsKeyframe {
            guard frame.isKeyframe else { return }  // 等关键帧, 之前的 P 帧解不出来, 发了也没用
            videoNeedsKeyframe = false
        }
        if checkCongestion() {
            videoFramesDropped += 1
            videoNeedsKeyframe = true
            encoder.requestKeyframe()
            return
        }

        var ts = UInt32(relative.rounded())
        if let last = lastVideoTs, ts < last { ts = last }
        if frame.isKeyframe, let sps, let pps {
            let changed = sentParameterSets.map { $0.sps != sps || $0.pps != pps } ?? true
            if changed {
                // 本连接第一次发视频: 序列头打 0(与音频序列头对齐); 中途参数集变了(改分辨率): 打这一帧的时间戳
                enqueue(Csid.video, .video, lastVideoTs == nil ? 0 : ts, Flv.avcSequenceHeader(sps: sps, pps: pps), .header)
                if sentParameterSets != nil { events.add(.video, "RTMP 参数集变了(\(frame.width)x\(frame.height)), 重发 AVC 序列头") }
                sentParameterSets = (sps, pps)
            }
        }
        var nalus = payload
        if config.inlineParameterSets, frame.isKeyframe, let sps, let pps { nalus = [sps, pps] + payload }
        if lastVideoTs == nil { events.add(.video, "RTMP 首个关键帧 ts=\(ts)ms \(frame.width)x\(frame.height)") }
        enqueue(Csid.video, .video, ts, Flv.avcVideoPacket(nalus: nalus, keyframe: frame.isKeyframe), .video)
        lastVideoTs = ts
    }

    private func audioTick() {
        guard running, let aac else { return }
        let frames = Int64(AacToneEncoder.framesPerPacket)
        let target = Int64(mediaNowMs() * Double(aac.sampleRate) / 1000)
        if target - samplesRendered > Int64(aac.sampleRate) * 2 {
            // 落后 2 秒以上(机器睡眠过), 整段跳过, 不一口气补出几百帧
            let skip = (target - samplesRendered) / frames * frames
            samplesRendered += skip
            samplesSkipped += skip
        }
        while samplesRendered + frames <= target {
            let pcm = tone.render(from: samplesRendered, count: Int(frames))
            samplesRendered += frames
            for packet in aac.encode(pcm) {
                // 第 j 个输出帧解出的第一个样点 = 输入的第 j*1024 - 前导延迟 个样点
                let firstSample = samplesSkipped + aacPacketsOut * frames - Int64(aac.leadingFrames)
                aacPacketsOut += 1
                handleAudio(packet, mediaMs: Double(firstSample) * 1000 / Double(aac.sampleRate))
            }
        }
    }

    private func handleAudio(_ packet: Data, mediaMs: Double) {
        guard state == .streaming else { return }
        let relative = mediaMs - baseMs
        guard relative >= 0 else { return }
        if isActive(.stall) || isActive(.dropAudio) || checkCongestion() {
            audioFramesDropped += 1
            return
        }
        var ts = UInt32(relative.rounded())
        if let last = lastAudioTs, ts < last { ts = last }
        enqueue(Csid.audio, .audio, ts, Flv.aacRawPacket(packet), .audio)
        lastAudioTs = ts
    }

    /// 发送缓冲积压超过上限就算拥塞(丢帧); 降到一半以下才解除, 免得在门槛上来回跳。
    private func checkCongestion() -> Bool {
        if congested, pendingSendBytes < config.congestionLimitBytes / 2 {
            congested = false
            events.add(.net, "RTMP 拥塞解除")
        } else if !congested, pendingSendBytes > config.congestionLimitBytes {
            congested = true
            events.add(.net, "RTMP 拥塞: \(pendingSendBytes) 字节没发出去, 开始丢帧")
        }
        return congested
    }

    // MARK: - 发送

    private func enqueue(_ csid: UInt32, _ type: RtmpMessageType, _ timestamp: UInt32, _ body: Data, _ kind: Kind) {
        let now = DispatchTime.now().uptimeNanoseconds
        var release = now
        if jitterMs > 0, kind != .header {
            release = now + UInt64.random(in: 0...UInt64(jitterMs)) * 1_000_000
        }
        release = max(release, lastRelease)             // 保序: 后产生的不越过先产生的
        lastRelease = release
        outbox.append(Outgoing(csid: csid, type: type, timestamp: timestamp, body: body, releaseAt: release, kind: kind))
        flush()
    }

    private func flush() {
        guard connection != nil, state == .streaming, !isActive(.hold) else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        var due = 0
        while due < outbox.count, outbox[due].releaseAt <= now { due += 1 }
        if due > 0 {
            var batch = Data()
            for item in outbox[0..<due] {
                batch.append(writer.encode(csid: item.csid, typeId: item.type.rawValue, streamId: messageStreamId,
                                           timestamp: item.timestamp, body: item.body))
                switch item.kind {
                case .video:
                    videoFramesSent += 1
                    windowFrames += 1
                    lastVideoTsSent = item.timestamp
                case .audio:
                    audioFramesSent += 1
                    lastAudioTsSent = item.timestamp
                case .header:
                    break
                }
            }
            outbox.removeFirst(due)
            sendNow(batch)
        }
        if let next = outbox.first, !flushScheduled {
            flushScheduled = true
            let wait = next.releaseAt > now ? next.releaseAt - now : 0
            queue.asyncAfter(deadline: .now() + .nanoseconds(Int(wait))) { [weak self] in
                self?.flushScheduled = false
                self?.flush()
            }
        }
    }

    private func sendNow(_ data: Data) {
        guard let conn = connection, !data.isEmpty else { return }
        let id = connectionId
        pendingSendBytes += data.count
        conn.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self, id == self.connectionId else { return }
            self.pendingSendBytes -= data.count
            if let error {
                self.connectionLost("发送出错: \(error)")
                return
            }
            self.bytesSent += Int64(data.count)
            self.windowBytes += data.count
        })
    }

    // MARK: - 故障

    private func isActive(_ fault: RtmpFault) -> Bool {
        guard let until = faultUntil[fault] else { return false }
        return until > .now()
    }

    private func setFault(_ fault: RtmpFault, until: DispatchTime?) {
        faultWork.removeValue(forKey: fault)?.cancel()
        guard let until else {
            if faultUntil[fault] != nil { endFault(fault, reason: "手动结束") }
            return
        }
        let wasActive = isActive(fault)
        faultUntil[fault] = until
        if until != .distantFuture {
            let work = DispatchWorkItem { [weak self] in self?.endFault(fault, reason: "到时") }
            faultWork[fault] = work
            queue.asyncAfter(deadline: until, execute: work)
        }
        if !wasActive, fault == .stall || fault == .dropVideo { videoNeedsKeyframe = true }
        let span = until == .distantFuture
            ? "直到手动结束"
            : String(format: "%.1f 秒", Double(until.uptimeNanoseconds &- DispatchTime.now().uptimeNanoseconds) / 1e9)
        events.add(.fault, "RTMP 故障 \(fault.title): \(span)")
        updateOverlay()
    }

    private func endFault(_ fault: RtmpFault, reason: String) {
        guard faultUntil.removeValue(forKey: fault) != nil else { return }
        faultWork.removeValue(forKey: fault)?.cancel()
        switch fault {
        case .stall, .dropVideo:
            if !isActive(.stall), !isActive(.dropVideo) {
                // 停发期间丢了参考帧, 要一个新关键帧才能接着解
                videoNeedsKeyframe = true
                encoder.requestKeyframe()
            }
        case .hold:
            flush()
        case .dropAudio, .refuseReconnect:
            break
        }
        events.add(.fault, "RTMP 故障结束 \(fault.title)(\(reason))")
        updateOverlay()
    }

    // MARK: - 状态

    private func statsTick() {
        fps = windowFrames
        kbps = windowBytes * 8 / 1000
        windowFrames = 0
        windowBytes = 0
        updateOverlay()
    }

    private func updateOverlay() {
        var lines: [String] = []
        if let target, running {
            // 只写主机端口: 带上 app / key 会压到右下的噪点块
            lines.append("RTMP \(state.title) → \(target.host):\(target.port)")
        }
        let now = DispatchTime.now()
        var faults: [String] = faultUntil.compactMap { fault, until in
            guard until > now else { return nil }
            if until == .distantFuture { return fault.title }
            return String(format: "%@ %.0fs", fault.title, Double(until.uptimeNanoseconds - now.uptimeNanoseconds) / 1e9)
        }.sorted()
        if jitterMs > 0 { faults.append("抖动 \(jitterMs)ms") }
        if !faults.isEmpty { lines.append("故障: " + faults.joined(separator: " · ")) }
        drawLock.lock()
        overlay = lines
        drawLock.unlock()
    }

    private func makeStatus() -> RtmpPublisherStatus {
        var s = RtmpPublisherStatus()
        s.state = state
        s.url = running ? target?.description : nil
        s.connections = connections
        s.reconnects = reconnects
        s.publishes = publishes
        s.totalPublishes = totalPublishes
        s.bytesSent = bytesSent
        s.videoFramesSent = videoFramesSent
        s.audioFramesSent = audioFramesSent
        s.videoFramesDropped = videoFramesDropped
        s.audioFramesDropped = audioFramesDropped
        s.fps = fps
        s.kbps = kbps
        s.pendingSendBytes = pendingSendBytes
        s.queuedMessages = outbox.count
        s.lastVideoTimestampMs = lastVideoTsSent
        s.lastAudioTimestampMs = lastAudioTsSent
        s.lastError = lastError
        s.config = config
        let now = DispatchTime.now()
        for (fault, until) in faultUntil where until > now {
            s.activeFaults[fault.rawValue] = until == .distantFuture
                ? -1
                : (Double(until.uptimeNanoseconds - now.uptimeNanoseconds) / 1e9 * 10).rounded() / 10
        }
        s.jitterMs = jitterMs
        return s
    }
}
