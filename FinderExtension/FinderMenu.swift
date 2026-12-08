import FinderSync
import os

final class FinderMenu: FIFinderSync {
    override init() {
        super.init()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
                     NSWorkspace.didRenameVolumeNotification] {
            center.addObserver(self, selector: #selector(volumesChanged(_:)), name: name, object: nil)
        }
        updateRoots()
    }

    @objc private func volumesChanged(_ note: Notification) { updateRoots() }

    private func updateRoots() {
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil,
                                                            options: .skipHiddenVolumes) ?? []
        FIFinderSyncController.default().directoryURLs = Set(volumes + [URL(filePath: "/")])
    }

    override func menu(for kind: FIMenuKind) -> NSMenu? {
        guard selectedURL(for: kind) != nil else { return nil }
        let menu = NSMenu()
        let item = menu.addItem(withTitle: NSLocalizedString("Open Folder in OriCmd", comment: "Finder context menu"),
                                action: #selector(openFolder(_:)), keyEquivalent: "")
        item.target = self
        item.tag = Int(kind.rawValue)
        return menu
    }

    private func selectedURL(for kind: FIMenuKind) -> URL? {
        let finder = FIFinderSyncController.default()
        let url: URL?
        switch kind {
        case .contextualMenuForItems:
            guard let selection = finder.selectedItemURLs(), selection.count == 1 else { return nil }
            url = selection.first
        case .contextualMenuForContainer:
            url = finder.targetedURL()
        default:
            return nil
        }
        return url?.isFileURL == true ? url : nil
    }

    @objc private func openFolder(_ sender: NSMenuItem) {
        guard let kind = FIMenuKind(rawValue: UInt(sender.tag)), let url = selectedURL(for: kind) else { return }
        // Pass a navigation request. Opening the file as a document would require file access here.
        var request = URLComponents()
        request.scheme = "oricmd"
        request.host = "reveal"
        request.path = url.path
        guard let location = request.url else { return }
        // The extension lives in OriCmd.app/Contents/PlugIns. Target this copy even if others are installed.
        let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.allowsRunningApplicationSubstitution = false
        NSWorkspace.shared.open([location], withApplicationAt: app, configuration: configuration) { _, error in
            if let error { Logger().error("Cannot open Finder selection in OriCmd: \(error.localizedDescription)") }
        }
    }
}
