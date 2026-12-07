import AppKit
import ApplicationServices
import Combine
import os
import Testing
@testable import MiRemote

private actor AsyncLatch {
    private var released = false
    private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var cancelledWaiters = Set<UUID>()

    func wait(timeout: Duration = .seconds(5)) async -> Bool {
        if released { return true }
        let id = UUID()
        let timeoutTask = Task {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            self.failWaiter(id: id)
        }
        let gotSignal = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if released {
                    continuation.resume(returning: true)
                    return
                }
                if cancelledWaiters.remove(id) != nil {
                    continuation.resume(returning: false)
                    return
                }
                waiters[id] = continuation
            }
        } onCancel: {
            Task { await self.failWaiter(id: id) }
        }
        timeoutTask.cancel()
        return gotSignal
    }

    private func failWaiter(id: UUID) {
        if let continuation = waiters.removeValue(forKey: id) {
            continuation.resume(returning: false)
        } else if !released {
            cancelledWaiters.insert(id)
        }
    }

    func release() {
        guard !released else { return }
        released = true
        cancelledWaiters.removeAll()
        let list = waiters.values
        waiters.removeAll()
        for waiter in list { waiter.resume(returning: true) }
    }
}

private actor RoundController {
    private var round = 0
    let firstEntered = AsyncLatch()
    let releaseFirst = AsyncLatch()

    func nextRound() -> Int {
        round += 1
        return round
    }
}

private func makeTestCGImage(width: Int = 2, height: Int = 2) -> CGImage {
    let space = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    return ctx.makeImage()!
}

private enum FakeSpaces {
    static let mainConnZero: SkyLightSpaces.MainConnectionFn = { 0 }
    static let mainConnValid: SkyLightSpaces.MainConnectionFn = { 1 }
    static let copySpacesNil: SkyLightSpaces.CopySpacesForWindowsFn = { _, _, _ in nil }
    static let copySpacesOtherOnly: SkyLightSpaces.CopySpacesForWindowsFn = { _, mask, _ in
        let arr: CFArray = mask == SkyLightSpaces.otherSpacesMask
            ? [NSNumber(value: 20)] as CFArray
            : [] as CFArray
        return Unmanaged.passRetained(arr)
    }
    static let copySpacesCurrentOnly: SkyLightSpaces.CopySpacesForWindowsFn = { _, mask, _ in
        let arr: CFArray = mask == SkyLightSpaces.currentSpacesMask
            ? [NSNumber(value: 10)] as CFArray
            : [] as CFArray
        return Unmanaged.passRetained(arr)
    }
    static let copySpacesNone: SkyLightSpaces.CopySpacesForWindowsFn = { _, _, _ in
        Unmanaged.passRetained([] as CFArray)
    }
    static let recheckTracker = OSAllocatedUnfairLock<[CGWindowID: Int]>(initialState: [:])
    static let copySpacesOtherRecheckHit: SkyLightSpaces.CopySpacesForWindowsFn = { _, mask, query in
        guard let ids = query as? [NSNumber], let rawID = ids.first?.uint32Value else {
            return Unmanaged.passRetained([] as CFArray)
        }
        if mask == SkyLightSpaces.otherSpacesMask {
            let callIndex = recheckTracker.withLock { counts in
                let next = (counts[rawID] ?? 0) + 1
                counts[rawID] = next
                return next
            }
            let arr: CFArray = callIndex >= 2 ? ([NSNumber(value: 30)] as CFArray) : ([] as CFArray)
            return Unmanaged.passRetained(arr)
        }
        return Unmanaged.passRetained([] as CFArray)
    }
    static let copySpacesOtherRecheckNil: SkyLightSpaces.CopySpacesForWindowsFn = { _, mask, query in
        guard let ids = query as? [NSNumber], let rawID = ids.first?.uint32Value else {
            return nil
        }
        if mask == SkyLightSpaces.otherSpacesMask {
            let callIndex = recheckTracker.withLock { counts in
                let next = (counts[rawID] ?? 0) + 1
                counts[rawID] = next
                return next
            }
            if callIndex >= 2 { return nil }
        }
        return Unmanaged.passRetained([] as CFArray)
    }
}

struct WindowSwitcherTests {
    private typealias Win = WindowSwitcher.WindowInfo
    private typealias Cand = WindowSwitcher.AXWindowCandidate

    @Test func planActivationPrefersExactIDAndDoesNotLetSameTitleStealHiddenTab() {
        let hiddenTab = Win(pid: 42, windowID: 202, title: "zsh")
        let visibleSameTitle = Cand(index: 0, windowID: 101, title: "zsh")

        // Hidden duplicate-title tab must press AXTabGroup buttons instead of raising the wrong visible window.
        let tabPlan = WindowSwitcher.planActivation(
            target: hiddenTab,
            axWindows: [visibleSameTitle],
            tabButtonTitles: ["logs", "zsh", "zsh"]
        )
        #expect(tabPlan == .pressTabs(indices: [1, 2], fallbackAXIndex: nil))

        // Exact CGWindowID match wins immediately even when another window shares the title.
        let exactPlan = WindowSwitcher.planActivation(
            target: hiddenTab,
            axWindows: [visibleSameTitle, Cand(index: 1, windowID: 202, title: "zsh")],
            tabButtonTitles: ["zsh"]
        )
        #expect(exactPlan == .raiseAXWindow(index: 1))

        // Same-title window on another Space (not in AX list, no matching tabs) uses SkyLight fallback.
        let otherSpacePlan = WindowSwitcher.planActivation(
            target: hiddenTab,
            axWindows: [visibleSameTitle],
            tabButtonTitles: ["other"]
        )
        #expect(otherSpacePlan == .skyLight)
    }

