#if os(macOS)
import Foundation

/// Holds a play until Private Internet Access reports Connected, so the
/// torrent engine never starts a swarm outside the tunnel.
///
/// Off unless `anicat_require_vpn` is set, and a no-op when `piactl` is not
/// installed: most users have no PIA, and a gate that blocked them would be
/// a play button that never works. `piactl connect` needs the PIA daemon
/// awake; `piactl background enable` keeps it awake when the PIA window is
/// closed.
enum VPNGate {
    static let defaultsKey = "anicat_require_vpn"
    private static let piactl = URL(fileURLWithPath: "/usr/local/bin/piactl")

    struct NotConnected: LocalizedError {
        var errorDescription: String? { "The VPN did not connect, so nothing was started." }
    }

    /// True only when this gate brought the tunnel up. A VPN the owner had
    /// already connected is theirs, and stopping an episode must not drop it.
    @MainActor private static var connectedByUs = false
    /// The disconnect in flight, through to `Disconnected`. A play right
    /// after a stop reads `Connected` while it is still running, then loses
    /// the tunnel under the swarm it just started; it waits for this first.
    @MainActor private static var release: Task<Void, Never>?

    private static var isActive: Bool {
        UserDefaults.standard.bool(forKey: defaultsKey)
            && FileManager.default.isExecutableFile(atPath: piactl.path)
    }

    /// Whether torrent traffic may run at a `piactl` state. An unreadable
    /// state counts as outside the tunnel.
    static func isSafe(required: Bool, state: String?) -> Bool {
        !required || state == "Connected"
    }

    /// Asks without connecting: work nobody pressed for is skipped, it never
    /// raises the tunnel.
    @MainActor
    static func isSafeNow() async -> Bool {
        guard isActive else { return true }
        await release?.value
        return isSafe(required: true, state: await run(["get", "connectionstate"]))
    }

    @MainActor
    static func ensureConnected() async throws {
        guard isActive else { return }
        await release?.value
        release = nil
        if await run(["get", "connectionstate"]) == "Connected" { return }
        AppLog.write("[vpn] not connected, asking PIA to connect")
        // Ours from here, not from the moment the poll sees Connected: PIA
        // can take longer than the wait below, finish connecting after the
        // throw, and a retry then finds it Connected and returns early. With
        // the flag set only on the poll, that tunnel was never released.
        connectedByUs = true
        _ = await run(["connect"])
        // 20 s: PIA measured 3-6 s to Connected on openvpn; past that the
        // region is unreachable and waiting longer only hides it.
        for _ in 0..<40 {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 500_000_000)
            if await run(["get", "connectionstate"]) == "Connected" { return }
        }
        AppLog.write("[vpn] gave up waiting for Connected")
        throw NotConnected()
    }

    @MainActor static var willRelease: Bool { connectedByUs && isActive }

    /// Drops the tunnel if `ensureConnected` raised it. The caller decides
    /// when nothing is playing or downloading.
    @MainActor
    static func releaseIfOurs() {
        guard connectedByUs, isActive else {
            AppLog.write("[vpn] release skipped: connectedByUs=\(connectedByUs) active=\(isActive)")
            return
        }
        connectedByUs = false
        AppLog.write("[vpn] nothing running, disconnecting PIA")
        release = Task {
            _ = await run(["disconnect"])
            // `piactl disconnect` returns while PIA still reads Disconnecting,
            // and a `connect` sent in that window is dropped: measured, a play
            // right after a stop sat 20 s on Disconnected and failed.
            for _ in 0..<20 {
                if await run(["get", "connectionstate"]) == "Disconnected" { return }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    /// stdout of `piactl`, trimmed; nil when it could not run.
    private static func run(_ arguments: [String]) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                let out = Pipe()
                process.executableURL = piactl
                process.arguments = arguments
                process.standardOutput = out
                process.standardError = FileHandle.nullDevice
                do { try process.run() } catch { return continuation.resume(returning: nil) }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                continuation.resume(returning: String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
    }
}
#endif
