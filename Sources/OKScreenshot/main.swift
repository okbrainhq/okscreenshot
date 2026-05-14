import AppKit
import Darwin
import SwiftUI

private enum DefaultsKey {
    static let prefix = "prefix"
    static let folderPath = "folderPath"
    static let folderBookmark = "folderBookmark"
    static let isWatching = "isWatching"
}

@main
struct OKScreenshotApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var controller: AppController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        let controller = AppController()
        self.controller = controller

        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentSize = NSSize(width: 360, height: 330)
        popover.contentViewController = NSHostingController(rootView: MenuBarView(controller: controller))
        self.popover = popover

        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.statusItem = statusItem

        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "OK Screenshot")
            button.image?.isTemplate = true
            button.action = #selector(statusItemClicked(_:))
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "OK Screenshot"
        }

        controller.start()
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showContextMenu()
            return
        }

        togglePopover(sender)
    }

    private func togglePopover(_ sender: NSStatusBarButton) {
        guard let popover else { return }

        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func showContextMenu() {
        guard let statusItem else { return }

        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Open OK Screenshot", action: #selector(openFromMenu), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit OK Screenshot", action: #selector(quit), keyEquivalent: "q"))

        for item in menu.items {
            item.target = self
        }

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func openFromMenu() {
        guard let button = statusItem?.button else { return }
        togglePopover(button)
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

@MainActor
final class AppController: NSObject, ObservableObject {
    @Published var prefix: String {
        didSet {
            UserDefaults.standard.set(prefix, forKey: DefaultsKey.prefix)
        }
    }

    @Published var folderURL: URL {
        didSet {
            UserDefaults.standard.set(folderURL.path, forKey: DefaultsKey.folderPath)
            saveBookmark(for: folderURL)
            restartWatcherIfNeeded()
        }
    }

    @Published var isWatching: Bool {
        didSet {
            UserDefaults.standard.set(isWatching, forKey: DefaultsKey.isWatching)
            restartWatcherIfNeeded()
        }
    }

    @Published private(set) var statusText = "Starting"
    @Published private(set) var lastClipboardText = "Nothing copied yet"
    @Published private(set) var permissionMessage: String?
    @Published private(set) var hasFolderAccess = false

    private let watcher = ScreenshotWatcher()
    private var scopedURL: URL?
    private var isUsingSecurityScope = false

    var folderDisplayName: String {
        if folderURL == Self.defaultDesktopURL {
            return "Desktop"
        }

        return folderURL.path
    }

    override init() {
        self.prefix = UserDefaults.standard.string(forKey: DefaultsKey.prefix) ?? ""
        self.folderURL = Self.loadSavedFolderURL() ?? Self.defaultDesktopURL

        if UserDefaults.standard.object(forKey: DefaultsKey.isWatching) == nil {
            self.isWatching = true
        } else {
            self.isWatching = UserDefaults.standard.bool(forKey: DefaultsKey.isWatching)
        }

        super.init()

        watcher.onCopied = { [weak self] copiedText, fileURL in
            Task { @MainActor in
                self?.lastClipboardText = copiedText
                self?.permissionMessage = nil
                self?.hasFolderAccess = true
                self?.statusText = "Copied \(fileURL.lastPathComponent)"
            }
        }

        watcher.onError = { [weak self] message in
            Task { @MainActor in
                self?.permissionMessage = message
                self?.hasFolderAccess = false
                self?.statusText = "Needs folder access"
            }
        }
    }

    func start() {
        restartWatcherIfNeeded()
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose Screenshot Folder"
        panel.prompt = "Watch"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = folderURL

        if panel.runModal() == .OK, let url = panel.url {
            folderURL = url
            isWatching = true
        }
    }

    func copyLastAgain() {
        guard lastClipboardText != "Nothing copied yet" else { return }
        copyToClipboard(lastClipboardText)
    }

    func openPrivacySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") else {
            return
        }

        NSWorkspace.shared.open(url)
    }

    func quit() {
        NSApp.terminate(nil)
    }

    private func restartWatcherIfNeeded() {
        stopSecurityScope()
        let resolvedURL = Self.loadSavedFolderURL() ?? folderURL

        guard isWatching else {
            watcher.stop()
            hasFolderAccess = Self.canReadFolder(resolvedURL)
            if hasFolderAccess {
                permissionMessage = nil
            }
            statusText = "Paused"
            return
        }

        scopedURL = resolvedURL
        isUsingSecurityScope = resolvedURL.startAccessingSecurityScopedResource()

        do {
            try watcher.start(watching: resolvedURL, prefixProvider: { [weak self] in
                self?.prefix ?? ""
            })
            permissionMessage = nil
            hasFolderAccess = true
            statusText = "Watching \(folderDisplayName)"
        } catch {
            permissionMessage = Self.permissionText(for: resolvedURL, error: error)
            hasFolderAccess = false
            statusText = "Needs folder access"
        }
    }

    private func stopSecurityScope() {
        if isUsingSecurityScope {
            scopedURL?.stopAccessingSecurityScopedResource()
        }

        isUsingSecurityScope = false
        scopedURL = nil
    }

    private func saveBookmark(for url: URL) {
        do {
            let data = try url.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            UserDefaults.standard.set(data, forKey: DefaultsKey.folderBookmark)
        } catch {
            UserDefaults.standard.removeObject(forKey: DefaultsKey.folderBookmark)
        }
    }

    private static func loadSavedFolderURL() -> URL? {
        if let data = UserDefaults.standard.data(forKey: DefaultsKey.folderBookmark) {
            var isStale = false
            if let url = try? URL(
                resolvingBookmarkData: data,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ), !isStale {
                return url
            }
        }

        if let path = UserDefaults.standard.string(forKey: DefaultsKey.folderPath), !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }

        return nil
    }

    private static var defaultDesktopURL: URL {
        FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Desktop", isDirectory: true)
    }

    private static func permissionText(for url: URL, error: Error) -> String {
        let detail = (error as NSError).localizedDescription
        return "Cannot watch \(url.lastPathComponent): \(detail)"
    }

    private static func canReadFolder(_ url: URL) -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped {
                url.stopAccessingSecurityScopedResource()
            }
        }

        return (try? FileManager.default.contentsOfDirectory(atPath: url.path)) != nil
    }
}

