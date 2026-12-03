import AppKit
import Carbon
import Foundation
import Observation

/// Common global summon hotkey presets shown in Folio Settings.
public enum GlobalHotkeyPreset: String, CaseIterable, Codable, Sendable, Identifiable {
    case optionSpace
    case commandShiftE
    case optionShiftF

    public var id: String { rawValue }

    public var keyCombo: KeyCombo {
        switch self {
        case .optionSpace:
            return KeyCombo(keyCode: UInt32(kVK_Space), keyDisplay: "Space", modifiers: [.option])
        case .commandShiftE:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_E), keyDisplay: "E", modifiers: [.command, .shift])
        case .optionShiftF:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_F), keyDisplay: "F", modifiers: [.option, .shift])
        }
    }

    public var localizedTitle: String {
        switch self {
        case .optionSpace: return "⌥Space（Option + 空格）"
        case .commandShiftE: return "⌘⇧E（Cmd + Shift + E）"
        case .optionShiftF: return "⌥⇧F（Option + Shift + F）"
        }
    }
}

/// FourCharCode `'FOLI'` (`0x464F4C49`) used as the Carbon `EventHotKeyID.signature`.
private let folioHotKeySignature: OSType = 0x464F4C49
private let folioHotKeyIdentifier: UInt32 = 1

/// C-compatible Carbon event callback invoked when the registered global hotkey fires.
private func folioCarbonHotKeyHandler(
    _ nextHandler: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event, let userData else {
        return OSStatus(eventNotHandledErr)
    }

    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )

    guard status == noErr,
          hotKeyID.signature == folioHotKeySignature,
          hotKeyID.id == folioHotKeyIdentifier else {
        return OSStatus(eventNotHandledErr)
    }

    let manager = Unmanaged<GlobalHotkeyManager>.fromOpaque(userData).takeUnretainedValue()
    DispatchQueue.main.async {
        manager.handleHotKeyPressed()
    }
    return noErr
}

/// Thread-safe holder for Carbon EventHotKey / EventHandler pointers so `deinit` cleans up safely in Swift 6.
private final class CarbonHotKeyStorage: @unchecked Sendable {
    private let lock = NSLock()
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?

    var hasEventHandler: Bool {
        lock.lock()
        defer { lock.unlock() }
        return eventHandlerRef != nil
    }

    func setEventHandler(_ ref: EventHandlerRef?) {
        lock.lock()
        defer { lock.unlock() }
        eventHandlerRef = ref
    }

    func setHotKey(_ ref: EventHotKeyRef?) {
        lock.lock()
        defer { lock.unlock() }
        hotKeyRef = ref
    }

    func unregisterHotKey() {
        lock.lock()
        let ref = hotKeyRef
        hotKeyRef = nil
        lock.unlock()
        if let ref {
            UnregisterEventHotKey(ref)
        }
    }

    func tearDownAll() {
        lock.lock()
        let hk = hotKeyRef
        let handler = eventHandlerRef
        hotKeyRef = nil
        eventHandlerRef = nil
        lock.unlock()
        if let hk {
            UnregisterEventHotKey(hk)
        }
        if let handler {
            RemoveEventHandler(handler)
        }
    }

    deinit {
        tearDownAll()
    }
}

/// Native Carbon `RegisterEventHotKey` manager allowing users to summon Folio from anywhere on macOS.
@MainActor
@Observable
public final class GlobalHotkeyManager {
    public static let shared = GlobalHotkeyManager()

    private enum DefaultsKey {
        static let isEnabled = "folio.globalHotkey.isEnabled"
        static let keyCombo = "folio.globalHotkey.keyCombo"
    }

    /// Toggles global summon hotkey registration live (persisted across launches).
    public var isEnabled: Bool {
        didSet {
            defaults.set(isEnabled, forKey: DefaultsKey.isEnabled)
            if isEnabled {
                register()
            } else {
                unregister()
            }
        }
    }

    /// Active global hotkey combination (defaults to `Option+Space`). Updating re-registers live.
    public var hotkey: KeyCombo {
        didSet {
            if let data = try? JSONEncoder().encode(hotkey) {
                defaults.set(data, forKey: DefaultsKey.keyCombo)
            }
            if isEnabled {
                register()
            }
        }
    }

