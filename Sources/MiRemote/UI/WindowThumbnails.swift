import AppKit
import ScreenCaptureKit

/// 窗口缩略图（ScreenCaptureKit）：选择器打开时异步抓，抓到一张刷一张；按 CGWindowID 缓存，
/// 最小化窗口抓不到时沿用上次缓存，从未抓到过就由视图退回 App 图标。
/// 需要「屏幕录制」权限；`CGWindowListCreateImage` 在 macOS 14+ 已废弃，不用。
@MainActor
final class WindowThumbnailCache {

    /// 目标宽度（点）；高度按窗口宽高比缩放。
    nonisolated static let targetWidth: CGFloat = 320
    /// 缓存新鲜期：短于此不重抓（连续开关选择器不反复截图）。
    nonisolated static let freshness: TimeInterval = 2

    /// 单窗异步抓图单元（便于测试注入，隔离 ScreenCaptureKit 运行时依赖）。
    struct CaptureWindow: Sendable {
        let id: CGWindowID
        let capture: @Sendable () async -> CGImage?
    }

    typealias WindowListLoader = @Sendable ([CGWindowID]) async throws -> [CaptureWindow]

    private struct Entry { let image: NSImage; let at: Date }
    private let hasCapturePermission: () -> Bool
    private let loadWindows: WindowListLoader
    private var cache: [CGWindowID: Entry] = [:]
    private var generation = 0

    init(
        hasCapturePermission: @escaping () -> Bool = { CGPreflightScreenCaptureAccess() },
        loadWindows: WindowListLoader? = nil
    ) {
        self.hasCapturePermission = hasCapturePermission
        self.loadWindows = loadWindows ?? { try await WindowThumbnailCache.defaultLoadWindows(for: $0) }
    }

    private nonisolated static func defaultLoadWindows(for wanted: [CGWindowID]) async throws -> [CaptureWindow] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let byID = Dictionary(content.windows.map { ($0.windowID, $0) },
                              uniquingKeysWith: { first, _ in first })
        return wanted.compactMap { id in
            guard let scWindow = byID[id] else { return nil }
            let (w, h) = Self.outputSize(for: scWindow.frame)
            return CaptureWindow(id: id) {
                let filter = SCContentFilter(desktopIndependentWindow: scWindow)
                let cfg = SCStreamConfiguration()
                cfg.width = w
                cfg.height = h
                cfg.showsCursor = false
                cfg.scalesToFit = true
                cfg.ignoreShadowsSingleWindow = true
                cfg.ignoreGlobalClipSingleWindow = true
                return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            }
        }
    }

    /// 供测试预置缓存条目，以验证权限撤销时缓存会立即清空。
    func storeForTesting(_ image: NSImage, for id: CGWindowID, at date: Date = Date()) {
        cache[id] = Entry(image: image, at: date)
    }

    /// 已有的缓存图（不论新旧），供视图首帧直接显示；若录屏权限已撤销则清空并拒返回。
    func images(for ids: [CGWindowID]) -> [CGWindowID: NSImage] {
        guard hasCapturePermission() else {
            cache.removeAll()
            return [:]
        }
        var out: [CGWindowID: NSImage] = [:]
        for id in ids { if let e = cache[id] { out[id] = e.image } }
        return out
    }

    /// 按缓存新鲜度筛出需要抓的 ID（纯逻辑，自测覆盖）。
    nonisolated static func stale(_ ids: [CGWindowID], cachedAt: [CGWindowID: Date], now: Date,
                      freshness: TimeInterval = freshness) -> [CGWindowID] {
        ids.filter { id in
            guard let at = cachedAt[id] else { return true }
            return now.timeIntervalSince(at) > freshness
        }
    }

    /// 输出尺寸纯逻辑：宽固定，高按比例，至少 1px。
    nonisolated static func outputSize(for frame: CGRect, width: CGFloat = targetWidth) -> (Int, Int) {
        guard frame.width > 0, frame.height > 0 else { return (Int(width), Int(width * 0.625)) }
        let h = max(1, (width * frame.height / frame.width).rounded())
        return (Int(width), Int(h))
    }

    nonisolated static func selfCheck() -> Bool {
        let now = Date()
        let cachedAt: [CGWindowID: Date] = [1: now, 2: now.addingTimeInterval(-10)]
        let s = stale([1, 2, 3], cachedAt: cachedAt, now: now)
        let (w, h) = outputSize(for: CGRect(x: 0, y: 0, width: 1600, height: 1000))
        return s == [2, 3] && w == 320 && h == 200
            && outputSize(for: .zero).0 == 320
    }

    /// 取消仍在飞的异步缩略图抓取（浮层关闭时调用）。
    func cancel() {
        generation += 1
    }

    /// 清除已关闭窗口的旧缩略图缓存。
    func prune(keeping existing: Set<CGWindowID>) {
        cache = cache.filter { existing.contains($0.key) }
    }

    /// 异步抓取；每抓到一张回调一次（主线程）。再次调用会让上一轮的迟到结果作废；
    /// 若权限被撤回或窗口列表获取失败，在清缓存的同时通过 `onInvalidate` 通知界面同步清图。
    @discardableResult
    func capture(
        _ ids: [CGWindowID],
        onImage: @escaping (CGWindowID, NSImage) -> Void,
        onInvalidate: @escaping () -> Void = {}
    ) -> Task<Void, Never>? {
        generation += 1
        let gen = generation
        guard hasCapturePermission() else {
            cache.removeAll()
            onInvalidate()
            return nil
        }
        let cachedAt = cache.mapValues { $0.at }
        let wanted = Self.stale(ids, cachedAt: cachedAt, now: Date())
        guard !wanted.isEmpty else { return nil }
        let loader = loadWindows
        return Task { @MainActor in
            let targets: [CaptureWindow]
            do {
                targets = try await loader(wanted)
            } catch {
                // 过期轮次的失败不得清掉新一轮刚建立的缓存或界面缩略图
                guard gen == self.generation else {
                    if !self.hasCapturePermission() { self.cache.removeAll() }
                    return
                }
                self.cache.removeAll()
                log("缩略图：SCShareableContent 不可用（屏幕录制权限？）")
                onInvalidate()
                return
            }
            guard gen == self.generation else {
                if !self.hasCapturePermission() { self.cache.removeAll() }
                return
            }
            guard self.hasCapturePermission() else {
                self.cache.removeAll()
                onInvalidate()
                return
            }
            await withTaskGroup(of: (CGWindowID, CGImage?).self) { group in
                for target in targets {
                    group.addTask {
                        let img = await target.capture()
                        return (target.id, img)
                    }
                }
                for await (id, cg) in group {
                    guard gen == self.generation else {
                        if !self.hasCapturePermission() { self.cache.removeAll() }
                        group.cancelAll()
                        return
                    }
                    // 在解包单张图片前检查权限，防止并发撤权导致后续窗口返回 nil 时遗留旧缩略图
                    guard self.hasCapturePermission() else {
                        self.cache.removeAll()
                        onInvalidate()
                        group.cancelAll()
                        return
                    }
                    guard let cg else { continue }
                    let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                    self.cache[id] = Entry(image: image, at: Date())
                    onImage(id, image)
                }
            }
        }
    }
}
