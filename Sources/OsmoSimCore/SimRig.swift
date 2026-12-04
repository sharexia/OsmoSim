import Foundation

/// 一台完整的假 Osmo: DUML 假相机(FakeCamera) + 蓝牙外设(BlePeripheral) + RTMP 推流端(RtmpPublisher),
/// 三者共用一份事件日志。界面、无界面运行、控制口都经它拿这三样, 三者之间的联动只在这里做:
///
/// - 机型只有一个: CameraConfig.model 与 BleCameraConfig.model 始终一致, 改哪边都两边一起变。
/// - BleCameraConfig.cameraName 永远等于 CameraConfig.name: App 入网后在局域网上用 DUML 07/07 读身份比对,
///   蓝牙这边报的名字对不上就不认这台相机。
/// - 蓝牙 startStreaming → 按请求的分辨率 / 帧率 / 码率改 RTMP 配置, 再往请求的地址推; stopStreaming → 停推。
/// - 蓝牙不开时与以前完全一样, 只有 DUML 假相机。
///
/// 线程: 联动逻辑都在 `queue` 上串行执行。它会同步等相机 / 蓝牙 / RTMP 的队列(读配置、状态),
/// 那三个队列只异步投递到它, 从不同步等它, 所以不会互相卡死。
public final class SimRig: @unchecked Sendable {
    public let camera: FakeCamera
    public let ble: BlePeripheral
    public let rtmp: RtmpPublisher
    public var events: EventLog { camera.events }

    private let queue = DispatchQueue(label: "osmosim.rig")
    /// 用户要不要蓝牙: stop() 停掉三样但记着它, 下次 start() 蓝牙跟着起。
    private var bleWanted = false

    public init(camera: FakeCamera = FakeCamera(), bleConfig: BleCameraConfig = BleCameraConfig(),
                rtmpConfig: RtmpStreamConfig = RtmpStreamConfig()) {
        self.camera = camera
        let cam = camera.currentConfig
        var b = bleConfig
        b.model = BleCameraModel(cam.model)
        b.cameraName = cam.name
        ble = BlePeripheral(events: camera.events, config: b)
        rtmp = RtmpPublisher(events: camera.events, config: rtmpConfig)
        ble.setEventHandler { [weak self] event in self?.receive(event) }
        camera.setConfigObserver { [weak self] _ in self?.queue.async { self?.followCamera() } }
    }

    // MARK: - 启停

    /// 启动 DUML 假相机; 之前开过蓝牙(startBle)的话蓝牙一起起。
    public func start() {
        camera.start()
        queue.async { if self.bleWanted { self.ble.start() } }
    }

    /// 三样都停(RTMP 在推也停)。蓝牙"开着"的意愿保留, 下次 start() 重新起。
    public func stop() {
        camera.stop()
        // 走 rig 队列: 排在前面的蓝牙启动 / 开始推流先执行完, 不会在停掉之后又起来
        queue.async {
            self.ble.stop()
            self.rtmp.stop()
        }
    }

    public func startBle() {
        queue.async {
            self.bleWanted = true
            self.ble.start()
        }
    }

    /// 只停蓝牙, RTMP 照推: 真相机断了蓝牙也继续推流, 要停推用相机复位或停 RTMP。
    public func stopBle() {
        queue.async {
            self.bleWanted = false
            self.ble.stop()
        }
    }

    // MARK: - 配置

    /// 改机型: 相机与蓝牙两边一起变(蓝牙由相机的配置回调带过去)。
    public func setModel(_ model: CameraModel) {
        var c = camera.currentConfig
        guard c.model != model else { return }
        c.model = model
        camera.update(config: c)
    }

    /// 改蓝牙设置, 返回实际生效的设置。机型变了相机跟着变; cameraName 不能单独改, 一律取相机名(要改走相机名)。
    /// 不要在 rig 自己的队列上调。
    @discardableResult
    public func updateBle(config requested: BleCameraConfig) -> BleCameraConfig {
        queue.sync { applyBle(requested) }
    }

    /// 带状态摘要的快照: 相机快照 + 蓝牙 / RTMP 摘要(控制口 GET /status 用)。
    public func snapshot() -> SimSnapshot {
        var s = camera.snapshot()
        s.ble = BleSummary(ble.snapshot())
        s.rtmp = RtmpSummary(rtmp.status())
        return s
    }

    /// 等 rig 队列上已排的联动做完(测试用)。
    func drain() {
        queue.sync {}
    }

    // MARK: - 联动(都在 queue 上)

    private func applyBle(_ requested: BleCameraConfig) -> BleCameraConfig {
        var cam = camera.currentConfig
        var b = requested
        let wanted = CameraModel(b.model)
        if wanted != cam.model {
            cam.model = wanted
            camera.update(config: cam)
            events.add(.session, "联动 蓝牙设置改机型 → 相机机型 \(wanted.title)")
        }
        if b.cameraName != cam.name {
            events.add(.session, "联动 蓝牙身份 07/07 只跟相机名走(\(cam.name)), 忽略单独设的 \(b.cameraName); 要改请改相机名")
            b.cameraName = cam.name
        }
        ble.update(config: b)
        return b
    }

    /// 相机配置变了: 蓝牙的机型、身份跟上。读的是相机的最新配置, 回调排队晚到也不会退回旧值。
    private func followCamera() {
        let cam = camera.currentConfig
        var b = ble.currentConfig
        let model = BleCameraModel(cam.model)
        guard b.model != model || b.cameraName != cam.name else { return }
        if b.model != model {
            b.model = model
            events.add(.session, "联动 相机机型 \(cam.model.title) → 蓝牙广播名 \(b.advertisedName)")
        }
        if b.cameraName != cam.name {
            b.cameraName = cam.name
            events.add(.session, "联动 相机名 → 蓝牙身份 07/07 改为 \(cam.name)")
        }
        ble.update(config: b)
    }

