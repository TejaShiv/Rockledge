import SwiftUI
import AppKit

// MARK: - Running things

enum Shell {
    /// Blocking, for the quick state probes.
    static func capture(_ command: String) -> String {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/bash")
        task.arguments = ["-c", command]
        let out = Pipe()
        task.standardOutput = out
        task.standardError = Pipe()
        guard (try? task.run()) != nil else { return "" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// Fire and forget, for the slow ones.
    static func detach(_ command: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/bash")
        task.arguments = ["-c", command]
        try? task.run()
    }
}

// MARK: - What we control

struct Service: Identifiable, Hashable {
    let id: String
    let name: String
    let blurb: String
    let pattern: String
    let startCommand: String
    let stopCommand: String
    /// Starting takes long enough that the panel should say so.
    let slowStart: Bool
    /// A command that proves the service is actually serving, where there
    /// is one. Preferred over the process match: pgrep -f compares whole
    /// command lines, so anything that merely names the file counts as a
    /// hit, and a `grep -l ... driftd.py ...` over the repo really did
    /// make drift read as alive while nothing was listening.
    var probe: String? = nil
}

let services: [Service] = [
    Service(
        id: "tejaflix",
        name: "TejaFlix",
        blurb: "media server",
        // The bracket keeps the pattern from matching the `bash -c` that
        // carries it: pgrep skips itself, never the shell that launched it.
        pattern: "Applications/TejaFlix/TejaFli[x]",
        startCommand: "'/Users/tejas/Applications/TejaFlix/TejaFlix' > /dev/null 2>&1 &",
        stopCommand: "pkill -f 'Applications/TejaFlix/TejaFlix'; exit 0",
        slowStart: false
    ),
    Service(
        id: "drift",
        name: "drift",
        blurb: "phone location",
        // Requires the interpreter, so a command that only mentions the
        // file is not mistaken for the daemon running it.
        pattern: "[Pp]ython[0-9.]* -u [^ ]*tools/drift/drif[t]d[.]py",
        startCommand: "/Users/tejas/Projects/Personal/tally/tools/drift/drift start > /dev/null 2>&1 &",
        stopCommand: "/Users/tejas/Projects/Personal/tally/tools/drift/drift stop > /dev/null 2>&1",
        slowStart: true,
        probe: "/usr/bin/curl -s --max-time 3 http://127.0.0.1:8765/status"
    ),
]

// MARK: - State

@MainActor
final class Panel: ObservableObject {
    @Published var running: [String: Bool] = [:]
    @Published var detail: [String: String] = [:]
    @Published var pending: Set<String> = []

    private var timer: Timer?

    func begin() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh() {
        Task.detached(priority: .utility) {
            var live: [String: Bool] = [:]
            var notes: [String: String] = [:]

            for service in services {
                let up: Bool
                if let probe = service.probe {
                    // Serving beats existing: a process that is up but not
                    // answering is not a service anyone can use.
                    up = !Shell.capture(probe).isEmpty
                } else {
                    up = Shell.capture(
                        "/usr/bin/pgrep -f \(shellQuote(service.pattern)) > /dev/null 2>&1 && echo y || echo n"
                    ) == "y"
                }
                live[service.id] = up
                if service.id == "drift" {
                    notes[service.id] = up ? driftDetail() : ""
                }
            }

            let finalLive = live
            let finalNotes = notes
            await MainActor.run {
                self.running = finalLive
                self.detail = finalNotes
                // A pending action is over once reality agrees with it.
                for service in services where self.pending.contains(service.id) {
                    if let up = finalLive[service.id], up != (self.wanted[service.id] == false) {
                        if up == self.wanted[service.id] { self.pending.remove(service.id) }
                    }
                }
            }
        }
    }

    private var wanted: [String: Bool] = [:]

    func toggle(_ service: Service) {
        let isUp = running[service.id] ?? false
        wanted[service.id] = !isUp
        pending.insert(service.id)
        if isUp {
            Shell.detach(service.stopCommand)
        } else {
            Shell.detach(service.startCommand)
        }
        // Stop is quick; start may take a while. Either way, never hang.
        DispatchQueue.main.asyncAfter(deadline: .now() + (service.slowStart && !isUp ? 75 : 8)) {
            self.pending.remove(service.id)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.refresh() }
    }
}

private func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

/// The coordinate drift is holding, if any.
private func driftDetail() -> String {
    let body = Shell.capture("/usr/bin/curl -s --max-time 3 http://127.0.0.1:8765/status")
    guard let data = body.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return "no answer on 8765" }

    let tunnel = (object["tunnel"] as? [String: Any])?["alive"] as? Bool ?? false
    guard tunnel else { return "tunnel down" }
    if let where_ = object["coord"] as? [String: Any],
       let lat = where_["lat"] as? Double, let lon = where_["lon"] as? Double {
        return String(format: "holding %.4f, %.4f", lat, lon)
    }
    return "real location"
}

// MARK: - UI

struct Row: View {
    let service: Service
    @ObservedObject var panel: Panel

    private var isUp: Bool { panel.running[service.id] ?? false }
    private var busy: Bool { panel.pending.contains(service.id) }

    var body: some View {
        HStack(spacing: 14) {
            Circle()
                .fill(isUp ? Color.green : Color.secondary.opacity(0.35))
                .frame(width: 9, height: 9)
                .overlay(
                    Circle()
                        .stroke(Color.green.opacity(isUp ? 0.25 : 0), lineWidth: 5)
                        .scaleEffect(1.6)
                )
                .animation(.easeOut(duration: 0.2), value: isUp)

            VStack(alignment: .leading, spacing: 2) {
                Text(service.name)
                    .font(.system(size: 14, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 12)

            Button(action: { panel.toggle(service) }) {
                Text(busy ? (isUp ? "Stopping" : "Starting") : (isUp ? "Stop" : "Start"))
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 62)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .tint(isUp ? .secondary : .accentColor)
            .disabled(busy)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
    }

    private var subtitle: String {
        if busy && service.slowStart && !isUp { return "bringing the tunnel up…" }
        if let note = panel.detail[service.id], !note.isEmpty { return note }
        return isUp ? "running" : service.blurb
    }
}

struct PanelView: View {
    @StateObject private var panel = Panel()

    var body: some View {
        VStack(spacing: 10) {
            ForEach(services) { service in
                Row(service: service, panel: panel)
            }
        }
        .padding(16)
        .frame(width: 340)
        .background(.ultraThinMaterial)
        .onAppear { panel.begin() }
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
}

@main
struct ControlPanelApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        Window("TejaFlix", id: "panel") {
            PanelView()
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
    }
}
