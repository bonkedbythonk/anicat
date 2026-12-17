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
        var errorDescription: String? { "The VPN did not connect, so playback was not started." }
    }

    static func ensureConnected() async throws {
        guard UserDefaults.standard.bool(forKey: defaultsKey),
              FileManager.default.isExecutableFile(atPath: piactl.path) else { return }
        if await run(["get", "connectionstate"]) == "Connected" { return }
        AppLog.write("[vpn] not connected, asking PIA to connect")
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
