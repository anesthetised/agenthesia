import AppKit
import SwiftUI

/// Read-only access to this window's unsaved text, independent of the agent and the saved queue.
struct QueueEditRecovery: View {
    let text: String
    let cancel: () -> Void
    let saving: Bool

    init?(model: SessionWindowModel, saving: Bool) {
        guard let id = model.disconnectedSessionID, let draft = model.composerDrafts[id], draft.hasUnsavedQueueEdit
        else { return nil }
        text = draft.message.text
        self.saving = saving
        cancel = { model.cancelQueueEdit(draft, in: id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Unsaved queue edit").font(.caption).foregroundStyle(.secondary)
            ScrollView {
                Text(verbatim: text).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 80).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Copy") { copy(to: .general) }
                    .accessibilityLabel("Copy unsaved queue edit")
                Button("Cancel Edit", action: cancel).disabled(saving)
            }
        }
    }

    func copy(to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}
