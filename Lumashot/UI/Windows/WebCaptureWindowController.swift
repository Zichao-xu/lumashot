import Cocoa
import WebKit

/// A small browser window for capturing whole web pages. The user opens a page,
/// signs in or dismisses banners if needed, and captures its full height.
/// The window width is the page width.
@MainActor
final class WebCaptureWindowController: NSObject {

    /// Called with the finished capture, after the window has closed.
    var onCapture: ((NSImage) -> Void)?
    var onClose: (() -> Void)?

    /// Sign-ins last until Lumashot quits; nothing is written to disk.
    private static let dataStore = WKWebsiteDataStore.nonPersistent()

    private let window: NSWindow
    private let webView: WKWebView
    private let addressField = NSTextField()
    private let captureButton = NSButton()
    private let statusLabel = NSTextField(labelWithString: "")
    private let progressBar = NSProgressIndicator()
    /// Keeps the user from scrolling or clicking the page during a capture.
    private let inputBlocker = InputBlockerView()
    private var backButton: NSButton!
    private var forwardButton: NSButton!
    private var reloadButton: NSButton!
    private var observations: [NSKeyValueObservation] = []
    private var captureTask: Task<Void, Never>?

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = Self.dataStore
        // Some sites serve a reduced page to web views without a Safari version.
        configuration.applicationNameForUserAgent = "Version/18.0 Safari/605.1.15"
        webView = WKWebView(frame: .zero, configuration: configuration)

        let visible = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        let size = NSSize(width: min(1280, visible.width * 0.9), height: min(860, visible.height * 0.9))
        window = WebCaptureWindow(
            contentRect: NSRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2,
                                width: size.width, height: size.height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        super.init()

        window.title = L("Capture Web Page")
        window.minSize = NSSize(width: 420, height: 400)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenAuxiliary]
        window.delegate = self
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        buildContent()
        observeWebView()
    }

    // MARK: - Show / load

    func show() {
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if webView.url == nil { focusAddressField() }
    }

    func load(address: String) {
        guard captureTask == nil else { return }
        guard let url = Self.webURL(from: address) else {
            statusLabel.stringValue = L("Enter a valid web address.")
            NSSound.beep()
            return
        }
        statusLabel.stringValue = ""
        addressField.stringValue = url.absoluteString
        webView.load(URLRequest(url: url))
        window.makeFirstResponder(webView)
    }

    /// Turns what the user typed into an http(s) URL, adding the scheme if missing.
    static func webURL(from input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: \.isWhitespace) else { return nil }

        var address = text
        if !text.contains("://") {
            let host = text.prefix { !"/:?#".contains($0) }.lowercased()
            let isLocal = host == "localhost" || host.hasSuffix(".local") || host.hasPrefix("127.")
            address = (isLocal ? "http://" : "https://") + text
        }
        // Older systems reject non-ASCII paths unless they are escaped.
        let allowed = CharacterSet.urlFragmentAllowed.union(CharacterSet(charactersIn: "#%[]"))
        guard let url = URL(string: address)
                ?? address.addingPercentEncoding(withAllowedCharacters: allowed).flatMap(URL.init(string:)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    // MARK: - Layout

    private func buildContent() {
        backButton = iconButton("chevron.left", tooltip: L("Back"), action: #selector(goBack))
        forwardButton = iconButton("chevron.right", tooltip: L("Forward"), action: #selector(goForward))
        reloadButton = iconButton("arrow.clockwise", tooltip: L("Reload"), action: #selector(reloadPage))

        addressField.placeholderString = L("Enter a web address")
        addressField.bezelStyle = .roundedBezel
        addressField.usesSingleLineMode = true
        addressField.cell?.isScrollable = true
        addressField.target = self
        addressField.action = #selector(addressEntered)
        (addressField.cell as? NSTextFieldCell)?.sendsActionOnEndEditing = false
        addressField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        captureButton.title = L("Capture Full Page")
        captureButton.bezelStyle = .rounded
        captureButton.image = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: nil)
        captureButton.imagePosition = .imageLeading
        captureButton.target = self
        captureButton.action = #selector(capturePage)
        captureButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let bar = NSStackView(views: [backButton, forwardButton, reloadButton, addressField, captureButton])
        bar.spacing = 8
        bar.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)

        progressBar.style = .bar
        progressBar.isIndeterminate = false
        progressBar.minValue = 0
        progressBar.maxValue = 1
        progressBar.controlSize = .small
        progressBar.isHidden = true
        progressBar.widthAnchor.constraint(equalToConstant: 160).isActive = true

        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let footer = NSStackView(views: [statusLabel, NSView(), progressBar])
        footer.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)

        inputBlocker.isHidden = true
        let content = NSView()
        for view in [bar, webView, inputBlocker, footer] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
            view.leadingAnchor.constraint(equalTo: content.leadingAnchor).isActive = true
            view.trailingAnchor.constraint(equalTo: content.trailingAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: content.topAnchor),
            bar.heightAnchor.constraint(equalToConstant: 44),
            webView.topAnchor.constraint(equalTo: bar.bottomAnchor),
            footer.topAnchor.constraint(equalTo: webView.bottomAnchor),
            footer.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: 26),
            inputBlocker.topAnchor.constraint(equalTo: webView.topAnchor),
            inputBlocker.bottomAnchor.constraint(equalTo: webView.bottomAnchor),
        ])
        let size = window.frame
        window.contentView = content
        window.setFrame(size, display: false)
        updateControls()
    }

    private func iconButton(_ symbol: String, tooltip: String, action: Selector) -> NSButton {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip) ?? NSImage()
        let button = NSButton(image: image, target: self, action: action)
        button.isBordered = false
        button.toolTip = tooltip
        button.widthAnchor.constraint(equalToConstant: 24).isActive = true
        return button
    }

    // MARK: - State

    private func observeWebView() {
        let update: @Sendable () -> Void = { [weak self] in
            DispatchQueue.main.async { self?.updateControls() }
        }
        observations = [
            webView.observe(\.isLoading) { _, _ in update() },
            webView.observe(\.estimatedProgress) { _, _ in update() },
            webView.observe(\.canGoBack) { _, _ in update() },
            webView.observe(\.canGoForward) { _, _ in update() },
            webView.observe(\.url) { _, _ in update() },
        ]
    }

    private func updateControls() {
        let isCapturing = captureTask != nil
        backButton.isEnabled = !isCapturing && webView.canGoBack
        forwardButton.isEnabled = !isCapturing && webView.canGoForward
        reloadButton.isEnabled = !isCapturing && webView.url != nil
        addressField.isEnabled = !isCapturing
        captureButton.isEnabled = !isCapturing && webView.url != nil
        inputBlocker.isHidden = !isCapturing

        guard !isCapturing else { return }
        progressBar.isHidden = !webView.isLoading
        progressBar.doubleValue = webView.estimatedProgress
        // Don't replace an address the user is typing.
        if addressField.currentEditor() == nil, let url = webView.url {
            addressField.stringValue = url.absoluteString
        }
    }

    // MARK: - Actions

    @objc private func addressEntered() { load(address: addressField.stringValue) }
    @objc private func goBack() { webView.goBack() }
    @objc private func goForward() { webView.goForward() }
    @objc fileprivate func reloadPage() { if captureTask == nil { webView.reload() } }
    @objc fileprivate func focusAddressField() { window.makeFirstResponder(addressField) }

    @objc private func capturePage() {
        guard captureTask == nil, webView.url != nil else { return }
        // Shares the limit of Settings > Scroll Capture.
        let maxHeight = UserDefaults.standard.object(forKey: "scrollMaxHeight") as? Int ?? 30000
        let capturer = WebPageCapturer(webView: webView, maxPixelHeight: maxHeight)

        window.makeFirstResponder(nil)
        // A fixed size keeps the page from reflowing between tiles.
        window.styleMask.remove(.resizable)
        statusLabel.stringValue = L("Capturing page…")
        progressBar.doubleValue = 0
        progressBar.isHidden = false

        captureTask = Task { [weak self] in
            var result: WebPageCapturer.Result?
            do {
                result = try await capturer.capture { self?.progressBar.doubleValue = $0 }
            } catch {
                result = nil
            }
            guard let self, !Task.isCancelled else { return }
            self.finishCapture(result)
        }
        updateControls()
    }

    private func finishCapture(_ result: WebPageCapturer.Result?) {
        captureTask = nil
        window.styleMask.insert(.resizable)
        updateControls()
        guard let result else {
            statusLabel.stringValue = L("This page could not be captured.")
            NSSound.beep()
            return
        }
        if result.isTruncated {
            let alert = NSAlert()
            alert.messageText = L("The page was cut off")
            alert.informativeText = L("It is longer than the maximum height for scroll captures. You can raise the limit in Settings.")
            alert.addButton(withTitle: L("OK"))
            alert.beginSheetModal(for: window) { [weak self] _ in self?.deliver(result.image) }
        } else {
            deliver(result.image)
        }
    }

    private func deliver(_ image: NSImage) {
        let onCapture = onCapture
        window.close()
        onCapture?(image)
    }
}

