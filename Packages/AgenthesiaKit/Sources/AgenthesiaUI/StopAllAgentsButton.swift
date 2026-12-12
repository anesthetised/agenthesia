import AgenthesiaCore
import SwiftUI

struct StopAllAgentsButton: View {
    let sessions: SessionManager

    var body: some View {
        Button("Stop All Agents") { Task.immediate { await sessions.stopAllAgents() } }
            .disabled(!sessions.canStopAllAgents)
    }
}
