import AppKit
import ApplicationServices
import Combine
import Testing
@testable import MiRemote

private actor AsyncLatch {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if released { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        guard !released else { return }
        released = true
        let list = waiters
        waiters.removeAll()
        for waiter in list { waiter.resume() }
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
    }

    @Test func spaceAwareGhostFilterDropsSameSpaceClosedTabsWhileKeepingLiveTabsAndOtherSpaceWindows() {
        let tabbed = WindowSwitcher.TabbedAXWindow(windowID: 5271, tabTitles: ["A", "B", "C"])
        // 输入已按 MRU 排好：4063（活标签 C）排在 2987（已关闭幽灵 C）之前
        let wins = [
            Win(pid: 1, windowID: 5271, title: "B"),
            Win(pid: 1, windowID: 4063, title: "C"),
            Win(pid: 1, windowID: 2987, title: "C"),
            Win(pid: 1, windowID: 584, title: "A"),
            Win(pid: 1, windowID: 999, title: "zombie"),
            Win(pid: 1, windowID: 998, title: "stale"),
            Win(pid: 1, windowID: 7001, title: "OtherWork"),
            Win(pid: 1, windowID: 7002, title: "A"),
        ]
        let placements: [CGWindowID: WindowSpacePlacement] = [
            4063: .noSpace,
            2987: .noSpace,
            584: .noSpace,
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
        #expect(kept.map(\.windowID) == [5271, 4063, 584, 7001, 7002])

        // 验证 MRU 顺序偏好：当另一条同名标签先于旧幽灵出现时，保留排序靠前的 ID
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
        #expect(keptReversed.map(\.windowID) == [5271, 2987])
    }

    @Test func spaceAwareGhostFilterPreservesNonTabbedStandaloneHiddenAndDegradedCases() {
        let tabbedA = WindowSwitcher.TabbedAXWindow(windowID: 10, tabTitles: ["Home", "Logs"])
        let tabbedB = WindowSwitcher.TabbedAXWindow(windowID: 20, tabTitles: ["Docs", "Logs"])
        let wins = [
            Win(pid: 1, windowID: 10, title: "Home"),
            Win(pid: 1, windowID: 11, title: "Logs"),       // 隐藏标签 1
            Win(pid: 1, windowID: 20, title: "Docs"),
            Win(pid: 1, windowID: 21, title: "Logs"),       // 隐藏标签 2（多标签窗累加配额）
            Win(pid: 1, windowID: 30, title: "Logs"),       // 独立无标签栏 AX 窗：不得抢占标签配额
            Win(pid: 1, windowID: 40, title: "OnScreen"),   // 不在 AX 但在屏窗口：保留
            Win(pid: 1, windowID: 50, title: "UnknownSp"),  // Space 未知：保留
            Win(pid: 1, windowID: 60, title: ""),           // 无标题隐藏窗：保留
            Win(pid: 1, windowID: 70, title: "OtherSpace"), // 其他 Space：保留
            Win(pid: 1, windowID: 80, title: "Ghost"),      // 同 Space 已关闭幽灵：过滤
        ]
        let placements: [CGWindowID: WindowSpacePlacement] = [
            11: .noSpace,
            21: .noSpace,
            60: .noSpace,
            70: .otherSpace,
            80: .noSpace,
        ]

        // 多标签窗 + 独立同名 AX 窗不抢占配额 + 各类保守保留分支
        let filtered = WindowSwitcher.filterGroupWindows(
            wins,
            axWindowIDs: [10, 20, 30],
            tabbedWindows: [tabbedA, tabbedB],
            onScreenIDs: [10, 20, 30, 40],
            spacePlacements: placements,
            hasWindowIDAPI: true,
            hasSpaceAPI: true
        )
        #expect(filtered.map(\.windowID) == [10, 11, 20, 21, 30, 40, 50, 60, 70])

        // 无原生标签栏 App（tabbedWindows 为空）保留全部窗口
        #expect(WindowSwitcher.filterGroupWindows(
            wins, axWindowIDs: [10], tabbedWindows: [], onScreenIDs: [10],
            spacePlacements: placements, hasWindowIDAPI: true, hasSpaceAPI: true
        ).map(\.windowID) == wins.map(\.windowID))

        // 缺少录屏权限（可见标签页标题为空）或标题格式不一致（如 Terminal.app）保守保留全部窗口
        let noScreenRecWins = [Win(pid: 1, windowID: 10, title: ""), Win(pid: 1, windowID: 80, title: "")]
        #expect(WindowSwitcher.filterGroupWindows(
            noScreenRecWins, axWindowIDs: [10], tabbedWindows: [tabbedA], onScreenIDs: [10],
            spacePlacements: [80: .noSpace], hasWindowIDAPI: true, hasSpaceAPI: true
        ).map(\.windowID) == [10, 80])

        let terminalMismatchWins = [
            Win(pid: 1, windowID: 10, title: "~/Code — zsh"),
            Win(pid: 1, windowID: 11, title: "~/Docs — zsh"),
        ]
        let terminalTabbed = WindowSwitcher.TabbedAXWindow(windowID: 10, tabTitles: ["~/Code", "~/Docs"])
        #expect(WindowSwitcher.filterGroupWindows(
            terminalMismatchWins, axWindowIDs: [10], tabbedWindows: [terminalTabbed], onScreenIDs: [10],
            spacePlacements: [11: .noSpace], hasWindowIDAPI: true, hasSpaceAPI: true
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
                            await gate.wait()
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
            await publishedFirst.wait()
            #expect(state.pickerThumbnails[10]?.size == NSSize(width: 3, height: 3))

            allowed = false
            await gate.release()
            await task?.value

            #expect(state.pickerThumbnails.isEmpty)
            #expect(cache.images(for: [10, 11]).isEmpty)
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
                            await gate.wait()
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
            let cancellable = state.$pickerThumbnails.sink { dict in
                if let img = dict[20], img !== staleOld {
                    Task { await publishedFirst.release() }
                }
            }
            defer { cancellable.cancel() }

            let task = controller.reload(ids: [20, 21], into: state)
            await publishedFirst.wait()

            allowed = false
            await gate.release()
            await task?.value

            #expect(state.pickerThumbnails.isEmpty)
            #expect(cache.images(for: [20, 21]).isEmpty)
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
                        await rounds.releaseFirst.wait()
                        throw NSError(domain: "test", code: 2)
                    }
                    return [WindowThumbnailCache.CaptureWindow(id: 20) { makeTestCGImage(width: 5, height: 5) }]
                }
            )
            let controller = PickerThumbnailController(cache: cache)
            let state = OverlayUIState()

            let task1 = controller.reload(ids: [10], into: state)
            await rounds.firstEntered.wait()

            let task2 = controller.reload(ids: [20], into: state)
            await task2?.value
            #expect(state.pickerThumbnails[20]?.size == NSSize(width: 5, height: 5))

            await rounds.releaseFirst.release()
            await task1?.value

            #expect(state.pickerThumbnails[20]?.size == NSSize(width: 5, height: 5))
            #expect(state.pickerThumbnails[10] == nil)
            #expect(cache.images(for: [20])[20] != nil)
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
                            await rounds.releaseFirst.wait()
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
            await rounds.firstEntered.wait()

            let task2 = controller.reload(ids: [40], into: state)
            await task2?.value
            #expect(state.pickerThumbnails[40]?.size == NSSize(width: 8, height: 8))

            await rounds.releaseFirst.release()
            await task1?.value
            #expect(state.pickerThumbnails[30] == nil)
            #expect(cache.images(for: [30]).isEmpty)
            #expect(state.pickerThumbnails[40]?.size == NSSize(width: 8, height: 8))

            // 再测 deactivate() 后即使异步结果完成也不写入 UI
            let deactivateLatch = AsyncLatch()
            let enteredLatch = AsyncLatch()
            let cache2 = WindowThumbnailCache(
                hasCapturePermission: { true },
                loadWindows: { _ in
                    [WindowThumbnailCache.CaptureWindow(id: 50) {
                        await enteredLatch.release()
                        await deactivateLatch.wait()
                        return makeTestCGImage(width: 9, height: 9)
                    }]
                }
            )
            let controller2 = PickerThumbnailController(cache: cache2)
            let state2 = OverlayUIState()
            let task3 = controller2.reload(ids: [50], into: state2)
            await enteredLatch.wait()
            controller2.deactivate()
            await deactivateLatch.release()
            await task3?.value
            #expect(state2.pickerThumbnails.isEmpty)
            #expect(cache2.images(for: [50]).isEmpty)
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