// MARK: - NSWindowDelegate

extension WebCaptureWindowController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        captureTask?.cancel()
        observations.removeAll()
        webView.stopLoading()
        (NSApp.delegate as? AppDelegate)?.returnFocusIfNeeded()
        onClose?()
    }
}

// MARK: - WebKit delegates

extension WebCaptureWindowController: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if captureTask == nil { statusLabel.stringValue = "" }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        showLoadError(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        showLoadError(error)
    }

    private func showLoadError(_ error: Error) {
        let error = error as NSError
        // Superseded navigations and downloads aren't failures worth reporting.
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return }
        if error.domain == "WebKitErrorDomain", error.code == 102 { return }
        statusLabel.stringValue = error.localizedDescription
    }

    /// Links that ask for a new window open in this one.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        webView.load(navigationAction.request)
        return nil
    }
}

// MARK: - Helper views

private final class InputBlockerView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { isHidden ? nil : self }
    override func mouseDown(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
}

/// Lumashot has no Edit menu, so the window routes the standard shortcuts itself.
private final class WebCaptureWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let controller = delegate as? WebCaptureWindowController
        var action: Selector?
        if flags == .command {
            switch event.keyCode {
            case 0: action = #selector(NSText.selectAll(_:))  // A
            case 7: action = #selector(NSText.cut(_:))        // X
            case 8: action = #selector(NSText.copy(_:))       // C
            case 9: action = #selector(NSText.paste(_:))      // V
            case 6: action = Selector(("undo:"))              // Z
            case 12, 13: performClose(nil); return true       // Q, W
            case 15: controller?.reloadPage(); return true    // R
            case 37: controller?.focusAddressField(); return true  // L
            default: break
            }
        } else if flags == [.command, .shift], event.keyCode == 6 {
            action = Selector(("redo:"))
        }
        if let action, NSApp.sendAction(action, to: nil, from: self) { return true }
        return super.performKeyEquivalent(with: event)
    }
}
