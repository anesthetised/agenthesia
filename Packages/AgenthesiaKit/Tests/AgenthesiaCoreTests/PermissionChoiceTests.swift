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
            toolCall: call
        )
    }

    @Test func ambiguousOneTimeChoicesRequireOpeningTheSession() {
        let command = ACP.ToolCall(toolCallId: "run", title: "Bash", kind: .execute, rawInput: ["command": "echo"])
        let anotherAllow = ACP.PermissionOption(optionId: "alt", name: "Allow elsewhere", kind: .allowOnce)
        let anotherReject = ACP.PermissionOption(optionId: "no", name: "Reject and explain", kind: .rejectOnce)
        let grants = request(command, options: [allow, anotherAllow, reject])
        #expect(PermissionChoice.choices(for: grants) == [.open, .option(reject)])
        let denials = request(command, options: [allow, reject, anotherReject])
        #expect(denials.rejectOnce == nil)
        #expect(PermissionChoice.choices(for: denials) == [.open])
        let reusedID = ACP.PermissionOption(optionId: reject.optionId, name: "Always", kind: .allowAlways)
        #expect(PermissionChoice.choices(for: request(command, options: [allow, reject, reusedID])) == [.open])
        #expect(PermissionChoice.choices(for: request(command, options: [allow])) == [.option(allow)])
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
