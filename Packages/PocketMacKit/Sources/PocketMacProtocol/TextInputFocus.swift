import Foundation

/// Whether an Accessibility element's role is a text input. Role strings match
/// `kAXTextFieldRole` and the other text roles; this stays free of
/// ApplicationServices so the check can be tested on any platform.
public enum TextInputFocus {
    public static func isTextInput(role: String, subrole: String? = nil) -> Bool {
        switch role {
        case "AXTextField", "AXTextArea", "AXComboBox":
            return true
        default:
            break
        }
        switch subrole {
        case "AXSecureTextField", "AXSearchField":
            return true
        default:
            return false
        }
    }
}