private struct MenuBarView: View {
    @ObservedObject var controller: AppController
    @State private var showsPermissions = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            statusRow
            prefixField
            folderRow
            Divider()
            recentRow
            permissionSection
            footer
        }
        .padding(18)
        .frame(width: 360)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "camera.viewfinder")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.primary)

            Text("OK Screenshot")
                .font(.headline)

            Spacer()

            Button(action: controller.quit) {
                Image(systemName: "power")
            }
            .buttonStyle(.borderless)
            .help("Quit")
        }
    }

    private var statusRow: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(controller.isWatching && controller.permissionMessage == nil ? Color.green : Color.orange)
                .frame(width: 8, height: 8)

            Text(controller.statusText)
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer()

            Toggle("", isOn: $controller.isWatching)
                .labelsHidden()
                .toggleStyle(.switch)
                .help("Watch screenshots")
        }
    }

    private var prefixField: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Prefix")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextField("ticket-", text: $controller.prefix)
                .textFieldStyle(.roundedBorder)
        }
    }

    private var folderRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Folder")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Text(controller.folderDisplayName)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button(action: controller.chooseFolder) {
                    Image(systemName: "folder")
                }
                .help("Choose folder")
            }
        }
    }

    private var recentRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Clipboard")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Text(controller.lastClipboardText)
                    .font(.system(.callout, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button(action: controller.copyLastAgain) {
                    Image(systemName: "doc.on.clipboard")
                }
                .disabled(controller.lastClipboardText == "Nothing copied yet")
                .help("Copy again")
            }
        }
    }

    private var permissionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: {
                showsPermissions.toggle()
            }) {
                HStack(spacing: 8) {
                    Image(systemName: showsPermissions ? "chevron.down" : "chevron.right")
                        .font(.system(size: 12, weight: .semibold))

                    Image(systemName: "lock")

                    Text("Permissions")

                    Spacer()

                    Image(systemName: controller.hasFolderAccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(controller.hasFolderAccess ? Color.green : Color.orange)
                        .help(controller.hasFolderAccess ? "Folder access is available" : "Folder access needs attention")
                }
                .font(.callout)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(showsPermissions ? "Hide permission details" : "Show permission details")

            if showsPermissions {
                VStack(alignment: .leading, spacing: 8) {
                if let permissionMessage = controller.permissionMessage {
                    Text(permissionMessage)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                Text("When macOS asks for Desktop or folder access, allow it. If watching is blocked, enable OK Screenshot in System Settings > Privacy & Security > Files and Folders, or add it under Full Disk Access, then restart the app.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        controller.openPrivacySettings()
                    }
                    .help("Open Privacy Settings")

                Button(action: controller.openPrivacySettings) {
                    Label("Open Privacy Settings", systemImage: "lock.shield")
                }
            }
            .padding(.top, 6)
            }
        }
    }

    private var footer: some View {
        HStack {
            Spacer()

            Button(action: controller.quit) {
                Label("Quit", systemImage: "xmark.circle")
            }
            .keyboardShortcut("q")
        }
    }
}

