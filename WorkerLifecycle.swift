import Foundation
import Darwin

enum WorkerLifecycle {
    static func stop(_ process: Process) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        // Only signal a group when this owned process is its leader.
        if getpgid(pid) == pid { kill(-pid, SIGKILL) } else { kill(pid, SIGKILL) }
    }
}
