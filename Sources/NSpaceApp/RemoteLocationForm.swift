import AppKit
import RemoteLocations

extension L10n {
    /// Packaged alongside Localizable.strings by build-app.sh.
    static func remote(_ key: String, _ arguments: any CVarArg...) -> String {
        let value = NSLocalizedString("remote." + key, tableName: "RemoteLocations", comment: "")
        return arguments.isEmpty ? value : String(format: value, arguments: arguments)
    }

    static func remoteUI(_ key: String, _ arguments: any CVarArg...) -> String {
        let value = NSLocalizedString("remote." + key, tableName: "RemoteInteraction", comment: "")
        return arguments.isEmpty ? value : String(format: value, arguments: arguments)
    }
}

@MainActor
final class RemoteLocationForm: NSView {
    var onConnect: (() -> Void)?
    var onChange: (() -> Void)?
    private let kinds: [RemoteKind] = [.sftp, .ftp, .webDAV, .s3, .cloudDrive]
    private let service = NSPopUpButton()
    private let address = NSTextField()
    private let user = NSTextField()
    private let accessKey = NSSecureTextField()
    private let secret = NSSecureTextField()
    private let token = NSSecureTextField()
    private let bucket = NSTextField()
    private let region = NSTextField()
    private let hint = NSTextField(wrappingLabelWithString: "")
    private let chooseKey = NSButton()
    private let clearKey = NSButton()
    private let chooseFolder = NSButton()
    private let connect = NSButton()
    private let useDefaults = NSButton()
    private let makePanel: RemoteOpenPanel.Factory
    private var selection: UUID?
    private var login: Login?
    private var identityFile: URL?
    private var cloudRoot: URL?
    private var rows: [(NSGridRow, [RemoteKind])] = []
    private let secretLabel = NSTextField(labelWithString: "")
    private let tokenLabel = NSTextField(labelWithString: "")
    private var kind: RemoteKind { kinds[service.indexOfSelectedItem] }

    // Keep only the required inputs after clearing a submitted login. A second
    // Return must not silently select anonymous access or the default SSH key.
    private enum Login {
        case credentials(password: Bool)
        case ssh(user: Bool, key: Bool)
    }

    var busy = false {
        didSet {
            if busy { selection = nil }
            for control in [service, address, user, accessKey, secret, token, bucket, region,
                            chooseKey, clearKey, chooseFolder, useDefaults, connect] as [NSControl] {
                control.isEnabled = !busy
            }
            updateButtons()
        }
    }