    @Test func planActivationFallsBackToTitleOnlyWhenWindowIDUnavailable() {
        let target = Win(pid: 42, windowID: 202, title: "Editor")
        let unknownID = Cand(index: 0, windowID: nil, title: "Editor")

        // When _AXUIElementGetWindow is missing (windowID == nil), title fallback works when no tabs match.
        #expect(WindowSwitcher.planActivation(target: target, axWindows: [unknownID], tabButtonTitles: [])
                == .raiseAXWindow(index: 0))

        // When matching tabs exist even with unknown windowID, tab press still goes first with AX fallback.
        #expect(WindowSwitcher.planActivation(target: target, axWindows: [unknownID], tabButtonTitles: ["Editor"])
                == .pressTabs(indices: [0], fallbackAXIndex: 0))
    }

    @Test func privateSymbolsDegradeGracefullyWhenMissing() {
        #expect(PrivateAXWindow.loadSymbol(open: { _ in nil }) == nil)
        #expect(PrivateAXWindow.loadSymbol(open: { _ in UnsafeMutableRawPointer(bitPattern: 1) },
                                           symbol: { _, _ in nil }) == nil)
        #expect(PrivateAXWindow.windowID(of: AXUIElementCreateSystemWide(), resolver: nil) == nil)

        #expect(SkyLightFocus.loadSymbols(open: { _ in nil }) == nil)
        #expect(SkyLightFocus.loadSymbols(open: { _ in UnsafeMutableRawPointer(bitPattern: 1) },
                                          symbol: { _, _ in nil }) == nil)
        #expect(!SkyLightFocus.focus(pid: 1, windowID: 99, symbols: nil))
    }

    @Test func skyLightSpacesSymbolsLoadFallbackAndDegradeSafely() {
        #expect(SkyLightSpaces.loadSymbols(open: { _ in nil }) == nil)
        #expect(SkyLightSpaces.loadSymbols(open: { _ in UnsafeMutableRawPointer(bitPattern: 1) },
                                           symbol: { _, _ in nil }) == nil)

        // SkyLight 打开失败时回退到 CoreGraphics，且支持 SLS* 备用符号名
        let coreGraphicsOnly = SkyLightSpaces.loadSymbols(
            open: { path in path.contains("CoreGraphics") ? UnsafeMutableRawPointer(bitPattern: 2) : nil },
            symbol: { _, name in
                switch name {
                case "SLSMainConnectionID":
                    return unsafeBitCast(FakeSpaces.mainConnValid, to: UnsafeMutableRawPointer.self)
                case "SLSCopySpacesForWindows":
                    return unsafeBitCast(FakeSpaces.copySpacesCurrentOnly, to: UnsafeMutableRawPointer.self)
                default:
                    return nil
                }
            }
        )
        #expect(coreGraphicsOnly != nil)
        #expect(SkyLightSpaces.placement(of: 10, symbols: coreGraphicsOnly) == .currentSpaceOnly)

        #expect(SkyLightSpaces.placement(of: 10, symbols: nil) == nil)
        #expect(SkyLightSpaces.placement(
            of: 10,
            symbols: .init(mainConnection: FakeSpaces.mainConnZero, copySpacesForWindows: FakeSpaces.copySpacesOtherOnly)
        ) == nil)
        #expect(SkyLightSpaces.placement(
            of: 10,
            symbols: .init(mainConnection: FakeSpaces.mainConnValid, copySpacesForWindows: FakeSpaces.copySpacesNil)
        ) == nil)
        #expect(SkyLightSpaces.placement(
            of: 10,
            symbols: .init(mainConnection: FakeSpaces.mainConnValid, copySpacesForWindows: FakeSpaces.copySpacesOtherOnly)
        ) == .otherSpace)
        #expect(SkyLightSpaces.placement(
            of: 10,
            symbols: .init(mainConnection: FakeSpaces.mainConnValid, copySpacesForWindows: FakeSpaces.copySpacesCurrentOnly)
        ) == .currentSpaceOnly)
        #expect(SkyLightSpaces.placement(
            of: 10,
            symbols: .init(mainConnection: FakeSpaces.mainConnValid, copySpacesForWindows: FakeSpaces.copySpacesNone)
        ) == .noSpace)

        defer {
            FakeSpaces.recheckTracker.withLock {
                $0.removeValue(forKey: 101)
                $0.removeValue(forKey: 102)
            }
        }
        // 两次查询间隙窗口被切到其他非活跃 Space：复查 otherSpacesMask 命中返回 .otherSpace
        #expect(SkyLightSpaces.placement(
            of: 101,
            symbols: .init(mainConnection: FakeSpaces.mainConnValid, copySpacesForWindows: FakeSpaces.copySpacesOtherRecheckHit)
        ) == .otherSpace)
        // 复查 otherSpacesMask 返回 nil 时降级返回 nil
        #expect(SkyLightSpaces.placement(
            of: 102,
            symbols: .init(mainConnection: FakeSpaces.mainConnValid, copySpacesForWindows: FakeSpaces.copySpacesOtherRecheckNil)
        ) == nil)
    }

    @Test func collectTabButtonsReportsFailureAndSnapshotDegradesToNil() {
        #expect(WindowSwitcher.isAbsentAXAttributeError(.noValue))
        #expect(WindowSwitcher.isAbsentAXAttributeError(.attributeUnsupported))
        #expect(!WindowSwitcher.isAbsentAXAttributeError(.cannotComplete))
        #expect(!WindowSwitcher.isAbsentAXAttributeError(.invalidUIElement))
        #expect(!WindowSwitcher.isAbsentAXAttributeError(.failure))
        #expect(!WindowSwitcher.isAbsentAXAttributeError(.notImplemented))
        #expect(!WindowSwitcher.isAbsentAXAttributeError(.apiDisabled))

        final class MockNode {
            let role: WindowSwitcher.AXAttrRead<String>
            let subrole: WindowSwitcher.AXAttrRead<String>
            let title: WindowSwitcher.AXAttrRead<String>
            let children: WindowSwitcher.AXAttrRead<[MockNode]>
            init(
                role: WindowSwitcher.AXAttrRead<String> = .absent,
                subrole: WindowSwitcher.AXAttrRead<String> = .absent,
                title: WindowSwitcher.AXAttrRead<String> = .absent,
                children: WindowSwitcher.AXAttrRead<[MockNode]> = .value([])
            ) {
                self.role = role
                self.subrole = subrole
                self.title = title
                self.children = children
            }
        }

        func collect(_ root: MockNode) -> [String]? {
            var out: [(MockNode, String)] = []
            guard WindowSwitcher.collectTabButtons(
                root,
                children: \.children,
                role: \.role,
                subrole: \.subrole,
                title: \.title,
                into: &out
            ) else { return nil }
            return out.map(\.1)
        }

        let failingTab = MockNode(subrole: .value("AXTabButton"), title: .absent)
        let activeTab = MockNode(subrole: .value("AXTabButton"), title: .value("B"))
        let incompleteGroup = MockNode(role: .value("AXTabGroup"), children: .value([activeTab, failingTab]))
        let incompleteRoot = MockNode(role: .value("AXWindow"), children: .value([incompleteGroup]))

        var partialOut: [(MockNode, String)] = []
        let okIncomplete = WindowSwitcher.collectTabButtons(
            incompleteRoot,
            children: \.children,
            role: \.role,
            subrole: \.subrole,
            title: \.title,
            into: &partialOut
        )
        #expect(!okIncomplete)
        #expect(partialOut.map(\.1) == ["B"])
        #expect(WindowSwitcher.buildAXWindowSnapshot(
            windows: [incompleteRoot],
            windowID: { _ in 10 },
            collectTabTitles: collect
        ) == nil)

        // 若兄弟节点读取 AXChildren 失败（如 .invalidUIElement / .cannotComplete），即使存在另一组完整标签栏也必须整体降级为 nil
        let validGroup = MockNode(role: .value("AXTabGroup"), children: .value([
            MockNode(subrole: .value("AXTabButton"), title: .value("B")),
            MockNode(subrole: .value("AXTabButton"), title: .value("C")),
        ]))
        let failedSibling = MockNode(role: .value("AXGroup"), children: .failed)
        let mixedFailureRoot = MockNode(role: .value("AXWindow"), children: .value([validGroup, failedSibling]))
        #expect(collect(mixedFailureRoot) == nil)
        #expect(WindowSwitcher.buildAXWindowSnapshot(
            windows: [mixedFailureRoot],
            windowID: { _ in 10 },
            collectTabTitles: collect
        ) == nil)

        // 仅当叶子节点返回 .absent（.noValue / .attributeUnsupported）时才视为无子项，不影响完整标签组
        let absentSibling = MockNode(role: .value("AXStaticText"), children: .absent)
        let completeRoot = MockNode(role: .value("AXWindow"), children: .value([validGroup, absentSibling]))
        let completeSnapshot = WindowSwitcher.buildAXWindowSnapshot(
            windows: [completeRoot],
            windowID: { _ in 10 },
            collectTabTitles: collect
        )
        #expect(completeSnapshot?.windowIDs == [10])
        #expect(completeSnapshot?.tabbedWindows == [
            WindowSwitcher.TabbedAXWindow(windowID: 10, tabTitles: ["B", "C"]),
        ])

        // 独立非标签 AX 窗口拿不到 windowID 时同样返回 nil，防止该独立窗在过滤时漏出 axWindowIDs
        let standaloneRoot = MockNode(role: .value("AXWindow"), children: .absent)
        #expect(WindowSwitcher.buildAXWindowSnapshot(
            windows: [completeRoot, standaloneRoot],
            windowID: { node in node === completeRoot ? 10 : nil },
            collectTabTitles: collect
        ) == nil)
    }

    @Test func spaceAwareGhostFilterDropsSameSpaceClosedTabsWhileKeepingLiveTabsAndOtherSpaceWindows() {
        let tabbed = WindowSwitcher.TabbedAXWindow(windowID: 5271, tabTitles: ["A", "B", "C"])
        // 同名候选（4063 与 2987 同名 "C"）超出剩余配额时保守全部保留；
        // .noSpace 候选（584 与跨 Space 隐藏标签 999）无法证明属于当前 Space 标签组，一律保守保留；
        // 仅确属当前 Space（.currentSpaceOnly）且无剩余配额（"B" 997 与 "stale" 998）被过滤。
        let wins = [
            Win(pid: 1, windowID: 5271, title: "B"),
            Win(pid: 1, windowID: 4063, title: "C"),
            Win(pid: 1, windowID: 2987, title: "C"),
            Win(pid: 1, windowID: 584, title: "A"),
            Win(pid: 1, windowID: 997, title: "B"),
            Win(pid: 1, windowID: 999, title: "OtherSpaceHiddenTab"),
            Win(pid: 1, windowID: 998, title: "stale"),
            Win(pid: 1, windowID: 7001, title: "OtherWork"),
            Win(pid: 1, windowID: 7002, title: "A"),
        ]
        let placements: [CGWindowID: WindowSpacePlacement] = [
            4063: .currentSpaceOnly,
            2987: .currentSpaceOnly,
            584: .noSpace,
            997: .currentSpaceOnly,
            999: .noSpace,
            998: .currentSpaceOnly,
            7001: .otherSpace,
            7002: .otherSpace,
        ]
        let kept = WindowSwitcher.filterGroupWindows(
            wins,
            axWindowIDs: [5271],
            tabbedWindows: [tabbed],
            onScreenIDs: [5271],
            spacePlacements: placements,
            hasWindowIDAPI: true,
            hasSpaceAPI: true
        )
        #expect(kept.map(\.windowID) == [5271, 4063, 2987, 584, 999, 7001, 7002])

        // 即使旧幽灵 2987 按 MRU 排在活标签 4063 之前，也绝不误删活标签 4063
        let reversedDuplicateOrder = [
            Win(pid: 1, windowID: 5271, title: "B"),
            Win(pid: 1, windowID: 2987, title: "C"),
            Win(pid: 1, windowID: 4063, title: "C"),
        ]
        let keptReversed = WindowSwitcher.filterGroupWindows(
            reversedDuplicateOrder,
            axWindowIDs: [5271],
            tabbedWindows: [tabbed],
            onScreenIDs: [5271],
            spacePlacements: placements,
            hasWindowIDAPI: true,
            hasSpaceAPI: true
        )
        #expect(keptReversed.map(\.windowID) == [5271, 2987, 4063])
    }

    @Test func spaceAwareGhostFilterPreservesNonTabbedStandaloneHiddenAndDegradedCases() {
        let tabbedA = WindowSwitcher.TabbedAXWindow(windowID: 10, tabTitles: ["Home", "Logs"])
        let tabbedB = WindowSwitcher.TabbedAXWindow(windowID: 20, tabTitles: ["Docs", "Logs"])
        let wins = [
            Win(pid: 1, windowID: 10, title: "Home"),
            Win(pid: 1, windowID: 11, title: "Logs"),          // 当前 Space 隐藏标签 1
            Win(pid: 1, windowID: 20, title: "Docs"),
            Win(pid: 1, windowID: 21, title: "Logs"),          // 当前 Space 隐藏标签 2（多标签窗累加配额）
            Win(pid: 1, windowID: 30, title: "Logs"),          // 独立无标签栏 AX 窗：不得抢占标签配额
            Win(pid: 1, windowID: 40, title: "OnScreen"),      // 不在 AX 但在屏窗口：保留
            Win(pid: 1, windowID: 50, title: "UnknownSp"),     // Space 未知：保留
            Win(pid: 1, windowID: 60, title: ""),              // 无标题隐藏窗：保留
            Win(pid: 1, windowID: 70, title: "OtherSpace"),    // 其他 Space：保留
            Win(pid: 1, windowID: 80, title: "Ghost"),         // 当前 Space 无配额幽灵：过滤
            Win(pid: 1, windowID: 81, title: "OtherSpaceTab"), // .noSpace 无法确认归属：保守保留
        ]
        let placements: [CGWindowID: WindowSpacePlacement] = [
            11: .currentSpaceOnly,
            21: .currentSpaceOnly,
            60: .currentSpaceOnly,
            70: .otherSpace,
            80: .currentSpaceOnly,
            81: .noSpace,
        ]

        // 多标签窗 + 独立同名 AX 窗不抢占配额 + .noSpace 与各类保守保留分支
        let filtered = WindowSwitcher.filterGroupWindows(
            wins,
            axWindowIDs: [10, 20, 30],
            tabbedWindows: [tabbedA, tabbedB],
            onScreenIDs: [10, 20, 30, 40],
            spacePlacements: placements,
            hasWindowIDAPI: true,
            hasSpaceAPI: true
        )
        #expect(filtered.map(\.windowID) == [10, 11, 20, 21, 30, 40, 50, 60, 70, 81])

        // 无原生标签栏 App（tabbedWindows 为空）保留全部窗口
        #expect(WindowSwitcher.filterGroupWindows(
            wins, axWindowIDs: [10], tabbedWindows: [], onScreenIDs: [10],
            spacePlacements: placements, hasWindowIDAPI: true, hasSpaceAPI: true
        ).map(\.windowID) == wins.map(\.windowID))

        // 缺少录屏权限（可见标签页标题为空）或标题格式不一致（如 Terminal.app）保守保留全部窗口
        let noScreenRecWins = [Win(pid: 1, windowID: 10, title: ""), Win(pid: 1, windowID: 80, title: "")]
        #expect(WindowSwitcher.filterGroupWindows(
            noScreenRecWins, axWindowIDs: [10], tabbedWindows: [tabbedA], onScreenIDs: [10],
            spacePlacements: [80: .currentSpaceOnly], hasWindowIDAPI: true, hasSpaceAPI: true
        ).map(\.windowID) == [10, 80])

        let terminalMismatchWins = [
            Win(pid: 1, windowID: 10, title: "~/Code — zsh"),
            Win(pid: 1, windowID: 11, title: "~/Docs — zsh"),
        ]
        let terminalTabbed = WindowSwitcher.TabbedAXWindow(windowID: 10, tabTitles: ["~/Code", "~/Docs"])
        #expect(WindowSwitcher.filterGroupWindows(
            terminalMismatchWins, axWindowIDs: [10], tabbedWindows: [terminalTabbed], onScreenIDs: [10],
            spacePlacements: [11: .currentSpaceOnly], hasWindowIDAPI: true, hasSpaceAPI: true
        ).map(\.windowID) == [10, 11])

        // 隐藏 App / 缺 AX 窗口 / 缺私有 ID API / 缺 Space API 均保留全部窗口
        for args in [
            (ax: Set<CGWindowID>([10, 20, 30]), widAPI: true, spAPI: true, hidden: true),
            (ax: Set<CGWindowID>(), widAPI: true, spAPI: true, hidden: false),
            (ax: Set<CGWindowID>([10, 20, 30]), widAPI: false, spAPI: true, hidden: false),
            (ax: Set<CGWindowID>([10, 20, 30]), widAPI: true, spAPI: false, hidden: false),
        ] {
            #expect(WindowSwitcher.filterGroupWindows(
                wins, axWindowIDs: args.ax, tabbedWindows: [tabbedA, tabbedB], onScreenIDs: [10],
                spacePlacements: placements, hasWindowIDAPI: args.widAPI, hasSpaceAPI: args.spAPI,
                isAppHidden: args.hidden
            ).map(\.windowID) == wins.map(\.windowID))
        }
    }

    @Test func dropGhostsSkipsUnnecessaryAppsRespectsBudgetAndReconcilesSelection() {
        let wins = [
            // pid 100: 全部在屏 → 跳过 Space 和 AX 查询
            Win(pid: 100, windowID: 1001, title: "On1"),
            Win(pid: 100, windowID: 1002, title: "On2"),
            // pid 101: 单窗 → 跳过
            Win(pid: 101, windowID: 1011, title: "Solo"),
            // pid 102: 仅无标题离线窗 → 跳过
            Win(pid: 102, windowID: 1021, title: "Active"),
            Win(pid: 102, windowID: 1022, title: ""),
            // pid 103: 隐藏 App → 跳过
            Win(pid: 103, windowID: 1031, title: "HiddenA"),
            Win(pid: 103, windowID: 1032, title: "HiddenB"),
            // pid 104: 全部离线有标题窗均在 otherSpace → 跳过 AX 查询
            Win(pid: 104, windowID: 1041, title: "Space1"),
            Win(pid: 104, windowID: 1042, title: "Space2"),
            // pid 107: 全部离线有标题窗均为 .noSpace（可能是其他 Space 隐藏标签）→ 跳过 AX 查询并保留
            Win(pid: 107, windowID: 1071, title: "OtherGroupMain"),
            Win(pid: 107, windowID: 1072, title: "OtherSpaceHidden"),
            // pid 105: 存在 .currentSpaceOnly 候选 → 查询 AX 并过滤幽灵 1052，之后耗尽预算
            Win(pid: 105, windowID: 1051, title: "Main"),
            Win(pid: 105, windowID: 1052, title: "Closed"),
            // pid 106: 预算耗尽后不得再发 AX，保守全部保留
            Win(pid: 106, windowID: 1061, title: "LateMain"),
            Win(pid: 106, windowID: 1062, title: "LateGhost"),
        ]
        let onScreen: Set<CGWindowID> = [1001, 1002, 1021, 1031, 1041, 1071, 1051, 1061]
        let hiddenPIDs: Set<pid_t> = [103]

        #expect(WindowSwitcher.hasGhostFilterCandidates(wins, onScreenIDs: onScreen, hiddenPIDs: hiddenPIDs))
        #expect(!WindowSwitcher.hasGhostFilterCandidates(
            wins.filter { $0.pid == 100 || $0.pid == 101 || $0.pid == 102 || $0.pid == 103 },
            onScreenIDs: onScreen,
            hiddenPIDs: hiddenPIDs
        ))

        var spaceQueriedIDs: [CGWindowID] = []
        var axQueriedPIDs: [pid_t] = []
        var clock: TimeInterval = 100.0

        let kept = WindowSwitcher.dropGhosts(
            wins,
            onScreenIDs: onScreen,
            hiddenPIDs: hiddenPIDs,
            budget: 0.15,
            now: { clock },
            hasWindowIDAPI: true,
            hasSpaceAPI: true,
            placementProvider: { wid in
                spaceQueriedIDs.append(wid)
                switch wid {
                case 1042: return .otherSpace
                case 1072: return .noSpace
                default: return .currentSpaceOnly
                }
            },
            axSnapshotProvider: { pid, remaining in
                axQueriedPIDs.append(pid)
                #expect(remaining > 0 && remaining <= 0.15)
                clock += 0.20
                return (
                    windowIDs: [1051],
                    tabbedWindows: [WindowSwitcher.TabbedAXWindow(windowID: 1051, tabTitles: ["Main"])]
                )
            }
        )

        #expect(spaceQueriedIDs == [1042, 1072, 1052])
        #expect(axQueriedPIDs == [105])
        #expect(!kept.contains(where: { $0.windowID == 1052 }))
        #expect(kept.map(\.windowID) == [1001, 1002, 1011, 1021, 1022, 1031, 1032, 1041, 1042, 1071, 1072, 1051, 1061, 1062])

        let entries = [
            WindowSwitcher.PickerEntry(window: Win(pid: 105, windowID: 1051, title: "Main"), appName: "App", bundleID: nil),
            WindowSwitcher.PickerEntry(window: Win(pid: 105, windowID: 1052, title: "Closed"), appName: "App", bundleID: nil),
            WindowSwitcher.PickerEntry(window: Win(pid: 106, windowID: 1061, title: "LateMain"), appName: "Late", bundleID: nil),
        ]
        #expect(WindowSwitcher.reconcileFilteredEntries(
            currentEntries: entries,
            currentIndex: 0,
            userNavigated: false,
            filteredMRUOrder: entries.map(\.window)
        ) == nil)

        let preserved = WindowSwitcher.reconcileFilteredEntries(
            currentEntries: entries,
            currentIndex: 2,
            userNavigated: true,
            filteredMRUOrder: [entries[0].window, entries[2].window]
        )
        #expect(preserved?.entries.map(\.window.windowID) == [1051, 1061])
        #expect(preserved?.selected == 1)

        let clamped = WindowSwitcher.reconcileFilteredEntries(
            currentEntries: entries,
            currentIndex: 1,
            userNavigated: true,
            filteredMRUOrder: [entries[0].window, entries[2].window]
        )
        #expect(clamped?.selected == 1)

        let autoDefault = WindowSwitcher.reconcileFilteredEntries(
            currentEntries: entries,
            currentIndex: 1,
            userNavigated: false,
            filteredMRUOrder: [entries[0].window, entries[2].window]
        )
        #expect(autoDefault?.selected == 1)
    }

    @Test func asyncLatchWaitTimesOutWhenNotReleased() async {
        let latch = AsyncLatch()
        let timedOut = await latch.wait(timeout: .milliseconds(20))
        #expect(!timedOut)
        await latch.release()
        let signalled = await latch.wait(timeout: .milliseconds(20))
        #expect(signalled)
    }

    @Test func activationGenerationAndMRUProviderLifecycle() {
        let g1 = WindowSwitcher.beginActivationGeneration()
        #expect(WindowSwitcher.isCurrentActivationGeneration(g1))
        let g2 = WindowSwitcher.beginActivationGeneration()
        #expect(g2 != g1)
        #expect(!WindowSwitcher.isCurrentActivationGeneration(g1))
        #expect(WindowSwitcher.isCurrentActivationGeneration(g2))

        let ownerA = UUID()
        let ownerB = UUID()
        defer {
            WindowSwitcher.clearMRUProvider(owner: ownerA)
            WindowSwitcher.clearMRUProvider(owner: ownerB)
        }
        WindowSwitcher.setMRUProvider(owner: ownerA) { [11] }
        #expect(WindowSwitcher.currentMRU() == [11])
        WindowSwitcher.setMRUProvider(owner: ownerB) { [22] }
        WindowSwitcher.clearMRUProvider(owner: ownerA)
        #expect(WindowSwitcher.currentMRU() == [22])
        WindowSwitcher.clearMRUProvider(owner: ownerB)
        #expect(WindowSwitcher.currentMRU().isEmpty)
    }

    @MainActor
    @Test func thumbnailCachePurgesEntriesWhenPermissionIsRevoked() {
        var allowed = true
        let cache = WindowThumbnailCache(hasCapturePermission: { allowed })
        let image = NSImage(size: NSSize(width: 20, height: 10))
        cache.storeForTesting(image, for: 42)
        #expect(cache.images(for: [42]).count == 1)

        allowed = false
        #expect(cache.images(for: [42]).isEmpty)

        // Revoked cache entries remain cleared even if permission becomes available again.
        allowed = true
        #expect(cache.images(for: [42]).isEmpty)

        cache.storeForTesting(image, for: 43)
        allowed = false
        cache.capture([43]) { _, _ in Issue.record("Should not capture without permission") }
        allowed = true
        #expect(cache.images(for: [43]).isEmpty)
    }

    @MainActor
    @Test func thumbnailSyncPermissionDenialTriggersOnInvalidate() {
        var allowed = true
        let cache = WindowThumbnailCache(hasCapturePermission: { allowed })
        cache.storeForTesting(NSImage(size: NSSize(width: 10, height: 10)), for: 99)
        allowed = false

        var invalidated = false
        let task = cache.capture(
            [99],
            onImage: { _, _ in Issue.record("Should not publish image when permission denied") },
            onInvalidate: { invalidated = true }
        )
        #expect(task == nil)
        #expect(invalidated)
        allowed = true
        #expect(cache.images(for: [99]).isEmpty)
    }

    @MainActor
    @Test func thumbnailCaptureFailureClearsCacheAndPublishedUIThumbnails() async {
        let cache = WindowThumbnailCache(
            hasCapturePermission: { true },
            loadWindows: { _ in throw NSError(domain: "test", code: 1) }
        )
        let freshImage = NSImage(size: NSSize(width: 12, height: 12))
        let staleImage = NSImage(size: NSSize(width: 14, height: 14))
        cache.storeForTesting(freshImage, for: 41, at: Date())
        cache.storeForTesting(staleImage, for: 42, at: .distantPast)

        let controller = PickerThumbnailController(cache: cache)
        let state = OverlayUIState()

        let task = controller.reload(ids: [41, 42], into: state)
        #expect(state.pickerThumbnails[41] === freshImage)
        #expect(state.pickerThumbnails[42] === staleImage)

        await task?.value
        #expect(state.pickerThumbnails.isEmpty)
        #expect(cache.images(for: [41, 42]).isEmpty)
    }

    @MainActor
    @Test func thumbnailPermissionRevokedMidFlightClearsUIAndStopsPublishing() async {
        // 子场景 A：权限在途被撤回，且后续窗口返回 nil 时仍清空界面与缓存
        do {
            var allowed = true
            let gate = AsyncLatch()
            let publishedFirst = AsyncLatch()
            let cache = WindowThumbnailCache(
                hasCapturePermission: { allowed },
                loadWindows: { _ in
                    [
                        WindowThumbnailCache.CaptureWindow(id: 10) { makeTestCGImage(width: 3, height: 3) },
                        WindowThumbnailCache.CaptureWindow(id: 11) {
                            _ = await gate.wait()
                            return nil
                        },
                    ]
                }
            )
            let staleOld = NSImage(size: NSSize(width: 20, height: 10))
            cache.storeForTesting(staleOld, for: 10, at: .distantPast)
            cache.storeForTesting(staleOld, for: 11, at: .distantPast)

            let controller = PickerThumbnailController(cache: cache)
            let state = OverlayUIState()
            let cancellable = state.$pickerThumbnails.sink { dict in
                if let img = dict[10], img !== staleOld {
                    Task { await publishedFirst.release() }
                }
            }
            defer { cancellable.cancel() }

            let task = controller.reload(ids: [10, 11], into: state)
            let didPublishFirst = await publishedFirst.wait()
            #expect(didPublishFirst)
            if !didPublishFirst {
                await gate.release()
                await task?.value
            } else {
                #expect(state.pickerThumbnails[10]?.size == NSSize(width: 3, height: 3))

                allowed = false
                await gate.release()
                await task?.value

                #expect(state.pickerThumbnails.isEmpty)
                allowed = true
                #expect(cache.images(for: [10, 11]).isEmpty)
            }
        }

        // 子场景 B：权限在途被撤回，后续窗口即使带回有效图也不再重新发布
        do {
            var allowed = true
            let gate = AsyncLatch()
            let publishedFirst = AsyncLatch()
            let cache = WindowThumbnailCache(
                hasCapturePermission: { allowed },
                loadWindows: { _ in
                    [
                        WindowThumbnailCache.CaptureWindow(id: 20) { makeTestCGImage(width: 3, height: 3) },
                        WindowThumbnailCache.CaptureWindow(id: 21) {
                            _ = await gate.wait()
                            return makeTestCGImage(width: 4, height: 4)
                        },
                    ]
                }
            )
            let staleOld = NSImage(size: NSSize(width: 20, height: 10))
            cache.storeForTesting(staleOld, for: 20, at: .distantPast)
            cache.storeForTesting(staleOld, for: 21, at: .distantPast)

            let controller = PickerThumbnailController(cache: cache)
            let state = OverlayUIState()
            var publishedNewWindow21 = false
            let cancellable = state.$pickerThumbnails.sink { dict in
                if let img = dict[20], img !== staleOld {
                    Task { await publishedFirst.release() }
                }
                if let img = dict[21], img !== staleOld {
                    publishedNewWindow21 = true
                }
            }
            defer { cancellable.cancel() }

            let task = controller.reload(ids: [20, 21], into: state)
            let didPublishFirst = await publishedFirst.wait()
            #expect(didPublishFirst)
            if !didPublishFirst {
                await gate.release()
                await task?.value
            } else {
                allowed = false
                await gate.release()
                await task?.value

                #expect(!publishedNewWindow21)
                #expect(state.pickerThumbnails.isEmpty)
                allowed = true
                #expect(cache.images(for: [20, 21]).isEmpty)
            }
        }
    }

    @MainActor
    @Test func thumbnailProgressiveRefreshPreservesMinimizedFallback() async {
        let cache = WindowThumbnailCache(
            hasCapturePermission: { true },
            loadWindows: { _ in
                [
                    WindowThumbnailCache.CaptureWindow(id: 1) { makeTestCGImage(width: 6, height: 4) },
                    WindowThumbnailCache.CaptureWindow(id: 2) { nil },
                ]
            }
        )
        let stale1 = NSImage(size: NSSize(width: 10, height: 10))
        let cachedMinimized = NSImage(size: NSSize(width: 16, height: 12))
        cache.storeForTesting(stale1, for: 1, at: .distantPast)
        cache.storeForTesting(cachedMinimized, for: 2, at: .distantPast)

        let controller = PickerThumbnailController(cache: cache)
        let state = OverlayUIState()
        let task = controller.reload(ids: [1, 2], into: state)
        await task?.value

        #expect(state.pickerThumbnails[1] !== stale1)
        #expect(state.pickerThumbnails[1]?.size == NSSize(width: 6, height: 4))
        #expect(state.pickerThumbnails[2] === cachedMinimized)
        #expect(cache.images(for: [1, 2])[2] === cachedMinimized)
    }

    @MainActor
    @Test func thumbnailStaleRoundFailureAndLateImageDoNotClobberNewerRound() async {
        // 子场景 A：旧轮次 loader 抛错不得清空新一轮缓存和 UI 缩略图
        do {
            let rounds = RoundController()
            let cache = WindowThumbnailCache(
                hasCapturePermission: { true },
                loadWindows: { _ in
                    let r = await rounds.nextRound()
                    if r == 1 {
                        await rounds.firstEntered.release()
                        _ = await rounds.releaseFirst.wait()
                        throw NSError(domain: "test", code: 2)
                    }
                    return [WindowThumbnailCache.CaptureWindow(id: 20) { makeTestCGImage(width: 5, height: 5) }]
                }
            )
            let controller = PickerThumbnailController(cache: cache)
            let state = OverlayUIState()

            let task1 = controller.reload(ids: [10], into: state)
            let enteredFirst = await rounds.firstEntered.wait()
            #expect(enteredFirst)
            if !enteredFirst {
                await rounds.releaseFirst.release()
                await task1?.value
            } else {
                let task2 = controller.reload(ids: [20], into: state)
                await task2?.value
                #expect(state.pickerThumbnails[20]?.size == NSSize(width: 5, height: 5))

                await rounds.releaseFirst.release()
                await task1?.value

                #expect(state.pickerThumbnails[20]?.size == NSSize(width: 5, height: 5))
                #expect(state.pickerThumbnails[10] == nil)
                #expect(cache.images(for: [20])[20] != nil)
            }
        }

        // 子场景 B：旧轮次迟到成图不得写入新轮次，且 deactivate() 后不得再更新 UI
        do {
            let rounds = RoundController()
            let cache = WindowThumbnailCache(
                hasCapturePermission: { true },
                loadWindows: { ids in
                    let r = await rounds.nextRound()
                    if r == 1 {
                        return [WindowThumbnailCache.CaptureWindow(id: 30) {
                            await rounds.firstEntered.release()
                            _ = await rounds.releaseFirst.wait()
                            return makeTestCGImage(width: 7, height: 7)
                        }]
                    }
                    return ids.map { id in
                        WindowThumbnailCache.CaptureWindow(id: id) { makeTestCGImage(width: 8, height: 8) }
                    }
                }
            )
            let controller = PickerThumbnailController(cache: cache)
            let state = OverlayUIState()

            let task1 = controller.reload(ids: [30], into: state)
            let enteredFirst = await rounds.firstEntered.wait()
            #expect(enteredFirst)
            if !enteredFirst {
                await rounds.releaseFirst.release()
                await task1?.value
            } else {
                let task2 = controller.reload(ids: [40], into: state)
                await task2?.value
                #expect(state.pickerThumbnails[40]?.size == NSSize(width: 8, height: 8))

                await rounds.releaseFirst.release()
                await task1?.value
                #expect(state.pickerThumbnails[30] == nil)
                #expect(cache.images(for: [30]).isEmpty)
                #expect(state.pickerThumbnails[40]?.size == NSSize(width: 8, height: 8))
            }

            // 再测 deactivate() 后即使异步结果完成也不写入 UI
            let deactivateLatch = AsyncLatch()
            let enteredLatch = AsyncLatch()
            let cache2 = WindowThumbnailCache(
                hasCapturePermission: { true },
                loadWindows: { _ in
                    [WindowThumbnailCache.CaptureWindow(id: 50) {
                        await enteredLatch.release()
                        _ = await deactivateLatch.wait()
                        return makeTestCGImage(width: 9, height: 9)
                    }]
                }
            )
            let controller2 = PickerThumbnailController(cache: cache2)
            let state2 = OverlayUIState()
            let task3 = controller2.reload(ids: [50], into: state2)
            let enteredDeactivate = await enteredLatch.wait()
            #expect(enteredDeactivate)
            if !enteredDeactivate {
                await deactivateLatch.release()
                await task3?.value
            } else {
                controller2.deactivate()
                await deactivateLatch.release()
                await task3?.value
                #expect(state2.pickerThumbnails.isEmpty)
                #expect(cache2.images(for: [50]).isEmpty)
            }
        }
    }

    @Test func mruAndThumbnailHelpersWorkDeterministically() {
        let mru = WindowMRU()
        mru.touch(10)
        mru.touch(20)
        mru.touch(10)
        #expect(mru.snapshot() == [10, 20])
        mru.pruneTo(existing: [20])
        #expect(mru.snapshot() == [20])

        let wins = [
            Win(pid: 1, windowID: 1, title: "A1"),
            Win(pid: 2, windowID: 2, title: "B1"),
            Win(pid: 1, windowID: 3, title: "A2"),
        ]
        let ordered = WindowSwitcher.orderByMRU(wins, mru: [1, 2, 3])
        let grouped = WindowSwitcher.groupByApp(ordered)
        #expect(grouped.map(\.windowID) == [1, 3, 2])
        #expect(WindowSwitcher.defaultSelection(grouped: grouped, mruOrdered: ordered) == 2)
        #expect(WindowThumbnailCache.selfCheck())
    }
}