private final class ScreenshotWatcher {
    var onCopied: ((String, URL) -> Void)?
    var onError: ((String) -> Void)?

    private let queue = DispatchQueue(label: "com.oklabs.okscreenshot.watcher")
    private var directoryURL: URL?
    private var prefixProvider: (@MainActor () -> String)?
    private var source: DispatchSourceFileSystemObject?
    private var fileDescriptor: CInt = -1
    private var knownFiles = Set<String>()
    private var pendingScan: DispatchWorkItem?

    func start(watching url: URL, prefixProvider: @escaping @MainActor () -> String) throws {
        stop()

        let initialFiles = try Self.pngFiles(in: url)
        let descriptor = open(url.path, O_EVTONLY)
        guard descriptor != -1 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
        }

        directoryURL = url
        self.prefixProvider = prefixProvider
        fileDescriptor = descriptor
        knownFiles = Set(initialFiles.map(Self.fileKey))

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .extend, .attrib, .link, .rename],
            queue: queue
        )

        source.setEventHandler { [weak self] in
            self?.scheduleScan()
        }

        source.setCancelHandler { [descriptor] in
            close(descriptor)
        }

        self.source = source
        source.resume()
    }

    func stop() {
        pendingScan?.cancel()
        pendingScan = nil

        source?.cancel()
        source = nil

        directoryURL = nil
        prefixProvider = nil
        knownFiles.removeAll()
        fileDescriptor = -1
    }

    private func scheduleScan() {
        pendingScan?.cancel()

        let workItem = DispatchWorkItem { [weak self] in
            self?.scanForNewScreenshots()
        }

        pendingScan = workItem
        queue.asyncAfter(deadline: .now() + .milliseconds(350), execute: workItem)
    }

    private func scanForNewScreenshots() {
        guard let directoryURL else { return }

        do {
            let currentFiles = try Self.pngFiles(in: directoryURL)
            let newFiles = currentFiles
                .filter { !knownFiles.contains(Self.fileKey(for: $0)) }
                .sorted { Self.modifiedDate(for: $0) < Self.modifiedDate(for: $1) }

            for fileURL in newFiles {
                knownFiles.insert(Self.fileKey(for: fileURL))
                copyNameToClipboard(fileURL)
            }
        } catch {
            DispatchQueue.main.async { [weak self] in
                self?.onError?((error as NSError).localizedDescription)
            }
        }
    }

    private func copyNameToClipboard(_ fileURL: URL) {
        DispatchQueue.main.async { [weak self] in
            let copiedText = clipboardText(prefix: self?.prefixProvider?() ?? "", fileName: fileURL.lastPathComponent)
            copyToClipboard(copiedText)
            self?.onCopied?(copiedText, fileURL)
        }
    }

    private static func pngFiles(in directoryURL: URL) throws -> [URL] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
        let urls = try FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        )

        return urls.filter { url in
            guard url.pathExtension.caseInsensitiveCompare("png") == .orderedSame else {
                return false
            }

            return (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
    }

    private static func modifiedDate(for url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    private static func fileKey(for url: URL) -> String {
        url.standardizedFileURL.path
    }
}

private func copyToClipboard(_ text: String) {
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)
}

private func clipboardText(prefix: String, fileName: String) -> String {
    let text = "\(prefix)\(fileName)"
    return text.quotedForShellIfNeeded()
}

private extension String {
    func quotedForShellIfNeeded() -> String {
        guard containsShellSensitiveCharacter else {
            return self
        }

        var escaped = ""
        for character in self {
            switch character {
            case "\\":
                escaped += "\\\\"
            case "\"":
                escaped += "\\\""
            case "$":
                escaped += "\\$"
            case "`":
                escaped += "\\`"
            default:
                escaped.append(character)
            }
        }

        return "\"\(escaped)\""
    }

    private var containsShellSensitiveCharacter: Bool {
        let sensitiveCharacters = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "\"'\\$`;&|()<>[]{}*?!~#"))

        return unicodeScalars.contains { sensitiveCharacters.contains($0) }
    }
}
