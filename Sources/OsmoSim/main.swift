import Foundation
import OsmoSimCore

// 两种跑法:
//   OsmoSim                                  打开界面(手动 + 自动)
//   OsmoSim --list-matrix [--seed N]         列出表现矩阵用例
//   OsmoSim --headless [--scenario <文件|内置名>] [--name <相机名>] [--port <控制口>] [--ble]
//                                            无界面: 起假相机与控制口; 带 --scenario 时跑完即退出, 退出码 0 = 通过
//                                            --ble: 同时起蓝牙外设(广播 OsmoSim-<机型>-<编号>), App 经蓝牙下发推流地址后
//                                            RTMP 跟着推; 蓝牙权限记在终端名下, 第一次会弹窗
let arguments = CommandLine.arguments

func argument(_ name: String) -> String? {
    guard let i = arguments.firstIndex(of: name), i + 1 < arguments.count else { return nil }
    return arguments[i + 1]
}

// OsmoSim --list-matrix [--seed N]          只列出表现矩阵的用例, 不起相机
if arguments.contains("--list-matrix") {
    let cases = Matrix.cases(seed: UInt64(argument("--seed") ?? "1") ?? 1)
    for c in cases { print("#\(c.index) \(c.title)") }
    print("共 \(cases.count) 个")
    exit(0)
}

if arguments.contains("--headless") {
    let rig = SimRig()
    rig.events.echoToStdout = true
    if let name = argument("--name") {
        var c = rig.camera.currentConfig
        c.name = name
        rig.camera.update(config: c)
    }
    let runner = ScenarioRunner(rig: rig)
    let server = ControlServer(rig: rig, runner: runner, port: UInt16(argument("--port") ?? "") ?? 8730)
    rig.start()
    if arguments.contains("--ble") { rig.startBle() }
    server.start()
    if let target = argument("--scenario") {
        let scenario: Scenario?
        if let builtin = BuiltinScenarios.all.first(where: { $0.name == target }) {
            scenario = builtin
        } else if let data = FileManager.default.contents(atPath: target) {
            scenario = try? JSONDecoder().decode(Scenario.self, from: data)
        } else {
            scenario = nil
        }
        guard let scenario else {
            print("找不到场景: \(target)。内置: \(BuiltinScenarios.all.map(\.name))")
            exit(2)
        }
        runner.run(scenario) { state in
            for r in state.results {
                print(String(format: "%@ %@ (%.1fs) %@", r.passed ? "✓" : "✗", r.title, r.elapsed, r.detail))
            }
            exit(state.passed == true ? 0 : 1)
        }
    }
    dispatchMain()
} else {
    OsmoSimApp.main()
}