    /// Reflects whether Carbon currently holds an active hotkey registration.
    public private(set) var isRegistered: Bool = false

    /// Human-readable error if registration failed (e.g., hotkey conflict with another app).
    public private(set) var lastRegistrationError: String?

    /// Optional hook invoked after activating Folio (e.g., to open a new browser window if none are visible).
    public var onTrigger: (@MainActor () -> Void)?

    private let defaults: UserDefaults
    private let carbonStorage = CarbonHotKeyStorage()

    public init(userDefaults: UserDefaults = .standard) {
        self.defaults = userDefaults

        if userDefaults.object(forKey: DefaultsKey.isEnabled) != nil {
            self.isEnabled = userDefaults.bool(forKey: DefaultsKey.isEnabled)
        } else {
            self.isEnabled = true
        }

        if let data = userDefaults.data(forKey: DefaultsKey.keyCombo),
           let decoded = try? JSONDecoder().decode(KeyCombo.self, from: data) {
            self.hotkey = decoded
        } else {
            self.hotkey = GlobalHotkeyPreset.optionSpace.keyCombo
        }

        if isEnabled {
            register()
        }
    }

    deinit {
        carbonStorage.tearDownAll()
    }

    // MARK: - Public Control

    /// Ensures the hotkey is registered if `isEnabled` is true (idempotent).
    public func start() {
        if isEnabled && !isRegistered {
            register()
        }
    }

    /// Convenience helper to apply one of the built-in global hotkey presets.
    public func applyPreset(_ preset: GlobalHotkeyPreset) {
        hotkey = preset.keyCombo
    }

    /// Registers (or re-registers) the active `hotkey` using Carbon `RegisterEventHotKey`.
    @discardableResult
    public func register() -> Bool {
        unregister()
        lastRegistrationError = nil

        guard !hotkey.modifiers.isEmpty else {
            lastRegistrationError = "全局热键至少需要包含一个修饰键（⌘ / ⌥ / ⌃ / ⇧）"
            return false
        }

        if !carbonStorage.hasEventHandler {
            var eventType = EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyPressed)
            )
            let userData = Unmanaged.passUnretained(self).toOpaque()
            var handlerRef: EventHandlerRef?
            let installStatus = InstallEventHandler(
                GetApplicationEventTarget(),
                folioCarbonHotKeyHandler,
                1,
                &eventType,
                userData,
                &handlerRef
            )
            guard installStatus == noErr else {
                lastRegistrationError = "无法安装全局热键事件处理器 (OSStatus: \(installStatus))"
                return false
            }
            carbonStorage.setEventHandler(handlerRef)
        }

        let hotKeyID = EventHotKeyID(
            signature: folioHotKeySignature,
            id: folioHotKeyIdentifier
        )

        var newRef: EventHotKeyRef?
        let status = RegisterEventHotKey(
            hotkey.keyCode,
            hotkey.modifiers.carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &newRef
        )

        if status == noErr, let newRef {
            carbonStorage.setHotKey(newRef)
            isRegistered = true
            lastRegistrationError = nil
            return true
        } else {
            carbonStorage.setHotKey(nil)
            isRegistered = false
            lastRegistrationError = "热键 \(hotkey.displayString) 注册失败，可能与其他应用冲突 (OSStatus: \(status))"
            return false
        }
    }

    /// Unregisters the Carbon global hotkey and clears registration state.
    public func unregister() {
        carbonStorage.unregisterHotKey()
        isRegistered = false
    }

    // MARK: - Activation

    fileprivate func handleHotKeyPressed() {
        summonApplicationToFront()
        onTrigger?()
    }

    /// Brings Folio to the foreground and un-minimizes/raises its main window.
    public func summonApplicationToFront() {
        guard let app = NSApp else { return }
        app.unhide(nil)
        app.activate(ignoringOtherApps: true)
        if let mainWindow = MainBrowserWindowMatcher.selectBestWindow(from: app.windows) {
            if mainWindow.isMiniaturized {
                mainWindow.deminiaturize(nil)
            }
            mainWindow.makeKeyAndOrderFront(nil)
            mainWindow.orderFrontRegardless()
        }
    }
}
