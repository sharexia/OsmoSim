import CoreBluetooth
import Foundation

/// Mac 作 BLE 外设扮演 DJI 相机, 让手机上的真 App 走相机的真实蓝牙流程(配对、RTMP 推流链、低延迟入网、Wi-Fi 扫描)。
///
/// GATT 与真相机一致: 服务 FFF0, FFF4 通知(相机 → App), FFF5 写(App → 相机, App 用 writeWithoutResponse)。
/// 广播只能放本地名与服务 UUID(macOS 外设放不了厂商数据), 所以广播名固定为 `OsmoSim-<机型>-<编号>`,
/// App 的 Debug 规则按这个名字认机型。
///
/// 协议逻辑全在 `BleCameraProtocol`, 这里只做: 广播、收写入拼帧、按 MTU 分片发通知(发不出去就排队)、驱动计时。
/// 线程: 所有状态只在 `queue` 上读写; 公开方法可在任意线程调用。事件回调在内部队列上执行。
public final class BlePeripheral: NSObject, @unchecked Sendable {
    public static let serviceUUID = CBUUID(string: "FFF0")
    public static let notifyUUID = CBUUID(string: "FFF4")
    public static let writeUUID = CBUUID(string: "FFF5")
    /// App 核心库要求单次可写 ≥ 256 字节(ATT MTU ≥ 259), 不够 Android 端直接放弃连接。
    public static let minimumUsableLength = 256

    public let events: EventLog

    private let queue = DispatchQueue(label: "osmosim.ble")
    private let engine: BleCameraProtocol
    private var manager: CBPeripheralManager?
    private var notifyCharacteristic: CBMutableCharacteristic?
    private var serviceAdded = false
    private var addingService = false
    private var running = false
    private var advertising = false
    private var advertisedName = ""
    private var subscribers: [UUID: CBCentral] = [:]
    private var seenCentrals: Set<UUID> = []
    private var assemblers: [UUID: DumlStreamAssembler] = [:]
    /// 待发的通知分片。updateValue 返回 false(发送队列满)时留在这里, 等 isReady 回调再发。
    private var outbox: [Data] = []
    private var timer: DispatchSourceTimer?
    private var eventHandler: ((BleCameraEvent) -> Void)?

    // ── 计数 ──
    private var writesIn = 0
    private var bytesIn = 0
    private var framesIn = 0
    private var badFrames = 0
    private var framesOut = 0
    private var chunksOut = 0
    private var backpressureHits = 0
    private var droppedNoSubscriber = 0

    public init(events: EventLog = EventLog(), config: BleCameraConfig = BleCameraConfig()) {
        self.events = events
        self.engine = BleCameraProtocol(config: config)
        super.init()
    }

    // MARK: - 公开接口

    /// 事件回调(配对、配网、开始 / 停止推流、入网……), 在内部队列上执行。
    public func setEventHandler(_ handler: ((BleCameraEvent) -> Void)?) {
        queue.async { self.eventHandler = handler }
    }

    public func start() {
        queue.async { self.startOnQueue() }
    }

    public func stop() {
        queue.async { self.stopOnQueue() }
    }

    public var currentConfig: BleCameraConfig {
        queue.sync { engine.config }
    }

    /// 改设置即时生效; 机型或编号变了会以新名字重新广播。
    public func update(config: BleCameraConfig) {
        queue.async {
            let oldName = self.engine.config.advertisedName
            self.engine.update(config: config)
            guard config.advertisedName != oldName else { return }
            self.events.add(.session, "BLE 广播名改为 \(config.advertisedName)")
            if self.advertising || self.serviceAdded {
                self.manager?.stopAdvertising()
                self.advertising = false
                self.startAdvertising()
            }
        }
    }

    /// 相机复位: 忘掉配对、回到 AP 角色、停止推流(连接保持)。
    public func resetCamera() {
        queue.async { self.handle(self.engine.resetCamera(now: Self.now())) }
    }

