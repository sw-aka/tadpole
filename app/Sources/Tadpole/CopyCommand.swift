import AppKit

/// Command-C. A click into the history selects a recording, but the keyboard can still belong to the sidebar or
/// the search field. Then the selected recording is what the user means.
@MainActor
struct CopyCommand {
    static let copy = Selector(("copy:"))

    /// The text of the selected recording, if the user sees one.
    var recording: () -> String?
    var clipboard: SystemClipboard

    /// Who copies by itself, like a field with selected text or the list.
    static func target(from first: NSResponder?) -> NSResponder? {
        let item = NSMenuItem(title: "", action: copy, keyEquivalent: "")
        var next = first
        while let responder = next {
            if responder.responds(to: copy) {
                // Asked like AppKit does it: the selectable text of SwiftUI has the method, but does not declare the protocol.
                let isValid: Bool, object = responder as AnyObject
                if responder.responds(to: #selector(NSMenuItemValidation.validateMenuItem(_:))) {
                    isValid = object.validateMenuItem(item)
                } else if responder.responds(to: #selector(NSUserInterfaceValidations.validateUserInterfaceItem(_:))) {
                    isValid = object.validateUserInterfaceItem(item)
                } else { isValid = true }
                if isValid { return responder }
            }
            next = responder.nextResponder
        }
        return nil
    }

    func isPossible(_ first: NSResponder?) -> Bool { Self.target(from: first) != nil || !(recording() ?? "").isEmpty }

    func perform(_ first: NSResponder?) {
        if let target = Self.target(from: first) { target.perform(Self.copy, with: nil) } else if let text = recording(), !text.isEmpty { clipboard.write(text) }
    }
}
