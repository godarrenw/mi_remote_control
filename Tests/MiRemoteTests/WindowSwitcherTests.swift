import AppKit
import ApplicationServices
import Testing
@testable import MiRemote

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
