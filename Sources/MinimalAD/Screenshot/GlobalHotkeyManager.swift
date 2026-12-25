import Foundation
import AppKit
import Carbon
import MinimalADCore

/// Named Carbon global hotkey slots owned by MinimalAD.
enum HotkeySlot: UInt32, CaseIterable, Sendable {
    case screenshot = 1
    case recording = 2
    case recordingCancelEscape = 3

    var isMenuCapturable: Bool {
        self == .screenshot || self == .recording
    }
}

/// Optional background CGEventTap bridge used when Accessibility or Input Monitoring
/// permission is already granted, allowing hotkeys to fire even while system or
/// third-party menus are open without ever prompting for permissions.
private final class HotkeyTapBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var bindings: [HotkeySlot: ScreenshotHotkeyConfig] = [:]
    private var machPort: CFMachPort?
    private var runLoop: CFRunLoop?
    private var isDefaultTap: Bool = false
    private var isRunning: Bool = false
    private let onMatch: @Sendable (HotkeySlot) -> Void

    init(onMatch: @escaping @Sendable (HotkeySlot) -> Void) {
        self.onMatch = onMatch
    }

    deinit {
        stop()
    }

    func updateBindings(_ newBindings: [HotkeySlot: ScreenshotHotkeyConfig]) {
        lock.lock()
        bindings = newBindings
        lock.unlock()
    }

    func ensureStarted() {
        lock.lock()
        let alreadyRunning = isRunning && machPort.map { CFMachPortIsValid($0) } == true
        lock.unlock()
        if alreadyRunning { return }

        // Only attach a CGEventTap when permission is already granted (never trigger an unsolicited TCC prompt).
        let useDefaultTap = AXIsProcessTrusted()
        let useListenOnly = !useDefaultTap && CGPreflightListenEventAccess()
        guard useDefaultTap || useListenOnly else { return }

        lock.lock()
        if isRunning {
            lock.unlock()
            return
        }
        isRunning = true
        isDefaultTap = useDefaultTap
        lock.unlock()

        let thread = Thread { [weak self] in
            self?.runTapLoop(useDefaultTap: useDefaultTap)
        }
        thread.name = "com.minimalad.hotkey-tap"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop() {
        lock.lock()
        let port = machPort
        let rl = runLoop
        machPort = nil
        runLoop = nil
        isRunning = false
        lock.unlock()

        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        if let rl {
            CFRunLoopStop(rl)
        }
    }

    private func runTapLoop(useDefaultTap: Bool) {
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        let options: CGEventTapOptions = useDefaultTap ? .defaultTap : .listenOnly
        let userInfo = Unmanaged.passUnretained(self).toOpaque()

        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else {
                return Unmanaged.passUnretained(event)
            }
            let bridge = Unmanaged<HotkeyTapBridge>.fromOpaque(userInfo).takeUnretainedValue()
            return bridge.handleTapEvent(type: type, event: event)
        }

        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: options,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: userInfo
        ) else {
            lock.lock()
            isRunning = false
            lock.unlock()
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        let rl = CFRunLoopGetCurrent()
        lock.lock()
        machPort = port
        runLoop = rl
        isDefaultTap = useDefaultTap
        lock.unlock()

        CFRunLoopAddSource(rl, source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        CFRunLoopRun()

        lock.lock()
        if machPort === port {
            machPort = nil
            runLoop = nil
            isRunning = false
        }
        lock.unlock()
    }

    private func handleTapEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            let port = machPort
            lock.unlock()
            if let port {
                CGEvent.tapEnable(tap: port, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }
        guard type == .keyDown else {
            return Unmanaged.passUnretained(event)
        }

        let keyCode = UInt32(event.getIntegerValueField(.keyboardEventKeycode))
        let mods = Self.carbonModifiers(from: event.flags)

        lock.lock()
        var matchedSlot: HotkeySlot?
        for (slot, config) in bindings {
            if config.matches(keyCode: keyCode, carbonModifiers: mods) {
                matchedSlot = slot
                break
            }
        }
        let suppress = isDefaultTap
        lock.unlock()

        guard let matchedSlot else {
            return Unmanaged.passUnretained(event)
        }

        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        if !isRepeat {
            onMatch(matchedSlot)
        }

        return suppress ? nil : Unmanaged.passUnretained(event)
    }

    private static func carbonModifiers(from flags: CGEventFlags) -> UInt32 {
        var mask: UInt32 = 0
        if flags.contains(.maskCommand) { mask |= ScreenshotHotkeyConfig.cmdFlag }
        if flags.contains(.maskShift) { mask |= ScreenshotHotkeyConfig.shiftFlag }
        if flags.contains(.maskAlternate) { mask |= ScreenshotHotkeyConfig.optionFlag }
        if flags.contains(.maskControl) { mask |= ScreenshotHotkeyConfig.controlFlag }
        return mask
    }
}

