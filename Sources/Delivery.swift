import Cocoa

enum CopyPlan: Equatable {
    case none, recover, copy(String)

    static func choose(_ draft: VoiceDraft, manual: Bool, uncertain: Bool, sleeping: Bool) -> CopyPlan {
        guard !sleeping, !draft.text.isEmpty else { return .none }
        if manual { return .copy(draft.text) }
        if uncertain || draft.boundaryChanged { return .recover }
        if draft.detached && !draft.remaining.isEmpty { return .copy(draft.remaining) }
        return .none
    }
}

enum VerifiedCopy {
    static func write(_ text: String, to board: NSPasteboard = .general) -> Bool {
        guard !text.isEmpty else { return false }
        board.clearContents()
        guard board.setString(text, forType: .string) else { return false }
        let count = board.changeCount
        return board.string(forType: .string) == text && count == board.changeCount
    }
}
