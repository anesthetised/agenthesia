import ACP
import Foundation
import JSONRPC
import Testing

@testable import AgenthesiaCore

struct PermissionChoiceTests {
    private let allow = ACP.PermissionOption(optionId: "allow", name: "Allow once", kind: .allowOnce)
    private let always = ACP.PermissionOption(optionId: "always", name: "Always allow", kind: .allowAlways)
    private let reject = ACP.PermissionOption(optionId: "reject", name: "Reject", kind: .rejectOnce)

    private func request(
        _ call: ACP.ToolCall,
        options: [ACP.PermissionOption]? = nil
    ) -> SessionController.PendingPermission {
        .init(
            id: UUID(),
            options: options ?? [allow, always, reject],
            toolTitle: call.title,
            callTitle: call.title,
            toolCall: call
        )
    }

    @Test func onlyAnExplicitCommandGetsOneTimeChoicesInAgentOrder() {
        let command = ACP.ToolCall(toolCallId: "run", title: "Bash", kind: .execute, rawInput: ["command": "echo"])
        let choices = PermissionChoice.choices(for: request(command, options: [reject, always, allow]))
        #expect(choices == [.option(reject), .option(allow)])
        #expect(Set(choices.map(\.id)).count == choices.count)
        #expect(
            PermissionChoice.choices(for: request(command, options: [always, reject])) == [.open, .option(reject)]
        )
    }

    @Test func descriptionsEditsAndIncompleteCommandsRequireOpeningTheSessionToAllow() {
        let diff = ACP.ToolCallContent.diff(.init(path: "notes.md", oldText: nil, newText: "new"))
        let calls: [ACP.ToolCall] = [
            .init(toolCallId: "t", title: "Edit", kind: .edit, content: [diff]),
            .init(toolCallId: "t", title: "Fetch", kind: .fetch),
            .init(toolCallId: "t", title: "Bash", kind: .execute),
            .init(
                toolCallId: "t",
                title: "Run",
                kind: .execute,
                content: [.content(.init(content: .init(text: "echo")))]
            ),
            .init(toolCallId: "t", title: "Run", kind: .execute, rawInput: ["command": " "]),
            .init(toolCallId: "t", title: "Run", kind: .execute, content: [diff], rawInput: ["command": "echo"]),
            .init(toolCallId: "t", title: "Run", kind: .execute, rawInput: ["command": "a\nb\nc\nd\ne"]),
        ]
        for call in calls {
            let choices = PermissionChoice.choices(for: request(call))
            #expect(choices == [.open, .option(reject)])
            #expect(choices.first?.id == "open")
        }
    }

    @Test func openIsTheOnlyChoiceWithoutAOneTimeRejectOrCompleteCommand() {
        let call = ACP.ToolCall(toolCallId: "run", title: "Bash", kind: .execute)
        let never = ACP.PermissionOption(optionId: "never", name: "Never", kind: .rejectAlways)
        #expect(PermissionChoice.choices(for: request(call, options: [allow, never])) == [.open])
        #expect(PermissionChoice.choices(for: request(call, options: [])) == [.open])
    }
}
