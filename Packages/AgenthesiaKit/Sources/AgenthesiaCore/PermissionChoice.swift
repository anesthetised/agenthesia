public import ACP

extension SessionController.PendingPermission {
    /// A shortcut must identify a single choice, including the ID sent back to the agent.
    fileprivate func uniqueOption(_ kind: ACP.PermissionOptionKind) -> ACP.PermissionOption? {
        let matches = options.filter { $0.kind == kind }
        guard matches.count == 1, let option = matches.first,
            options.count(where: { $0.optionId == option.optionId }) == 1
        else { return nil }
        return option
    }

    public var rejectOnce: ACP.PermissionOption? { uniqueOption(.rejectOnce) }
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
        let reject = request.rejectOnce
        let hasDiff = (call.content ?? []).contains { if case .diff = $0 { true } else { false } }
        if !hasDiff, request.uniqueOption(.allowOnce) != nil,
            reject != nil || !request.options.contains(where: { $0.kind == .rejectOnce }),
            let command = PermissionCommand.explicitCommand(of: call), !PermissionCommand.isCutOnBoard(command)
        {
            return request.options.filter { $0.kind == .allowOnce || $0.kind == .rejectOnce }.map(Self.option)
        }
        guard let reject else { return [.open] }
        return [.open, .option(reject)]
    }
}
