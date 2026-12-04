import AppKit
import OsmoSimCore
import SwiftUI

struct OsmoSimApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = SimModel()

    var body: some Scene {
        WindowGroup("OsmoSim") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 1100, minHeight: 720)
        }
        .windowResizability(.contentMinSize)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // SPM 可执行文件默认是后台进程: 显式设成普通 App 才有 Dock 图标与前台窗口
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

/// 界面状态: 每 0.25s 从引擎拉一次快照与新事件。所有改动经引擎的公开方法下发。
@MainActor
final class SimModel: ObservableObject {
    /// 假相机 + 蓝牙外设 + RTMP 推流端, 联动在 SimRig 里做。
    let rig = SimRig()
    var camera: FakeCamera { rig.camera }
    let runner: ScenarioRunner
    let server: ControlServer

    @Published var snapshot = SimSnapshot()
    @Published var config = CameraConfig()
    @Published var events: [SimEvent] = []
    @Published var scenario = ScenarioState()
    @Published var preview: CGImage?
    @Published var running = false
    @Published var pulseSeconds: Double = 8
    @Published var rebootSeconds: Double = 10

    // ── 蓝牙 / RTMP ──
    @Published var bleSnapshot = BlePeripheralSnapshot()
    @Published var bleConfig = BleCameraConfig()
    @Published var rtmpStatus = RtmpPublisherStatus()
    @Published var rtmpPreview: CGImage?
    @Published var rtmpPulseSeconds: Double = 8
    /// 手动推流地址(不经蓝牙时用), 填手机上 App 的 RTMP 地址。
    @Published var rtmpUrl = ""

    private var lastEventId = 0
    private var timer: Timer?
    /// 刚改过的故障在这段时间内以本地值为准, 避免轮询回来的旧值把开关弹回去。
    private var localFaults: FaultState?
    private var localFaultsUntil = Date.distantPast

    init() {
        runner = ScenarioRunner(rig: rig)
        server = ControlServer(rig: rig, runner: runner)
        config = rig.camera.currentConfig
        bleConfig = rig.ble.currentConfig
        server.start()
        start()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
    }

    /// 启动假相机(之前开过蓝牙的话蓝牙一起起)。
    func start() {
        rig.start()
        running = true
    }

    /// 假相机、蓝牙、RTMP 三样都停。
    func stop() {
        rig.stop()
        running = false
    }

    func bleBinding<T>(_ keyPath: WritableKeyPath<BleCameraConfig, T>) -> Binding<T> {
        Binding(
            get: { self.bleConfig[keyPath: keyPath] },
            set: { value in
                var c = self.bleConfig
                c[keyPath: keyPath] = value
                self.bleConfig = self.rig.updateBle(config: c)
            }
        )
    }

    /// RTMP 设置的读改写(噪点等); 码率、抖动走推流端的专用方法, 有日志与提示。
    func updateRtmp(_ change: (inout RtmpStreamConfig) -> Void) {
        var c = rig.rtmp.currentConfig
        change(&c)
        rig.rtmp.update(config: c)
    }

    var faults: FaultState {
        if let localFaults, Date() < localFaultsUntil { return localFaults }
        return snapshot.faults
    }

    func setFaults(_ f: FaultState) {
        localFaults = f
        localFaultsUntil = Date().addingTimeInterval(0.6)
        camera.set(faults: f)
        objectWillChange.send()
    }

    func fault<T>(_ keyPath: WritableKeyPath<FaultState, T>) -> Binding<T> {
        Binding(
            get: { self.faults[keyPath: keyPath] },
            set: { value in
                var f = self.faults
                f[keyPath: keyPath] = value
                self.setFaults(f)
            }
        )
    }

    /// 换到同网卡的另一个地址; 没有别名地址时在事件里提示怎么加。
    func moveIp(seconds: Double) {
        guard let target = camera.alternateAddress() else {
            camera.events.add(.error, "相机换 IP: Mac 同一块网卡上只有一个地址, 先 sudo ifconfig en0 alias <同网段空闲 IP> 255.255.255.255")
            return
        }
        camera.moveAddress(to: target, outage: seconds)
    }

    func configBinding<T>(_ keyPath: WritableKeyPath<CameraConfig, T>) -> Binding<T> {
        Binding(
            get: { self.config[keyPath: keyPath] },
            set: { value in
                self.config[keyPath: keyPath] = value
                self.camera.update(config: self.config)
            }
        )
    }

    func rotate() {
        var c = config
        (c.width, c.height) = (c.height, c.width)
        config = c
        camera.update(config: c)
    }

    func clearEvents() {
        events.removeAll()
    }

    private func poll() {
        snapshot = camera.snapshot()
        preview = camera.preview
        bleSnapshot = rig.ble.snapshot()
        if bleSnapshot.config != bleConfig { bleConfig = bleSnapshot.config }
        rtmpStatus = rig.rtmp.status()
        rtmpPreview = rtmpStatus.state == .idle ? nil : rig.rtmp.preview
        scenario = runner.currentState
        let current = camera.currentConfig
        if current != config { config = current }
        let fresh = camera.events.since(lastEventId, limit: 2000)
        if let last = fresh.last {
            lastEventId = last.id
            events.append(contentsOf: fresh)
            if events.count > 3000 { events.removeFirst(events.count - 3000) }
        }
    }
}