    /// 蓝牙事件入口(蓝牙队列上调用): 转到 rig 队列处理, 不在蓝牙队列上同步等别人。
    func receive(_ event: BleCameraEvent) {
        queue.async { self.handle(event) }
    }

    private func handle(_ event: BleCameraEvent) {
        switch event {
        case .startStreaming(let request):
            startRtmp(for: request)
        case .stopStreaming:
            events.add(.session, "联动 蓝牙停止推流 → RTMP 停推")
            rtmp.stop()
        case .wifiSetup(let ssid, _, let result):
            // 密码不进日志
            guard result.joined else { return }
            events.add(.session, "联动 相机\"加入\" \(ssid)(Mac 本来就在局域网上, 不真的入网), 等 App 下发推流地址")
        case .stationJoined(let ssid):
            if camera.snapshot().listening {
                events.add(.session, "联动 相机\"加入\" \(ssid), App 接下来在局域网上找 DUML 假相机 \(camera.currentConfig.name)")
            } else {
                events.add(.error, "联动 相机\"加入\" \(ssid), 但 DUML 假相机没在运行, App 在局域网上找不到相机")
            }
        case .paired, .stationJoinFailed, .accessPointsPushed:
            break
        }
    }

    /// 按 App 经蓝牙下发的参数推 RTMP。分辨率认不出、帧率 0(= 相机默认)、码率 0 时用默认值。
    private func startRtmp(for request: BleStreamRequest) {
        var c = rtmp.currentConfig
        if let w = request.resolution.width, let h = request.resolution.height {
            c.width = w
            c.height = h
        }
        c.fps = request.fps > 0 ? Double(request.fps) : RtmpStreamConfig().fps
        if request.bitrateKbps > 0 { c.bitrateKbps = request.bitrateKbps }
        c.label = "\(request.model.title) RTMP"
        rtmp.update(config: c)
        events.add(.session, "联动 蓝牙开始推流 → RTMP \(c.width)x\(c.height) \(Int(c.fps))fps \(c.bitrateKbps)kbps → \(request.url)")
        if let codec = request.codec, !["H264", "AVC"].contains(codec.uppercased()) {
            events.add(.session, "联动 提示: App 要 \(codec), OsmoSim 只推 H.264")
        }
        if c.noise, c.bitrateKbps < 5000, c.width * c.height >= 1920 * 1080 {
            events.add(.session, "联动 提示: 1080p 开着噪点时实际码率下限约 5Mbps, 比 App 要的 \(c.bitrateKbps)kbps 高")
        }
        if !rtmp.start(url: request.url) {
            events.add(.error, "联动 蓝牙下发的推流地址无效, RTMP 没推: \(request.url)")
        }
    }
}

// MARK: - 机型对应

public extension BleCameraModel {
    init(_ model: CameraModel) {
        switch model {
        case .pocket3: self = .p3
        case .pocket4: self = .p4
        case .action5Pro: self = .a5p
        }
    }
}

public extension CameraModel {
    init(_ model: BleCameraModel) {
        switch model {
        case .p3: self = .pocket3
        case .p4: self = .pocket4
        case .a5p: self = .action5Pro
        }
    }
}

// MARK: - 状态摘要(GET /status 里的 ble / rtmp)

public struct BleSummary: Codable, Equatable {
    public var running: Bool
    public var bluetooth: String
    public var authorization: String
    public var advertising: Bool
    public var advertisedName: String
    public var model: BleCameraModel
    public var subscribers: Int
    /// 协商出的通知上限(ATT MTU - 3); < 256 时 App 不可用。
    public var maximumUpdateValueLength: Int?
    public var paired: Bool
    public var streaming: Bool
    public var streamUrl: String?
    public var wifiRole: String
    public var lastSsid: String?

    public init(_ s: BlePeripheralSnapshot) {
        running = s.running
        bluetooth = s.bluetooth
        authorization = s.authorization
        advertising = s.advertising
        advertisedName = s.advertisedName
        model = s.config.model
        subscribers = s.subscribers
        maximumUpdateValueLength = s.maximumUpdateValueLength
        paired = s.camera.paired
        streaming = s.camera.streaming
        streamUrl = s.camera.stream?.url
        wifiRole = s.camera.wifiRole
        lastSsid = s.camera.lastSsid
    }
}

public struct RtmpSummary: Codable, Equatable {
    public var state: RtmpPublisherState
    public var url: String?
    public var connections: Int
    public var reconnects: Int
    public var publishes: Int
    public var totalPublishes: Int
    public var fps: Int
    public var kbps: Int
    public var videoFramesDropped: Int
    public var audioFramesDropped: Int
    public var lastError: String?
    public var activeFaults: [String: Double]
    public var jitterMs: Int

    public init(_ s: RtmpPublisherStatus) {
        state = s.state
        url = s.url
        connections = s.connections
        reconnects = s.reconnects
        publishes = s.publishes
        totalPublishes = s.totalPublishes
        fps = s.fps
        kbps = s.kbps
        videoFramesDropped = s.videoFramesDropped
        audioFramesDropped = s.audioFramesDropped
        lastError = s.lastError
        activeFaults = s.activeFaults
        jitterMs = s.jitterMs
    }
}
