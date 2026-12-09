import AppKit
import Foundation

/// Preferences shared by the menu bar app and the `pid` CLI.
enum Settings {
    static let suiteName = "dev.pidstop.menubar"
    /// Domain from before the rename (Pitstop → Pidstop).
    static let legacySuiteName = "dev.pitstop.menubar"

    /// One-time copy of the old settings (hotkey, hidden commands, sort …) into the new domain.
    static func migrateLegacySettings() {
        let ud = UserDefaults.standard
        guard ud.persistentDomain(forName: suiteName)?.isEmpty ?? true,
              let old = ud.persistentDomain(forName: legacySuiteName), !old.isEmpty else { return }
        ud.setPersistentDomain(old, forName: suiteName)
    }
    /// Inside the app bundle `.standard` already is this domain; the bare CLI binary needs the suite.
    static let defaults: UserDefaults = Bundle.main.bundleIdentifier == suiteName
        ? .standard
        : (UserDefaults(suiteName: suiteName) ?? .standard)

    enum Key {
        static let editor = "editorBundleID"
        static let terminal = "terminalBundleID"
        static let showOthers = "showOtherListeners"
        static let showAgentTools = "showAgentTools"
        static let hidden = "hiddenCommands"
        static let collapsed = "collapsedGroups"
        static let hotkeyCode = "hotkeyKeyCode"
        static let hotkeyMods = "hotkeyModifiers"
        static let hotkeyOff = "hotkeyDisabled"
        static let sort = "groupSort"
    }

    static var groupSort: GroupSort {
        get { GroupSort(rawValue: defaults.string(forKey: Key.sort) ?? "") ?? .nameAscending }
        set { defaults.set(newValue.rawValue, forKey: Key.sort) }
    }

    /// Global shortcut that opens the popover; nil = switched off. Defaults to ⌥⌘P.
    static var hotkey: Shortcut? {
        get {
            if defaults.bool(forKey: Key.hotkeyOff) { return nil }
            guard defaults.object(forKey: Key.hotkeyCode) != nil else { return .default }
            return Shortcut(keyCode: UInt32(defaults.integer(forKey: Key.hotkeyCode)),
                            modifiers: NSEvent.ModifierFlags(rawValue: UInt(defaults.integer(forKey: Key.hotkeyMods))))
        }
        set {
            defaults.set(newValue == nil, forKey: Key.hotkeyOff)
            if let newValue {
                defaults.set(Int(newValue.keyCode), forKey: Key.hotkeyCode)
                defaults.set(Int(newValue.modifiers.rawValue), forKey: Key.hotkeyMods)
            }
        }
    }

    static var editorBundleID: String {
        get { defaults.string(forKey: Key.editor) ?? AppCatalog.installedEditors.first?.bundleID ?? "com.microsoft.VSCode" }
        set { defaults.set(newValue, forKey: Key.editor) }
    }

    static var terminalBundleID: String {
        get { defaults.string(forKey: Key.terminal) ?? AppCatalog.installedTerminals.first?.bundleID ?? "com.apple.Terminal" }
        set { defaults.set(newValue, forKey: Key.terminal) }
    }

    static var showOtherListeners: Bool {
        get { defaults.object(forKey: Key.showOthers) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.showOthers) }
    }

    static var showAgentTools: Bool {
        get { defaults.bool(forKey: Key.showAgentTools) }
        set { defaults.set(newValue, forKey: Key.showAgentTools) }
    }

    static var hiddenCommands: [String] {
        get { defaults.stringArray(forKey: Key.hidden) ?? [] }
        set { defaults.set(newValue, forKey: Key.hidden) }
    }

    static var collapsedGroups: Set<String> {
        get { Set(defaults.stringArray(forKey: Key.collapsed) ?? []) }
        set { defaults.set(Array(newValue), forKey: Key.collapsed) }
    }

    static func scanOptions() -> ScanOptions {
        ScanOptions(showAgentTools: showAgentTools,
                    hiddenCommands: Set(hiddenCommands),
                    managedLaunches: ManagedLaunches.all())
    }
}
