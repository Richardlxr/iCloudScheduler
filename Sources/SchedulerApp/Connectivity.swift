import Foundation
import Network

/// Listen for an available path only after URLSession reports an offline device.
/// The monitor does not make an HTTP probe. A cancellation or timeout tears it down.
enum Connectivity {
    static func waitForPath(seconds: TimeInterval = 90) async -> Bool {
        let monitor = NWPathMonitor()
        let changes = AsyncStream<Void> { stream in
            monitor.pathUpdateHandler = { path in
                if path.status == .satisfied {
                    stream.yield(())
                    stream.finish()
                }
            }
            monitor.start(queue: DispatchQueue(label: "dev.icloudscheduler.connectivity"))
        }
        defer { monitor.cancel() }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await _ in changes { return !Task.isCancelled }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }
}
