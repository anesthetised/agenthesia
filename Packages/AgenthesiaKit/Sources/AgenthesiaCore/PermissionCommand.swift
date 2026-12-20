public import ACP
import Foundation
import JSONRPC

/// The command a permission request for a shell call asks to run, so that the surfaces which answer it can show it
/// whole instead of the agent's title, which for some agents is only the tool's name.
public enum PermissionCommand {
    /// Lines the board card shows of a command, and the characters it estimates a line holds. A card cannot tell the
    /// core how it wraps, so a command is cut when it has more lines than this or is longer than they hold.
    public static let boardLines = 4
    static let boardLineWidth = 50

    /// Only a structured command identifies what would run. Text and titles may just name the tool.
    public static func explicitCommand(of call: ACP.ToolCall) -> String? {
        guard call.kind == .execute, let input = call.rawInput, let value = input["command"] else { return nil }
        // Separate argument fields have no standard shell semantics. Never authorize the executable alone.
        guard argumentKeys.allSatisfy({ input[$0] == nil }), let command = words(value) else { return nil }
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static let argumentKeys = ["args", "arguments", "argv"]

    /// Some agents send only text or a title, or send the structured command in a later update.
    public static func of(_ call: ACP.ToolCall) -> String? {
        guard call.kind == .execute else { return nil }
        if let command = explicitCommand(of: call) { return command }
        if let input = call.rawInput?.objectValue, let preview = preview(input) { return preview }
        let candidates: [String?] = [
            (call.content ?? []).compactMap { content -> String? in
                if case .content(let block) = content, case .text(let text) = block.content { text.text } else { nil }
            }.first,
            call.title,
        ]
        return candidates.lazy.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first {
            !$0.isEmpty
        }
    }

    /// Keep a single list of argument strings readable. For ambiguous input show the fields as supplied,
    /// without splitting strings, dropping malformed values or choosing between competing lists.
    private static func preview(_ input: [String: JSONValue]) -> String? {
        let lists = argumentKeys.compactMap { input[$0] }
        // A standalone string was already handled by explicitCommand, including the blank case.
        if lists.isEmpty, input["command"]?.stringValue != nil { return nil }
        if lists.count == 1, let values = lists.first?.arrayValue, let executable = input["command"]?.stringValue,
            !executable.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            let arguments = values.compactMap(\.stringValue)
            if arguments.count == values.count {
                return ([executable] + arguments).map(quoted).joined(separator: " ")
            }
        }
        let fields = input.filter { $0.key == "command" || argumentKeys.contains($0.key) }
        guard !fields.isEmpty else { return nil }
        let encoder = JSONEncoder.rpc
        encoder.outputFormatting.insert(.sortedKeys)
        guard let data = try? encoder.encode(fields) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// The first line of `command`, for a surface that has room for one: VoiceOver's announcement.
    public static func firstLine(_ command: String) -> String {
        command.split(whereSeparator: \.isNewline).first.map(String.init) ?? command
    }

    /// Whether the board card, which shows ``boardLines`` lines, would cut `command`.
    public static func isCutOnBoard(_ command: String) -> Bool {
        let lines = command.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.reduce(0) { $0 + max(1, ($1.count + boardLineWidth - 1) / boardLineWidth) } > boardLines
    }

    private static func words(_ value: JSONValue) -> String? {
        switch value {
        case .string(let string): return string
        case .array(let items):
            let arguments = items.compactMap(\.stringValue)
            guard arguments.count == items.count, let executable = arguments.first,
                !executable.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            // Extra arguments after the script set $0, $1, … inside the shell. Keep the whole invocation then.
            if arguments.count == 3,
                ["bash", "sh", "zsh", "/bin/bash", "/bin/sh", "/bin/zsh"].contains(executable),
                ["-c", "-lc"].contains(arguments[1])
            {
                return arguments[2]
            }
            return arguments.map(quoted).joined(separator: " ")
        default: return nil
        }
    }

    /// `argument` as one shell word: as it is when it needs no quoting, else in single quotes.
    private static func quoted(_ argument: String) -> String {
        let plain = argument.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_@%+=:,./-".contains($0)) }
        if !argument.isEmpty, plain { return argument }
        return "'" + argument.replacing("'", with: "'\\''") + "'"
    }
}
