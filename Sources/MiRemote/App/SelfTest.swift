import AppKit
import Foundation
import CoreBluetooth
import CoreGraphics

// ponytail: CLT 不带 XCTest/Swift Testing，测试编进二进制用 --self-test 跑；装了 Xcode 后可迁回 testTarget

/// 测试内的标准 IMA ADPCM 编码器，与被测解码器共用步长/索引表，
/// 用来构造已知向量：正弦波 → 编码 → 解码 → 比对 RMS 误差。
private struct IMAEncoder {
    static let stepTable: [Int32] = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31,
        34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143,
        157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658,
        724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024,
        3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
        15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767
    ]
    static let indexTable: [Int] = [-1, -1, -1, -1, 2, 4, 6, 8]

    var predictor: Int32 = 0
    var stepIndex: Int = 0

    mutating func reset(predictor: Int16, stepIndex: Int) {
        self.predictor = Int32(predictor)
        self.stepIndex = min(max(stepIndex, 0), 88)
    }

    mutating func encodeNibble(_ sample: Int16) -> UInt8 {
        let step = IMAEncoder.stepTable[stepIndex]
        var diff = Int32(sample) - predictor
        var nibble: UInt8 = 0
        if diff < 0 { nibble = 0x08; diff = -diff }

        var tempStep = step
        if diff >= tempStep { nibble |= 0x04; diff -= tempStep }
        tempStep >>= 1
        if diff >= tempStep { nibble |= 0x02; diff -= tempStep }
        tempStep >>= 1
        if diff >= tempStep { nibble |= 0x01 }

        var predDiff = step >> 3
        if nibble & 4 != 0 { predDiff += step }
        if nibble & 2 != 0 { predDiff += step >> 1 }
        if nibble & 1 != 0 { predDiff += step >> 2 }
        predictor += (nibble & 0x08 != 0) ? -predDiff : predDiff
        predictor = min(max(predictor, -32768), 32767)

        stepIndex += IMAEncoder.indexTable[Int(nibble & 0x07)]
        stepIndex = min(max(stepIndex, 0), 88)
        return nibble
    }

    mutating func encode(_ samples: [Int16]) -> Data {
        var data = Data()
        var i = 0
        while i + 1 < samples.count {
            let hi = encodeNibble(samples[i])
            let lo = encodeNibble(samples[i + 1])
            data.append((hi << 4) | lo)
            i += 2
        }
        return data
    }
}

private func rms(_ a: [Int16], _ b: [Int16]) -> Double {
    precondition(a.count == b.count)
    var acc = 0.0
    for i in 0..<a.count {
        let d = Double(a[i]) - Double(b[i])
        acc += d * d
    }
    return (a.isEmpty ? 0 : (acc / Double(a.count)).squareRoot())
}

private final class RecordingPCMSink: PCMSink {
    private(set) var startCount = 0
    private(set) var writeCount = 0
    private(set) var stopCount = 0

    func streamStarted(sampleRate: Double) { startCount += 1 }
    func write(_ samples: [Int16]) { writeCount += 1 }
    func streamStopped() { stopCount += 1 }
}

enum SelfTest {
    private static var failures = 0

    private static func expect(_ cond: Bool, _ name: String, _ detail: String = "") {
        if cond {
            print("  ok  \(name)")
        } else {
            failures += 1
            print("FAIL  \(name)\(detail.isEmpty ? "" : " — \(detail)")")
        }
    }