    public func snapshot() -> BlePeripheralSnapshot {
        queue.sync {
            var s = BlePeripheralSnapshot()
            s.running = running
            s.bluetooth = Self.describe(manager?.state)
            s.authorization = Self.describeAuthorization()
            s.advertising = advertising
            s.advertisedName = advertisedName.isEmpty ? engine.config.advertisedName : advertisedName
            s.subscribers = subscribers.count
            s.maximumUpdateValueLength = subscribers.values.map(\.maximumUpdateValueLength).min()
            s.writesIn = writesIn
            s.bytesIn = bytesIn
            s.framesIn = framesIn
            s.badFrames = badFrames
            s.framesOut = framesOut
            s.chunksOut = chunksOut
            s.queuedChunks = outbox.count
            s.backpressureHits = backpressureHits
            s.droppedNoSubscriber = droppedNoSubscriber
            s.camera = engine.snapshot
            s.config = engine.config
            return s
        }
    }

    // MARK: - 启停

    private func startOnQueue() {
        guard !running else { return }
        if !Self.bluetoothUsageDeclared {
            events.add(.error, "BLE 没启动: Info.plist 缺 NSBluetoothAlwaysUsageDescription(见 scripts/make-app.sh)")
            return
        }
        switch CBPeripheralManager.authorization {
        case .denied, .restricted:
            events.add(.error, "BLE 没有蓝牙权限: 系统设置 → 隐私与安全性 → 蓝牙 里允许 OsmoSim")
        default:
            break
        }
        running = true
        if let manager {
            if manager.state == .poweredOn { setUpService() }
        } else {
            // 首次创建会触发系统的蓝牙权限弹窗; 状态回调里再建服务
            manager = CBPeripheralManager(delegate: self, queue: queue,
                                          options: [CBPeripheralManagerOptionShowPowerAlertKey: true])
        }
        startTimer()
    }

    private func stopOnQueue() {
        guard running else { return }
        running = false
        timer?.cancel()
        timer = nil
        manager?.stopAdvertising()
        // 移除服务后已连的 App 拿不到特征, 相当于断开(外设没有主动断开中心的 API)
        manager?.removeAllServices()
        serviceAdded = false
        addingService = false
        advertising = false
        notifyCharacteristic = nil
        dropAllCentrals(reason: "BLE 已停止")
        events.add(.session, "BLE 外设已停止")
    }

    private func startTimer() {
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        // 20ms 粒度足够: 回包延迟是百毫秒级, 状态包 1 秒一次
        t.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(5))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func tick() {
        guard running else { return }
        if let due = engine.nextDue, due <= Self.now() {
            handle(engine.poll(now: Self.now()))
        }
        flush()
    }

    private func setUpService() {
        guard running, let manager, !serviceAdded, !addingService else { return }
        let notify = CBMutableCharacteristic(type: Self.notifyUUID, properties: [.notify], value: nil, permissions: [.readable])
        let write = CBMutableCharacteristic(type: Self.writeUUID, properties: [.write, .writeWithoutResponse],
                                            value: nil, permissions: [.writeable])
        let service = CBMutableService(type: Self.serviceUUID, primary: true)
        service.characteristics = [notify, write]
        notifyCharacteristic = notify
        addingService = true
        manager.add(service)
    }

    private func startAdvertising() {
        guard running, serviceAdded, let manager, manager.state == .poweredOn else { return }
        let name = engine.config.advertisedName
        advertisedName = name
        manager.startAdvertising([
            CBAdvertisementDataLocalNameKey: name,
            CBAdvertisementDataServiceUUIDsKey: [Self.serviceUUID],
        ])
    }

    private func dropAllCentrals(reason: String) {
        let hadSubscribers = !subscribers.isEmpty
        subscribers.removeAll()
        assemblers.removeAll()
        seenCentrals.removeAll()
        outbox.removeAll()
        if hadSubscribers {
            events.add(.session, "BLE \(reason), 视为 App 断开")
            handle(engine.disconnect(now: Self.now()))
        }
    }

    // MARK: - 收发

