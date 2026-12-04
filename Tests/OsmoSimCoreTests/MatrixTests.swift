import Network
import XCTest
@testable import OsmoSimCore

final class MatrixTests: XCTestCase {
    /// 任意两个维度的任意取值组合都必须至少出现在一个用例里, 这是矩阵能代替"逐个事件模拟"的前提。
    func testPairwiseCoversEveryPair() {
        let sizes = Matrix.sizes
        var rng = SplitMix64(seed: 1)
        let rows = Pairwise.generate(sizes: sizes, rng: &rng)
        var covered = Set<Pairwise.Pair>()
        for row in rows { covered.formUnion(Pairwise.pairs(of: row)) }
        for i in 0..<sizes.count {
            for j in (i + 1)..<sizes.count {
                for a in 0..<sizes[i] {
                    for b in 0..<sizes[j] {
                        XCTAssertTrue(covered.contains(.init(i: i, a: a, j: j, b: b)), "漏了 维度\(i)=\(a) × 维度\(j)=\(b)")
                    }
                }
            }
        }
        // 下限是最大两维之积(形态 11 × 恢复条件 5 = 55); 贪心结果不应比下限多太多
        XCTAssertLessThanOrEqual(rows.count, 70)
    }

    func testSameSeedSameCases() {
        XCTAssertEqual(Matrix.cases(seed: 7), Matrix.cases(seed: 7))
        XCTAssertNotEqual(Matrix.cases(seed: 7), Matrix.cases(seed: 8))
    }

    func testEveryGarbageKindBuilds() {
        for kind in GarbageKind.allCases {
            for _ in 0..<50 {
                let d = FakeCamera.garbagePacket(kind, session: 0x1234, videoSeq: 0x0010, frameNo: 3)
                XCTAssertFalse(d.isEmpty, "\(kind) 造出空包")
                XCTAssertLessThanOrEqual(d.count, 1500, "\(kind) 超过一个 UDP 包的常见上限")
                if kind == .truncated { XCTAssertLessThan(d.count, 20) }
                if kind == .foreignSession { XCTAssertNotEqual(d.u16LE(2), 0x1234) }
                if kind == .staleSeq { XCTAssertEqual(d.u16LE(4), UInt16(0x0010) &- 0x4000) }
            }
        }
    }

    /// 换 IP 靠"只在一个地址上监听": 绑 127.0.0.1 后, 从本机另一个地址连同一端口必须被拒。
    func testBindAddressRejectsOtherAddresses() throws {
        guard let other = FakeCamera.localIPv4().first(where: { $0.0.hasPrefix("en") })?.1 else {
            throw XCTSkip("没有 en 网卡地址")
        }
        let camera = FakeCamera()
        var config = CameraConfig()
        config.tcpPort = 17_001
        config.udpPort = 19_004
        config.bindAddress = "127.0.0.1"
        camera.update(config: config)
        camera.start()
        defer { camera.stop() }
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertTrue(tcpConnects(host: "127.0.0.1", port: 17_001), "绑定地址上应能连上")
        XCTAssertFalse(tcpConnects(host: other, port: 17_001), "\(other) 不是绑定地址, 应连不上")
    }

    private func tcpConnects(host: String, port: UInt16) -> Bool {
        let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let done = DispatchSemaphore(value: 0)
        var ready = false
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready: ready = true; done.signal()
            case .failed, .waiting: done.signal()
            default: break
            }
        }
        conn.start(queue: .global())
        _ = done.wait(timeout: .now() + 3)
        conn.cancel()
        return ready
    }
}
