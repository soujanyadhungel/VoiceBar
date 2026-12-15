import AppKit
import ApplicationServices
import Carbon.HIToolbox
import VoiceBarCore

/// Zero-keylogging Fn/Globe hotkey monitor:
/// - While idle, ONLY observes `flagsChanged` (modifier bitmasks — physically cannot see typed letters or passwords).
/// - A strictly scoped `keyDown` watcher (for Esc cancel & Fn+Arrow suppression) is ONLY active while `Fn` is held
///   or a dictation session is actively running, and is immediately torn down the moment VoiceBar returns to idle.
/// - Immediately ignores all events whenever macOS Secure Keyboard Entry (`IsSecureEventInputEnabled()`) is active.
/// - Never reads Unicode characters (`keyboardGetUnicodeString` / `event.characters`) and never stores/logs keystrokes.
@MainActor
final class FnKeyMonitor {
    var onStartRecording: ((RecordingTriggerMode) -> Void)?
    var onStopRecording: (() -> Void)?
    var onCancelRecording: (() -> Void)?

    private var machine = FnKeyStateMachine()
    private var flagsEventTap: CFMachPort?
    private var flagsRunLoopSource: CFRunLoopSource?
    private var activeKeyDownTap: CFMachPort?
    private var activeKeyDownSource: CFRunLoopSource?
    private var holdWorkItem: DispatchWorkItem?

    private var globalFlagsFallback: Any?
    private var localFlagsFallback: Any?
    private var activeGlobalKeyFallback: Any?
    private var activeLocalKeyFallback: Any?
    private var usingCGEventTap = false

    /// Exposed for automated verification: confirms normal typing is never observed while idle.
    var isKeyDownMonitoringActive: Bool {
        activeKeyDownTap != nil || activeGlobalKeyFallback != nil || activeLocalKeyFallback != nil
    }

    func start() {
        stop()
        if startFlagsOnlyCGEventTap() {
            usingCGEventTap = true
            VoiceLogger.log("FnKeyMonitor started via flags-only CGEventTap (zero idle keyDown capture)")
        } else {
            usingCGEventTap = false
            startFlagsOnlyNSEventFallback()
            VoiceLogger.log("FnKeyMonitor started via flags-only NSEvent fallback (waiting for Accessibility)")
        }
    }

    func stop() {
        holdWorkItem?.cancel()
        holdWorkItem = nil
        disableScopedKeyDownMonitor()

        if let tap = flagsEventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let src = flagsRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        }
        flagsEventTap = nil
        flagsRunLoopSource = nil