    private func ingest(_ data: Data, from central: CBCentral) {
        let id = central.identifier
        writesIn += 1
        bytesIn += data.count
        if seenCentrals.insert(id).inserted {
            events.add(.net, "BLE App 开始写入 FFF5(\(Self.short(id)), 可用通知长度 \(central.maximumUpdateValueLength))")
        }
        var assembler = assemblers[id] ?? DumlStreamAssembler()
        let now = Self.now()
        let frames = assembler.append(data, now: now)
        assemblers[id] = assembler
        for raw in frames {
            guard let (frame, _) = DumlFrame.decode(raw, at: 0) else {
                badFrames += 1
                events.add(.error, "BLE 收到坏帧(CRC / 长度不对) \(raw.count) 字节: \(raw.prefix(24).hex)")
                continue
            }
            framesIn += 1
            handle(engine.receive(frame, now: now))
        }
    }

    private func handle(_ outputs: [BleOutput]) {
        for output in outputs {
            switch output {
            case .notify(let frame):
                send(frame)
            case .event(let event):
                eventHandler?(event)
            case .log(let kind, let text):
                events.add(kind, "BLE " + text)
            }
        }
    }

    /// 一帧按分片长度切开排进发送队列。真相机长帧按 248 字节分片, 不足一片的短帧原样一片。
    private func send(_ frame: Data) {
        guard !subscribers.isEmpty else {
            droppedNoSubscriber += 1
            return
        }
        framesOut += 1
        let mtuLimit = subscribers.values.map(\.maximumUpdateValueLength).min() ?? 20
        let chunk = max(20, min(engine.config.notifyChunkBytes, mtuLimit))
        var offset = 0
        let bytes = [UInt8](frame)
        while offset < bytes.count {
            let end = min(offset + chunk, bytes.count)
            outbox.append(Data(bytes[offset..<end]))
            offset = end
        }
        flush()
    }

    private func flush() {
        guard let manager, let characteristic = notifyCharacteristic, !outbox.isEmpty else { return }
        guard !subscribers.isEmpty else {
            outbox.removeAll()
            return
        }
        while let chunk = outbox.first {
            guard manager.updateValue(chunk, for: characteristic, onSubscribedCentrals: nil) else {
                // 系统发送队列满, 等 peripheralManagerIsReady(toUpdateSubscribers:) 再续
                backpressureHits += 1
                return
            }
            outbox.removeFirst()
            chunksOut += 1
        }
    }

    // MARK: - 工具

    static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    static func short(_ id: UUID) -> String { String(id.uuidString.prefix(8)) }

    /// 打成 .app 却没声明蓝牙用途时, 系统一碰 CoreBluetooth 就杀进程; 命令行运行时权限记在终端名下, 不受影响。
    static var bluetoothUsageDeclared: Bool {
        Bundle.main.bundleURL.pathExtension != "app"
            || Bundle.main.object(forInfoDictionaryKey: "NSBluetoothAlwaysUsageDescription") != nil
    }

    /// 只读权限状态, 不弹窗; 没声明用途时不去碰 CoreBluetooth。
    static func describeAuthorization() -> String {
        guard bluetoothUsageDeclared else { return "missingUsageDescription" }
        switch CBPeripheralManager.authorization {
        case .allowedAlways: return "allowedAlways"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "notDetermined"
        @unknown default: return "unknown"
        }
    }

    static func describe(_ state: CBManagerState?) -> String {
        guard let state else { return "notStarted" }
        switch state {
        case .poweredOn: return "poweredOn"
        case .poweredOff: return "poweredOff"
        case .unauthorized: return "unauthorized"
        case .unsupported: return "unsupported"
        case .resetting: return "resetting"
        case .unknown: return "unknown"
        @unknown default: return "unknown"
        }
    }
}

// MARK: - CBPeripheralManagerDelegate(都在 queue 上回调)

