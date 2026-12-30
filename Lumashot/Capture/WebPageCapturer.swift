import Cocoa
import WebKit

/// Captures the full height of the page loaded in a `WKWebView` as one image.
///
/// The page is scrolled one viewport at a time and each viewport is snapshotted
/// and drawn into its exact place. Compared with resizing the web view to the
/// full content height, this keeps `100vh` layouts intact, triggers lazy-loaded
/// images and stays clear of GPU texture limits on long pages. WebKit renders
/// the tiles itself, so no Screen Recording permission is involved.
@MainActor
final class WebPageCapturer {

    enum CaptureError: Error {
        case snapshotFailed
    }

    struct Result {
        let image: NSImage
        /// True when the page was longer than the height limit.
        let isTruncated: Bool
    }

    /// Tiles are rendered at this scale or the display's, whichever is higher,
    /// so captures stay sharp when Lumashot runs on a non-Retina display.
    private static let minimumScale: CGFloat = 2
    /// Ceiling (in pixels) that applies even when the user's limit is "unlimited".
    private static let absoluteMaxPixelHeight = 100_000

    private let webView: WKWebView
    private let maxPixelHeight: Int
    /// Runs our scripts isolated from the page's own JavaScript.
    private let world = WKContentWorld.world(name: "LumashotCapture")

    /// - Parameter maxPixelHeight: Height limit in output pixels, 0 for no limit.
    init(webView: WKWebView, maxPixelHeight: Int) {
        self.webView = webView
        self.maxPixelHeight = maxPixelHeight > 0
            ? min(maxPixelHeight, Self.absoluteMaxPixelHeight)
            : Self.absoluteMaxPixelHeight
    }

    /// `onProgress` receives values from 0 to 1.
    func capture(onProgress: (Double) -> Void) async throws -> Result {
        // Pages stop loading images and running animations once their window is
        // covered, so keep it in front until the capture is done.
        let window = webView.window
        let originalLevel = window?.level
        window?.level = .floating
        defer { if let originalLevel { window?.level = originalLevel } }

        let originalOffset = try await number("return window.scrollY;")
        _ = try await run(Self.prepareScript)
        do {
            let result = try await captureTiles(onProgress: onProgress)
            await restorePage(scrollY: originalOffset)
            return result
        } catch {
            await restorePage(scrollY: originalOffset)
            throw error
        }
    }

    // MARK: - Tiles

    private func captureTiles(onProgress: (Double) -> Void) async throws -> Result {
        let viewport = webView.bounds.size
        guard viewport.width >= 1, viewport.height >= 1 else { throw CaptureError.snapshotFailed }
        let scale = max(webView.window?.backingScaleFactor ?? Self.minimumScale, Self.minimumScale)
        let maxHeight = (CGFloat(maxPixelHeight) / scale).rounded(.down)

        // Pass 1: walk down the page so lazy content loads and the height settles.
        var pageHeight = try await contentHeight()
        var offset: CGFloat = 0
        while offset < min(pageHeight, maxHeight) {
            try await scroll(to: offset)
            try await settle(timeout: 1.5)
            pageHeight = try await contentHeight()
            offset += viewport.height
            onProgress(0.4 * min(1, Double(offset / min(pageHeight, maxHeight))))
        }
        try await scroll(to: 0)
        try await settle(timeout: 5)
        pageHeight = try await contentHeight()

        // Pass 2: snapshot every viewport into its place.
        let height = min(pageHeight, maxHeight)
        let pixelWidth = Int((viewport.width * scale).rounded())
        let pixelHeight = Int((height * scale).rounded())
        var context: CGContext?
        var top: CGFloat = 0
        while top < height {
            try Task.checkCancellation()
            // The page clamps the last scroll, so draw at the offset it reports.
            let actualTop = try await scroll(to: top)
            if top > 0 { _ = try await run(Self.hideFixedElementsScript) }
            try await settle(timeout: 3)

            let tile = try await snapshot(width: viewport.width * scale)
            if context == nil {
                context = Self.makeContext(width: pixelWidth, height: pixelHeight, colorSpace: tile.colorSpace)
            }
            guard let context else { throw CaptureError.snapshotFailed }
            let tileHeight = (viewport.height * scale).rounded()
            context.draw(tile, in: CGRect(
                x: 0,
                y: CGFloat(pixelHeight) - (actualTop * scale).rounded() - tileHeight,
                width: CGFloat(pixelWidth),
                height: tileHeight
            ))

            // Stop if the page refuses to scroll any further.
            if actualTop + 1 < top { break }
            top += viewport.height
            onProgress(0.4 + 0.6 * min(1, Double(top / height)))
        }

        guard let image = context?.makeImage() else { throw CaptureError.snapshotFailed }
        return Result(
            image: NSImage(cgImage: image, size: NSSize(
                width: CGFloat(pixelWidth) / scale, height: CGFloat(pixelHeight) / scale)),
            isTruncated: pageHeight > height
        )
    }