        if let m = globalFlagsFallback { NSEvent.removeMonitor(m) }
        if let m = localFlagsFallback { NSEvent.removeMonitor(m) }
        globalFlagsFallback = nil
        localFlagsFallback = nil
        usingCGEventTap = false
    }

    func resetState() {
        holdWorkItem?.cancel()
        holdWorkItem = nil
        machine.reset()
        syncScopedKeyDownMonitor()
    }

    /// Creates a `flagsChanged`-ONLY tap: normal character keystrokes never enter VoiceBar while idle.
    private func startFlagsOnlyCGEventTap() -> Bool {
        guard AXIsProcessTrusted() else { return false }

        let mask: CGEventMask = (1 << CGEventType.flagsChanged.rawValue)
        let userInfo = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<FnKeyMonitor>.fromOpaque(userInfo).takeUnretainedValue()

                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    Task { @MainActor in
                        if let t = monitor.flagsEventTap {
                            CGEvent.tapEnable(tap: t, enable: true)
                        }
                        let currentlyDown = CGEventSource.flagsState(.hidSystemState).contains(.maskSecondaryFn)
                        if !currentlyDown && monitor.machine.fnIsDown {
                            monitor.apply(monitor.machine.handleFlags(isFnOnlyDown: false, now: Date().timeIntervalSinceReferenceDate))
                        }
                    }
                    return Unmanaged.passUnretained(event)
                }

                if type == .flagsChanged {
                    // Never react to keys while macOS Secure Keyboard Entry (password fields / sudo) is active
                    if IsSecureEventInputEnabled() {
                        return Unmanaged.passUnretained(event)
                    }
                    let flags = event.flags
                    let isFnFlag = flags.contains(.maskSecondaryFn)
                    let otherMods = !flags.intersection([.maskCommand, .maskAlternate, .maskControl, .maskShift]).isEmpty
                    Task { @MainActor in
                        monitor.handleFlagsEvent(isFnOnlyDown: isFnFlag && !otherMods)
                    }
                }

                return Unmanaged.passUnretained(event)
            },
            userInfo: userInfo
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.flagsEventTap = tap
        self.flagsRunLoopSource = source
        return true
    }

    private func startFlagsOnlyNSEventFallback() {
        globalFlagsFallback = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            if IsSecureEventInputEnabled() { return }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let otherMods = !flags.intersection([.command, .option, .control, .shift]).isEmpty
            let isFn = flags.contains(.function) && !otherMods
            Task { @MainActor in
                guard let self else { return }
                self.handleFlagsEvent(isFnOnlyDown: isFn)
            }
        }

        localFlagsFallback = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            if IsSecureEventInputEnabled() { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let otherMods = !flags.intersection([.command, .option, .control, .shift]).isEmpty
            let isFn = flags.contains(.function) && !otherMods
            Task { @MainActor in
                guard let self else { return }
                self.handleFlagsEvent(isFnOnlyDown: isFn)
            }
            return event
        }
    }

    /// Completely suppresses Fn activation (and never enables scoped keyDown listening) whenever
    /// Google Chrome, a password manager, or macOS Secure Keyboard Entry is active.
    private func handleFlagsEvent(isFnOnlyDown: Bool) {
        let front = NSWorkspace.shared.frontmostApplication
        let bundleId = front?.bundleIdentifier ?? ""
        let appName = front?.localizedName ?? ""

        if IsSecureEventInputEnabled()
            || SecurityGuard.isChromeApp(bundleId: bundleId, appName: appName)
            || SecurityGuard.isPasswordManager(bundleId: bundleId, appName: appName) {
            if machine.fnIsDown && !machine.isRecording {
                resetState()
            }
            return
        }

        apply(machine.handleFlags(isFnOnlyDown: isFnOnlyDown, now: Date().timeIntervalSinceReferenceDate))
    }

    /// Enables Esc/Fn-combo detection ONLY while Fn is physically held or VoiceBar is actively recording.
    /// Immediately destroys the watcher as soon as VoiceBar returns to idle.
    private func syncScopedKeyDownMonitor() {
        let shouldWatch = machine.fnIsDown || machine.isRecording
        if shouldWatch {
            enableScopedKeyDownMonitor()
        } else {
            disableScopedKeyDownMonitor()
        }
    }

    private func enableScopedKeyDownMonitor() {
        guard !isKeyDownMonitoringActive else { return }

        if usingCGEventTap && AXIsProcessTrusted() {
            let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue)
            let userInfo = Unmanaged.passUnretained(self).toOpaque()
            if let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .listenOnly,
                eventsOfInterest: mask,
                callback: { _, type, event, userInfo in
                    guard let userInfo else { return Unmanaged.passUnretained(event) }
                    let monitor = Unmanaged<FnKeyMonitor>.fromOpaque(userInfo).takeUnretainedValue()
                    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                        Task { @MainActor in
                            if let t = monitor.activeKeyDownTap {
                                CGEvent.tapEnable(tap: t, enable: true)
                            }
                        }
                        return Unmanaged.passUnretained(event)
                    }
                    if type == .keyDown && !IsSecureEventInputEnabled() {
                        // Inspect ONLY whether this is Escape (53) or an Fn-combo key — NEVER read characters
                        let isEscape = UInt16(event.getIntegerValueField(.keyboardEventKeycode)) == FnKeyStateMachine.escapeKeyCode
                        let syntheticCode: UInt16 = isEscape ? FnKeyStateMachine.escapeKeyCode : 0
                        Task { @MainActor in
                            monitor.apply(monitor.machine.handleKeyDown(keyCode: syntheticCode))
                        }
                    }
                    return Unmanaged.passUnretained(event)
                },
                userInfo: userInfo
            ) {
                let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
                CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
                CGEvent.tapEnable(tap: tap, enable: true)
                activeKeyDownTap = tap
                activeKeyDownSource = source
                return
            }
        }

        // Scoped NSEvent fallback while Fn is held / recording
        activeGlobalKeyFallback = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if IsSecureEventInputEnabled() { return }
            let syntheticCode: UInt16 = event.keyCode == FnKeyStateMachine.escapeKeyCode ? FnKeyStateMachine.escapeKeyCode : 0
            Task { @MainActor in
                guard let self else { return }
                self.apply(self.machine.handleKeyDown(keyCode: syntheticCode))
            }
        }
        activeLocalKeyFallback = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if IsSecureEventInputEnabled() { return event }
            let syntheticCode: UInt16 = event.keyCode == FnKeyStateMachine.escapeKeyCode ? FnKeyStateMachine.escapeKeyCode : 0
            Task { @MainActor in
                guard let self else { return }
                self.apply(self.machine.handleKeyDown(keyCode: syntheticCode))
            }
            return event
        }
    }

    private func disableScopedKeyDownMonitor() {
        if let tap = activeKeyDownTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let src = activeKeyDownSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        }
        activeKeyDownTap = nil
        activeKeyDownSource = nil

        if let m = activeGlobalKeyFallback { NSEvent.removeMonitor(m) }
        if let m = activeLocalKeyFallback { NSEvent.removeMonitor(m) }
        activeGlobalKeyFallback = nil
        activeLocalKeyFallback = nil
    }

    private func apply(_ action: FnAction) {
        syncScopedKeyDownMonitor()

        switch action {
        case .none:
            break
        case .scheduleHoldCheck(let delay):
            holdWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.apply(self.machine.handleHoldTimerFired())
            }
            holdWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        case .cancelHoldCheck:
            holdWorkItem?.cancel()
            holdWorkItem = nil
        case .startRecording(let mode):
            holdWorkItem?.cancel()
            holdWorkItem = nil
            VoiceLogger.log("Fn trigger -> start (\(mode == .handsFree ? "handsFree" : "pushToTalk"))")
            onStartRecording?(mode)
        case .stopRecording:
            holdWorkItem?.cancel()
            holdWorkItem = nil
            VoiceLogger.log("Fn trigger -> stop")
            onStopRecording?()
        case .cancelRecording:
            holdWorkItem?.cancel()
            holdWorkItem = nil
            VoiceLogger.log("Esc trigger -> cancel")
            onCancelRecording?()
        }
    }
}