extension BlePeripheral: CBPeripheralManagerDelegate {
    public func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        events.add(peripheral.state == .poweredOn ? .net : .error, "BLE 蓝牙状态: \(Self.describe(peripheral.state))")
        guard peripheral.state == .poweredOn else {
            // 关蓝牙 / 重置后系统清掉了已加的服务, 回到 poweredOn 时重建
            serviceAdded = false
            addingService = false
            advertising = false
            dropAllCentrals(reason: "蓝牙不可用")
            return
        }
        setUpService()
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        addingService = false
        if let error {
            events.add(.error, "BLE 添加 GATT 服务失败: \(error.localizedDescription)")
            return
        }
        serviceAdded = true
        startAdvertising()
    }

    public func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        if let error {
            advertising = false
            events.add(.error, "BLE 广播失败: \(error.localizedDescription)")
            return
        }
        advertising = true
        events.add(.net, "BLE 开始广播: \(advertisedName) + 服务 FFF0(\(engine.config.model.title))")
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                                  didSubscribeTo characteristic: CBCharacteristic) {
        guard characteristic.uuid == Self.notifyUUID else { return }
        let first = subscribers.isEmpty
        subscribers[central.identifier] = central
        let length = central.maximumUpdateValueLength
        events.add(.net, "BLE App 订阅 FFF4(\(Self.short(central.identifier)), 可用通知长度 \(length))")
        if length < Self.minimumUsableLength {
            // 通知与写入共用协商出的 MTU: 这个值偏小说明 App 那侧可写长度同样不够
            events.add(.error, "BLE 协商出的 MTU 偏小(可用 \(length) < \(Self.minimumUsableLength)), Android 端会以 MTU 不足放弃连接")
        }
        if first { handle(engine.connect(now: Self.now())) }
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                                  didUnsubscribeFrom characteristic: CBCharacteristic) {
        guard characteristic.uuid == Self.notifyUUID else { return }
        subscribers.removeValue(forKey: central.identifier)
        assemblers.removeValue(forKey: central.identifier)
        seenCentrals.remove(central.identifier)
        events.add(.net, "BLE App 取消订阅 / 断开(\(Self.short(central.identifier)))")
        guard subscribers.isEmpty else { return }
        outbox.removeAll()
        handle(engine.disconnect(now: Self.now()))
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard let first = requests.first else { return }
        // 一批请求要么全收要么全拒(CoreBluetooth 约定只回第一条)
        guard requests.allSatisfy({ $0.characteristic.uuid == Self.writeUUID && $0.value != nil }) else {
            peripheral.respond(to: first, withResult: .writeNotPermitted)
            return
        }
        // writeWithoutResponse 不需要应答, 带应答的写必须回; 回第一条对两者都无害
        peripheral.respond(to: first, withResult: .success)
        for request in requests {
            if let value = request.value { ingest(value, from: request.central) }
        }
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        peripheral.respond(to: request, withResult: .readNotPermitted)
    }

    public func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        flush()
    }
}

// MARK: - 状态快照

public struct BlePeripheralSnapshot: Codable, Equatable {
    public var running = false
    /// poweredOn / poweredOff / unauthorized / unsupported / resetting / unknown / notStarted
    public var bluetooth = "notStarted"
    /// 蓝牙权限: allowedAlways / denied / restricted / notDetermined / missingUsageDescription(.app 缺用途说明)
    public var authorization = "notDetermined"
    public var advertising = false
    public var advertisedName = ""
    /// 订阅了 FFF4 的 App 数(= 连着的手机数)。
    public var subscribers = 0
    /// 协商出的通知上限(ATT MTU - 3); 小于 256 时 Android 端会放弃连接。
    public var maximumUpdateValueLength: Int?
    public var writesIn = 0
    public var bytesIn = 0
    public var framesIn = 0
    public var badFrames = 0
    public var framesOut = 0
    public var chunksOut = 0
    public var queuedChunks = 0
    public var backpressureHits = 0
    /// 没人订阅时要发的帧(被丢弃)。
    public var droppedNoSubscriber = 0
    public var camera = BleCameraSnapshot()
    public var config = BleCameraConfig()

    public init() {}
}