    static func run() -> Int32 {
        // 1. 正弦波 round-trip：RMS 误差应在满量程 5% 以内
        do {
            let n = 4000
            var sine = [Int16]()
            let amp = 20000.0
            for i in 0..<n {
                sine.append(Int16(amp * sin(2.0 * Double.pi * Double(i) * 300.0 / 16000.0)))
            }
            var enc = IMAEncoder()
            enc.reset(predictor: sine[0], stepIndex: 0)
            let encoded = enc.encode(sine)
            let dec = ADPCMDecoder()
            dec.reset(predictor: sine[0], stepIndex: 0)
            let decoded = dec.decode(encoded)
            expect(decoded.count == encoded.count * 2, "sine 解码样本数")
            let error = rms(Array(sine.prefix(decoded.count)), decoded)
            expect(error / 65535.0 < 0.05, "sine RMS 误差", "rms=\(error)")
        }

        // 2. reset 后从同步值继续解码
        do {
            var enc = IMAEncoder()
            enc.reset(predictor: 1000, stepIndex: 10)
            let samples: [Int16] = [1200, 1500, 900, 300, -200, -800, -100, 400]
            let encoded = enc.encode(samples)
            let dec = ADPCMDecoder()
            dec.reset(predictor: -5000, stepIndex: 50)
            _ = dec.decode(Data([0x12, 0x34, 0x56]))
            dec.reset(predictor: 1000, stepIndex: 10)
            let decoded = dec.decode(encoded)
            expect(rms(samples, decoded) < 200, "resync 闭环误差")
        }

        // 3. nibble 顺序：高 nibble 先解
        do {
            let dec = ADPCMDecoder()
            dec.reset(predictor: 0, stepIndex: 0)
            let decoded = dec.decode(Data([0xAB]))
            expect(decoded.count == 2, "0xAB 解出两样本")
            expect(decoded.count == 2 && decoded[0] < 0, "高 nibble 0xA 先解出负样本")
            var predictor: Int32 = 0
            var stepIndex = 0
            func ref(_ nib: UInt8) -> Int16 {
                let step = IMAEncoder.stepTable[stepIndex]
                var diff = step >> 3
                if nib & 4 != 0 { diff += step }
                if nib & 2 != 0 { diff += step >> 1 }
                if nib & 1 != 0 { diff += step >> 2 }
                predictor += (nib & 0x08 != 0) ? -diff : diff
                predictor = min(max(predictor, -32768), 32767)
                stepIndex += IMAEncoder.indexTable[Int(nib & 0x07)]
                stepIndex = min(max(stepIndex, 0), 88)
                return Int16(predictor)
            }
            expect(decoded[0] == ref(0xA) && decoded[1] == ref(0xB), "nibble 逐步参考对照")
        }

        // 4. FrameAccumulator：1 字节一包
        do {
            var acc = FrameAccumulator(frameSize: 4)
            var frames = [Data]()
            for b in [UInt8(1), 2, 3, 4, 5, 6, 7, 8, 9] {
                frames.append(contentsOf: acc.append(Data([b])))
            }
            expect(frames.count == 2 && Array(frames[0]) == [1, 2, 3, 4] && Array(frames[1]) == [5, 6, 7, 8],
                   "FrameAccumulator 逐字节重组")
        }

        // 5. FrameAccumulator：粘包 + 余量
        do {
            var acc = FrameAccumulator(frameSize: 3)
            let frames = acc.append(Data([1, 2, 3, 4, 5, 6, 7]))
            let more = acc.append(Data([8, 9]))
            expect(frames.count == 2 && Array(frames[0]) == [1, 2, 3] && Array(frames[1]) == [4, 5, 6]
                   && more.count == 1 && Array(more[0]) == [7, 8, 9], "FrameAccumulator 粘包/余量")
        }

        // 6. stepIndex 上界 clamp
        do {
            let dec = ADPCMDecoder()
            dec.reset(predictor: 0, stepIndex: 80)
            let decoded = dec.decode(Data(repeating: 0x77, count: 50))
            expect(decoded.count == 100 && decoded.last == 32767, "stepIndex 上界 clamp + 样本饱和")
        }

        // 7. stepIndex 下界 clamp
        do {
            let dec = ADPCMDecoder()
            dec.reset(predictor: 0, stepIndex: -10)
            expect(dec.decode(Data([0x00, 0x00])).count == 4, "stepIndex 下界 clamp")
        }

        // 8. PCMPostprocessor 平滑跨批连续
        do {
            let pp = PCMPostprocessor(gainDB: 0)
            let b1 = pp.process([100, 200, 300])
            let b2 = pp.process([400, 500])
            expect(b1.count == 3 && b2.count == 2 && b2[0] == 300, "平滑跨批连续", "b2[0]=\(b2.first.map(String.init) ?? "-")")
        }

        // 9. PCMPostprocessor 增益 clamp
        do {
            let pp = PCMPostprocessor(gainDB: 40)
            let out = pp.process([1000, 1000, 1000])
            expect(out.count == 3 && out.last == 32767, "增益放大 clamp")
        }

        // 固件 2671 真机回归：这些字节来自同 VID/PID 遥控器的 GATT 抓包。
        // 测试直接调用 ATVVBridge 运行时采用的纯协议入口，锁住写入属性和字段偏移。
        do {
            expect(ATVVBridge.preferredWriteType(for: [.writeWithoutResponse]) == .withoutResponse,
                   "ATVV TX 遵循 writeWithoutResponse 特征属性")
            expect(ATVVBridge.preferredWriteType(for: [.write]) == .withResponse,
                   "ATVV TX 保留 write-with-response 回退")

            let caps2671: [UInt8] = [0x0B, 0x01, 0x00, 0x02, 0x00, 0x00, 0x78, 0x00, 0x00]
            let parsed2671 = ATVVBridge.parseCapabilities(caps2671)
            expect(parsed2671?.version == 0x0100
                   && parsed2671?.codecMask == 0x02
                   && parsed2671?.frameSize == 120,
                   "固件 2671 能力帧识别 16kHz/120B", "\(String(describing: parsed2671))")

            let capsV10: [UInt8] = [0x0B, 0x01, 0x00, 0x02, 0x03, 0x00, 0x78]
            expect(ATVVBridge.parseCapabilities(capsV10)?.codecMask == 0x02,
                   "ATVV v1 codec 字段只读 byte[3]")

            let capsLegacy: [UInt8] = [0x0B, 0x00, 0x01, 0x00, 0x02, 0x00, 0x78]
            expect(ATVVBridge.parseCapabilities(capsLegacy)?.codecMask == 0x02,
                   "旧版 CAPS codec 低字节布局仍兼容")

            let streamStart: [UInt8] = [0x04, 0x03, 0x02, 0x7A]
            expect(ATVVBridge.parseStreamSessionID(streamStart) == 0x7A,
                   "AUDIO_START stream ID 读取 byte[3]")

            let syncFrame: [UInt8] = [0x0A, 0x02, 0x00, 0x05, 0x12, 0x34, 0x21]
            let sync = ATVVBridge.parseSync(syncFrame)
            expect(sync?.predictor == Int16(0x1234) && sync?.stepIndex == 0x21,
                   "AUDIO_SYNC predictor/step 读取 byte[4...6]")

            expect(ATVVBridge.microphoneOpenCommand(version: 0x0100, codec: 0x02)
                   == [0x0C, 0x00], "ATVV v1 MIC_OPEN 布局")
            expect(ATVVBridge.microphoneCloseCommand(version: 0x0100, sessionID: 0x7A)
                   == [0x0D, 0x7A], "ATVV v1 MIC_CLOSE 使用单字节 stream ID")
        }

        // M2 模块自测
        expect(MappingEngine.selfCheck(), "MappingEngine 状态机自测")
        expect(MappingEngine.directionRepeatSelfCheck(), "方向键连发与权限失效自测")
        expect(MappingEngine.mouseScrollSelfCheck(), "鼠标滚轮短按、长按、松手和中断自测")
        expect(ActionRunner.selfCheck(), "ActionRunner 键表/修饰位自测")
        expect(WorkspaceActions.selfCheck(), "WorkspaceActions 工作区动作目录自测")
        expect(Set(KeyRemapper.entries.map(\.src)).isSuperset(of: [0x700000080, 0x700000081]),
               "音量键进入映射引擎（基础音量 / AI 数字 2、3）")

        do {
            let location = CGPoint(x: 137, y: 204)
            for (direction, delta) in [(MouseScroll.Direction.up, Int64(24)), (.down, -24)] {
                let scroll = MouseScroll(direction: direction, pixelsPerTick: 24)
                let event = ActionRunner.makeMouseScrollEvent(scroll, at: location)
                expect(event?.type == .scrollWheel && event?.location == location
                       && event?.getIntegerValueField(.scrollWheelEventIsContinuous) == 1
                       && event?.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == delta
                       && event?.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == 0,
                       "鼠标滚轮 \(direction) 生成指定坐标的垂直像素事件")
            }
            let d = JSONDecoder()
            expect(try d.decode(Action.self, from: Data(#"{"type":"mouse_scroll","direction":"up"}"#.utf8))
                       == .mouseScroll(MouseScroll(direction: .up)), "鼠标滚轮参数可省略")
            let limits = #"{"type":"mouse_scroll","direction":"down","pixelsPerTick":999,"repeatMs":-1}"#
            expect(try d.decode(Action.self, from: Data(limits.utf8))
                       == .mouseScroll(MouseScroll(direction: .down, pixelsPerTick: 120, repeatMs: 8)),
                   "鼠标滚轮参数限制在安全范围")
        } catch { expect(false, "鼠标滚轮配置解析", "\(error)") }

        // M4-1. Action JSON 编解码往返（全部新旧 case）
        do {
            let actions: [Action] = [
                .keyStroke(key: "a", mods: ["left_cmd"]), .system("mute"),
                .openApp("com.apple.Terminal"), .shell("true"), .voice,
                .layerMomentary(1), .layerToggle(2), .none,
                .windowCycle(scope: "app"), .windowCycle(scope: "global"),
                .tabJump(dir: 1, index: nil), .tabJump(dir: -1, index: nil), .tabJump(dir: nil, index: 3),
                .focusInput, .mouseMode, .jevNextPending, .jevVoiceCommand,
                .mouseScroll(MouseScroll(direction: .down, pixelsPerTick: 24, repeatMs: 32)),
                .macro(steps: [.action(.keyStroke(key: "return", mods: [])),
                               .delay(ms: 100), .text("hello 世界"),
                               .action(.macro(steps: [.text("x")]))]),
            ]
            var bad: String? = nil
            for a in actions {
                let back = try JSONDecoder().decode(Action.self, from: JSONEncoder().encode(a))
                if back != a { bad = "\(a)"; break }
            }
            expect(bad == nil, "Action JSON 往返", bad ?? "")
        } catch { expect(false, "Action JSON 往返", "\(error)") }

        // M4-2. 新格式 JSON 字面量解析（scope 省略默认 app；macro 混合步骤）
        do {
            let d = JSONDecoder()
            expect(try d.decode(Action.self, from: Data(#"{"type":"window_cycle"}"#.utf8))
                       == .windowCycle(scope: "app"), "window_cycle 无 scope 默认 app")
            expect(try d.decode(Action.self, from: Data(#"{"type":"tab_jump","index":2}"#.utf8))
                       == .tabJump(dir: nil, index: 2), "tab_jump index 模式解析")
            let macroJSON = #"{"type":"macro","steps":[{"type":"focus_input"},{"type":"delay","ms":50},{"type":"text","value":"hi"},{"type":"key_stroke","key":"return"}]}"#
            expect(try d.decode(Action.self, from: Data(macroJSON.utf8))
                       == .macro(steps: [.action(.focusInput), .delay(ms: 50), .text("hi"),
                                         .action(.keyStroke(key: "return", mods: []))]),
                   "macro 混合步骤 JSON 解析")
        } catch { expect(false, "M4 新格式 JSON 解析", "\(error)") }

        // M4-3. 旧配置 JSON 向后兼容（M2 生成的 config.json 结构原样解析）
        do {
            let legacy = #"""
            {"version":1,"settings":{"holdMs":350,"doubleMs":0},"profiles":{"global":{
              "ok":{"tap":{"type":"key_stroke","key":"return","mods":[]}},
              "menu":{"tap":{"type":"system","value":"mission_control"}},
              "tv":{"tap":{"type":"open_app","value":"com.apple.systempreferences"}},
              "voice":{"tap":{"type":"voice"}}}}}
            """#
            let cfg = try JSONDecoder().decode(MappingConfig.self, from: Data(legacy.utf8))
            expect(cfg.profiles["global"]?["ok"]?.tap == .keyStroke(key: "return", mods: [])
                   && cfg.profiles["global"]?["menu"]?.tap == .system("mission_control")
                   && cfg.profiles["global"]?["voice"]?.tap == .voice,
                   "旧配置 JSON 向后兼容")
        } catch { expect(false, "旧配置 JSON 向后兼容", "\(error)") }

        // M4-4. Macro 步骤序列纯逻辑（假 primitives 记录顺序与延时；嵌套限深 1 层）
        do {
            final class Recorder: MacroPrimitives {
                var log: [String] = []
                func perform(_ action: Action) { log.append("act(\(actionTag(action)))") }
                func typeText(_ text: String) { log.append("text(\(text))") }
                func wait(ms: Int) { log.append("wait(\(ms))") }
                private func actionTag(_ a: Action) -> String {
                    if case .keyStroke(let k, _) = a { return k }
                    return "?"
                }
            }
            let steps: [MacroStep] = [
                .action(.keyStroke(key: "a", mods: [])),
                .delay(ms: 50),
                .text("hi"),
                .action(.macro(steps: [.text("in"),
                                       .action(.macro(steps: [.text("deep")]))])), // 第 2 层应被忽略
            ]
            let rec = Recorder()
            MacroEngine.execute(steps, primitives: rec, depth: 0)
            expect(rec.log == ["act(a)", "wait(20)", "wait(50)", "wait(20)", "text(hi)",
                               "wait(20)", "text(in)", "wait(20)"],
                   "Macro 步骤顺序/间隔/嵌套限深", "\(rec.log)")
        }

        // M4-5. MouseMode 加速曲线纯函数
        expect(MouseMode.speed(afterSeconds: 0) == 4.0, "MouseMode 初速 4px/tick")
        expect(abs(MouseMode.speed(afterSeconds: 0.75) - 22.0) < 0.001, "MouseMode 中点 22px/tick")
        expect(MouseMode.speed(afterSeconds: 1.5) == 40.0, "MouseMode 1.5s 满速 40px/tick")
        expect(MouseMode.speed(afterSeconds: 10) == 40.0, "MouseMode 满速封顶")
        expect(MouseMode.speed(afterSeconds: -1) == 4.0, "MouseMode 负时长取初速")

        // M4-6. MouseMode 方向向量（对角线/相消）
        do {
            let d1 = MouseMode.delta(dirs: [.up, .right], speed: 10)
            expect(d1.dx == 10 && d1.dy == -10, "MouseMode 对角线向量")
            let d2 = MouseMode.delta(dirs: [.left, .right], speed: 10)
            expect(d2.dx == 0 && d2.dy == 0, "MouseMode 反向相消")
        }

        // M4-7. FocusInput 终端白名单判定
        expect(FocusInput.isTerminalApp("com.mitchellh.ghostty")
               && FocusInput.isTerminalApp("com.apple.Terminal")
               && FocusInput.isTerminalApp("com.googlecode.iterm2"), "FocusInput 终端白名单命中")
        expect(!FocusInput.isTerminalApp("com.google.Chrome")
               && !FocusInput.isTerminalApp(nil), "FocusInput 非终端/空 bundle 判非")
        let focusRoot = CGRect(x: 0, y: 0, width: 1200, height: 900)
        let sidebarSearch = FocusInput.candidateScore(
            role: "AXSearchField", label: "Search",
            frame: CGRect(x: 20, y: 80, width: 220, height: 32), rootFrame: focusRoot,
            focused: false, editable: true)
        let bottomComposer = FocusInput.candidateScore(
            role: "AXTextArea", label: "Message composer",
            frame: CGRect(x: 280, y: 720, width: 800, height: 120), rootFrame: focusRoot,
            focused: false, editable: true)
        expect(bottomComposer > sidebarSearch, "FocusInput 底部编辑区优先于侧栏搜索框")

        // M4-8. WindowSwitcher 纯逻辑（循环下标 + 全局目标挑选）
        expect(WindowSwitcher.nextIndex(after: 0, count: 3) == 1
               && WindowSwitcher.nextIndex(after: 2, count: 3) == 0
               && WindowSwitcher.nextIndex(after: 5, count: 0) == 0, "WindowSwitcher 循环下标")
        do {
            typealias W = WindowSwitcher.WindowInfo
            let wins = [W(pid: 1, windowID: 11, title: "front"),
                        W(pid: 2, windowID: 22, title: ""),
                        W(pid: 3, windowID: 33, title: "titled")]
            expect(WindowSwitcher.pickGlobalTarget(wins)?.windowID == 33, "全局切换有标题优先")
            expect(WindowSwitcher.pickGlobalTarget([wins[0], wins[1]])?.windowID == 22, "全局切换无标题兜底")
            expect(WindowSwitcher.pickGlobalTarget([wins[0]]) == nil, "单窗口不切换")
            // MRU 排序：栈内按栈序，栈外保持 z 序接尾
            let ordered = WindowSwitcher.orderByMRU(wins, mru: [33, 99, 11]).map(\.windowID)
            expect(ordered == [33, 11, 22], "WindowSwitcher MRU 排序")
            expect(WindowSwitcher.orderByMRU(wins, mru: []).map(\.windowID) == [11, 22, 33], "无 MRU 保持 z 序")
        }
        do {
            // 切换世代防过期回调 + owner 隔离的 MRU 提供器生命周期
            let g1 = WindowSwitcher.beginActivationGeneration()
            expect(WindowSwitcher.isCurrentActivationGeneration(g1), "新切窗世代立即生效")
            let g2 = WindowSwitcher.beginActivationGeneration()
            expect(g2 != g1 && !WindowSwitcher.isCurrentActivationGeneration(g1) && WindowSwitcher.isCurrentActivationGeneration(g2),
                   "后续切窗使旧世代失效")

            let ownerA = UUID()
            let ownerB = UUID()
            WindowSwitcher.setMRUProvider(owner: ownerA) { [101] }
            expect(WindowSwitcher.currentMRU() == [101], "注册 ownerA MRU provider 生效")
            WindowSwitcher.setMRUProvider(owner: ownerB) { [202] }
            WindowSwitcher.clearMRUProvider(owner: ownerA)
            expect(WindowSwitcher.currentMRU() == [202], "旧 ownerA 注销不清除新 ownerB 的 MRU provider")
            WindowSwitcher.clearMRUProvider(owner: ownerB)
            expect(WindowSwitcher.currentMRU().isEmpty, "当前 ownerB 注销后清空 MRU provider")
        }
        do {
            // 激活规划：同名隐藏标签页优先按标签按钮切换，不被不同 ID 的同名可见窗截胡
            typealias W = WindowSwitcher.WindowInfo
            typealias C = WindowSwitcher.AXWindowCandidate
            let targetTab = W(pid: 1, windowID: 200, title: "zsh")
            let plan = WindowSwitcher.planActivation(
                target: targetTab,
                axWindows: [C(index: 0, windowID: 100, title: "zsh")],
                tabButtonTitles: ["zsh", "zsh"]
            )
            expect(plan == .pressTabs(indices: [0, 1], fallbackAXIndex: nil), "同名隐藏标签不被同名可见窗口截胡")
            expect(WindowSwitcher.planActivation(target: targetTab,
                                                 axWindows: [C(index: 0, windowID: 100, title: "zsh")],
                                                 tabButtonTitles: []) == .skyLight,
                   "不同 ID 同名窗口无标签时走 SkyLight 兜底")
            expect(WindowSwitcher.planActivation(target: targetTab,
                                                 axWindows: [C(index: 0, windowID: nil, title: "zsh")],
                                                 tabButtonTitles: []) == .raiseAXWindow(index: 0),
                   "私有 AX 符号缺失时退回标题匹配")
        }
        expect(PrivateAXWindow.loadSymbol(open: { _ in nil }) == nil, "PrivateAXWindow 库缺失时安全降级")
        expect(SkyLightFocus.loadSymbols(open: { _ in nil }) == nil
               && !SkyLightFocus.focus(pid: 1, windowID: 1, symbols: nil),
               "SkyLightFocus 符号缺失时静默降级")
        expect(SkyLightSpaces.loadSymbols(open: { _ in nil }) == nil
               && SkyLightSpaces.placement(of: 1, symbols: nil) == nil,
               "SkyLightSpaces 符号缺失时安全降级")
        do {
            // 跨 Space 感知的已关闭标签过滤：同 Space 幽灵丢弃，活隐藏标签/其他 Space 同名窗/独立无标签窗全部保留
            typealias W = WindowSwitcher.WindowInfo
            typealias Tabbed = WindowSwitcher.TabbedAXWindow
            let tabbed = Tabbed(windowID: 5271, tabTitles: ["A", "B", "C"])
            let wins = [
                W(pid: 1, windowID: 5271, title: "B"),
                W(pid: 1, windowID: 4063, title: "C"),
                W(pid: 1, windowID: 2987, title: "C"),
                W(pid: 1, windowID: 584, title: "A"),
                W(pid: 1, windowID: 6001, title: "OtherSpaceHiddenTab"),
                W(pid: 1, windowID: 997, title: "B"),
                W(pid: 1, windowID: 999, title: "zombie"),
                W(pid: 1, windowID: 7001, title: "A"),
                W(pid: 1, windowID: 8001, title: "A"),
            ]
            let placements: [CGWindowID: WindowSpacePlacement] = [
                4063: .currentSpaceOnly,
                2987: .currentSpaceOnly,
                584: .noSpace,
                6001: .noSpace,
                997: .currentSpaceOnly,
                999: .currentSpaceOnly,
                7001: .otherSpace,
            ]
            let kept = WindowSwitcher.filterGroupWindows(
                wins,
                axWindowIDs: [5271, 8001],
                tabbedWindows: [tabbed],
                onScreenIDs: [5271, 8001],
                spacePlacements: placements,
                hasWindowIDAPI: true,
                hasSpaceAPI: true
            ).map(\.windowID)
            expect(kept == [5271, 4063, 2987, 584, 6001, 7001, 8001],
                   "同 Space 无配额幽灵过滤且保守保留 noSpace/同名候选/跨 Space/独立窗")
            expect(WindowSwitcher.filterGroupWindows(
                wins, axWindowIDs: [5271], tabbedWindows: [], onScreenIDs: [5271],
                spacePlacements: placements, hasWindowIDAPI: true, hasSpaceAPI: true
            ).map(\.windowID) == wins.map(\.windowID), "无原生标签栏窗口完整保留")
            expect(WindowSwitcher.filterGroupWindows(
                wins, axWindowIDs: [5271], tabbedWindows: [tabbed], onScreenIDs: [5271],
                spacePlacements: placements, hasWindowIDAPI: true, hasSpaceAPI: false
            ).map(\.windowID) == wins.map(\.windowID), "Space API 不可用时保守保留全部窗口")
            expect(WindowSwitcher.filterGroupWindows(
                [W(pid: 1, windowID: 5271, title: "~/Code — zsh"), W(pid: 1, windowID: 584, title: "~/Docs — zsh")],
                axWindowIDs: [5271],
                tabbedWindows: [Tabbed(windowID: 5271, tabTitles: ["~/Code", "~/Docs"])],
                onScreenIDs: [5271],
                spacePlacements: [584: .currentSpaceOnly],
                hasWindowIDAPI: true,
                hasSpaceAPI: true
            ).map(\.windowID) == [5271, 584], "标题格式与标签不一致时不误删隐藏标签")
        }
        expect(WindowMRU.selfCheck(), "WindowMRU 压栈/清理自测")
        do {
            // 分组：MRU 序 [G1, Chrome, G2, G3, Feishu] → 同 App 紧挨：[G1, G2, G3, Chrome, Feishu]；
            // 默认选中仍是 MRU 第二个（Chrome，下标 3），一按 OK 回切
            typealias W = WindowSwitcher.WindowInfo
            let mru = [W(pid: 1, windowID: 11, title: "G1"), W(pid: 2, windowID: 21, title: "Chrome"),
                       W(pid: 1, windowID: 12, title: "G2"), W(pid: 1, windowID: 13, title: "G3"),
                       W(pid: 3, windowID: 31, title: "Feishu")]
            let grouped = WindowSwitcher.groupByApp(mru)
            expect(grouped.map(\.windowID) == [11, 12, 13, 21, 31], "选择器同 App 窗口分组、App 按最近使用排")
            expect(WindowSwitcher.defaultSelection(grouped: grouped, mruOrdered: mru) == 3, "默认选中=上一个用过的窗口")
            expect(WindowSwitcher.defaultSelection(grouped: [mru[0]], mruOrdered: [mru[0]]) == 0, "单窗口默认 0")
            expect(WindowSwitcher.defaultSelection(grouped: grouped, mruOrdered: [mru[0]]) == 1, "无 MRU 信息退回 1")
        }
        expect(WindowThumbnailCache.selfCheck(), "缩略图新鲜度/尺寸自测")
        MainActor.assumeIsolated {
            var allowed = true
            let cache = WindowThumbnailCache(hasCapturePermission: { allowed })
            cache.storeForTesting(NSImage(size: NSSize(width: 10, height: 10)), for: 77)
            allowed = false
            var invalidated = false
            _ = cache.capture([77], onImage: { _, _ in }, onInvalidate: { invalidated = true })
            expect(invalidated, "缩略图权限撤回同步触发失效回调")
            allowed = true
            expect(cache.images(for: [77]).isEmpty, "缩略图权限撤回在 capture 阶段已清空缓存")
        }

        // Presets-1. 所有预设的每个 KeyBinding 能被 JSONEncoder/Decoder 无损往返
        do {
            let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
            let dec = JSONDecoder()
            var bad: String? = nil
            outer: for preset in Presets.all {
                for (key, binding) in preset.bindings {
                    let d1 = try enc.encode(binding)
                    let d2 = try enc.encode(dec.decode(KeyBinding.self, from: d1))
                    if d1 != d2 { bad = "\(preset.id).\(key)"; break outer }
                }
            }
            expect(bad == nil, "预设 KeyBinding JSON 往返", bad ?? "")
        } catch { expect(false, "预设 KeyBinding JSON 往返", "\(error)") }

        // Presets-2. 预设内所有 key_stroke 的键名/修饰名都在 ActionRunner 表内（防拼错）
        do {
            func collectKeyStrokes(_ a: Action, into out: inout [(String, [String])]) {
                switch a {
                case .keyStroke(let k, let m): out.append((k, m))
                case .macro(let steps):
                    for s in steps { if case .action(let inner) = s { collectKeyStrokes(inner, into: &out) } }
                default: break
                }
            }
            var badName: String? = nil
            outer: for preset in Presets.all {
                for (key, binding) in preset.bindings {
                    var strokes = [(String, [String])]()
                    for act in Presets.actions(in: binding) { collectKeyStrokes(act, into: &strokes) }
                    for (k, mods) in strokes {
                        if ActionRunner.keyCodes[k.lowercased()] == nil {
                            badName = "\(preset.id).\(key) 未知键名 '\(k)'"; break outer
                        }
                        for m in mods where ActionRunner.modifiers[m.lowercased()] == nil {
                            badName = "\(preset.id).\(key) 未知修饰 '\(m)'"; break outer
                        }
                    }
                }
            }
            expect(badName == nil, "预设键名/修饰名全部有效", badName ?? "")
        }

        // Presets-3. apply 合并语义：空配置写入 / 不覆盖用户绑定 / force 覆盖 / 层槽合并
        do {
            // (a) 空配置：per-app 预设写进对应 bundle profile
            var cfg = MappingConfig()
            Presets.apply(Presets.iina, to: &cfg)
            expect(cfg.profiles["com.colliderli.iina"]?["ok"]?.tap == .keyStroke(key: "space", mods: []),
                   "apply 空配置写入 per-app")

            // (b) 不覆盖用户已设的同一槽位，但补齐用户未设的槽
            var cfg2 = MappingConfig()
            cfg2.profiles["com.colliderli.iina"] = ["ok": KeyBinding(tap: .system("mute"))]
            Presets.apply(Presets.iina, to: &cfg2)   // 预设 ok.tap=space，与用户冲突
            expect(cfg2.profiles["com.colliderli.iina"]?["ok"]?.tap == .system("mute"),
                   "apply 不覆盖用户已有槽位")
            expect(cfg2.profiles["com.colliderli.iina"]?["up"]?.tap == .keyStroke(key: "f", mods: []),
                   "apply 仍补齐用户未设的键")

            // (c) force=true 覆盖用户绑定
            var cfg3 = MappingConfig()
            cfg3.profiles["com.colliderli.iina"] = ["ok": KeyBinding(tap: .system("mute"))]
            Presets.apply(Presets.iina, to: &cfg3, force: true)
            expect(cfg3.profiles["com.colliderli.iina"]?["ok"]?.tap == .keyStroke(key: "space", mods: []),
                   "apply force 覆盖用户绑定")

            // (d) 层绑定类并入 global 的 layers["2"]，不动用户已有 base tap
            var cfg4 = MappingConfig()
            cfg4.profiles["global"] = ["ok": KeyBinding(tap: .keyStroke(key: "return", mods: []))]
            Presets.apply(Presets.aiApprovalLayer, to: &cfg4)
            expect(cfg4.profiles["global"]?["ok"]?.tap == .keyStroke(key: "return", mods: []),
                   "层预设保留 base tap")
            expect(cfg4.profiles["global"]?["ok"]?.layers?["2"] == .keyStroke(key: "return", mods: []),
                   "层预设写入 layers[2]")
            expect(cfg4.profiles["global"]?["menu"]?.layers?["2"] == .keyStroke(key: "tab", mods: ["left_shift"]),
                   "层预设 Shift+Tab 切自动模式")

            // (e) 两个层预设叠加，各自的 layer[2] 键互不覆盖
            Presets.apply(Presets.multiAgentBindings, to: &cfg4)
            expect(cfg4.profiles["global"]?["left"]?.layers?["2"] == .tabJump(dir: -1, index: nil)
                   && cfg4.profiles["global"]?["right"]?.layers?["2"] == .tabJump(dir: 1, index: nil),
                   "多 agent 层预设叠加到 layer[2]")
        }

        // Presets-4. v1 老配置只迁移一次：保留用户手势，补齐 Profile/导航入口与可用双击窗口。
        do {
            var legacy = MappingConfig()
            legacy.version = 1
            legacy.settings.doubleMs = 50
            legacy.profiles["global"] = [
                "menu": KeyBinding(tap: .system("display_sleep")),
                "ok": KeyBinding(gesture: ["up": .openApp("com.example.custom")]),
            ]
            let migrated = migrateConfigIfNeeded(legacy)
            // v1→v2 曾把 menu.tap 设为导航模式，v4（心智模型 v2）再统一改写为窗口选择器浮层。
            expect(migrated.version == MappingConfig.currentVersion
                   && migrated.settings.doubleMs == 250
                   && migrated.profiles["global"]?["menu"]?.tap == .overlay("window_picker"),
                   "v1 迁移版本/菜单键 v2 语义/双击窗口")
            // 零同按原则：预设不再注入 OK 手势，但用户自己设过的手势必须原样保留。
            expect(migrated.profiles["global"]?["ok"]?.gesture?["up"] == .openApp("com.example.custom")
                   && migrated.profiles["global"]?["ok"]?.gesture?["down"] == nil,
                   "v1 迁移保留用户手势且不注入新手势")
            expect(migrated.profiles["com.mitchellh.ghostty"] != nil
                   && migrated.profiles["com.openai.codex"] != nil
                   && migrated.profiles["com.google.Chrome"] != nil
                   && migrated.profiles["com.apple.Safari"] != nil
                   && migrated.profiles["com.anthropic.claudefordesktop"] != nil
                   && migrated.profiles["com.openai.chat"] != nil
                   && migrated.profiles["com.tencent.xinWeChat"] != nil,
                   "v1 迁移补齐高频 Profile（含 ChatGPT 桌面版）")

            var alreadyV2 = migrated
            alreadyV2.version = 2
            alreadyV2.voiceProfiles = nil
            alreadyV2.profiles.removeValue(forKey: "com.mitchellh.ghostty")
            let migratedV3 = migrateConfigIfNeeded(alreadyV2)
            expect(migratedV3.profiles["com.mitchellh.ghostty"] == nil,
                   "v2→v3 不补回用户删除的 Profile")
            expect(migratedV3.version == MappingConfig.currentVersion
                   && migratedV3.voiceProfiles?["global"] == VoiceTriggerRule(),
                   "v2→v3 补全全局语音触发规则")

            var voiceRules = migratedV3.voiceProfiles ?? [:]
            voiceRules["com.example.writer"] = VoiceTriggerRule(
                keyName: "f13", mode: "tap", imeBundlePrefix: nil)
            let appVoice = VoiceTriggerRouting.resolve(voiceRules, bundleID: "com.example.writer")
            let inheritedVoice = VoiceTriggerRouting.resolve(voiceRules, bundleID: "com.example.other")
            expect(appVoice == VoiceTriggerConfig(keyName: "f13", mode: .tap, imeBundlePrefix: nil),
                   "语音快捷键按 App 覆盖")
            expect(inheritedVoice == VoiceTriggerConfig(), "未配置 App 继承全局语音快捷键")
            voiceRules["com.example.bad"] = VoiceTriggerRule(
                keyName: "invalid", mode: "invalid", imeBundlePrefix: nil)
            let safeVoice = VoiceTriggerRouting.resolve(voiceRules, bundleID: "com.example.bad")
            expect(safeVoice.keyName == "right_option" && safeVoice.mode == .hold,
                   "坏语音按键/模式安全回退")
        }

        // 加固-1. Action 严格解码：未知 type 抛错（拼写错误不再伪装成 .none），显式 none 正常。
        do {
            let d = JSONDecoder()
            expect((try? d.decode(Action.self, from: Data(#"{"type":"warp_drive"}"#.utf8))) == nil,
                   "Action 未知 type 抛解码错误")
            expect((try? d.decode(Action.self, from: Data(#"{"type":"none"}"#.utf8))) == Action.none,
                   "Action 显式 none 正常解码")
            expect((try? d.decode(MacroStep.self, from: Data(#"{"type":"warp_drive"}"#.utf8))) == nil,
                   "MacroStep 未知 type 抛解码错误")
            expect((try? d.decode(MappingConfig.self, from: Data(
                #"{"version":1,"settings":{"holdMs":350,"doubleMs":0},"profiles":{"global":{"ok":{"tap":{"type":"tpyo"}}}}}"#.utf8))) == nil,
                   "含未知动作的整份配置解码失败（触发 main 回退默认配置）")
        }

        // 终审-2. 单实例锁 owner 信息解析（GUI/CLI 分流提示的判定依据）。
        do {
            let owner = HealthMonitor.parseLockOwner(Data(#"{"pid":1234,"mode":"cli"}"#.utf8))
            expect(owner == HealthMonitor.LockOwner(pid: 1234, mode: "cli"), "锁 owner JSON 解析")
            expect(HealthMonitor.parseLockOwner(Data()) == nil, "锁 owner 空内容 → nil")
            expect(HealthMonitor.parseLockOwner(Data("garbage".utf8)) == nil, "锁 owner 坏内容 → nil")
            if let data = try? JSONEncoder().encode(HealthMonitor.LockOwner(pid: getpid(), mode: "gui")) {
                expect(HealthMonitor.parseLockOwner(data)?.mode == "gui", "锁 owner 编码往返")
            } else { expect(false, "锁 owner 编码往返") }
        }

        // 终审-5. 宏 delay 解码限界：负数拒绝、超大 clamp 到 60s（防 useconds_t trap）。
        do {
            let d = JSONDecoder()
            expect((try? d.decode(MacroStep.self, from: Data(#"{"type":"delay","ms":-5}"#.utf8))) == nil,
                   "宏 delay 负数解码拒绝")
            expect((try? d.decode(MacroStep.self, from: Data(#"{"type":"delay","ms":99999999}"#.utf8)))
                       == .delay(ms: MacroStep.maxDelayMs),
                   "宏 delay 超大值 clamp 到上限")
            expect((try? d.decode(MacroStep.self, from: Data(#"{"type":"delay","ms":0}"#.utf8)))
                       == .delay(ms: 0), "宏 delay 0 合法")
        }

        // 加固-3. resetInputState：清瞬时层/OK 物理态/在途定时器（设备移除/睡眠/监听失效恢复路径）
        expect(MappingEngine.resetSelfCheck(), "MappingEngine resetInputState 自测")
        expect(MappingEngine.escapeHatchSelfCheck(), "全局逃生键（长按菜单 1.5s）自测")
        expect(MappingEngine.suspendSelfCheck(), "暂停遥控 suspend/resume 状态机自测")

        // 暂停遥控：健康判定与自动重装豁免（纯逻辑）。
        do {
            var s = HealthSources()
            s.keysEnabled = true
            s.bleConnected = true
            s.listenerAlive = false          // 暂停期间 监听/映射不按故障判定
            s.mappingInstalled = false
            s.suspended = true
            if case .degraded(let why) = HealthMonitor.computeOverall(s) {
                expect(why.count == 1 && why[0].contains("暂停"), "健康态：暂停 → 仅提示不算故障", "\(why)")
            } else {
                expect(false, "健康态：暂停应为 degraded 提示", HealthMonitor.describe(HealthMonitor.computeOverall(s)))
            }
            s.suspended = false
            if case .broken = HealthMonitor.computeOverall(s) {} else {
                expect(false, "健康态：恢复后监听失效重新按故障判定")
            }
        }

        // M6-1. EnvironmentCheck API 健全性：只断言可调用不崩、返回结构完整，
        //       不断言具体授权状态（取决于运行环境）。
        do {
            func stateTag(_ s: EnvCheckState) -> String {
                switch s {
                case .granted: return "granted"
                case .denied: return "denied"
                case .unknown: return "unknown"
                }
            }
            let ax = EnvironmentCheck.accessibility()
            expect(ax.guideURL?.scheme == "x-apple.systempreferences",
                   "EnvCheck 辅助功能可调用+设置面板URL", stateTag(ax.state))
            let im = EnvironmentCheck.inputMonitoring()
            expect(im.guideURL?.scheme == "x-apple.systempreferences",
                   "EnvCheck 输入监控可调用+设置面板URL", stateTag(im.state))
            let bh = EnvironmentCheck.blackHole()
            expect(bh.guideURL?.host == "existential.audio",
                   "EnvCheck BlackHole 可调用+官方下载URL", stateTag(bh.state))
            let rc = EnvironmentCheck.remoteConnected()
            expect((rc.state == .granted || rc.state == .denied)
                   && rc.guideURL?.scheme == "x-apple.systempreferences",
                   "EnvCheck 遥控器枚举可调用+蓝牙面板URL", stateTag(rc.state))

            expect(!PermissionGate.needsOnboarding(
                hasCompletedOnboarding: true, bluetooth: .allowedAlways,
                accessibility: .granted, inputMonitoring: .granted),
                "启动权限门槛：向导完成且三项授权齐全 → 不弹")
            expect(PermissionGate.needsOnboarding(
                hasCompletedOnboarding: true, bluetooth: .denied,
                accessibility: .granted, inputMonitoring: .granted),
                "启动权限门槛：蓝牙撤权 → 重弹向导")
            expect(PermissionGate.needsOnboarding(
                hasCompletedOnboarding: true, bluetooth: .allowedAlways,
                accessibility: .denied, inputMonitoring: .granted),
                "启动权限门槛：辅助功能撤权 → 重弹向导")
            expect(PermissionGate.needsOnboarding(
                hasCompletedOnboarding: false, bluetooth: .allowedAlways,
                accessibility: .granted, inputMonitoring: .granted),
                "启动权限门槛：首次启动 → 弹向导")
            expect(PermissionGate.shouldUseReauth(
                hasCompletedOnboarding: true, bluetooth: .allowedAlways,
                lostCorePermissions: ["辅助功能"]),
                "启动权限路由：仅核心权限撤销 → 精简重授权")
            expect(!PermissionGate.shouldUseReauth(
                hasCompletedOnboarding: true, bluetooth: .denied,
                lostCorePermissions: ["辅助功能"]),
                "启动权限路由：蓝牙与核心权限同时失效 → 完整向导")
        }

        // 稳定性-1. HealthMonitor.computeOverall 四源汇聚纯逻辑
        do {
            var s = HealthSources(keysEnabled: true, bleConnected: true, listenerAlive: true,
                                  mappingInstalled: true, accessibilityGranted: true,
                                  inputMonitoringGranted: true)
            expect(HealthMonitor.computeOverall(s) == .healthy, "健康态：四源全好 → healthy")
            s.bleConnected = false
            if case .degraded(let why) = HealthMonitor.computeOverall(s) {
                expect(why.count == 1 && why[0].contains("蓝牙"), "健康态：BLE 断开 → degraded(蓝牙)", "\(why)")
            } else { expect(false, "健康态：BLE 断开 → degraded") }
            s.listenerAlive = false
            if case .broken(let why) = HealthMonitor.computeOverall(s) {
                expect(why.contains(where: { $0.contains("IOHID") }), "健康态：监听失效 → broken", "\(why)")
            } else { expect(false, "健康态：监听失效 → broken") }
            s = HealthSources(keysEnabled: false, bleConnected: true, listenerAlive: false,
                              mappingInstalled: false, accessibilityGranted: true,
                              inputMonitoringGranted: true)
            expect(HealthMonitor.computeOverall(s) == .healthy, "健康态：未启用按键模式时监听/映射不参与判定")
            s.accessibilityGranted = false
            if case .broken = HealthMonitor.computeOverall(s) {
                expect(true, "健康态：辅助功能撤权 → broken")
            } else { expect(false, "健康态：辅助功能撤权 → broken") }
            s = HealthSources(keysEnabled: true, bleConnected: true, listenerAlive: true,
                              mappingInstalled: false, accessibilityGranted: true,
                              inputMonitoringGranted: true)
            if case .degraded(let why) = HealthMonitor.computeOverall(s) {
                expect(why.contains(where: { $0.contains("F21 映射") }), "健康态：映射缺失 → degraded(映射)", "\(why)")
            } else { expect(false, "健康态：映射缺失 → degraded") }
        }

        // 稳定性-2. 单实例锁：路径生成 + flock 独占互斥（同进程二次 open 也拿不到）
        do {
            expect(HealthMonitor.lockFilePath().hasSuffix("MiRemote/miremote.lock"),
                   "锁文件路径生成", HealthMonitor.lockFilePath())
            let tmp = NSTemporaryDirectory() + "miremote-selftest-\(getpid()).lock"
            defer { unlink(tmp) }
            let fd1 = HealthMonitor.tryLock(path: tmp)
            expect(fd1 != nil, "首次加锁成功")
            expect(HealthMonitor.tryLock(path: tmp) == nil, "锁被持有时二次加锁失败（独占非阻塞）")
            if let fd1 { flock(fd1, LOCK_UN); close(fd1) }
            let fd2 = HealthMonitor.tryLock(path: tmp)
            expect(fd2 != nil, "释放后可重新加锁")
            if let fd2 { flock(fd2, LOCK_UN); close(fd2) }
        }

        // 稳定性-3. --login-item 参数解析三态 + 非法值
        do {
            expect(LoginItemCommand(rawValue: "on") == .on
                   && LoginItemCommand(rawValue: "off") == .off
                   && LoginItemCommand(rawValue: "status") == .status, "--login-item 三态解析")
            expect(LoginItemCommand(rawValue: "enable") == nil
                   && LoginItemCommand(rawValue: "") == nil, "--login-item 非法值拒绝")
        }

        // 稳定性-4. RepairReport 结构与文案纯逻辑（needsUser/exitCode/lines）
        do {
            let allOK = RepairReport(items: [
                RepairItem(name: "甲", status: .ok, message: "已就绪", guideURL: nil),
                RepairItem(name: "乙", status: .repaired, message: "已清理", guideURL: nil),
                RepairItem(name: "丙", status: .info, message: "仅提示", guideURL: nil),
            ])
            expect(!allOK.needsUser && allOK.exitCode == 0, "RepairReport 全好/已修/提示 → 退出码 0")
            let bad = RepairReport(items: [
                RepairItem(name: "权限", status: .needsUser, message: "去系统设置勾选",
                           guideURL: URL(string: "x-apple.systempreferences:com.apple.preference.security")),
            ])
            expect(bad.needsUser && bad.exitCode == 1, "RepairReport 有需处理项 → 退出码 1")
            let lines = bad.lines()
            expect(lines.count == 1 && lines[0].contains("[需处理]") && lines[0].contains("权限")
                   && lines[0].contains("去系统设置勾选") && lines[0].contains("x-apple.systempreferences"),
                   "RepairReport 文案含标记/名称/指引/URL", lines.first ?? "")
            expect(allOK.lines().allSatisfy { !$0.contains("http") },
                   "非需处理项不拼接 guideURL")
        }
        // M5-1. ConfigStore 写回往返（临时文件；pretty/sortedKeys 编码稳定）
        do {
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("miremote-selftest-\(ProcessInfo.processInfo.processIdentifier).json")
            defer { try? FileManager.default.removeItem(at: tmp) }
            var cfg = MappingConfig()
            cfg.settings.holdMs = 420
            cfg.settings.doubleMs = 250
            cfg.profiles["global"] = [
                "ok": KeyBinding(tap: .keyStroke(key: "return", mods: ["right_option"]),
                                 hold: .layerMomentary(1),
                                 gesture: ["up": .system("mission_control")],
                                 layers: ["2": .keyStroke(key: "1", mods: [])]),
            ]
            cfg.profiles["com.example.app"] = ["tv": KeyBinding(tap: .shell("true"))]
            expect(ConfigStore.save(cfg, to: tmp), "ConfigStore 写入成功")
            let back = ConfigStore.load(from: tmp)
            expect(back?.settings.holdMs == 420 && back?.settings.doubleMs == 250
                   && back?.profiles["global"]?["ok"]?.tap == .keyStroke(key: "return", mods: ["right_option"])
                   && back?.profiles["global"]?["ok"]?.layers?["2"] == .keyStroke(key: "1", mods: [])
                   && back?.profiles["com.example.app"]?["tv"]?.tap == .shell("true"),
                   "ConfigStore 写回往返")
            // 损坏文件 → load 返回 nil（UI 体检页「恢复默认配置」路径）
            try? Data("not json".utf8).write(to: tmp)
            expect(ConfigStore.load(from: tmp) == nil, "ConfigStore 损坏文件返回 nil")
        }

        // M5-2. Action 人类可读摘要（ActionPicker 关闭态 / 预设预览共用的纯函数）
        expect(ActionSummary.selfCheck(), "ActionSummary 摘要渲染")

        // M5-3. RemoteDiagram 几何命中测试（13 键 + 空白区）
        expect(RemoteDiagramGeometry.selfCheck(), "RemoteDiagram 命中测试")

        // M5-4. 键展示元数据齐备（13 键中文名/usage/徽标）
        expect(KeyDisplay.selfCheck(), "KeyDisplay 13 键元数据齐备")

        // 电量特征解析：实机 GATT 0x2A19 当前上报 0x61（97%）。
        expect(ATVVBridge.parseBatteryLevel(Data([0x61])) == 97, "Battery Level 0x61 → 97%")
        expect(ATVVBridge.parseBatteryLevel(Data([0xFF])) == 100, "Battery Level 坏值钳到 100%")
        expect(ATVVBridge.parseBatteryLevel(Data()) == nil, "Battery Level 空包忽略")

        // ===== M5 v2：浮层体系 / uiCapture 路由 / 默认配置 v2 =====

        // v2-1. uiCapture 路由纯逻辑：捕获态事件全量转交浮层、方向键分流吞给引擎、关闭恢复。
        expect(MappingEngine.uiCaptureSelfCheck(), "MappingEngine uiCapture 路由自测")

        // v2-2. Action.overlay JSON 往返 + 未知浮层名不影响解码（名字是自由字符串）。
        do {
            let a = Action.overlay("window_picker")
            let back = try JSONDecoder().decode(Action.self, from: JSONEncoder().encode(a))
            expect(back == a, "Action.overlay JSON 往返")
            let parsed = try JSONDecoder().decode(
                Action.self, from: Data(#"{"type":"overlay","value":"system_menu"}"#.utf8))
            expect(parsed == .overlay("system_menu"), "overlay JSON 字面量解析")
        } catch { expect(false, "Action.overlay JSON", "\(error)") }

        // v2-3. show_desktop 走 Mission Control 系统入口，不依赖用户 Fn/F11 快捷键偏好。
        expect(WorkspaceActions.shortcuts[.showDesktop] == nil,
               "show_desktop 使用直接系统入口而非易失效的 Fn+F11")
        TransientSystemUI.markMissionControlEntered(nowNs: 100)
        expect(TransientSystemUI.isMissionControlActive(nowNs: 101),
               "Mission Control 进入后方向捕获态有效")
        expect(TransientSystemUI.consumeMissionControlExit(nowNs: 101),
               "Mission Control 进入后退出令牌可消费")
        expect(!TransientSystemUI.consumeMissionControlExit(nowNs: 102),
               "Mission Control 退出令牌只消费一次")
        TransientSystemUI.markMissionControlEntered(nowNs: 100)
        expect(!TransientSystemUI.consumeMissionControlExit(nowNs: 21_000_000_000),
               "Mission Control 退出令牌超时自动作废")

        // v2-4. 浮层数据模型：系统功能菜单目录 + 网格移动纯逻辑。
        expect(SystemMenuCatalog.selfCheck(), "系统功能菜单目录/网格移动自测")
        expect(WindowPickerFlow.nextAfterMenu(currentAppOnly: false) == true
               && WindowPickerFlow.nextAfterMenu(currentAppOnly: true) == nil,
               "窗口选择器菜单键：全局 → 当前 App → 关闭")
        expect(WindowSwitcher.globalListOptions.rawValue == CGWindowListOption.excludeDesktopElements.rawValue
               && !WindowSwitcher.globalListOptions.contains(.optionOnScreenOnly)
               && WindowSwitcher.visibleListOptions.contains(.optionOnScreenOnly),
               "窗口选择器全局范围使用 optionAll 跨桌面")

        // v2-5. 默认配置 v2 结构断言（DESIGN §3.1b 心智模型）。
        do {
            let cfg = defaultConfig()
            let g = cfg.profiles["global"]
            expect(g?["home"]?.tap == .system("mission_control")
                   && g?["home"]?.hold == .overlay("tutorial")
                   && g?["home"]?.double == nil,
                   "默认配置 v2：Home=调度中心/教程浮层，无双击等待")
            expect(g?["menu"]?.tap == .overlay("window_picker")
                   && g?["menu"]?.hold == .overlay("system_menu"),
                   "默认配置 v2：菜单=窗口选择器/系统功能菜单")
            expect(g?["tv"]?.tap == .layerToggle(2)
                   && g?["tv"]?.hold == .overlay("app_wheel")
                   && g?["tv"]?.double == nil,
                   "默认配置 v2：TV=控制模式开关/App 轮盘，双击不定义")
            expect(g?["tv"]?.layers?["2"] == nil,
                   "默认配置 v2：TV 层2 留空保证再按退出")
            // 零同按原则（DESIGN §3.1b）：整份默认配置不含 OK+方向手势与瞬时层入口。
            do {
                var combo: String? = nil
                outer: for (profile, keys) in cfg.profiles {
                    for (key, b) in keys {
                        if let gestures = b.gesture, !gestures.isEmpty { combo = "\(profile).\(key).gesture"; break outer }
                        for slot in [b.tap, b.hold, b.double] {
                            if case .layerMomentary = slot { combo = "\(profile).\(key) momentary"; break outer }
                        }
                    }
                }
                expect(combo == nil, "默认配置零同按组合（无手势/无瞬时层入口）", combo ?? "")
            }
            let baseNavigationOverride = cfg.profiles.first { profile, keys in
                guard profile != "global" else { return false }
                return ["home", "menu"].contains { key in
                    guard let b = keys[key] else { return false }
                    return b.tap != nil || b.hold != nil || b.double != nil
                }
            }
            expect(baseNavigationOverride == nil,
                   "支持 App 默认不覆盖 Home/菜单基础语义",
                   baseNavigationOverride?.key ?? "")
            expect(cfg.profiles["com.openai.codex"]?["home"]?.layers?["2"] == .focusInput
                   && cfg.profiles["com.colliderli.iina"]?["menu"]?.layers?["2"]
                        == .keyStroke(key: "s", mods: ["left_ctrl", "left_shift"]),
                   "App 专属 Home/菜单动作改放控制模式")
            expect(g?["volUp"]?.tap == .system("volume_up")
                   && g?["volDown"]?.tap == .system("volume_down"),
                   "默认配置 v2：音量±=系统音量")
            expect(g?["volUp"]?.layers?["2"] == .tabJump(dir: 1, index: nil)
                   && g?["volDown"]?.layers?["2"] == .tabJump(dir: -1, index: nil),
                   "默认配置 v2：控制模式内 ±=切 Agent")
            expect(g?["ok"]?.layers?["2"] == .keyStroke(key: "return", mods: [])
                   && g?["back"]?.layers?["2"] == .keyStroke(key: "escape", mods: [])
                   && g?["menu"]?.layers?["2"] == .keyStroke(key: "tab", mods: ["left_shift"]),
                   "默认配置 v2：控制模式 OK=Enter/返回=Esc/菜单=Shift+Tab")
            // 控制模式 HUD 数据源：默认配置能产出非空键位表，末行=退出提示。
            let rows = OverlayCenter.controlModeRows(config: cfg, profile: "global")
            expect(rows.count >= 5 && rows.last?.1 == "退出控制模式",
                   "控制模式 HUD 键位表数据源")

            // 飞书能进控制模式：TV base 槽不被 per-app 覆盖，且该 App 有自己的层2 键位。
            let larkRows = OverlayCenter.controlModeRows(config: cfg, profile: "com.electron.lark")
            expect(cfg.profiles["com.electron.lark"]?["tv"]?.tap == nil
                   && cfg.profiles["global"]?["tv"]?.tap == .layerToggle(2)
                   && larkRows.contains { $0.1.contains("⌥") && $0.1.contains("⇧") },
                   "飞书 TV 仍进控制模式，且 HUD 列出飞书静音")

            // profile 切换提示条：飞书列 OK，未覆盖基础态的 App 不打扰。
            // 端到端：默认配置下切到飞书，按一次 OK 必须真的发出 ⌘Return（用户实际场景）。
            expect(MappingEngine.baseOverrideSelfCheck(), "飞书 OK 短按端到端产出 ⌘Return")

            let larkHints = HintBarCatalog.hints(forBaseProfile: "com.electron.lark", config: cfg)
            expect(larkHints.count == 1 && larkHints[0].keys == [.ok]
                   && larkHints[0].text.contains("⌘")
                   && HintBarCatalog.hints(forBaseProfile: "us.zoom.xos", config: cfg).isEmpty,
                   "profile 切换提示条：飞书提示 OK=⌘Return，Zoom 无基础覆盖不提示")
        }

        // v2-6. v3→当前版本迁移：心智模型 v2 + Home 单按调度中心。
        do {
            var old = MappingConfig()
            old.version = 3
            old.voiceProfiles = ["global": VoiceTriggerRule()]
            old.profiles["global"] = [
                "home": KeyBinding(tap: .system("launchpad")),
                "menu": KeyBinding(tap: .layerToggle(3)),
                "tv": KeyBinding(tap: .openApp("com.apple.systempreferences"),
                                 hold: .layerMomentary(1),
                                 double: .layerToggle(2),
                                 layers: ["2": .keyStroke(key: "1", mods: [])]),
                "volUp": KeyBinding(tap: .system("volume_up"),
                                    layers: ["2": .keyStroke(key: "2", mods: [])]),
                "volDown": KeyBinding(tap: .system("volume_down"),
                                      layers: ["2": .keyStroke(key: "3", mods: [])]),
                "ok": KeyBinding(tap: .keyStroke(key: "return", mods: [])),
            ]
            old.profiles["com.mitchellh.ghostty"] = [
                "tv": KeyBinding(tap: .keyStroke(key: "return", mods: ["left_cmd", "left_shift"]),
                                 double: .layerToggle(2)),
            ]
            let cfg = migrateConfigIfNeeded(old)
            let g = cfg.profiles["global"]
            expect(cfg.version == MappingConfig.currentVersion
                   && g?["home"]?.tap == .system("mission_control")
                   && g?["home"]?.double == nil
                   && g?["menu"]?.tap == .overlay("window_picker")
                   && g?["tv"]?.tap == .layerToggle(2)
                   && g?["tv"]?.double == nil
                   && g?["tv"]?.layers?["2"] == nil,
                   "v3→v7 心智模型 v2 + Home 单击调度中心")
            expect(g?["volUp"]?.layers?["2"] == .tabJump(dir: 1, index: nil)
                   && g?["volDown"]?.layers?["2"] == .tabJump(dir: -1, index: nil)
                   && g?["ok"]?.hold == nil
                   && g?["tv"]?.hold == .overlay("app_wheel"),
                   "v3→v4 层2 音量切 Agent + 零同按（不注入 OK 瞬时层）+ TV 长按=轮盘")
            let ghosttyTV = cfg.profiles["com.mitchellh.ghostty"]?["tv"]
            expect(ghosttyTV?.double == nil && ghosttyTV?.tap == nil,
                   "v3→v4 per-app 旧 TV 接线清除")
        }

        // v2-8. v6→v7：已有安装也强制切到 Home 单按调度中心，并消除双击等待。
        do {
            var old = defaultConfig()
            old.version = 6
            old.profiles["global"]?["home"]?.tap = .system("show_desktop")
            old.profiles["global"]?["home"]?.double = .system("mission_control")
            let cfg = migrateConfigIfNeeded(old)
            expect(cfg.version == MappingConfig.currentVersion
                   && cfg.profiles["global"]?["home"]?.tap == .system("mission_control")
                   && cfg.profiles["global"]?["home"]?.double == nil,
                   "v6→v7 Home 单按调度中心且无双击等待")
        }

        // v2-9. v7→v8：飞书 TV 键归还控制模式，静音搬进控制模式菜单；用户改过的不动。
        do {
            let mute = Action.keyStroke(key: "d", mods: ["left_option", "left_shift"])
            var old = defaultConfig()
            old.version = 7
            old.profiles["com.electron.lark"] = ["tv": KeyBinding(tap: mute)]
            let cfg = migrateConfigIfNeeded(old)
            let lark = cfg.profiles["com.electron.lark"]
            expect(cfg.version == MappingConfig.currentVersion
                   && lark?["tv"]?.tap == nil
                   && lark?["menu"]?.layers?["2"] == mute
                   && lark?["ok"]?.tap == .keyStroke(key: "return", mods: ["left_cmd"]),
                   "v7→v8 飞书 TV 归还控制模式、静音搬到控制模式菜单、OK=⌘Enter")

            // 用户把 TV 改成了别的动作 → 迁移不得回收（只认老预设原值）。
            var custom = defaultConfig()
            custom.version = 7
            custom.profiles["com.electron.lark"] = ["tv": KeyBinding(tap: .focusInput)]
            let kept = migrateConfigIfNeeded(custom)
            expect(kept.profiles["com.electron.lark"]?["tv"]?.tap == .focusInput,
                   "v7→v8 用户自改的飞书 TV 绑定不被迁移覆盖")
        }

        // v2-7. v5→v6：只清理内置支持 App 的 Home/菜单基础槽，并搬入层2。
        do {
            var old = MappingConfig()
            old.version = 5
            old.profiles["global"] = defaultConfig().profiles["global"]
            old.profiles["com.openai.codex"] = [
                "home": KeyBinding(tap: .focusInput),
                "menu": KeyBinding(tap: .layerToggle(3)),
            ]
            old.profiles["com.colliderli.iina"] = [
                "menu": KeyBinding(tap: .layerToggle(3),
                                   hold: .keyStroke(key: "s", mods: ["left_ctrl", "left_shift"])),
            ]
            old.profiles["com.example.custom"] = [
                "home": KeyBinding(tap: .system("spotlight")),
            ]
            let cfg = migrateConfigIfNeeded(old)
            expect(cfg.version == MappingConfig.currentVersion
                   && cfg.profiles["com.openai.codex"]?["home"]?.tap == nil
                   && cfg.profiles["com.openai.codex"]?["home"]?.layers?["2"] == .focusInput
                   && cfg.profiles["com.openai.codex"]?["menu"]?.tap == nil,
                   "v5→v6 支持 App 基础导航槽统一")
            expect(cfg.profiles["com.colliderli.iina"]?["menu"]?.hold == nil
                   && cfg.profiles["com.colliderli.iina"]?["menu"]?.layers?["2"]
                        == .keyStroke(key: "s", mods: ["left_ctrl", "left_shift"]),
                   "v5→v6 媒体菜单动作搬入层2")
            expect(cfg.profiles["com.example.custom"]?["home"]?.tap == .system("spotlight"),
                   "v5→v6 用户自建 Profile 不改写")
        }

        // v2-9. 预设不再劫持 v2 系统导航键的 base 槽位。
        do {
            var bad: String? = nil
            for p in Presets.all {
                if p.bindings["home"]?.tap != nil || p.bindings["home"]?.hold != nil
                    || p.bindings["home"]?.double != nil { bad = "\(p.id).home.base"; break }
                if p.bindings["menu"]?.tap != nil { bad = "\(p.id).menu.tap"; break }
                if p.bindings["menu"]?.hold != nil || p.bindings["menu"]?.double != nil {
                    bad = "\(p.id).menu.base"; break
                }
            }
            if bad == nil {
                for p in [Presets.coreGestures, Presets.aiApprovalLayer, Presets.multiAgentBindings]
                        + Presets.workPresets {
                    if p.bindings["tv"]?.tap != nil { bad = "\(p.id).tv.tap"; break }
                    if p.bindings["tv"]?.double != nil { bad = "\(p.id).tv.double"; break }
                    if p.bindings["tv"]?.layers?["2"] != nil { bad = "\(p.id).tv.layers[2]"; break }
                }
            }
            expect(bad == nil, "预设不占用 v2 导航键 base 槽位", bad ?? "")
        }

        // M5-5. 录制键名反查表：常用键可反查、别名不夺位
        expect(KeyNameLookup.canonical[36] == "return"
               && KeyNameLookup.canonical[53] == "escape"
               && KeyNameLookup.canonical[51] == "delete"
               && KeyNameLookup.canonical[126] == "up_arrow",
               "KeyNameLookup 反查表规范名")
        // 修饰键设备位 → 名称
        expect(KeyNameLookup.mods(fromRawFlags: 0x08 | 0x02).sorted() == ["left_cmd", "left_shift"]
               && KeyNameLookup.mods(fromRawFlags: 0x40) == ["right_option"],
               "KeyNameLookup 左右修饰位解析")
        // EV-1. Agent 事件 JSON 行协议解析（合法/未知字段/非法/未知事件）
        do {
            let full = AgentEvent.parse(line:
                #"{"event":"waiting_approval","source":"claude-code","session":"s1","cwd":"/p","message":"批准?","extra":123}"#)
            expect(full == AgentEvent(kind: .waitingApproval, source: "claude-code",
                                      session: "s1", cwd: "/p", message: "批准?"),
                   "AgentEvent 合法行解析（未知字段忽略）")
            expect(AgentEvent.parse(line: #"{"event":"agent_done"}"#)?.kind == .agentDone
                   && AgentEvent.parse(line: #"{"event":"agent_done"}"#)?.session == "",
                   "AgentEvent 缺省字段取空串")
            expect(AgentEvent.parse(line: "not json") == nil, "AgentEvent 非法 JSON 丢弃")
            expect(AgentEvent.parse(line: #"{"event":"reboot"}"#) == nil, "AgentEvent 未知事件丢弃")
        }

        // EV-2. socket/inbox 路径生成 + 统一收件箱状态机（去重、done→unreviewedDone、优先级、markReviewed、inbox.json 落盘）
        do {
            expect(EventListener.socketPath().hasSuffix("/MiRemote/events.sock"),
                   "events.sock 路径生成", EventListener.socketPath())
            expect(EventListener.inboxPath().hasSuffix("/MiRemote/inbox.json"),
                   "inbox.json 路径生成", EventListener.inboxPath())
            let tmpInbox = FileManager.default.temporaryDirectory
                .appendingPathComponent("miremote-inbox-test-\(ProcessInfo.processInfo.processIdentifier).json").path
            defer { try? FileManager.default.removeItem(atPath: tmpInbox) }
            let listener = EventListener(inboxPath: tmpInbox)
            listener.track(AgentEvent(kind: .waitingApproval, source: "cc", session: "a", cwd: "/1", message: "m1"))
            listener.track(AgentEvent(kind: .agentNeedsInput, source: "cc", session: "b", cwd: "/2", message: "m2"))
            listener.track(AgentEvent(kind: .waitingApproval, source: "cc", session: "a", cwd: "/1", message: "m3"))
            expect(listener.pendingApprovals.count == 2
                   && listener.pendingApprovals.first { $0.session == "a" }?.message == "m3",
                   "pendingApprovals 同 session 去重更新")
            listener.track(AgentEvent(kind: .agentDone, source: "cc", session: "a", cwd: "", message: ""))
            expect(listener.pendingApprovals.map(\.session) == ["b"], "agent_done 从 pendingApprovals 移除对应 session")
            expect(listener.inboxItems.first { $0.session == "a" }?.kind == .unreviewedDone
                   && listener.inboxItems.first { $0.session == "a" }?.cwd == "/1",
                   "agent_done 转为 unreviewedDone 并继承原 cwd")
            expect(listener.nextPending()?.session == "b",
                   "nextPending 优先返回 waitingApproval/agentNeedsInput")
            expect(listener.markReviewed(session: "b") && listener.nextPending()?.session == "a",
                   "markReviewed 移除后 nextPending 返回 unreviewedDone")
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601
            let persisted = (try? Data(contentsOf: URL(fileURLWithPath: tmpInbox)))
                .flatMap { try? dec.decode(InboxSnapshot.self, from: $0) }
            expect(persisted?.next?.session == "a" && persisted?.items.map(\.session) == ["a"],
                   "inbox.json 持久化快照与 next/items 一致")
            listener.track(AgentEvent(kind: .markReviewed, source: "cli", session: "a", cwd: "", message: ""))
            expect(listener.nextPending() == nil && listener.inboxItems.isEmpty,
                   "mark_reviewed 事件清空对应会话")
        }

        // EV-3. Claude hooks 注入合并：幂等 + 保留用户已有条目 + 卸载还原（临时目录实测文件操作）
        do {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("miremote-hooks-test-\(ProcessInfo.processInfo.processIdentifier)")
            defer { try? FileManager.default.removeItem(at: dir) }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let settings = dir.appendingPathComponent("settings.json")
            let script = dir.appendingPathComponent("miremote-notify.sh")
            let original = """
            {"model":"opus","hooks":{"Notification":[{"matcher":"*","hooks":[{"type":"command","command":"other-tool.sh"}]}],\
            "Stop":[{"hooks":[{"type":"command","command":"other-tool.sh stop"}]}]}}
            """
            try? Data(original.utf8).write(to: settings)

            expect(ClaudeHooks.install(settings: settings, script: script).code == 0, "hooks install 成功")
            expect(FileManager.default.isExecutableFile(atPath: script.path), "发信脚本已写入且可执行")
            expect(FileManager.default.fileExists(atPath: settings.appendingPathExtension("miremote-bak").path),
                   "安装前已备份 settings.json")
            let read = { () -> [String: Any] in
                (try? JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any]) ?? [:]
            }
            let afterInstall = read()
            expect(ClaudeHooks.installed(settings: settings), "install 后 status=已安装")
            let notif = (afterInstall["hooks"] as? [String: Any])?["Notification"] as? [[String: Any]] ?? []
            expect(notif.count == 3 && notif.contains { $0["matcher"] as? String == "permission_prompt" }
                   && notif.contains { $0["matcher"] as? String == "agent_needs_input" }
                   && notif.contains { $0["matcher"] as? String == "*" },
                   "注入 permission_prompt/agent_needs_input 且保留用户已有条目", "\(notif.count)")
            _ = ClaudeHooks.install(settings: settings, script: script)
            expect(NSDictionary(dictionary: read()).isEqual(to: afterInstall), "再次 install 幂等（内容不变）")

            expect(ClaudeHooks.uninstall(settings: settings, script: script).code == 0, "hooks uninstall 成功")
            let afterUninstall = read()
            let origObj = (try? JSONSerialization.jsonObject(with: Data(original.utf8)) as? [String: Any]) ?? [:]
            expect(NSDictionary(dictionary: afterUninstall).isEqual(to: origObj),
                   "uninstall 只删自己的条目，还原为原始配置")
            expect(!FileManager.default.fileExists(atPath: script.path), "uninstall 移除发信脚本")
            expect(!ClaudeHooks.installed(settings: settings), "uninstall 后 status=未安装")
        }

        // ===== 体验修复批次（persona 报告 N-29/P2/P4/P6/P7）=====

        // FX-1. doubleMs 收敛（P7）：默认配置里存在双击绑定的键（Zoom TV），故 doubleMs 必须 >0。
        do {
            let cfg = defaultConfig()
            let hasDouble = cfg.profiles.values.contains { profile in
                profile.values.contains { $0.double != nil }
            }
            expect(hasDouble, "默认配置存在双击绑定（Zoom TV）")
            expect(cfg.settings.doubleMs == 250 && MappingConfig.Settings().doubleMs == 250,
                   "doubleMs 默认 250（有双击绑定时窗口必须 >0）", "\(cfg.settings.doubleMs)")
        }

        // FX-2. 电源键升级为 JEV / Inbox Hub（v9），鼠标模式迁入层2。
        do {
            let p = defaultConfig().profiles["global"]?["power"]
            expect(p?.tap == .jevNextPending
                   && p?.hold == .jevVoiceCommand
                   && p?.double == .jevVoiceCommand
                   && p?.layers?["2"] == .mouseMode,
                   "默认配置：电源键=JEV/Inbox Hub，鼠标模式迁入层2")
        }

        // v2-10. v8→v9：电源键迁移到 JEV/Inbox Hub + Orca 预设补齐（用户自定义保留）。
        do {
            var old = defaultConfig()
            old.version = 8
            old.profiles["global"]?["power"] = KeyBinding(tap: .system("display_sleep"),
                                                          hold: .mouseMode,
                                                          layers: ["2": .focusInput])
            old.profiles.removeValue(forKey: "com.stablyai.orca")
            let cfg = migrateConfigIfNeeded(old)
            let p = cfg.profiles["global"]?["power"]
            expect(cfg.version == MappingConfig.currentVersion
                   && p?.tap == .jevNextPending
                   && p?.hold == .jevVoiceCommand
                   && p?.double == .jevVoiceCommand
                   && p?.layers?["2"] == .mouseMode
                   && cfg.profiles["com.stablyai.orca"]?["menu"]?.layers?["2"]
                       == .keyStroke(key: "k", mods: ["left_cmd"]),
                   "v8→v9 电源键升级为 JEV/Inbox Hub 并补齐 Orca 预设")
        }

        // FX-3. MRU 回切纯逻辑（P6）：压栈去重/截断 + 回切目标挑选。
        do {
            var s: [String] = []
            s = KeyMapperApp.mruPush(s, "a")
            s = KeyMapperApp.mruPush(s, "b")
            s = KeyMapperApp.mruPush(s, "c")
            expect(s == ["c", "b", "a"], "MRU 压栈最新在前", "\(s)")
            s = KeyMapperApp.mruPush(s, "b")
            expect(s == ["b", "c", "a"], "MRU 重复项上浮去重", "\(s)")
            s = KeyMapperApp.mruPush(s, "d")
            expect(s == ["d", "b", "c", "a"], "MRU 容量 5 内不截断", "\(s)")
            s = KeyMapperApp.mruPush(s, "e"); s = KeyMapperApp.mruPush(s, "f")
            expect(s == ["f", "e", "d", "b", "c"], "MRU 容量截断到 5", "\(s)")
            expect(KeyMapperApp.mruBackTarget(s, current: "f") == "e", "MRU 回切=第一个非当前项")
            expect(KeyMapperApp.mruBackTarget(["d"], current: "d") == nil, "MRU 只有当前项时无目标")
            expect(KeyMapperApp.mruBackTarget([], current: nil) == nil, "MRU 空栈无目标")
        }

        // FX-4. app_mru_back 是合法的 system 动作 JSON（可绑定）。
        do {
            let parsed = try? JSONDecoder().decode(
                Action.self, from: Data(#"{"type":"system","value":"app_mru_back"}"#.utf8))
            expect(parsed == .system("app_mru_back"), "system(app_mru_back) JSON 可解析绑定")
        }

        // FX-5. vibe 对齐抽查：ChatGPT 桌面预设入库、飞书静音键改官方值、
        // 零同按原则下预设不占 TV hold（长按让位全局 App 轮盘）、不含 OK 手势。
        do {
            expect(Presets.workPresets.contains { $0.id == "ai_orca" }
                   && Presets.orca.bundleID == "com.stablyai.orca"
                   && Presets.orca.bindings["ok"]?.hold == .keyStroke(key: "c", mods: ["left_ctrl"])
                   && Presets.orca.bindings["ok"]?.layers?["2"] == .keyStroke(key: "a", mods: ["left_cmd", "left_option"])
                   && Presets.orca.bindings["up"]?.layers?["2"] == .keyStroke(key: "f7", mods: ["left_shift"]),
                   "Orca 预设（层0 + 层1/2 快捷键）")
            expect(Presets.workPresets.contains { $0.id == "ai_chatgpt_desktop" }
                   && Presets.chatGPT.bundleID == "com.openai.chat"
                   && Presets.chatGPT.bindings["menu"]?.layers?["2"] == .keyStroke(key: "k", mods: ["left_cmd"]),
                   "ChatGPT 桌面预设（控制模式菜单=Cmd+K）")
            expect(Presets.feishu.bundleID == "com.electron.lark"
                   && Presets.feishu.bindings["menu"]?.layers?["2"]
                       == .keyStroke(key: "d", mods: ["left_option", "left_shift"])
                   && Presets.feishu.bindings["tv"] == nil
                   && Presets.feishu.bindings["ok"]?.tap == .keyStroke(key: "return", mods: ["left_cmd"]),
                   "飞书：OK=⌘Enter 发送、静音进控制模式菜单、TV 归还控制模式")
            expect(Presets.weChat.bindings["menu"]?.layers?["2"] != nil
                   && Presets.weChat.bindings["menu"]?.tap == nil,
                   "微信控制模式菜单=文件传输助手宏且不占菜单 base 槽")
            var combo: String? = nil
            outer: for p in Presets.layerPresets + Presets.workPresets {
                for (key, b) in p.bindings {
                    if let g = b.gesture, !g.isEmpty { combo = "\(p.id).\(key).gesture"; break outer }
                    if key == "tv", b.hold != nil { combo = "\(p.id).tv.hold"; break outer }
                }
            }
            expect(combo == nil, "工作/层预设零同按：无手势、TV hold 让位轮盘", combo ?? "")
        }

        // CZ-1. Settings 新增覆盖项向后兼容：旧 JSON（无新字段）照常解码为 nil/默认。
        do {
            let old = #"{"holdMs":350,"doubleMs":250}"#
            let s = try? JSONDecoder().decode(MappingConfig.Settings.self, from: Data(old.utf8))
            expect(s != nil && s?.remoteVendorID == nil && s?.remoteProductID == nil
                   && s?.voiceOutputDevice == nil && s?.voiceCustomOutputDevice == nil && s?.terminalApps == nil,
                   "旧 settings JSON 解码兼容（新字段全 nil）")
            let new = #"{"holdMs":350,"doubleMs":250,"remoteVendorID":4660,"remoteProductID":43981,"voiceOutputDevice":"Loopback Audio","terminalApps":["com.example.term"]}"#
            let s2 = try? JSONDecoder().decode(MappingConfig.Settings.self, from: Data(new.utf8))
            expect(s2?.remoteVendorID == 0x1234 && s2?.remoteProductID == 0xABCD
                   && s2?.voiceOutputDevice == "Loopback Audio"
                   && s2?.terminalApps == ["com.example.term"],
                   "新 settings 字段解码")

            var selection = MappingConfig.Settings()
            selection.voiceOutputDevice = "MiRemoteV 2ch"
            selection.voiceCustomOutputDevice = "Loopback Audio"
            let saved = try? JSONEncoder().encode(selection)
            let restored = saved.flatMap { try? JSONDecoder().decode(MappingConfig.Settings.self, from: $0) }
            expect(restored?.voiceOutputDevice == "MiRemoteV 2ch"
                   && restored?.voiceCustomOutputDevice == "Loopback Audio",
                   "保存当前声卡后保留可切回的自定义设备")
        }

        // CZ-2. 遥控器 VID/PID 注入贯通：hidutil matching 串与 VID/PID 同步生成，
        // 默认值与历史硬编码字面量逐字节一致。
        do {
            expect(RemoteIdentity.hidutilMatching(vendorID: 0x2717, productID: 0x32B8)
                   == #"{"VendorID":0x2717,"ProductID":0x32B8}"#,
                   "hidutil matching 默认串与旧硬编码一致")
            RemoteIdentity.configure(vendorID: 0x1234, productID: 0xABCD)
            expect(RemoteIdentity.vendorID == 0x1234
                   && RemoteIdentity.hidutilMatching == #"{"VendorID":0x1234,"ProductID":0xABCD}"#,
                   "配置注入的 VID/PID 贯通到 matching 串")
            RemoteIdentity.configure(vendorID: nil, productID: nil)
            expect(RemoteIdentity.vendorID == 0x2717 && RemoteIdentity.productID == 0x32B8,
                   "VID/PID 配置缺省回落内置默认")
        }

        // CZ-3. 终端白名单可追加：配置项与内置列表合并，互不覆盖。
        do {
            FocusInput.extraTerminalBundles = ["com.example.myterm"]
            expect(FocusInput.isTerminalApp("com.example.myterm")
                   && FocusInput.isTerminalApp("com.apple.Terminal")
                   && !FocusInput.isTerminalApp("com.google.Chrome"),
                   "终端白名单配置追加生效且内置列表保留")
            FocusInput.extraTerminalBundles = []
        }

        // CZ-4. 语音触发三级合并：CLI 覆盖 配置(voiceProfiles.global) 覆盖 内置默认。
        do {
            let d = AppServices.startupVoiceTriggerConfig(globalRule: nil, cliKey: nil, cliMode: nil, cliIME: nil)
            expect(d == VoiceTriggerConfig(), "无配置无 CLI = 内置默认（右Option/hold/豆包）")
            let rule = VoiceTriggerRule(keyName: "fn", mode: "tap", imeBundlePrefix: "com.example.ime")
            let c = AppServices.startupVoiceTriggerConfig(globalRule: rule, cliKey: nil, cliMode: nil, cliIME: nil)
            expect(c.keyName == "fn" && c.mode == .tap && c.imeBundlePrefix == "com.example.ime",
                   "配置 global 规则覆盖内置默认")
            let cli = AppServices.startupVoiceTriggerConfig(
                globalRule: rule, cliKey: "f13", cliMode: "double", cliIME: .some(nil))
            expect(cli.keyName == "f13" && cli.mode == .double && cli.imeBundlePrefix == nil,
                   "CLI 三件套覆盖配置（--ime none → 不切输入法）")
            let bad = AppServices.startupVoiceTriggerConfig(
                globalRule: rule, cliKey: "no_such_key", cliMode: "no_such_mode", cliIME: nil)
            expect(bad.keyName == "fn" && bad.mode == .tap, "CLI 坏值安全回落配置值")
        }

        do {
            let cfg = VoiceTriggerConfig(keyName: "f13", mode: .tap, imeBundlePrefix: nil)
            let other = VoiceTriggerConfig(keyName: "fn", mode: .tap, imeBundlePrefix: nil)
            var context = VoiceTriggerContext(processID: 101, config: cfg)
            var keys: [VoiceTriggerConfig] = []
            var releases: [Bool] = []
            var inputSwitches = 0
            var inputRestores = 0
            var work: [(DispatchTimeInterval, DispatchWorkItem)] = []
            var nowNs: UInt64 = 0
            let voice = VoiceBridgeApp(
                outputName: nil, wavPath: nil, gainDB: 0, verbose: false,
                switchInput: true, doubao: true, sinkOverride: RecordingPCMSink(),
                io: VoiceBridgeApp.VoiceIO(
                    engageMic: { _ in inputSwitches += 1; return true },
                    restoreMic: { inputRestores += 1; return true },
                    begin: { request, done in keys.append(request.context.config); done(.emitted) }, end: { releases.append($0) },
                    cancel: {}, shutdown: {}
                ),
                schedule: { work.append(($0, $1)) },
                nowNs: { nowNs }
            )
            voice.resolveTriggerContext = { context }
            func pressVoice() {
                nowNs += 1_000_000_000
                voice.queue.sync {
                    voice.atvvVoiceStarted()
                    voice.atvvAudioFrame(Data([0]), sync: nil)
                    voice.atvvVoiceStopped()
                }
            }

            pressVoice()
            expect(!work.contains { $0.0 == .milliseconds(1_200) } && releases == [true],
                   "tap 第一击松手后保留默认输入和输入法")
            context = VoiceTriggerContext(processID: 202, config: other)
            pressVoice()
            expect(keys == [cfg] && inputSwitches == 1,
                   "tap 跨 App 不发快捷键也不重新切换默认输入")
            context = VoiceTriggerContext(processID: 101, config: other)
            pressVoice()
            voice.queue.sync { work.first { $0.0 == .milliseconds(1_200) }?.1.perform() }
            expect(keys == [cfg, cfg] && releases == [true, false] && inputRestores == 1,
                   "tap 切回时沿用原快捷键，结束后恢复默认输入")

            var selection = DefaultInputSelection()
            let switched = selection.engage(target: 2, current: 1) { $0 == 2 }
            var restored = false
            selection.restore(current: 3) { _ in restored = true; return true }
            expect(switched && !restored, "手动改选默认输入后保留用户的选择")

            var retrySelection = DefaultInputSelection()
            _ = retrySelection.engage(target: 2, current: 1) { $0 == 2 }
            let readFailed = retrySelection.restore(current: nil) { _ in true }
            var restoredAfterRetry: UInt32?
            let retried = retrySelection.restore(current: 2) { restoredAfterRetry = $0; return true }
            expect(readFailed == .retryNeeded && retried == .restored && restoredAfterRetry == 1,
                   "默认输入读取失败时保留待恢复记录并允许重试")
        }

        // CZ-5. 模式 B 的契约是「只触发、不碰音频」：即使收到遥控器音频帧，
        // 也不能启动、写入或停止 BlackHole sink；模式 A 保持完整音频生命周期。
        do {
            let macSink = RecordingPCMSink()
            let macMic = VoiceBridgeApp(outputName: nil, wavPath: nil, gainDB: 0, verbose: false,
                                        switchInput: false, doubao: false, sinkOverride: macSink)
            macMic.configureVoiceMode(routeRemoteAudio: false, switchInput: false, doubao: false)
            macMic.atvvVoiceStarted()
            macMic.atvvAudioFrame(Data([0x00]), sync: nil)
            macMic.atvvVoiceStopped()
            expect(macSink.startCount == 0 && macSink.writeCount == 0 && macSink.stopCount == 0,
                   "Mac 麦克风模式完全绕过 PCM/BlackHole sink")

            let remoteSink = RecordingPCMSink()
            let remoteMic = VoiceBridgeApp(outputName: nil, wavPath: nil, gainDB: 0, verbose: false,
                                           switchInput: false, doubao: false, sinkOverride: remoteSink)
            remoteMic.configureVoiceMode(routeRemoteAudio: true, switchInput: false, doubao: false)
            remoteMic.atvvVoiceStarted()
            remoteMic.atvvAudioFrame(Data([0x00]), sync: nil)
            remoteMic.atvvVoiceStopped()
            expect(remoteSink.startCount == 1 && remoteSink.writeCount == 1 && remoteSink.stopCount == 1,
                   "遥控器麦克风模式保留 PCM sink 完整生命周期")

            remoteMic.atvvVoiceStarted()
            remoteMic.configureVoiceMode(routeRemoteAudio: false, switchInput: false, doubao: false)
            remoteMic.atvvVoiceStarted()
            remoteMic.atvvAudioFrame(Data([0x00]), sync: nil)
            remoteMic.atvvVoiceStopped()
            expect(remoteSink.startCount == 2 && remoteSink.writeCount == 2 && remoteSink.stopCount == 2,
                   "切换模式后的重复 START 保留当前会话路由并对称停止")

            remoteMic.atvvVoiceStarted()
            remoteMic.atvvAudioFrame(Data([0x00]), sync: nil)
            remoteMic.atvvVoiceStopped()
            expect(remoteSink.startCount == 2 && remoteSink.writeCount == 2 && remoteSink.stopCount == 2,
                   "下一次语音会话采用更新后的麦克风模式")

            remoteMic.configureVoiceMode(routeRemoteAudio: true, switchInput: false, doubao: false)
            remoteMic.atvvVoiceStarted()
            remoteMic.atvvDisconnected(error: nil)
            expect(remoteSink.startCount == 3 && remoteSink.stopCount == 3,
                   "活动语音会话断连时停止已启用的 PCM sink")

            remoteMic.atvvVoiceStarted()
            remoteMic.atvvAudioFrame(Data([0x00]), sync: nil)
            remoteMic.atvvVoiceStopped()
            expect(remoteSink.startCount == 4 && remoteSink.writeCount == 3 && remoteSink.stopCount == 4,
                   "断连后的新 START 可以启动并结束新会话")
        }

        do {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("miremote-selftest-\(UUID().uuidString).wav")
            defer { try? FileManager.default.removeItem(at: url) }
            let sink = TeeSink([WAVSink(url: url)])
            sink.streamStarted(sampleRate: 16000)
            sink.write([12])
            sink.streamStopped()
            let completed = try? Data(contentsOf: url)
            sink.streamStarted(sampleRate: 16000)
            sink.write([42, 43])
            sink.streamAborted()
            expect(completed?.count == 46 && (try? Data(contentsOf: url)) == completed,
                   "中断语音流保留上一段完整 WAV")
        }

        do {
            let ring = AudioPlaybackRingBuffer(capacity: 128)
            expect(ring.prepareToStop() == .noAudio, "零帧语音流可以直接停机")
            ring.beginRendering()
            ring.write([0.25, -0.25])
            var out = [Float](repeating: -1, count: 4)
            out.withUnsafeMutableBufferPointer { buffer in
                ring.submit(into: buffer.baseAddress!, count: buffer.count) {
                    expect(ring.prepareToStop() == .waitingForSamples,
                           "最后一批音频提交期间继续等待")
                }
            }
            expect(out == [0.25, -0.25, 0, 0] && ring.prepareToStop() == .ready,
                   "尾音交给 AudioQueue 后可以请求异步停机")
        }

        // 语音触发状态机：tap 只在按下发键、松开不补发；double 保持双击开始 / 单击结束。
        do {
            var sm = VoiceTriggerStateMachine()
            let holdCfg = VoiceTriggerConfig()
            expect(sm.begin(config: holdCfg).emission == .keyDown, "hold 开始按下触发键")
            expect(sm.begin(config: holdCfg).emission == .none, "hold 抖动合并：已按下不再发 keyDown")
            expect(sm.end(keepTapOpen: false) == .scheduleHoldRelease, "hold 结束安排松键")
            expect(sm.completeHoldRelease() == .init(config: holdCfg, emission: .keyUp),
                   "hold 用原配置松开触发键")
            expect(sm.end(keepTapOpen: false) == .none, "hold 未按下时 end 为空")
            expect(sm.begin(config: holdCfg).emission == .keyDown, "hold 可以重新按下")
            expect(sm.shutdown() == .init(config: holdCfg, emission: .keyUp), "hold shutdown 对称释放触发键")

            let doubleCfg = VoiceTriggerConfig(keyName: "right_option", mode: .double, imeBundlePrefix: "com.bytedance.inputmethod")
            expect(sm.begin(config: doubleCfg).emission == .doubleTap, "double 完整周期开始发双击")
            expect(sm.end(keepTapOpen: false) == .emitAndRestore(.init(config: doubleCfg, emission: .tap)),
                   "double 完整周期结束发单击并恢复输入法")
            expect(sm.end(keepTapOpen: false) == .none, "double 未处于活跃会话时 end 不发键")
            expect(sm.begin(config: doubleCfg).emission == .doubleTap, "double 结束后立即按下仍发双击")
            expect(sm.shutdown() == .init(config: doubleCfg, emission: .tap), "double shutdown 补发结束单击")
            expect(sm.shutdown() == nil, "double shutdown 无活跃会话时不补发")

            let tapCfg = VoiceTriggerConfig(keyName: "fn", mode: .tap, imeBundlePrefix: "com.bytedance.inputmethod")
            let tapContext = VoiceTriggerContext(processID: 101, config: tapCfg)
            var tapSession = TapVoiceSession()
            expect(tapSession.press(tapContext, nowNs: 0) == .startTap(tapCfg, token: 1), "tap 首按开始录音")
            expect(tapSession.confirm(token: 1, result: .emitted) == .started, "tap 首按发键成功后锁存")
            expect(sm.begin(config: tapCfg).emission == .tap, "tap 首按发单击")
            expect(sm.end(keepTapOpen: tapSession.isOpen) == .none, "tap 首按松开不提前恢复输入法")
            expect(tapSession.press(tapContext, nowNs: 249_999_999) == .ignored, "tap 250ms 内第二次按下合并")
            expect(tapSession.press(tapContext, nowNs: 250_000_000) == .stopTap(tapCfg, token: 2), "tap 250ms 后允许次按结束")
            expect(tapSession.confirm(token: 2, result: .emitted) == .stopped, "tap 次按发键成功后解除锁存")
            expect(sm.begin(config: tapCfg).emission == .tap, "tap 次按发单击")
            expect(sm.end(keepTapOpen: tapSession.isOpen) == .restoreOnly, "tap 次按结束后才恢复输入法")
            expect(sm.begin(config: tapCfg).emission == .tap, "tap 可以重新按下")
            expect(sm.shutdown() == nil, "tap shutdown 不补发单击")
        }

        print(failures == 0 ? "SELF-TEST PASS" : "SELF-TEST FAIL (\(failures))")
        return failures == 0 ? 0 : 1
    }
}