    init(makePanel: @escaping RemoteOpenPanel.Factory = { NSOpenPanel() }) {
        self.makePanel = makePanel
        super.init(frame: .zero)
        service.addItems(withTitles: kinds.map { L10n.remote("kind." + $0.rawValue) })
        service.selectItem(at: 0)
        service.target = self
        service.action = #selector(changeService)
        region.stringValue = "us-east-1"
        for (button, title, action) in [
            (chooseKey, "chooseKey", #selector(pickKey)),
            (clearKey, "clearKey", #selector(removeKey)),
            (chooseFolder, "chooseFolder", #selector(pickFolder)),
            (connect, "connect", #selector(submit))
        ] {
            button.title = L10n.remote(title)
            button.identifier = .init("remote." + title)
            button.bezelStyle = .rounded
            button.target = self
            button.action = action
        }
        useDefaults.identifier = .init("remote.useDefaults")
        useDefaults.bezelStyle = .rounded
        useDefaults.target = self
        useDefaults.action = #selector(allowDefaults)
        connect.keyEquivalent = "\r"
        let keyRow = NSStackView(views: [chooseKey, clearKey])
        keyRow.spacing = 8
        chooseKey.lineBreakMode = .byTruncatingMiddle
        chooseKey.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        clearKey.setContentCompressionResistancePriority(.required, for: .horizontal)
        chooseFolder.lineBreakMode = .byTruncatingMiddle
        let grid = NSGridView()
        grid.columnSpacing = 12
        grid.rowSpacing = 8
        grid.rowAlignment = .firstBaseline
        func add(_ key: String, _ control: NSView, _ kinds: [RemoteKind], label: NSTextField? = nil) {
            let title = label ?? NSTextField(labelWithString: L10n.remote(key))
            title.textColor = .secondaryLabelColor
            if control.identifier == nil { control.identifier = .init("remote." + key) }
            control.setAccessibilityTitleUIElement(title)
            control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            rows.append((grid.addRow(with: [title, control]), kinds))
        }
        let servers: [RemoteKind] = [.ftp, .sftp, .webDAV, .s3]
        add("service", service, kinds)
        add("address", address, servers)
        add("folder", chooseFolder, [.cloudDrive])
        add("bucket", bucket, [.s3])
        add("region", region, [.s3])
        add("user", user, [.ftp, .sftp, .webDAV])
        add("key", keyRow, [.sftp])
        add("accessKey", accessKey, [.s3])
        add("password", secret, [.ftp, .webDAV, .s3], label: secretLabel)
        add("token", token, [.webDAV, .s3], label: tokenLabel)
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).width = 384
        grid.column(at: 1).xPlacement = .fill
        hint.font = .systemFont(ofSize: 12)
        hint.textColor = .secondaryLabelColor
        hint.preferredMaxLayoutWidth = 508
        for view in [grid, hint, useDefaults, connect] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            grid.centerXAnchor.constraint(equalTo: centerXAnchor),
            grid.topAnchor.constraint(equalTo: topAnchor),
            hint.widthAnchor.constraint(equalToConstant: 508),
            hint.centerXAnchor.constraint(equalTo: centerXAnchor),
            hint.topAnchor.constraint(equalTo: grid.bottomAnchor, constant: 16),
            connect.topAnchor.constraint(equalTo: hint.bottomAnchor, constant: 16),
            useDefaults.leadingAnchor.constraint(equalTo: grid.leadingAnchor),
            useDefaults.centerYAnchor.constraint(equalTo: connect.centerYAnchor),
            connect.trailingAnchor.constraint(equalTo: grid.trailingAnchor),
            connect.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        changeService()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func focus() { window?.makeFirstResponder(kind == .cloudDrive ? chooseFolder : address) }

    func clearCredentials() {
        selection = nil
        for field in [user, accessKey, secret, token] { field.stringValue = "" }
        identityFile = nil
        updateButtons()
    }

    func didSubmit(_ settings: RemoteSettings) {
        switch kind {
        case .ftp, .webDAV:
            if !settings.username.isEmpty || !settings.token.isEmpty {
                login = .credentials(password: !settings.password.isEmpty)
            }
        case .sftp:
            if !settings.username.isEmpty || settings.identityFile != nil {
                login = .ssh(user: !settings.username.isEmpty, key: settings.identityFile != nil)
            }
        case .s3, .cloudDrive: break
        }
        clearCredentials()
    }

    @objc private func allowDefaults() {
        guard !busy, selection == nil, login != nil else { return }
        login = nil
        clearCredentials()
        onChange?()
        focus()
    }

    func reset() {
        login = nil
        clearCredentials()
        address.stringValue = ""
        cloudRoot = nil
        bucket.stringValue = ""
        region.stringValue = "us-east-1"
        updateButtons()
    }

    @objc private func changeService() {
        reset()
        for (row, options) in rows { row.isHidden = !options.contains(kind) }
        if kind != .cloudDrive { address.placeholderString = L10n.remote("address." + kind.rawValue) }
        secretLabel.stringValue = L10n.remote(kind == .s3 ? "secretKey" : "password")
        tokenLabel.stringValue = L10n.remote(kind == .s3 ? "sessionToken" : "token")
        onChange?()
        focus()
    }

    @objc private func submit() { if connect.isEnabled { onConnect?() } }

    @objc private func pickKey() { pick(folder: false) }
    @objc private func pickFolder() { pick(folder: true) }

    @objc private func removeKey() {
        guard !busy, selection == nil else { return }
        identityFile = nil
        updateButtons()
    }

    private func pick(folder: Bool) {
        let expected: RemoteKind = folder ? .cloudDrive : .sftp
        guard let window, window.attachedSheet == nil, !busy, selection == nil, kind == expected else { return }
        let request = UUID()
        selection = request
        updateButtons()
        makePanel().choose(folder ? .folder : .key, in: window) { [weak self, weak window] url in
            guard let self, self.selection == request else { return }
            self.selection = nil
            defer { self.updateButtons() }
            guard let url, let window, self.window === window, self.kind == expected, !self.busy else { return }
            if folder { self.cloudRoot = url } else { self.identityFile = url }
        }
    }

    private func updateButtons() {
        let ready = !busy && selection == nil
        chooseKey.isEnabled = ready
        chooseFolder.isEnabled = ready
        useDefaults.isEnabled = ready && login != nil
        useDefaults.isHidden = login == nil
        useDefaults.title = L10n.remoteUI(kind == .sftp ? "defaultSSH" : "anonymous")
        if login != nil {
            hint.stringValue = L10n.remoteUI(kind == .sftp ? "repeatSSH" : "repeatLogin")
        } else {
            hint.stringValue = L10n.remote("hint." + kind.rawValue)
            if kind == .ftp { hint.stringValue += " " + L10n.remoteUI("ftpUpload") }
        }
        clearKey.isEnabled = ready && identityFile != nil
        chooseKey.title = identityFile?.lastPathComponent ?? L10n.remote("chooseKey")
        chooseKey.toolTip = identityFile?.lastPathComponent
        chooseFolder.title = cloudRoot?.lastPathComponent ?? L10n.remote("chooseFolder")
        chooseFolder.toolTip = cloudRoot?.lastPathComponent
        connect.isEnabled = ready && (kind != .cloudDrive || cloudRoot != nil)
    }

    func settings() throws -> RemoteSettings {
        guard selection == nil else { throw RemoteError.busy }
        if kind == .cloudDrive {
            guard let cloudRoot else { throw RemoteError.invalidSettings }
            return try RemoteSettings(kind: kind, endpoint: cloudRoot)
        }
        let input = address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let endpoint = Self.endpoint(input) else {
            address.stringValue = ""
            throw RemoteError.invalidSettings
        }
        try validateLogin()
        return try RemoteSettings(kind: kind, endpoint: endpoint,
                                  username: kind == .s3 ? accessKey.stringValue : user.stringValue,
                                  password: secret.stringValue, token: token.stringValue,
                                  bucket: bucket.stringValue, region: region.stringValue,
                                  identityFile: kind == .sftp ? identityFile : nil)
    }

    // Foundation re-escapes every '%' in a component if even one character
    // requires encoding. Encode the original path, keeping escapes intact for
    // RemoteSettings to validate each segment before any provider decodes it.
    private static func endpoint(_ input: String) -> URL? {
        guard var parts = URLComponents(string: input), let scheme = parts.scheme,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              input.utf8.dropFirst(scheme.utf8.count).starts(with: "://".utf8) else { return nil }
        let path = input.utf8.dropFirst(scheme.utf8.count + 3).drop(while: { $0 != 47 })
        let allowed = CharacterSet.urlPathAllowed.union(CharacterSet(charactersIn: "%"))
        let raw = String(decoding: path, as: UTF8.self)
        guard let encoded = raw.addingPercentEncoding(withAllowedCharacters: allowed),
              encoded.removingPercentEncoding != nil else { return nil }
        parts.percentEncodedPath = encoded
        return parts.url
    }

    private func validateLogin() throws {
        let name = user.stringValue
        let hasToken = !token.stringValue.isEmpty
        let hasPassword = !secret.stringValue.isEmpty
        switch login {
        case .credentials(let needsPassword):
            guard hasToken || (!name.isEmpty && (!needsPassword || hasPassword)) else {
                throw RemoteError.invalidSettings
            }
        case .ssh(let needsUser, let needsKey):
            guard !needsUser || !name.isEmpty, !needsKey || identityFile != nil else {
                throw RemoteError.invalidSettings
            }
        case nil: break
        }
        switch kind {
        case .ftp, .webDAV:
            guard !name.utf8.contains(58), !hasPassword || !name.isEmpty,
                  !hasToken || (kind == .webDAV && name.isEmpty && !hasPassword) else {
                throw RemoteError.invalidSettings
            }
        case .sftp:
            guard name.utf8.first != 45, !name.utf8.contains(64), !name.utf8.contains(37),
                  name.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
                  identityFile?.path.contains("%") != true, identityFile?.path.contains("${") != true else {
                throw RemoteError.invalidSettings
            }
        case .s3:
            guard !bucket.stringValue.isEmpty, !region.stringValue.isEmpty,
                  !accessKey.stringValue.isEmpty, hasPassword else { throw RemoteError.invalidSettings }
        case .cloudDrive: break
        }
    }
}
