import PocketMacProtocol
import SwiftUI
import UIKit

struct NativeKeyboard: View {
    let send: (InputEvent) -> Void
    let dismiss: () -> Void
    @State private var modifiers: ModifierFlags = []

    var body: some View {
        GeometryReader { geometry in
            ShortcutToolbar(width: geometry.size.width, modifiers: $modifiers, press: press,
                            clipboard: clipboard, dismiss: dismiss)
                .id(geometry.size.width)
        }
        .frame(height: 56)
        .padding(.horizontal, 4)
        .padding(.top, 6)
        .background {
            KeyboardResponder(commit: commit, press: press, dismiss: dismiss)
                .frame(width: 1, height: 1)
                .allowsHitTesting(false)
        }
    }

    // Copy and paste operate on the Mac, independent of any latched modifiers.
    private func clipboard(_ code: UInt16) {
        modifiers = []
        NativeTyping.press(code, modifiers: .command).forEach(send)
    }

    private func press(_ code: UInt16) {
        NativeTyping.press(code, modifiers: modifiers).forEach(send)
        modifiers = []
    }

    private func commit(_ value: String) {
        let events = NativeTyping.shortcut(value, modifiers: modifiers) ?? NativeTyping.events(for: value)
        modifiers = []
        events.forEach(send)
    }
}

/// Keep the system toolbar independent of keyboard height, so it can float
/// in the free space below the streamed desktop.
private struct ShortcutToolbar: UIViewRepresentable {
    let width: CGFloat
    @Binding var modifiers: ModifierFlags
    let press: (UInt16) -> Void
    let clipboard: (UInt16) -> Void
    let dismiss: () -> Void

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIToolbar, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        return CGSize(width: width, height: 56)
    }

    func makeUIView(context: Context) -> UIToolbar {
        let bar = UIToolbar(frame: CGRect(x: 0, y: 0, width: width, height: 56))
        // Reserve room for the system margins and gap between button groups.
        let keyWidth = min(48, max(30, floor((width - 144) / 8)))
        let appearance = UIToolbarAppearance()
        appearance.configureWithTransparentBackground()
        bar.standardAppearance = appearance
        bar.scrollEdgeAppearance = appearance
        bar.tintColor = .white

        func item(_ title: String, _ icon: String?, action: @escaping () -> Void) -> UIButton {
            let button = UIButton(type: .system, primaryAction: UIAction { _ in action() })
            if let icon {
                button.setImage(UIImage(systemName: icon), for: .normal)
            } else {
                button.setTitle(title, for: .normal)
            }
            button.widthAnchor.constraint(equalToConstant: keyWidth).isActive = true
            button.heightAnchor.constraint(equalToConstant: 44).isActive = true
            button.accessibilityLabel = title
            return button
        }

        func group(_ buttons: [UIButton]) -> UIBarButtonItem {
            let group = UIBarButtonItem(customView: UIStackView(arrangedSubviews: buttons))
            if #available(iOS 27, *) { group.isPaddingRemoved = true }
            return group
        }

        bar.items = [
            group([
                item("Command", "command") { modifiers.formSymmetricDifference(.command) },
                item("Option", "option") { modifiers.formSymmetricDifference(.option) },
                item("Control", "control") { modifiers.formSymmetricDifference(.control) },
                item("Tab", "arrow.right.to.line") { press(MacKeyCode.tab) },
                item("Esc", nil) { press(MacKeyCode.escape) }
            ]),
            .flexibleSpace(),
            group([
                item("Copy", "doc.on.doc") { clipboard(MacKeyCode.c) },
                item("Paste", "doc.on.clipboard") { clipboard(MacKeyCode.v) },
                item("Dismiss keyboard", "keyboard.chevron.compact.down", action: dismiss)
            ])
        ]
        return bar
    }

    func updateUIView(_ bar: UIToolbar, context: Context) {
        let flags: [ModifierFlags] = [.command, .option, .control]
        guard let group = bar.items?.first?.customView as? UIStackView else { return }
        for (button, flag) in zip(group.arrangedSubviews, flags) {
            (button as? UIButton)?.isSelected = modifiers.contains(flag)
        }
    }
}

private struct KeyboardResponder: UIViewRepresentable {
    let commit: (String) -> Void
    let press: (UInt16) -> Void
    let dismiss: () -> Void

    func makeUIView(context: Context) -> RemoteTextField {
        RemoteTextField(frame: .zero)
    }

    func updateUIView(_ field: RemoteTextField, context: Context) {
        field.commit = commit
        field.press = press
        field.dismiss = dismiss
    }

    static func dismantleUIView(_ field: RemoteTextField, coordinator: ()) {
        field.commit = nil
        field.press = nil
        field.dismiss = nil
        field.resignFirstResponder()
    }
}

final class RemoteTextField: UITextField, UITextFieldDelegate {
    var commit: ((String) -> Void)?
    var press: ((UInt16) -> Void)?
    var dismiss: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        tintColor = .clear
        textColor = .clear
        autocorrectionType = .no
        autocapitalizationType = .none
        spellCheckingType = .no
        smartDashesType = .no
        smartQuotesType = .no
        smartInsertDeleteType = .no
        keyboardAppearance = .dark
        accessibilityLabel = "Type on Mac"
        addTarget(self, action: #selector(commitText), for: .editingChanged)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, window != nil, commit != nil else { return }
            if !becomeFirstResponder() { dismiss?() }
        }
    }

    // Leave marked text to the input method until a candidate is committed.
    // Never keep a local transcript or replay it after a focus change.
    @objc private func commitText() {
        guard markedTextRange == nil, let value = text, !value.isEmpty else { return }
        text = ""
        commit?(value)
    }

    override func unmarkText() {
        super.unmarkText()
        commitText()
    }

    override func insertText(_ text: String) {
        // Some keyboard paths insert a newline directly instead of asking
        // the delegate. A single-line UITextField would discard it.
        if markedTextRange == nil, text == "\n" || text == "\r" || text == "\r\n" {
            pressReturn()
        } else {
            super.insertText(text)
        }
    }

    override func deleteBackward() {
        if hasText || markedTextRange != nil {
            super.deleteBackward()
        } else {
            press?(MacKeyCode.delete)
        }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        pressReturn()
        return false
    }

    private func pressReturn() {
        press?(MacKeyCode.returnKey)
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        dismiss?()
    }
}
