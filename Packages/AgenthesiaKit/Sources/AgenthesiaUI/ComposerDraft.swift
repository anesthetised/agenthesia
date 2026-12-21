import ACP
import AgenthesiaCore
import Foundation

/// What a session's composer holds until it is sent, so that looking at another session loses nothing.
struct ComposerDraft: Equatable {
    var message = PromptDraft()
    /// The queued message being edited, shown as `message`; `saved` is the draft it replaced.
    var editingQueueID: UUID?
    /// Another window can change the entry while this window is editing its own copy.
    private(set) var originalQueueText: String?
    var hasUnsavedQueueEdit: Bool { originalQueueText.map { $0 != message.text } ?? false }
    func conflicts(with queue: [QueuedPrompt]) -> Bool {
        guard let id = editingQueueID, let originalQueueText, let current = queue.first(where: { $0.id == id })
        else { return false }
        return current.text != originalQueueText
    }

    var saved: PromptDraft?
    /// Why the edit became this draft: its message left the queue or another window changed it.
    var editLeftQueue: LeftQueue?

    enum LeftQueue: Equatable {
        case sent, removed, changed

        var line: String {
            switch self {
            case .sent: "The message was already sent; your edit is now a draft"
            case .removed: "The message was removed from the queue; your edit is now a draft"
            case .changed: "Another window changed the queued message. Your edit is now a draft."
            }
        }
    }

    mutating func edit(_ entry: QueuedPrompt) {
        saved = message
        editLeftQueue = nil
        editingQueueID = entry.id
        let text = entry.text
        originalQueueText = text
        message = PromptDraft(
            text: text,
            attachments: entry.content.compactMap {
                guard case .resourceLink(let link) = $0, let url = URL(string: link.uri), url.isFileURL else {
                    return nil
                }
                return url
            }
        )
    }

    /// Keeps the typed text, followed by the draft the edit replaced; the message's attachments stay with it.
    mutating func keepEditAsDraft(_ reason: LeftQueue) {
        let saved = saved ?? PromptDraft()
        message = PromptDraft(
            text: [message.text, saved.text].filter { !$0.isEmpty }.joined(separator: "\n\n"),
            attachments: saved.attachments
        )
        editingQueueID = nil
        originalQueueText = nil
        self.saved = nil
        editLeftQueue = reason
    }

    mutating func finishEditing() {
        message = saved ?? PromptDraft()
        editingQueueID = nil
        originalQueueText = nil
        saved = nil
    }
}