    private func snapshot(width: CGFloat) async throws -> CGImage {
        let config = WKSnapshotConfiguration()
        config.rect = webView.bounds
        // `snapshotWidth` is in points; the bitmap is that times the display scale.
        config.snapshotWidth = NSNumber(value: Double(width / (webView.window?.backingScaleFactor ?? 1)))
        let image = try await webView.takeSnapshot(configuration: config)
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw CaptureError.snapshotFailed
        }
        return cgImage
    }

    private static func makeContext(width: Int, height: Int, colorSpace: CGColorSpace?) -> CGContext? {
        // Keep the display's (possibly wide-gamut) color space.
        let space = colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        context?.interpolationQuality = .none
        return context
    }

    // MARK: - Page scripting

    private func contentHeight() async throws -> CGFloat {
        try await number("""
            const root = document.scrollingElement || document.documentElement;
            return Math.max(root.scrollHeight, window.innerHeight);
            """)
    }

    @discardableResult
    private func scroll(to y: CGFloat) async throws -> CGFloat {
        try await number(
            "window.scrollTo({ left: 0, top: y, behavior: 'instant' }); return window.scrollY;",
            arguments: ["y": Double(y)])
    }

    /// Waits until the content in view has loaded and its reveal animations are
    /// done, or `timeout` passes.
    private func settle(timeout: Double) async throws {
        try Task.checkCancellation()
        _ = try await run(Self.settleScript, arguments: ["timeout": timeout * 1000])
        try Task.checkCancellation()
    }

    private func restorePage(scrollY: CGFloat) async {
        _ = try? await run(Self.restoreScript, arguments: ["y": Double(scrollY)])
    }

    private func number(_ script: String, arguments: [String: Any] = [:]) async throws -> CGFloat {
        CGFloat((try await run(script, arguments: arguments) as? NSNumber)?.doubleValue ?? 0)
    }

    private func run(_ script: String, arguments: [String: Any] = [:]) async throws -> Any? {
        try await webView.callAsyncJavaScript(script, arguments: arguments, in: nil, contentWorld: world)
    }

    /// Hides scroll bars and lets sticky elements flow normally, so neither
    /// repeats in every tile. All changes are undone by `restoreScript`.
    private static let prepareScript = """
        const saved = [];
        window.lumashotSet = (el, property, value) => {
            saved.push([el, property, el.style.getPropertyValue(property), el.style.getPropertyPriority(property)]);
            el.style.setProperty(property, value, 'important');
        };
        window.lumashotSaved = saved;

        const style = document.createElement('style');
        style.textContent = `
            html::-webkit-scrollbar, body::-webkit-scrollbar { display: none !important; }
            [data-lumashot-before]::before, [data-lumashot-after]::after { display: none !important; }
        `;
        document.documentElement.appendChild(style);
        window.lumashotStyle = style;

        for (const el of document.querySelectorAll('body *')) {
            if (getComputedStyle(el).position !== 'sticky') continue;
            window.lumashotSet(el, 'position', 'relative');
            for (const side of ['top', 'right', 'bottom', 'left']) window.lumashotSet(el, side, 'auto');
        }
        return true;
        """

    /// Fixed elements belong to the first tile only. Ones covering the whole
    /// viewport are kept: those are page backgrounds. Removing them is safe
    /// for the layout, and unlike `visibility` or `opacity` it also takes out
    /// `visibility: visible` children and backdrop filters.
    private static let hideFixedElementsScript = """
        for (const el of document.querySelectorAll('body *')) {
            const style = getComputedStyle(el);
            if (style.position !== 'fixed' || style.display === 'none') continue;
            const rect = el.getBoundingClientRect();
            if (rect.width >= window.innerWidth && rect.height >= window.innerHeight) continue;
            window.lumashotSet(el, 'display', 'none');
        }
        for (const el of document.querySelectorAll('body, body *')) {
            for (const pseudo of ['before', 'after']) {
                const style = getComputedStyle(el, '::' + pseudo);
                if (style.position !== 'fixed' || style.content === 'none' || style.display === 'none') continue;
                if (parseFloat(style.width) >= window.innerWidth && parseFloat(style.height) >= window.innerHeight) continue;
                el.setAttribute('data-lumashot-' + pseudo, '');
            }
        }
        return true;
        """

    /// Uses timers instead of `requestAnimationFrame`, which stops firing when
    /// the window is covered by another one.
    private static let settleScript = """
        const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
        const deadline = Date.now() + timeout;
        const inView = el => {
            const rect = el.getBoundingClientRect();
            return rect.bottom > 0 && rect.top < window.innerHeight && rect.width > 0;
        };
        const isLoading = () => {
            if (document.fonts && document.fonts.status === 'loading') return true;
            return Array.from(document.images).some(img => !img.complete && inView(img));
        };
        const isAnimating = () => document.getAnimations().some(animation => {
            if (animation.playState !== 'running' || !animation.effect) return false;
            const target = animation.effect.target;
            return animation.effect.getComputedTiming().endTime < 3000 && target && inView(target);
        });
        // Carousels animate forever; reveal effects are over well before this.
        const animationDeadline = Date.now() + 1000;
        // Scripts often start the next request once the previous one is done,
        // so only a quiet period counts as settled.
        const resourceCount = () => performance.getEntriesByType('resource').length;
        let quietSince = Date.now();
        let lastCount = resourceCount();
        while (Date.now() < deadline) {
            await sleep(40);
            const count = resourceCount();
            if (isLoading() || count !== lastCount || (Date.now() < animationDeadline && isAnimating())) quietSince = Date.now();
            lastCount = count;
            if (Date.now() - quietSince >= 200) break;
        }
        return true;
        """

    private static let restoreScript = """
        for (const [el, property, value, priority] of (window.lumashotSaved || []).reverse()) {
            if (value) el.style.setProperty(property, value, priority);
            else el.style.removeProperty(property);
        }
        window.lumashotSaved = [];
        for (const name of ['data-lumashot-before', 'data-lumashot-after']) {
            document.querySelectorAll(`[${name}]`).forEach(el => el.removeAttribute(name));
        }
        if (window.lumashotStyle) window.lumashotStyle.remove();
        window.scrollTo({ left: 0, top: y, behavior: 'instant' });
        return true;
        """
}