/// Native Carbon global hotkey manager supporting multiple slots (requires no Accessibility permissions),
/// enhanced with menu-tracking local key interception and an optional permission-safe CGEventTap so
/// screenshots can capture open menus (including MinimalAD's own right-click menu).
@MainActor
final class GlobalHotkeyManager {
    static let shared = GlobalHotkeyManager()

    private static let signature: OSType = 0x4D414453 // 'MADS'

    private final class WeakMenuBox {
        weak var menu: NSMenu?
        init(_ menu: NSMenu) { self.menu = menu }
    }

    private nonisolated(unsafe) var hotKeyRefs: [UInt32: EventHotKeyRef] = [:]
    private nonisolated(unsafe) var eventHandlerRef: EventHandlerRef?
    private var handlers: [HotkeySlot: () -> Void] = [:]
    private var registeredConfigs: [HotkeySlot: ScreenshotHotkeyConfig] = [:]
    private var registeredSlots: Set<HotkeySlot> = []
    private var lastTriggeredAt: [HotkeySlot: TimeInterval] = [:]

    private var activeTrackingMenus: [ObjectIdentifier: WeakMenuBox] = [:]
    private var menuEndWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var localKeyMonitor: Any?
    private var observers: [NSObjectProtocol] = []
    private lazy var tapBridge = HotkeyTapBridge { slot in
        Task { @MainActor in
            GlobalHotkeyManager.shared.handleTriggered(slot: slot)
        }
    }

    init() {
        installEventHandler()
        installLocalKeyMonitor()
        installMenuObservers()
        tapBridge.ensureStarted()
    }

