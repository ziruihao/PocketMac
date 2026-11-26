import PocketMacProtocol
import SwiftUI
import UIKit

/// On-screen Mac keyboard. Modifier keys latch: tap ⌘ then C sends ⌘C and
/// releases ⌘. Tap a latched modifier again to release it without typing.
/// Caps lock toggles. Key codes assume an ANSI (US) layout on the Mac.
struct KeyboardView: View {
    let send: (InputEvent) -> Void

    @State private var latched: ModifierFlags = []
    @State private var capsLock = false

    private let spacing: CGFloat = 4

    var body: some View {
        GeometryReader { geo in
            let rows = KeyboardLayout.laptop
            let rowHeight = (geo.size.height - spacing * CGFloat(rows.count - 1)) / CGFloat(rows.count)

            VStack(spacing: spacing) {
                ForEach(rows.indices, id: \.self) { rowIndex in
                    let row = rows[rowIndex]
                    HStack(spacing: spacing) {
                        ForEach(row) { key in
                            KeyCapView(
                                label: key.displayLabel(shift: latched.contains(.shift) || capsLock),
                                isActive: isActive(key),
                                onPress: { press(key) },
                                onRelease: { release(key) }
                            )
                            .frame(width: keyWidth(key, in: row, totalWidth: geo.size.width), height: rowHeight)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 4)
    }

    /// Spreads leftover width so every row spans the full keyboard despite
    /// differing key counts (and therefore differing gap counts).
    private func keyWidth(_ key: KeySpec, in row: [KeySpec], totalWidth: CGFloat) -> CGFloat {
        let gaps = spacing * CGFloat(row.count - 1)
        let available = totalWidth - gaps
        return max(available * CGFloat(key.width) / CGFloat(KeyboardLayout.rowWidth), 1)
    }

    private func isActive(_ key: KeySpec) -> Bool {
        guard let modifier = key.modifier else { return false }
        if modifier == .capsLock { return capsLock }
        return latched.contains(modifier)
    }

    private var currentModifiers: ModifierFlags {
        capsLock ? latched.union(.capsLock) : latched
    }

    private func press(_ key: KeySpec) {
        if let modifier = key.modifier {
            if modifier == .capsLock {
                capsLock.toggle()
                send(.key(code: key.code, isDown: capsLock, modifiers: currentModifiers))
            } else if latched.contains(modifier) {
                latched.remove(modifier)
                send(.key(code: key.code, isDown: false, modifiers: currentModifiers))
            } else {
                latched.insert(modifier)
                send(.key(code: key.code, isDown: true, modifiers: currentModifiers))
            }
            return
        }
        send(.key(code: key.code, isDown: true, modifiers: currentModifiers))
    }

    private func release(_ key: KeySpec) {
        guard key.modifier == nil else { return }
        send(.key(code: key.code, isDown: false, modifiers: currentModifiers))
        releaseLatchedModifiers()
    }

    private func releaseLatchedModifiers() {
        let keys = KeyboardLayout.laptop.flatMap { $0 }
        for key in keys {
            guard let modifier = key.modifier, modifier != .capsLock, latched.contains(modifier) else { continue }
            latched.remove(modifier)
            send(.key(code: key.code, isDown: false, modifiers: currentModifiers))
        }
    }
}

private struct KeyCapView: View {
    let label: String
    let isActive: Bool
    let onPress: () -> Void
    let onRelease: () -> Void

    @State private var isPressed = false

    var body: some View {
        Text(label)
            .font(.system(size: 15, weight: .medium))
            .minimumScaleFactor(0.5)
            .lineLimit(1)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(isActive ? Color.black : Color.white)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(isActive ? Color.white : (isPressed ? Color(white: 0.45) : Color(white: 0.22)))
            )
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !isPressed else { return }
                        isPressed = true
                        UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.5)
                        onPress()
                    }
                    .onEnded { _ in
                        isPressed = false
                        onRelease()
                    }
            )
    }
}
