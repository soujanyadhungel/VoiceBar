import Foundation

/// Pure, deterministic state machine for Fn/Globe key press-and-hold + double-press hands-free.
/// Separated from CGEvent/NSEvent so every transition and timing edge case is unit-tested.
public enum RecordingTriggerMode: Equatable, Sendable {
    case pushToTalk
    case handsFree
}

public enum FnAction: Equatable, Sendable {
    case none
    case scheduleHoldCheck(delay: TimeInterval)
    case cancelHoldCheck
    case startRecording(RecordingTriggerMode)
    case stopRecording
    case cancelRecording
}

public struct FnKeyStateMachine: Sendable {
    public static let escapeKeyCode: UInt16 = 53

    public private(set) var fnIsDown = false
    public private(set) var activeMode: RecordingTriggerMode?
    public var isRecording: Bool { activeMode != nil }
    private var fnDownAt: TimeInterval?
    private var otherKeyPressedDuringFn = false
    private var ignoreNextFnUp = false
    private var lastQuickTapUpAt: TimeInterval?

    public let holdThreshold: TimeInterval
    public let maxTapDuration: TimeInterval
    public let doubleTapWindow: TimeInterval

    public init(
        holdThreshold: TimeInterval = 0.12,
        maxTapDuration: TimeInterval = 0.30,
        doubleTapWindow: TimeInterval = 0.42
    ) {
        self.holdThreshold = holdThreshold
        self.maxTapDuration = maxTapDuration
        self.doubleTapWindow = doubleTapWindow
    }

    public mutating func reset() {
        fnIsDown = false
        activeMode = nil
        fnDownAt = nil
        otherKeyPressedDuringFn = false
        ignoreNextFnUp = false
        lastQuickTapUpAt = nil
    }

    public mutating func handleFlags(isFnOnlyDown: Bool, now: TimeInterval) -> FnAction {
        if isFnOnlyDown && !fnIsDown {
            fnIsDown = true
            fnDownAt = now
            otherKeyPressedDuringFn = false
            ignoreNextFnUp = false

            // Pressing Fn while in hands-free mode stops & finishes
            if activeMode == .handsFree {
                activeMode = nil
                lastQuickTapUpAt = nil
                ignoreNextFnUp = true
                return .stopRecording
            }

            // Second quick press within doubleTapWindow starts hands-free immediately
            if activeMode == nil,
               let lastUp = lastQuickTapUpAt,
               (now - lastUp) <= doubleTapWindow {
                lastQuickTapUpAt = nil
                activeMode = .handsFree
                ignoreNextFnUp = true
                return .startRecording(.handsFree)
            }

            return .scheduleHoldCheck(delay: holdThreshold)
        }

        if !isFnOnlyDown && fnIsDown {
            fnIsDown = false
            let duration = fnDownAt.map { now - $0 } ?? 1.0
            fnDownAt = nil

            if ignoreNextFnUp {
                ignoreNextFnUp = false
                return .cancelHoldCheck
            }

            if activeMode == .pushToTalk {
                activeMode = nil
                return .stopRecording
            }

            if !otherKeyPressedDuringFn && activeMode == nil && duration <= maxTapDuration {
                lastQuickTapUpAt = now
            } else {
                lastQuickTapUpAt = nil
            }
            return .cancelHoldCheck
        }

        return .none
    }

    /// Called when the scheduled hold timer fires after `holdThreshold`.
    public mutating func handleHoldTimerFired() -> FnAction {
        guard fnIsDown, !otherKeyPressedDuringFn, activeMode == nil else {
            return .none
        }
        activeMode = .pushToTalk
        lastQuickTapUpAt = nil
        return .startRecording(.pushToTalk)
    }

    public mutating func handleKeyDown(keyCode: UInt16) -> FnAction {
        // Escape (53) cancels any active recording
        if keyCode == 53, activeMode != nil {
            activeMode = nil
            ignoreNextFnUp = false
            return .cancelRecording
        }

        // Any other key pressed while holding Fn (e.g. Fn+Arrow, Fn+Delete) suppresses dictation
        if fnIsDown && keyCode != 63 {
            otherKeyPressedDuringFn = true
            return .cancelHoldCheck
        }

        return .none
    }
}
