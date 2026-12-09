import AppKit
import ApplicationServices
import CoreGraphics
import os

/// 窗口切换（DESIGN §4.2）：
///   - scope "app"   ：同 app 多窗口循环（AX 枚举 → 下一个 → AXRaise）
///   - scope "global"：全局 MRU 循环（CGWindowList z 序即近似 MRU，取下一窗口 activate + AXRaise）
/// AX 调用失败一律静默降级为 NSRunningApplication.activate()，全程不抛异常。
/// 需要「辅助功能」权限（AXRaise）；无「屏幕录制」权限时窗口标题可能为空。
///
/// 目标窗口定位以 **CGWindowID** 为准（私有符号 `_AXUIElementGetWindow` 动态解析，AltTab/yabai 同款），
/// 标题只做最后兜底——同 App 多窗口标题相同/为空时，按标题匹配会把三个窗口切成同一个（2026-08-26 实测 bug）。
enum WindowSwitcher {

    static let visibleListOptions: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    static let globalListOptions: CGWindowListOption = [.optionAll, .excludeDesktopElements]

    struct WindowInfo: Equatable, Sendable {
        let pid: pid_t
        let windowID: CGWindowID
        let title: String
    }

    // MARK: - AX ↔ CGWindowID

    /// AX 窗口元素对应的 CGWindowID；私有 API 缺失或失败返回 nil（此时退回标题匹配）。
    static func windowID(of element: AXUIElement) -> CGWindowID? {
        PrivateAXWindow.windowID(of: element)
    }