    deinit {
        for (_, ref) in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
        }
    }

    var isTrackingMenu: Bool {
        pruneDeadMenus()
        return !activeTrackingMenus.isEmpty
    }

    func setHandler(for slot: HotkeySlot, handler: (() -> Void)?) {
        handlers[slot] = handler
    }

    func isRegistered(_ slot: HotkeySlot) -> Bool {
        registeredSlots.contains(slot)
    }

    func refreshEventTapIfNeeded() {
        tapBridge.ensureStarted()
    }

    @discardableResult
    func register(_ hotkey: ScreenshotHotkeyConfig, for slot: HotkeySlot) -> Bool {
        unregister(slot)
        guard hotkey.isAllowed else { return false }

        registeredConfigs[slot] = hotkey
        syncTapBindings()
        tapBridge.ensureStarted()

        if isTrackingMenu && slot.isMenuCapturable {
            // Carbon hotkeys are temporarily suspended while a menu is tracking;
            // local key monitor and CGEventTap handle triggers immediately.
            registeredSlots.insert(slot)
            return true
        }

        let ok = registerRaw(keyCode: hotkey.keyCode, carbonModifiers: hotkey.carbonModifiers, for: slot)
        if !ok {
            registeredConfigs.removeValue(forKey: slot)
            syncTapBindings()
        }
        return ok
    }

    @discardableResult
    func registerEscape(for slot: HotkeySlot = .recordingCancelEscape) -> Bool {
        unregister(slot)
        return registerRaw(keyCode: 53, carbonModifiers: 0, for: slot) // kVK_Escape = 53
    }

    private func registerRaw(keyCode: UInt32, carbonModifiers: UInt32, for slot: HotkeySlot) -> Bool {
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: slot.rawValue)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode,
            carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let ref {
            hotKeyRefs[slot.rawValue] = ref
            registeredSlots.insert(slot)
            return true
        }
        registeredSlots.remove(slot)
        return false
    }

    func unregister(_ slot: HotkeySlot) {
        registeredConfigs.removeValue(forKey: slot)
        syncTapBindings()
        if let ref = hotKeyRefs.removeValue(forKey: slot.rawValue) {
            UnregisterEventHotKey(ref)
        }
        registeredSlots.remove(slot)
    }

    // MARK: - Menu Tracking Coordination

    func beginTrackingMenu(_ menu: NSMenu) {
        pruneDeadMenus()
        let wasEmpty = activeTrackingMenus.isEmpty
        activeTrackingMenus[ObjectIdentifier(menu)] = WeakMenuBox(menu)
        if wasEmpty {
            suspendCarbonHotkeysForMenuTracking()
            tapBridge.ensureStarted()
        }
    }

    func endTrackingMenu(_ menu: NSMenu) {
        activeTrackingMenus.removeValue(forKey: ObjectIdentifier(menu))
        pruneDeadMenus()
        if activeTrackingMenus.isEmpty {
            resumeCarbonHotkeysAfterMenuTracking()
            if !menuEndWaiters.isEmpty {
                DispatchQueue.main.async { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.resumeMenuEndWaiters()
                    }
                }
            }
        }
    }

    /// Dismisses any open MinimalAD menus without animation and waits for their modal tracking loop to unwind.
    /// Call AFTER capturing the screen pixels so the open menu stays preserved in the captured frame.
    func dismissActiveMenusIfNeeded() async {
        pruneDeadMenus()
        let liveMenus = activeTrackingMenus.values.compactMap(\.menu)
        guard !liveMenus.isEmpty else { return }

        for menu in liveMenus {
            menu.cancelTrackingWithoutAnimation()
        }

        let waiterID = UUID()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            pruneDeadMenus()
            if activeTrackingMenus.isEmpty {
                DispatchQueue.main.async {
                    cont.resume()
                }
                return
            }
            menuEndWaiters[waiterID] = cont
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(180)) { [weak self] in
                Task { @MainActor [weak self] in
                    if let pending = self?.menuEndWaiters.removeValue(forKey: waiterID) {
                        pending.resume()
                    }
                }
            }
        }
    }

    private func pruneDeadMenus() {
        activeTrackingMenus = activeTrackingMenus.filter { $0.value.menu != nil }
    }

    private func resumeMenuEndWaiters() {
        let waiters = menuEndWaiters
        menuEndWaiters.removeAll()
        for (_, cont) in waiters {
            cont.resume()
        }
    }

    private func suspendCarbonHotkeysForMenuTracking() {
        // Temporarily release Carbon hotkeys while MinimalAD's own NSMenu is tracking so
        // WindowServer delivers raw keyDown events to our local monitor / CGEventTap
        // instead of swallowing kEventHotKeyPressed during modal menu tracking.
        for slot in HotkeySlot.allCases where slot.isMenuCapturable {
            if let ref = hotKeyRefs.removeValue(forKey: slot.rawValue) {
                UnregisterEventHotKey(ref)
            }
        }
    }

    private func resumeCarbonHotkeysAfterMenuTracking() {
        for (slot, config) in registeredConfigs where slot.isMenuCapturable {
            if hotKeyRefs[slot.rawValue] == nil {
                _ = registerRaw(keyCode: config.keyCode, carbonModifiers: config.carbonModifiers, for: slot)
            }
        }
    }

    private func syncTapBindings() {
        let capturable = registeredConfigs.filter { $0.key.isMenuCapturable }
        tapBridge.updateBindings(capturable)
    }

    // MARK: - Trigger Dispatch

    private func handleTriggered(slot: HotkeySlot) {
        let now = ProcessInfo.processInfo.systemUptime
        if let prev = lastTriggeredAt[slot], now - prev < 0.20 {
            return
        }
        lastTriggeredAt[slot] = now
        handlers[slot]?()
    }

    private func handlePressed(id: UInt32) {
        guard let slot = HotkeySlot(rawValue: id) else { return }
        handleTriggered(slot: slot)
    }

    private func handleLocalKeyDown(keyCode: UInt32, carbonModifiers mods: UInt32, isRepeat: Bool) -> Bool {
        guard isTrackingMenu else { return false }

        for (slot, config) in registeredConfigs where slot.isMenuCapturable {
            if config.matches(keyCode: keyCode, carbonModifiers: mods) {
                if !isRepeat {
                    handleTriggered(slot: slot)
                }
                // Consume the key so the open menu does not beep or close before capture finishes.
                return true
            }
        }
        return false
    }

    private func installLocalKeyMonitor() {
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = UInt32(event.keyCode)
            let mods = Self.carbonModifiers(from: event.modifierFlags)
            let isRepeat = event.isARepeat
            let consumed = MainActor.assumeIsolated {
                self?.handleLocalKeyDown(keyCode: keyCode, carbonModifiers: mods, isRepeat: isRepeat) ?? false
            }
            return consumed ? nil : event
        }
    }

    private func installMenuObservers() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            nonisolated(unsafe) let rawObject = note.object
            MainActor.assumeIsolated {
                guard let menu = rawObject as? NSMenu else { return }
                self?.beginTrackingMenu(menu)
            }
        })
        observers.append(nc.addObserver(
            forName: NSMenu.didEndTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            nonisolated(unsafe) let rawObject = note.object
            MainActor.assumeIsolated {
                guard let menu = rawObject as? NSMenu else { return }
                self?.endTrackingMenu(menu)
            }
        })
        observers.append(nc.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshEventTapIfNeeded()
            }
        })
    }

    private func installEventHandler() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let callback: EventHandlerUPP = { _, event, _ in
            var hkID = EventHotKeyID()
            let err = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hkID
            )
            if err == noErr && hkID.signature == GlobalHotkeyManager.signature {
                let rawId = hkID.id
                Task { @MainActor in
                    GlobalHotkeyManager.shared.handlePressed(id: rawId)
                }
            }
            return noErr
        }

        InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            nil,
            &eventHandlerRef
        )
    }

    private static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var mask: UInt32 = 0
        if flags.contains(.command) { mask |= ScreenshotHotkeyConfig.cmdFlag }
        if flags.contains(.shift) { mask |= ScreenshotHotkeyConfig.shiftFlag }
        if flags.contains(.option) { mask |= ScreenshotHotkeyConfig.optionFlag }
        if flags.contains(.control) { mask |= ScreenshotHotkeyConfig.controlFlag }
        return mask
    }
}
