public import ACP

extension SessionController.PendingPermission {
    /// A background rejection must never change a remembered rule.
    public var rejectOnce: ACP.PermissionOption? { options.first { $0.kind == .rejectOnce } }
}

/// The board can grant a single operation only when it shows the whole command.
public enum PermissionChoice: Identifiable, Equatable, Sendable {
    case open
    case option(ACP.PermissionOption)

    public var id: String {
        switch self {
        case .open: "open"
        case .option(let option): "option:\(option.optionId)"
        }
    }

    public static func choices(for request: SessionController.PendingPermission) -> [PermissionChoice] {
        let call = request.toolCall
        let hasDiff = (call.content ?? []).contains { if case .diff = $0 { true } else { false } }
        if !hasDiff, let command = PermissionCommand.explicitCommand(of: call),
            !PermissionCommand.isCutOnBoard(command), request.options.contains(where: { $0.kind == .allowOnce })
        {
            return request.options.filter { $0.kind == .allowOnce || $0.kind == .rejectOnce }.map(Self.option)
        }
        guard let reject = request.rejectOnce else { return [.open] }
        return [.open, .option(reject)]
    }
}
