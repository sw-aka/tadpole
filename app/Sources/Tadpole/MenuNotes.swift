import TadpoleCore

/// The lines of the menu that are only there when something needs attention.
struct MenuNote: Equatable {
    var title: String
    var page: AppModel.Page

    static func all(needsSetup: Bool, model: ModelStatus, update: Updates.State) -> [MenuNote] {
        var notes: [MenuNote] = []
        if needsSetup { notes.append(MenuNote(title: "Finish setup", page: .setup)) }
        if let short = model.short { notes.append(MenuNote(title: short, page: needsSetup ? .setup : .transcription)) }
        if case .available(let version, _) = update { notes.append(MenuNote(title: "Update to Tadpole \(version)", page: .settings)) }
        return notes
    }
}
