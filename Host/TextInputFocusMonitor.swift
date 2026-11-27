import ApplicationServices
import AppKit
import PocketMacProtocol

/// Watches the Accessibility focused element and reports when it is a text
/// input. Requires the same Accessibility permission as event injection.
final class TextInputFocusMonitor {
    var onChange: ((_ focused: Bool, _ generation: UInt32) -> Void)?

    private var observer: AXObserver?
    private var observedPID: pid_t?
    private var timer: Timer?
    private var workspaceObserver: NSObjectProtocol?
    private var signature: Signature?
    private var generation: UInt32 = 0
    private var started = false

    /// Identity of the focused element, coarse enough that a one-point layout
    /// change does not look like a new field.
    private struct Signature: Equatable {
        var focused: Bool
        var pid: Int32
        var role: String
        var subrole: String
        var label: String
        var bucketX: Int
        var bucketY: Int
    }

    func start() {
        guard !started else { return }
        started = true
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.retarget()
            self?.publish()
        }
        retarget()
        publish()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.publish()
        }
    }

    func stop() {
        guard started else { return }
        started = false
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
        }
        workspaceObserver = nil
        timer?.invalidate()
        timer = nil
        removeObserver()
    }

    private func retarget() {
        removeObserver()
        guard let app = NSWorkspace.shared.frontmostApplication else { return }
        let pid = app.processIdentifier
        var created: AXObserver?
        let status = AXObserverCreate(pid, { _, _, _, refcon in
            guard let refcon else { return }
            let monitor = Unmanaged<TextInputFocusMonitor>.fromOpaque(refcon).takeUnretainedValue()
            DispatchQueue.main.async { [weak monitor] in monitor?.publish() }
        }, &created)
        guard status == .success, let created else { return }
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.2)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        AXObserverAddNotification(created, element, kAXFocusedUIElementChangedNotification as CFString, refcon)
        AXObserverAddNotification(created, element, kAXFocusedWindowChangedNotification as CFString, refcon)
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
        observer = created
        observedPID = pid
    }

    private func removeObserver() {
        if let observer, let observedPID {
            let element = AXUIElementCreateApplication(observedPID)
            AXObserverRemoveNotification(observer, element, kAXFocusedUIElementChangedNotification as CFString)
            AXObserverRemoveNotification(observer, element, kAXFocusedWindowChangedNotification as CFString)
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observer = nil
        observedPID = nil
    }

    private func publish() {
        let next = currentSignature()
        guard next != signature else { return }
        signature = next
        generation &+= 1
        onChange?(next.focused, generation)
    }

    private func currentSignature() -> Signature {
        let empty = Signature(focused: false, pid: 0, role: "", subrole: "", label: "", bucketX: 0, bucketY: 0)
        guard AXIsProcessTrusted() else { return empty }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.15)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return empty
        }
        let element = unsafeBitCast(value, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(element, 0.15)
        let role = copyString(element, kAXRoleAttribute)
        let subrole = copyString(element, kAXSubroleAttribute)
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        let identifier = copyString(element, kAXIdentifierAttribute)
        let label = identifier.isEmpty ? copyString(element, kAXDescriptionAttribute) : identifier
        let focused = TextInputFocus.isTextInput(role: role, subrole: subrole.isEmpty ? nil : subrole)
        // Keep the last position bucket when Accessibility omits one, so a missed
        // read does not look like a different field and pull the keyboard back.
        let bucketX: Int
        let bucketY: Int
        if let position = copyPoint(element, kAXPositionAttribute) {
            bucketX = Int(position.x) / 128
            bucketY = Int(position.y) / 128
        } else if let signature, signature.pid == pid, signature.role == role, signature.label == label {
            bucketX = signature.bucketX
            bucketY = signature.bucketY
        } else {
            bucketX = 0
            bucketY = 0
        }
        return Signature(
            focused: focused,
            pid: pid,
            role: role,
            subrole: subrole,
            label: label,
            bucketX: bucketX,
            bucketY: bucketY
        )
    }

    private func copyString(_ element: AXUIElement, _ attribute: String) -> String {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return "" }
        return value as? String ?? ""
    }

    private func copyPoint(_ element: AXUIElement, _ attribute: String) -> CGPoint? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(unsafeBitCast(value, to: AXValue.self), .cgPoint, &point) else { return nil }
        return point
    }
}