    /// 某 App 当前聚焦窗口的 CGWindowID（MRU 压栈用）。
    static func focusedWindowID(pid: pid_t) -> CGWindowID? {
        let axApp = AXUIElementCreateApplication(pid)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &ref) == .success,
              let ref else { return nil }
        return windowID(of: ref as! AXUIElement)
    }

    /// 在 App 的 AX 窗口列表里定位目标：ID 精确匹配；仅当元素拿不到 windowID 时才按标题兜底。
    static func axWindow(for target: WindowInfo, app: NSRunningApplication) -> AXUIElement? {
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var winsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
              let wins = winsRef as? [AXUIElement] else { return nil }
        if let byID = wins.first(where: { windowID(of: $0) == target.windowID }) { return byID }
        guard !target.title.isEmpty else { return nil }
        return wins.first { w in
            windowID(of: w) == nil && axString(w, kAXTitleAttribute) == target.title
        }
    }

    struct AXWindowCandidate: Equatable {
        let index: Int
        let windowID: CGWindowID?
        let title: String
    }

    enum ActivationPlan: Equatable {
        case raiseAXWindow(index: Int)
        case pressTabs(indices: [Int], fallbackAXIndex: Int?)
        case skyLight
    }

    /// 窗口前置决策纯逻辑：
    ///   1) AX 列表内 ID 精确命中 → 直接前置该 AX 窗口；
    ///   2) 先在 AXTabGroup 里按标题匹配标签页（避免可见窗口以同名截胡隐藏标签页）；
    ///   3) 无可用标签页时，仅对 `windowID == nil` 的 AX 窗口做标题兜底；
    ///   4) 仍未命中（其他 Space）→ SkyLight 置前。
    static func planActivation(target: WindowInfo,
                               axWindows: [AXWindowCandidate],
                               tabButtonTitles: [String]) -> ActivationPlan {
        if let exact = axWindows.first(where: { $0.windowID == target.windowID }) {
            return .raiseAXWindow(index: exact.index)
        }
        let unknownIDTitleMatch: Int? = target.title.isEmpty ? nil : axWindows.first(where: {
            $0.windowID == nil && $0.title == target.title
        })?.index
        if !target.title.isEmpty {
            let tabIndices = tabButtonTitles.enumerated().compactMap {
                $0.element == target.title ? $0.offset : nil
            }
            if !tabIndices.isEmpty {
                return .pressTabs(indices: tabIndices, fallbackAXIndex: unknownIDTitleMatch)
            }
        }
        if let fallback = unknownIDTitleMatch {
            return .raiseAXWindow(index: fallback)
        }
        return .skyLight
    }

    // MARK: - 原生标签页（AXTabGroup）

    /// 一个 App 里所有窗口的标签按钮（AXTabButton）及其标题。
    /// macOS 原生标签页未选中时是被 order-out 的 NSWindow：CGWindowList 里有、不在任何 Space、
    /// **AX 窗口列表里没有**（Ghostty 三个标签页实测只暴露当前页）。要切过去只能按它的标签按钮。
    static func tabButtons(pid: pid_t) -> [(element: AXUIElement, title: String)] {
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.3)   // 无响应 App 不拖慢选择器
        var winsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
              let wins = winsRef as? [AXUIElement] else { return [] }
        var out: [(AXUIElement, String)] = []
        for w in wins {
            _ = collectTabButtons(w, depth: 0, elementTimeout: 0.3, deadline: nil, into: &out)
        }
        return out
    }

    enum AXAttrRead<Value> {
        case value(Value)
        case absent
        case failed
    }

    /// 仅将 `.noValue` 与 `.attributeUnsupported` 视为元素本就无该属性/无子项；
    /// 其余 AXError（含 `.cannotComplete`、`.invalidUIElement`）均视为读取失败。
    static func isAbsentAXAttributeError(_ error: AXError) -> Bool {
        error == .noValue || error == .attributeUnsupported
    }

    private static func axString(_ e: AXUIElement, _ attr: String) -> String? {
        var r: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, attr as CFString, &r) == .success ? r as? String : nil
    }

    private static func readAXChildren(_ e: AXUIElement, timeout: Float? = nil) -> AXAttrRead<[AXUIElement]> {
        if let timeout { AXUIElementSetMessagingTimeout(e, timeout) }
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &ref)
        switch err {
        case .success:
            if let kids = ref as? [AXUIElement] { return .value(kids) }
            return .failed
        case _ where isAbsentAXAttributeError(err):
            return .absent
        default:
            return .failed
        }
    }

    private static func readAXString(_ e: AXUIElement, _ attr: String, timeout: Float? = nil) -> AXAttrRead<String> {
        if let timeout { AXUIElementSetMessagingTimeout(e, timeout) }
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(e, attr as CFString, &ref)
        switch err {
        case .success:
            if let s = ref as? String { return .value(s) }
            return .failed
        case _ where isAbsentAXAttributeError(err):
            return .absent
        default:
            return .failed
        }
    }

    private static func axTimeout(for deadline: TimeInterval?, fallback: Float, now: () -> TimeInterval) -> Float? {
        guard let deadline else { return fallback }
        let remaining = deadline - now()
        guard remaining > 0 else { return nil }
        return Float(max(0.01, min(Double(maxAXElementTimeout), remaining)))
    }

    /// 通用标签遍历（生产与单测共用）：仅当所有识别到的 AXTabButton 都成功读出标题且无遍历/属性读取失败时返回 true。
    @discardableResult
    static func collectTabButtons<Element>(
        _ element: Element,
        depth: Int = 0,
        shouldContinue: () -> Bool = { true },
        children: (Element) -> AXAttrRead<[Element]>,
        role: (Element) -> AXAttrRead<String>,
        subrole: (Element) -> AXAttrRead<String>,
        title: (Element) -> AXAttrRead<String>,
        into out: inout [(Element, String)]
    ) -> Bool {
        guard shouldContinue() else { return false }
        let kids: [Element]
        switch children(element) {
        case .value(let list):
            kids = list
        case .absent:
            return true
        case .failed:
            return false
        }

        switch role(element) {
        case .failed:
            return false
        case .value("AXTabGroup"):
            var complete = true
            for k in kids {
                guard shouldContinue() else { return false }
                switch subrole(k) {
                case .failed:
                    complete = false
                case .absent:
                    continue
                case .value("AXTabButton"):
                    guard shouldContinue() else { return false }
                    switch title(k) {
                    case .value(let tabTitle):
                        out.append((k, tabTitle))
                    case .absent, .failed:
                        // 读不到标签标题时绝不写入空串充数，通知调用方保守降级
                        complete = false
                    }
                case .value:
                    continue
                }
            }
            return complete
        case .absent, .value:
            break
        }

        guard depth < 4 else { return true }   // 标签栏都在窗口顶层附近，不深挖整棵树
        var complete = true
        for k in kids {
            guard shouldContinue() else { return false }
            if !collectTabButtons(
                k,
                depth: depth + 1,
                shouldContinue: shouldContinue,
                children: children,
                role: role,
                subrole: subrole,
                title: title,
                into: &out
            ) {
                complete = false
            }
        }
        return complete
    }

    @discardableResult
    private static func collectTabButtons(
        _ e: AXUIElement,
        depth: Int,
        elementTimeout: Float = maxAXElementTimeout,
        deadline: TimeInterval?,
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        into out: inout [(AXUIElement, String)]
    ) -> Bool {
        collectTabButtons(
            e,
            depth: depth,
            shouldContinue: { deadline == nil || deadline! - now() > 0 },
            children: { elem in
                guard let timeout = axTimeout(for: deadline, fallback: elementTimeout, now: now) else { return .failed }
                return readAXChildren(elem, timeout: timeout)
            },
            role: { elem in
                guard let timeout = axTimeout(for: deadline, fallback: elementTimeout, now: now) else { return .failed }
                return readAXString(elem, kAXRoleAttribute, timeout: timeout)
            },
            subrole: { elem in
                guard let timeout = axTimeout(for: deadline, fallback: elementTimeout, now: now) else { return .failed }
                return readAXString(elem, kAXSubroleAttribute, timeout: timeout)
            },
            title: { elem in
                guard let timeout = axTimeout(for: deadline, fallback: elementTimeout, now: now) else { return .failed }
                return readAXString(elem, kAXTitleAttribute, timeout: timeout)
            },
            into: &out
        )
    }

    struct TabbedAXWindow: Equatable, Sendable {
        let windowID: CGWindowID
        let tabTitles: [String]
    }

    /// 构造 AX 窗口快照纯逻辑：任一 AX 窗口缺失 CGWindowID 或标签读取不完整时返回 nil 保守保留全部条目。
    static func buildAXWindowSnapshot<Element>(
        windows: [Element],
        windowID: (Element) -> CGWindowID?,
        collectTabTitles: (Element) -> [String]?
    ) -> (windowIDs: Set<CGWindowID>, tabbedWindows: [TabbedAXWindow])? {
        var ids = Set<CGWindowID>()
        var tabbed: [TabbedAXWindow] = []
        var seenTabbed = Set<CGWindowID>()
        for w in windows {
            // 任一 AX 窗口拿不到 CGWindowID 都可能导致独立在屏/当前页窗口漏出 axWindowIDs，返回 nil 保守保留全部
            guard let wid = windowID(w) else { return nil }
            ids.insert(wid)
            guard let titles = collectTabTitles(w) else { return nil }
            if !titles.isEmpty {
                if seenTabbed.insert(wid).inserted {
                    tabbed.append(TabbedAXWindow(windowID: wid, tabTitles: titles))
                }
            }
        }
        return (ids, tabbed)
    }

    /// 一次读取 App 当前可见 AX 窗口 ID 及其中携带原生标签栏的窗口；任一标签标题读取失败、超时或 AX 窗口拿不到 ID 时返回 nil 保守降级。
    private static func axWindowSnapshot(
        pid: pid_t,
        maxDuration: TimeInterval = defaultGhostFilterBudget,
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) -> (windowIDs: Set<CGWindowID>, tabbedWindows: [TabbedAXWindow])? {
        let deadline = now() + maxDuration
        guard let appTimeout = axTimeout(for: deadline, fallback: maxAXElementTimeout, now: now) else { return nil }
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, appTimeout)
        var winsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
              let wins = winsRef as? [AXUIElement] else { return nil }
        return buildAXWindowSnapshot(
            windows: wins,
            windowID: { w in
                guard let t = axTimeout(for: deadline, fallback: maxAXElementTimeout, now: now) else { return nil }
                AXUIElementSetMessagingTimeout(w, t)
                return windowID(of: w)
            },
            collectTabTitles: { w in
                var buttons: [(AXUIElement, String)] = []
                guard collectTabButtons(w, depth: 0, deadline: deadline, now: now, into: &buttons) else {
                    return nil
                }
                return buttons.map(\.1)
            }
        )
    }

    /// 跨 Space 感知的幽灵标签过滤纯逻辑：
    ///   1) 仅在私有 ID/Space API 可用、App 未隐藏、存在可见 AX 窗口与原生标签栏且当前页标题校验一致时启用；
    ///   2) 只用含原生标签栏的 AX 窗口消耗标签配额（独立非标签窗不抢占配额）；
    ///   3) 其他 Space（`otherSpace`）、无 Space 归属（`noSpace`，另一 Space 标签组内的隐藏标签亦无 Space 归属，无法仅凭此归属到已核验标签组）、在屏（`onScreenIDs`）、无标题或 Space 未知窗口一律保守保留；
    ///   4) 同名候选在无法可靠区分活标签与幽灵时，只要该标题仍有剩余隐藏标签配额（`quota > 0`）即全部保留，仅过滤确属当前 Space（`currentSpaceOnly`）且无对应标签标题配额的候选。
    static func filterGroupWindows(
        _ group: [WindowInfo],
        axWindowIDs: Set<CGWindowID>,
        tabbedWindows: [TabbedAXWindow],
        onScreenIDs: Set<CGWindowID>,
        spacePlacements: [CGWindowID: WindowSpacePlacement],
        hasWindowIDAPI: Bool,
        hasSpaceAPI: Bool,
        isAppHidden: Bool = false
    ) -> [WindowInfo] {
        guard hasWindowIDAPI, hasSpaceAPI, !isAppHidden, !axWindowIDs.isEmpty, !tabbedWindows.isEmpty else {
            return group
        }
        if group.allSatisfy({ axWindowIDs.contains($0.windowID) }) { return group }

        let byID = Dictionary(group.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
        var quota: [String: Int] = [:]
        for tabbed in tabbedWindows {
            // 仅当标签栏按钮与当前可见标签页标题一致时才信任配额（避免无录屏权限空标题或终端标题格式差异误删）
            guard let activeWindow = byID[tabbed.windowID],
                  !activeWindow.title.isEmpty,
                  tabbed.tabTitles.contains(activeWindow.title) else { return group }
            for title in tabbed.tabTitles where !title.isEmpty {
                quota[title, default: 0] += 1
            }
            quota[activeWindow.title, default: 0] -= 1
        }

        return group.filter { w in
            if axWindowIDs.contains(w.windowID) { return true }
            if onScreenIDs.contains(w.windowID) { return true }
            switch spacePlacements[w.windowID] {
            case .otherSpace, .noSpace, nil:
                // 其他 Space 正常窗口、无 Space 归属（无法证明属于当前 Space 已核验标签组，可能是其他 Space 的隐藏标签）或归属未知时一律保留
                return true
            case .currentSpaceOnly:
                guard !w.title.isEmpty else { return true }
                // 同名候选超出配额时无法可靠区分活标签与幽灵，保守全部保留；仅过滤确属当前 Space 且无剩余隐藏标签配额（quota <= 0）的候选
                return quota[w.title, default: 0] > 0
            }
        }
    }

    /// 按 App 分组纯逻辑（自测覆盖）：输入已按 MRU 排好的列表，输出同 pid 的窗口紧挨着，
    /// App 之间按各自首个（=最近使用）窗口的先后排。同 App 三个窗口不再被别的 App 穿插。
    static func groupByApp(_ ordered: [WindowInfo]) -> [WindowInfo] {
        var order: [pid_t] = []
        var buckets: [pid_t: [WindowInfo]] = [:]
        for w in ordered {
            if buckets[w.pid] == nil { order.append(w.pid) }
            buckets[w.pid, default: []].append(w)
        }
        return order.flatMap { buckets[$0]! }
    }

    /// 默认选中纯逻辑（自测覆盖）：分组后「上一个用过的窗口」（MRU 序第二个）落在哪个下标就选哪个，
    /// 保住一按 OK 即回切；找不到退回 1（列表 ≥2）或 0。
    static func defaultSelection(grouped: [WindowInfo], mruOrdered: [WindowInfo]) -> Int {
        guard grouped.count > 1 else { return 0 }
        if mruOrdered.count > 1, let i = grouped.firstIndex(where: { $0.windowID == mruOrdered[1].windowID }) {
            return i
        }
        return 1
    }

    /// MRU 排序纯逻辑（自测覆盖）：在 `mru`（最新在前）里出现的窗口按其次序排前，
    /// 其余保持原（z 序）相对顺序接在后面。
    static func orderByMRU(_ wins: [WindowInfo], mru: [CGWindowID]) -> [WindowInfo] {
        var rank: [CGWindowID: Int] = [:]
        for (i, id) in mru.enumerated() where rank[id] == nil { rank[id] = i }
        let indexed = wins.enumerated().map { ($0.offset, $0.element) }
        return indexed.sorted { a, b in
            switch (rank[a.1.windowID], rank[b.1.windowID]) {
            case let (ra?, rb?): return ra < rb
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.0 < b.0
            }
        }.map { $0.1 }
    }

    // MARK: - 纯逻辑（可单测）

    /// 循环取下一个下标（count<=0 时返回 0）。
    static func nextIndex(after i: Int, count: Int) -> Int {
        count <= 0 ? 0 : ((i + 1) % count + count) % count
    }

    /// 从 MRU 候选列表（前到后）里挑全局切换目标：跳过第 0 个（当前前台），有标题的优先。
    static func pickGlobalTarget(_ wins: [WindowInfo]) -> WindowInfo? {
        guard wins.count > 1 else { return nil }
        let rest = wins.dropFirst()
        return rest.first(where: { !$0.title.isEmpty }) ?? rest.first
    }

    // MARK: - 窗口枚举

    /// 当前桌面上的可见窗口（layer 0，z 序前到后 ≈ MRU）。
    static func visibleWindows() -> [WindowInfo] {
        windowsWithMetadata(options: visibleListOptions).windows
    }

    /// 当前用户会话的全部普通 App 窗口，包括其他 Space/桌面和最小化窗口。
    /// `.optionAll` 会返回很多 0×0 helper/menu-bar 表面，因此统一做尺寸和 App 类型过滤。
    static func allWindows() -> [WindowInfo] {
        windowsWithMetadata(options: globalListOptions).windows
    }

    private static func windowsWithMetadata(options: CGWindowListOption) -> (windows: [WindowInfo], onScreenIDs: Set<CGWindowID>) {
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID)
                as? [[String: Any]] else { return ([], []) }
        let myPid = getpid()
        var wins: [WindowInfo] = []
        var onScreenIDs = Set<CGWindowID>()
        for d in list {
            guard (d[kCGWindowLayer as String] as? Int) == 0,
                  let pid = d[kCGWindowOwnerPID as String] as? pid_t, pid != myPid,
                  let wid = d[kCGWindowNumber as String] as? CGWindowID,
                  let boundsDict = d[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  bounds.width >= 80, bounds.height >= 60,
                  let app = NSRunningApplication(processIdentifier: pid),
                  app.activationPolicy == .regular, !app.isTerminated else { continue }
            if (d[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true {
                onScreenIDs.insert(wid)
            }
            wins.append(WindowInfo(pid: pid, windowID: wid,
                                   title: d[kCGWindowName as String] as? String ?? ""))
        }
        return (wins, onScreenIDs)
    }

    // MARK: - 执行入口

    private struct MRUProviderBox {
        let owner: UUID
        let provider: () -> [CGWindowID]
    }

    /// 窗口级 MRU 数据源（KeyMapperApp 启动时注入 `WindowMRU.snapshot`）；未注入时退回 z 序。
    private static let mruProviderLock = OSAllocatedUnfairLock<MRUProviderBox?>(initialState: nil)
    private static let activationGeneration = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    @discardableResult
    static func setMRUProvider(owner: UUID = UUID(), _ provider: @escaping () -> [CGWindowID]) -> UUID {
        mruProviderLock.withLock { $0 = MRUProviderBox(owner: owner, provider: provider) }
        return owner
    }

    static func clearMRUProvider(owner: UUID) {
        mruProviderLock.withLock {
            if $0?.owner == owner { $0 = nil }
        }
    }

    static func currentMRU() -> [CGWindowID] {
        mruProviderLock.withLock { $0?.provider() } ?? []
    }

    @discardableResult
    static func beginActivationGeneration() -> UInt64 {
        activationGeneration.withLock {
            $0 &+= 1
            return $0
        }
    }

    static func isCurrentActivationGeneration(_ generation: UInt64) -> Bool {
        activationGeneration.withLock { $0 == generation }
    }

    static func cycle(scope: String) {
        scope == "global" ? cycleGlobal() : cycleApp()
    }

    /// 同 app 窗口循环：AX 枚举窗口 → 当前 focused 的下一个 → raise。失败降级 activate。
    private static func cycleApp() {
        _ = beginActivationGeneration()
        guard let app = NSWorkspace.shared.frontmostApplication else { return }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var winsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
              let wins = winsRef as? [AXUIElement], wins.count > 1 else {
            app.activate()   // 降级：单窗口或 AX 不可用
            return
        }
        var focusedRef: CFTypeRef?
        var current = 0
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
           let f = focusedRef {
            current = wins.firstIndex(where: { CFEqual($0, f) }) ?? 0
        }
        raise(wins[nextIndex(after: current, count: wins.count)], app: app)
    }

    /// 全局 MRU 循环：z 序第二个（≈上一个用过的）窗口所属 app 前置 + 按 ID/标签/SkyLight 精确定位。
    private static func cycleGlobal() {
        let gen = beginActivationGeneration()
        let ordered = orderByMRU(allWindows(), mru: currentMRU())
        guard let target = pickGlobalTarget(ordered),
              let app = NSRunningApplication(processIdentifier: target.pid) else { return }
        activateApplication(app) { activeApp in
            guard isCurrentActivationGeneration(gen) else { return }
            raiseMatchingWindow(target, app: activeApp, generation: gen, onFocused: nil)
        }
    }

    /// AXRaise + activate；AX 失败静默（activate 已保证 app 前置）。
    private static func raise(_ window: AXUIElement, app: NSRunningApplication) {
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        app.activate()
    }

    // MARK: - M5 v2 窗口选择器数据源与激活

    /// 选择器条目：CGWindowList 窗口 + 所属 App 的展示信息。
    struct PickerEntry: Sendable {
        let window: WindowInfo
        let appName: String
        let bundleID: String?
    }

    /// 首帧无 AX 阻塞的选择器快照结果，供后台幽灵过滤与主线程视图增量对账复用。
    struct PickerSnapshot: Sendable {
        let entries: [PickerEntry]
        let selected: Int
        let mruOrdered: [WindowInfo]
        let onScreenIDs: Set<CGWindowID>
        let allWindowIDs: Set<CGWindowID>
        let hiddenPIDs: Set<pid_t>
    }

    static let defaultGhostFilterBudget: TimeInterval = 0.15
    private static let maxAXElementTimeout: Float = 0.08

    /// 某 App 的候选集合是否需要幽灵过滤（至少存在多于 1 个窗口且包含不在屏的有标题窗口）。
    static func needsGhostFilter(_ group: [WindowInfo], onScreenIDs: Set<CGWindowID>) -> Bool {
        group.count > 1 && group.contains { !onScreenIDs.contains($0.windowID) && !$0.title.isEmpty }
    }

    /// 检查整批候选中是否存在需要后台触发幽灵过滤的非隐藏 App。
    static func hasGhostFilterCandidates(
        _ wins: [WindowInfo],
        onScreenIDs: Set<CGWindowID>,
        hiddenPIDs: Set<pid_t>
    ) -> Bool {
        var byPid: [pid_t: [WindowInfo]] = [:]
        for w in wins where !hiddenPIDs.contains(w.pid) {
            byPid[w.pid, default: []].append(w)
        }
        return byPid.values.contains { needsGhostFilter($0, onScreenIDs: onScreenIDs) }
    }

    /// 选择器首帧快照（纯 CGWindowList + MRU，不做任何同步 AX 查询，保证即时弹出）。
    static func pickerSnapshot(currentAppOnly: Bool, frontPid: pid_t?) -> PickerSnapshot {
        let snapshot = windowsWithMetadata(options: globalListOptions)
        let allWindowIDs = Set(snapshot.windows.map(\.windowID))
        let scoped = snapshot.windows.filter { !currentAppOnly || $0.pid == frontPid }
        let mruOrdered = orderByMRU(scoped, mru: currentMRU())
        let grouped = groupByApp(mruOrdered)
        var hiddenPIDs = Set<pid_t>()
        let entries: [PickerEntry] = grouped.compactMap { info in
            guard let app = NSRunningApplication(processIdentifier: info.pid) else { return nil }
            if app.isHidden { hiddenPIDs.insert(info.pid) }
            return PickerEntry(window: info,
                               appName: app.localizedName ?? "未知应用",
                               bundleID: app.bundleIdentifier)
        }
        let kept = entries.map(\.window)
        let selected = defaultSelection(
            grouped: kept,
            mruOrdered: mruOrdered.filter { w in kept.contains { $0.windowID == w.windowID } }
        )
        return PickerSnapshot(
            entries: entries,
            selected: selected,
            mruOrdered: mruOrdered,
            onScreenIDs: snapshot.onScreenIDs,
            allWindowIDs: allWindowIDs,
            hiddenPIDs: hiddenPIDs
        )
    }

    /// 将后台幽灵过滤结果并入当前选择器列表；若无条目被删则返回 nil 避免无效刷新。
    static func reconcileFilteredEntries(
        currentEntries: [PickerEntry],
        currentIndex: Int,
        userNavigated: Bool,
        filteredMRUOrder: [WindowInfo]
    ) -> (entries: [PickerEntry], selected: Int)? {
        let keptIDs = Set(filteredMRUOrder.map(\.windowID))
        guard !currentEntries.allSatisfy({ keptIDs.contains($0.window.windowID) }) else { return nil }
        let filteredEntries = currentEntries.filter { keptIDs.contains($0.window.windowID) }
        let selected: Int
        if userNavigated, currentEntries.indices.contains(currentIndex) {
            let currentID = currentEntries[currentIndex].window.windowID
            if let preserved = filteredEntries.firstIndex(where: { $0.window.windowID == currentID }) {
                selected = preserved
            } else {
                selected = filteredEntries.isEmpty ? 0 : min(currentIndex, filteredEntries.count - 1)
            }
        } else {
            let keptWindows = filteredEntries.map(\.window)
            let filteredMRU = filteredMRUOrder.filter { w in keptWindows.contains { $0.windowID == w.windowID } }
            selected = defaultSelection(grouped: keptWindows, mruOrdered: filteredMRU)
        }
        return (filteredEntries, selected)
    }

    /// 按 App 过滤当前 Space 下已关闭原生标签残留的幽灵窗口；跳过全在屏/无标题/单窗/隐藏/全跨 Space App，并遵守刷新总预算。
    static func dropGhosts(
        _ wins: [WindowInfo],
        onScreenIDs: Set<CGWindowID>,
        hiddenPIDs: Set<pid_t>? = nil,
        budget: TimeInterval = defaultGhostFilterBudget,
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        isCancelled: () -> Bool = { false },
        hasWindowIDAPI: Bool = PrivateAXWindow.available,
        hasSpaceAPI: Bool = SkyLightSpaces.available,
        placementProvider: (CGWindowID) -> WindowSpacePlacement? = { SkyLightSpaces.placement(of: $0) },
        axSnapshotProvider: (pid_t, TimeInterval) -> (windowIDs: Set<CGWindowID>, tabbedWindows: [TabbedAXWindow])? = { pid, remaining in
            axWindowSnapshot(pid: pid, maxDuration: remaining)
        }
    ) -> [WindowInfo] {
        guard hasWindowIDAPI, hasSpaceAPI else { return wins }
        var byPid: [pid_t: [WindowInfo]] = [:]
        var order: [pid_t] = []
        for w in wins {
            if byPid[w.pid] == nil { order.append(w.pid) }
            byPid[w.pid, default: []].append(w)
        }
        let deadline = now() + max(0, budget)
        var keep = Set<CGWindowID>()
        for index in order.indices {
            if isCancelled() {
                for remIndex in index..<order.count {
                    byPid[order[remIndex]]!.forEach { keep.insert($0.windowID) }
                }
                break
            }
            let pid = order[index]
            let group = byPid[pid]!
            let isHidden = hiddenPIDs?.contains(pid) ?? (NSRunningApplication(processIdentifier: pid)?.isHidden == true)
            if isHidden || !needsGhostFilter(group, onScreenIDs: onScreenIDs) {
                group.forEach { keep.insert($0.windowID) }
                continue
            }
            if deadline - now() <= 0 {
                // 刷新总预算耗尽后，保守保留尚未确认的全部条目
                for remIndex in index..<order.count {
                    byPid[order[remIndex]]!.forEach { keep.insert($0.windowID) }
                }
                break
            }
            var placements: [CGWindowID: WindowSpacePlacement] = [:]
            var hasSuspectCandidate = false
            for w in group where !onScreenIDs.contains(w.windowID) && !w.title.isEmpty {
                if let placement = placementProvider(w.windowID) {
                    placements[w.windowID] = placement
                    if placement == .currentSpaceOnly {
                        hasSuspectCandidate = true
                    }
                }
            }
            guard hasSuspectCandidate else {
                group.forEach { keep.insert($0.windowID) }
                continue
            }
            let rawRemaining = deadline - now()
            guard rawRemaining > 0, !isCancelled() else {
                for remIndex in index..<order.count {
                    byPid[order[remIndex]]!.forEach { keep.insert($0.windowID) }
                }
                break
            }
            let remaining = min(budget, rawRemaining)
            guard let snapshot = axSnapshotProvider(pid, remaining),
                  !snapshot.windowIDs.isEmpty,
                  !snapshot.tabbedWindows.isEmpty,
                  !group.allSatisfy({ snapshot.windowIDs.contains($0.windowID) }) else {
                group.forEach { keep.insert($0.windowID) }
                continue
            }
            filterGroupWindows(
                group,
                axWindowIDs: snapshot.windowIDs,
                tabbedWindows: snapshot.tabbedWindows,
                onScreenIDs: onScreenIDs,
                spacePlacements: placements,
                hasWindowIDAPI: true,
                hasSpaceAPI: true,
                isAppHidden: false
            ).forEach { keep.insert($0.windowID) }
        }
        return wins.filter { keep.contains($0.windowID) }
    }

    /// 激活指定窗口：app 前置 + 按 ID/标题/标签精确定位（复用全局切换的成熟逻辑）。
    static func activate(_ target: WindowInfo, onFocused: (() -> Void)? = nil) {
        let gen = beginActivationGeneration()
        guard let app = NSRunningApplication(processIdentifier: target.pid) else { return }
        activateApplication(app) { activeApp in
            guard isCurrentActivationGeneration(gen) else { return }
            raiseMatchingWindow(target, app: activeApp, generation: gen, onFocused: onFocused)
        }
    }

    /// 跨 App 激活统一入口。macOS 的协作式激活不保证一个后台 accessory App 直接
    /// 调用 target.activate() 能拿到焦点；NSWorkspace 会代表当前前台 App 完成交接。
    static func activateApplication(_ app: NSRunningApplication,
                                    completion: ((NSRunningApplication) -> Void)? = nil) {
        if app.isActive {
            completion?(app)
            return
        }
        guard let url = app.bundleURL else {
            _ = app.activate(options: [.activateAllWindows])
            completion?(app)
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.allowsRunningApplicationSubstitution = true
        NSWorkspace.shared.openApplication(at: url, configuration: config) { running, error in
            DispatchQueue.main.async {
                let activated = running ?? app
                if error != nil {
                    _ = app.activate(options: [.activateAllWindows])
                }
                completion?(activated)
            }
        }
    }

    /// App 已前置后精确前置目标窗口，按 `planActivation` 分四级执行：
    ///   ① AX 窗口按 CGWindowID 精确命中 → 取消最小化 + AXRaise + 设主窗口/焦点；
    ///   ② 命不中 → 先按标题匹配 AXTabGroup 标签按钮逐个 AXPress 并核对焦点窗口 ID（防同名可见窗截胡隐藏标签）；
    ///   ③ 仅当 AX 窗口拿不到 windowID（私有符号缺失）时再按标题兜底；
    ///   ④ 仍不中（其他 Space 的窗口，AX 不可见）→ SkyLight 按窗口 ID 置前（best-effort）。
    private static func raiseMatchingWindow(_ target: WindowInfo, app: NSRunningApplication,
                                            generation: UInt64, onFocused: (() -> Void)?) {
        guard isCurrentActivationGeneration(generation) else { return }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, 0.3)
        var winsRef: CFTypeRef?
        let wins: [AXUIElement]
        if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
           let fetched = winsRef as? [AXUIElement] {
            wins = fetched
        } else {
            wins = []
        }

        let candidates = wins.enumerated().map { index, element in
            AXWindowCandidate(
                index: index,
                windowID: windowID(of: element),
                title: axString(element, kAXTitleAttribute) ?? ""
            )
        }
        if let exact = candidates.first(where: { $0.windowID == target.windowID }) {
            if focusAXWindow(wins[exact.index]) { onFocused?() }
            return
        }

        let tabs = target.title.isEmpty ? [] : tabButtons(pid: app.processIdentifier)
        switch planActivation(target: target, axWindows: candidates, tabButtonTitles: tabs.map(\.title)) {
        case .raiseAXWindow(let index):
            if focusAXWindow(wins[index]) { onFocused?() }
        case .pressTabs(let indices, let fallbackAXIndex):
            let elements = indices.map { tabs[$0].element }
            pressTabs(elements, target: target, pid: app.processIdentifier, generation: generation,
                      hasWindowIDAPI: PrivateAXWindow.available, onFocused: onFocused) {
                guard isCurrentActivationGeneration(generation) else { return }
                if let fallbackAXIndex {
                    if focusAXWindow(wins[fallbackAXIndex]) { onFocused?() }
                } else {
                    focusViaSkyLight(target: target, pid: app.processIdentifier,
                                     generation: generation, onFocused: onFocused)
                }
            }
        case .skyLight:
            focusViaSkyLight(target: target, pid: app.processIdentifier,
                             generation: generation, onFocused: onFocused)
        }
    }

    private static func focusViaSkyLight(target: WindowInfo, pid: pid_t,
                                         generation: UInt64, onFocused: (() -> Void)?) {
        guard isCurrentActivationGeneration(generation),
              SkyLightFocus.focus(pid: pid, windowID: target.windowID) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            guard isCurrentActivationGeneration(generation) else { return }
            if !PrivateAXWindow.available || focusedWindowID(pid: pid) == target.windowID {
                onFocused?()
            }
        }
    }

    @discardableResult
    private static func focusAXWindow(_ window: AXUIElement) -> Bool {
        var minimized: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimized) == .success,
           (minimized as? Bool) == true {
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        let raised = AXUIElementPerformAction(window, kAXRaiseAction as CFString) == .success
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(window, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        return raised
    }

    /// 逐个按同名标签，150ms 后核对焦点窗口 ID；取消/命中即停，全部不中则回落 `onMiss`。
    private static func pressTabs(_ tabs: [AXUIElement], target: WindowInfo, pid: pid_t,
                                  generation: UInt64, hasWindowIDAPI: Bool,
                                  onFocused: (() -> Void)?,
                                  onMiss: @escaping () -> Void) {
        guard isCurrentActivationGeneration(generation) else { return }
        guard let first = tabs.first else {
            onMiss()
            return
        }
        AXUIElementPerformAction(first, kAXPressAction as CFString)
        guard hasWindowIDAPI else { return }
        let rest = Array(tabs.dropFirst())
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            guard isCurrentActivationGeneration(generation) else { return }
            if focusedWindowID(pid: pid) == target.windowID {
                onFocused?()
                return
            }
            if rest.isEmpty {
                onMiss()
            } else {
                pressTabs(rest, target: target, pid: pid, generation: generation,
                          hasWindowIDAPI: hasWindowIDAPI, onFocused: onFocused, onMiss: onMiss)
            }
        }
    }
}

/// 私有 AX 符号动态解析：AX 窗口元素 → CGWindowID。符号缺失时返回 nil，走标题/标签降级路径。
enum PrivateAXWindow {
    typealias GetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

    static func loadSymbol(
        open: (String) -> UnsafeMutableRawPointer? = { dlopen($0, RTLD_LAZY) },
        symbol: (UnsafeMutableRawPointer, String) -> UnsafeMutableRawPointer? = { dlsym($0, $1) }
    ) -> GetWindowFn? {
        guard let handle = open("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices"),
              let sym = symbol(handle, "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(sym, to: GetWindowFn.self)
    }

    private static let defaultResolver: GetWindowFn? = loadSymbol()
    static var available: Bool { defaultResolver != nil }

    static func windowID(of element: AXUIElement, resolver: GetWindowFn? = defaultResolver) -> CGWindowID? {
        guard let resolver else { return nil }
        var wid: CGWindowID = 0
        return resolver(element, &wid) == .success && wid != 0 ? wid : nil
    }
}

/// SkyLight 私有接口：按 CGWindowID 把窗口置前并设为 key（AltTab `Window.focus()` 同款字节序列）。
/// 全部 dlsym 动态解析，符号缺失即静默不做——只作为 AX 完全不可见（其他 Space）时的兜底。
enum SkyLightFocus {
    typealias GetPSN = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
    typealias SetFront = @convention(c) (UnsafePointer<ProcessSerialNumber>, UInt32, UInt32) -> CGError
    typealias PostRecord = @convention(c) (UnsafePointer<ProcessSerialNumber>, UnsafePointer<UInt8>) -> CGError

    struct Symbols {
        let getPSN: GetPSN
        let setFront: SetFront
        let post: PostRecord
    }

    static func loadSymbols(
        open: (String) -> UnsafeMutableRawPointer? = { dlopen($0, RTLD_LAZY) },
        symbol: (UnsafeMutableRawPointer, String) -> UnsafeMutableRawPointer? = { dlsym($0, $1) }
    ) -> Symbols? {
        guard let sky = open("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"),
              let app = open("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices"),
              let g = symbol(app, "GetProcessForPID"),
              let f = symbol(sky, "_SLPSSetFrontProcessWithOptions"),
              let p = symbol(sky, "SLPSPostEventRecordTo") else { return nil }
        return Symbols(
            getPSN: unsafeBitCast(g, to: GetPSN.self),
            setFront: unsafeBitCast(f, to: SetFront.self),
            post: unsafeBitCast(p, to: PostRecord.self)
        )
    }

    private static let defaultSymbols: Symbols? = loadSymbols()
    static var available: Bool { defaultSymbols != nil }

    @discardableResult
    static func focus(pid: pid_t, windowID: CGWindowID, symbols: Symbols? = defaultSymbols) -> Bool {
        guard let symbols else { return false }
        var psn = ProcessSerialNumber()
        guard symbols.getPSN(pid, &psn) == noErr else { return false }
        _ = symbols.setFront(&psn, windowID, 0x200)   // kCPSUserGenerated
        var bytes = [UInt8](repeating: 0, count: 0xf8)
        bytes[0x04] = 0xF8
        bytes[0x3a] = 0x10
        var wid = windowID
        withUnsafeBytes(of: &wid) { for (i, b) in $0.enumerated() { bytes[0x3c + i] = b } }
        for i in 0x20..<0x30 { bytes[i] = 0xFF }
        bytes[0x08] = 0x01
        _ = symbols.post(&psn, bytes)
        bytes[0x08] = 0x02
        _ = symbols.post(&psn, bytes)
        return true
    }
}

enum WindowSpacePlacement: Equatable, Sendable {
    /// 至少归属一个非当前活跃 Space（其他桌面、非当前全屏或全桌面置顶窗口）。
    case otherSpace
    /// 仅归属当前活跃 Space（不在其他 Space）。
    case currentSpaceOnly
    /// 不归属任何 Space（如被 order-out 的原生隐藏标签页或已关闭标签残留窗口）。
    case noSpace
}

/// SkyLight / CoreGraphics 窗口 Space 归属查询（dlsym 动态解析，符号缺失时返回 nil 保守保留所有窗口）。
enum SkyLightSpaces {
    typealias MainConnectionFn = @convention(c) () -> UInt32
    /// CoreFoundation Copy 语义返回 +1 引用，使用 Unmanaged + takeRetainedValue 防止泄漏。
    typealias CopySpacesForWindowsFn = @convention(c) (UInt32, Int32, CFArray) -> Unmanaged<CFArray>?

    static let currentSpacesMask: Int32 = 5   // kCGSSpaceIncludesCurrent | kCGSSpaceIncludesUser
    static let otherSpacesMask: Int32 = 6     // kCGSSpaceIncludesOthers  | kCGSSpaceIncludesUser

    struct Symbols {
        let mainConnection: MainConnectionFn
        let copySpacesForWindows: CopySpacesForWindowsFn
    }

    static func loadSymbols(
        open: (String) -> UnsafeMutableRawPointer? = { dlopen($0, RTLD_LAZY) },
        symbol: (UnsafeMutableRawPointer, String) -> UnsafeMutableRawPointer? = { dlsym($0, $1) }
    ) -> Symbols? {
        let libraries = [
            "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
            "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics",
        ]
        for path in libraries {
            guard let handle = open(path) else { continue }
            let connSym = symbol(handle, "CGSMainConnectionID") ?? symbol(handle, "SLSMainConnectionID")
            let copySym = symbol(handle, "CGSCopySpacesForWindows") ?? symbol(handle, "SLSCopySpacesForWindows")
            if let connSym, let copySym {
                return Symbols(
                    mainConnection: unsafeBitCast(connSym, to: MainConnectionFn.self),
                    copySpacesForWindows: unsafeBitCast(copySym, to: CopySpacesForWindowsFn.self)
                )
            }
        }
        return nil
    }

    private static let defaultSymbols: Symbols? = loadSymbols()
    static var available: Bool { defaultSymbols != nil }

    static func placement(of windowID: CGWindowID, symbols: Symbols? = defaultSymbols) -> WindowSpacePlacement? {
        guard let symbols else { return nil }
        let cid = symbols.mainConnection()
        guard cid != 0 else { return nil }
        let query = [NSNumber(value: windowID)] as CFArray
        guard let otherRef = symbols.copySpacesForWindows(cid, otherSpacesMask, query)?.takeRetainedValue()
        else { return nil }
        if CFArrayGetCount(otherRef) > 0 { return .otherSpace }
        guard let currentRef = symbols.copySpacesForWindows(cid, currentSpacesMask, query)?.takeRetainedValue()
        else { return nil }
        if CFArrayGetCount(currentRef) > 0 { return .currentSpaceOnly }
        // 两次查询之间活跃 Space 可能变化，因此返回 .noSpace 前需再次确认其他 Space 归属。
        guard let recheckRef = symbols.copySpacesForWindows(cid, otherSpacesMask, query)?.takeRetainedValue()
        else { return nil }
        return CFArrayGetCount(recheckRef) > 0 ? .otherSpace : .noSpace
    }
}
