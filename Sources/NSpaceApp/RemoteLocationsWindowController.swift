import AppKit
import RemoteLocations

private final class RemoteWindow: NSWindow {
    var handleShortcut: ((NSEvent) -> Bool)?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleShortcut?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
}

/// Menu entry: RemoteLocationsWindowController.shared.show()
@MainActor
final class RemoteLocationsWindowController: NSWindowController, NSWindowDelegate {
    static let shared = RemoteLocationsWindowController()
    private let form: RemoteLocationForm
    private let makePanel: RemoteOpenPanel.Factory
    private let makeSession: (RemoteKind) -> RemoteSession
    private let browser = RemoteBrowserView()
    private let status = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let cancel = NSButton()
    private let retry = NSButton()
    private var retryAction: (() -> Void)?
    private var session: RemoteSession?
    private let picker = RemoteTransferPicker()
    private var work: Task<Void, Never>?
    private var generation = 0

    init(makePanel: @escaping RemoteOpenPanel.Factory = { NSOpenPanel() },
         makeSession: @escaping (RemoteKind) -> RemoteSession = { RemoteSession(kind: $0) }) {
        self.makePanel = makePanel
        self.makeSession = makeSession
        form = RemoteLocationForm(makePanel: makePanel)
        let window = RemoteWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 560),
                                  styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                  backing: .buffered, defer: false)
        window.title = L10n.remote("title")
        window.isRestorable = false
        window.disableSnapshotRestoration()
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 680, height: 472)
        super.init(window: window)
        window.delegate = self
        window.handleShortcut = { [weak self] in self?.browser.shortcut($0) ?? false }
        configureContent(window)
        window.center()
        form.onConnect = { [weak self] in self?.connect() }
        form.onChange = { [weak self] in self?.message(L10n.remote("privacy")) }
        browser.onMove = { [weak self] in self?.navigate($0, $1) }
        browser.onInvalidPath = { [weak self] in self?.failure(.invalidPath) }
        browser.onDisconnect = { [weak self] in self?.disconnect() }
        browser.onUpload = { [weak self] in self?.pickTransfer(download: nil) }
        browser.onDownload = { [weak self] in self?.pickTransfer(download: $0) }
        message(L10n.remote("privacy"))
        render()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func configureContent(_ window: NSWindow) {
        let root = NSView(frame: window.contentLayoutRect)
        let rule = NSBox()
        rule.boxType = .separator
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        status.font = .systemFont(ofSize: 12)
        status.identifier = .init("remote.status")
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        status.setContentHuggingPriority(.defaultLow, for: .horizontal)
        cancel.title = L10n.remote("cancel")
        cancel.identifier = .init("remote.cancel")
        cancel.keyEquivalent = "\u{1b}"
        cancel.action = #selector(cancelWork)
        retry.title = L10n.remote("retry")
        retry.identifier = .init("remote.retry")
        retry.action = #selector(retryWork)
        for button in [cancel, retry] {
            button.bezelStyle = .rounded
            button.target = self
        }
        let footer = NSStackView(views: [spinner, status, retry, cancel])
        footer.spacing = 8
        for view in [form, browser, rule, footer] as [NSView] {
            root.addSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        NSLayoutConstraint.activate([
            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: 40),
            rule.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            rule.bottomAnchor.constraint(equalTo: footer.topAnchor),
            browser.topAnchor.constraint(equalTo: root.topAnchor),
            browser.bottomAnchor.constraint(equalTo: rule.topAnchor),
            browser.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            browser.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            form.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            form.centerYAnchor.constraint(equalTo: root.centerYAnchor, constant: -20),
            form.widthAnchor.constraint(equalToConstant: 560)
        ])
        window.contentView = root
    }

    func show() {
        let wasVisible = window?.isVisible == true
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        if !wasVisible { form.focus() }
    }

    func windowWillClose(_ notification: Notification) {
        window?.makeFirstResponder(nil)
        disconnect()
        form.reset()
    }

    private func connect() {
        guard work == nil, session == nil, window?.attachedSheet == nil else { return }
        window?.makeFirstResponder(nil)
        let settings: RemoteSettings
        do { settings = try form.settings() }
        catch { failure(error as? RemoteError ?? .invalidSettings); return }
        form.didSubmit(settings)
        let candidate = makeSession(settings.kind)
        start("connecting") { [weak self] in
            do {
                let root = try await candidate.connect(settings)
                try Task.checkCancellation()
                guard let self else { await candidate.disconnect(); return }
                self.session = candidate
                let location: String
                if settings.kind == .cloudDrive {
                    location = settings.endpoint.lastPathComponent
                } else {
                    let port = settings.endpoint.port.map { ":\($0)" } ?? ""
                    let bucket = settings.kind == .s3 ? "/" + settings.bucket : ""
                    location = (settings.endpoint.host ?? "") + port + bucket + settings.endpoint.path
                }
                let title = L10n.remote("location", L10n.remote("kind." + settings.kind.rawValue), location)
                self.browser.open(root, location: title)
                self.showCount(root)
            } catch {
                await candidate.disconnect()
                throw error
            }
        }
    }

    private func disconnect() {
        picker.invalidate()
        generation &+= 1
        let old = session
        session = nil
        work?.cancel()
        work = nil
        browser.reset()
        form.clearCredentials()
        message(L10n.remote("privacy"))
        render()
        form.focus()
        Task { await old?.disconnect() }
    }

    private func navigate(_ path: RemotePath, _ movement: RemoteBrowserView.Movement) {
        guard let session else { return }
        let token = generation
        start("loading", retry: { [weak self] in self?.navigate(path, movement) }) { [weak self] in
            let listing = try await session.navigate(to: path)
            // A successful read already committed the session's current directory.
            guard let self, self.generation == token else { return }
            self.browser.show(listing, movement: movement)
            self.showCount(listing)
        }
    }

    private func pickTransfer(download item: RemoteEntry?) {
        guard let window, window.attachedSheet == nil, work == nil, !picker.isPending, let session,
              let directory = browser.listing?.path else { return }
        let panel = makePanel()
        guard let request = picker.begin(sheet: panel, session: session, generation: generation) else { return }
        render()
        panel.choose(item.map(RemoteSelection.download) ?? .upload(directory), in: window) { [weak self, weak window] url in
            guard let self, self.picker.owns(request) else { return }
            defer { if self.work == nil { self.render() } }
            guard let url, let window, window === self.window,
                  self.browser.listing?.path == directory, let session = self.session else {
                self.picker.cancel(request)
                return
            }
            self.transfer(item: item, directory: directory, local: url, in: session, completing: request)
        }
        // The parent had no sheet immediately before presentation. Record a distinct
        // backing window only if this call installed exactly one sheet synchronously.
        if panel.sheetParent == nil, window.sheets.count == 1,
           let presented = window.attachedSheet, presented.sheetParent === window {
            picker.didPresent(presented, for: request)
        }
    }

    private func transfer(item: RemoteEntry?, directory: RemotePath, local: URL,
                          in session: RemoteSession, completing request: RemoteTransferPicker.Request) {
        let transfer = item.map { RemoteTransferNode.Transfer.download($0, to: local) }
            ?? .upload(local, to: directory)
        let token = generation
        start(item == nil ? "uploading" : "downloading", completing: request,
              retry: { [weak self] in self?.pickTransfer(download: item) }) { [weak self] in
            let (outcome, uploadedPath) = try await RemoteTransferRunner.runWithPath(transfer, in: session)
            guard let self, self.generation == token else { return }
            switch outcome {
            case .downloaded:
                self.message(L10n.remote("downloaded"))
            case .uploaded(let listing):
                // FTP STOU may assign a different name. Compare exact bytes,
                // since even canonically equivalent spellings can be distinct.
                let renamed = uploadedPath.flatMap { path in
                    path.name.utf8.elementsEqual(local.lastPathComponent.utf8) ? nil : path.name
                }
                if let listing {
                    self.browser.show(listing, movement: .refresh)
                    self.message(renamed.map { L10n.remoteUI("uploadedAs", $0) } ?? L10n.remote("uploaded"))
                } else {
                    let text = renamed.map { L10n.remoteUI("uploadedAsRefreshFailed", $0) }
                        ?? L10n.remote("uploadedRefreshFailed")
                    self.offerRefresh(text, in: directory)
                }
            }
        }
    }

    private func start(_ label: String, completing request: RemoteTransferPicker.Request? = nil,
                       retry: (() -> Void)? = nil,
                       operation: @escaping @MainActor () async throws -> Void) {
        guard picker.claimStart(completing: request, attachedSheet: window?.attachedSheet,
                                session: session, generation: generation, busy: work != nil) else { return }
        let token = generation
        message(L10n.remote(label))
        work = Task { [weak self] in
            do { try await operation() }
            catch {
                guard let self, self.generation == token else { return }
                // Loss of an acknowledgement outranks cancellation. A second
                // upload could create another file even with exclusive writes.
                if error as? RemoteError == .outcomeUnknown, let directory = self.browser.listing?.path {
                    self.offerRefresh(L10n.remote("error.outcomeUnknown"), in: directory)
                } else if error is CancellationError || Task.isCancelled {
                    self.message(L10n.remote("error.cancelled"))
                } else {
                    self.failure(error as? RemoteError ?? .localIO, retry: retry)
                }
            }
            guard let self, self.generation == token else { return }
            self.work = nil
            self.render()
            if self.session == nil { self.form.focus() } else { self.browser.focus() }
        }
        render()
    }

    @objc private func retryWork() { retryAction?() }

    @objc private func cancelWork() {
        work?.cancel()
        cancel.isEnabled = false
        message(L10n.remote("cancelling"))
    }

    private func render() {
        let busy = work != nil
        form.isHidden = session != nil
        form.busy = busy || session != nil
        browser.isHidden = session == nil
        browser.busy = busy || picker.isPending
        retry.isEnabled = !busy && !picker.isPending
        cancel.isHidden = !busy
        cancel.isEnabled = busy
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    }

    private func showCount(_ directory: RemoteDirectory) {
        message(L10n.remote("count", directory.entries.count))
    }

    private func offerRefresh(_ text: String, in directory: RemotePath) {
        message(text, error: true, retryTitle: L10n.remote("refresh")) { [weak self] in
            self?.navigate(directory, .refresh)
        }
    }

    private func failure(_ error: RemoteError, retry: (() -> Void)? = nil) {
        let canRetry = error.errorClass == .transient || [.localIO, .permissionDenied, .conflict].contains(error)
        message(L10n.remote("error." + error.rawValue), error: true, retry: canRetry ? retry : nil)
    }

    private func message(_ text: String, error: Bool = false, retryTitle: String? = nil,
                         retry action: (() -> Void)? = nil) {
        let omitted = browser.listing?.omittedCount ?? 0
        status.stringValue = omitted > 0 ? L10n.remoteUI("withOmissions", text, omitted) : text
        status.toolTip = status.stringValue
        status.textColor = error ? .systemRed : .secondaryLabelColor
        retryAction = action
        retry.title = retryTitle ?? L10n.remote("retry")
        retry.isHidden = action == nil
    }
}
