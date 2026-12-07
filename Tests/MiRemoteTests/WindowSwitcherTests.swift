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

    @Test func ghostFilterPreservesOtherSpaceAndDegradedCases() {
        let wins = [
            Win(pid: 1, windowID: 10, title: "Active"),
            Win(pid: 1, windowID: 11, title: "OtherSpace"),
            Win(pid: 1, windowID: 12, title: "Zombie"),
        ]

        // Non-tabbed app (empty tabTitles): other-Space window 11 must NOT be dropped.
        #expect(WindowSwitcher.filterGroupWindows(wins, axWindowIDs: [10], tabTitles: [], hasWindowIDAPI: true)
            .map(\.windowID) == [10, 11, 12])

        // Missing AX permission (empty axWindowIDs) or missing private ID API: keep all windows.
        #expect(WindowSwitcher.filterGroupWindows(wins, axWindowIDs: [], tabTitles: ["Active"], hasWindowIDAPI: true)
            .map(\.windowID) == [10, 11, 12])
        #expect(WindowSwitcher.filterGroupWindows(wins, axWindowIDs: [10], tabTitles: ["Active"], hasWindowIDAPI: false)
            .map(\.windowID) == [10, 11, 12])

        // Tabbed app with AX window IDs available drops closed-tab ghost 12 while keeping hidden tab 11.
        #expect(WindowSwitcher.filterGroupWindows(wins, axWindowIDs: [10], tabTitles: ["Active", "OtherSpace"], hasWindowIDAPI: true)
            .map(\.windowID) == [10, 11])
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
