import SwiftUI
import UIKit

@main
@MainActor
struct PumpkinApp: App {
    @StateObject private var launcher = Launcher()

    var body: some Scene {
        WindowGroup { LauncherView(launcher: launcher) }
    }
}

@MainActor
final class Launcher: ObservableObject {
    @Published private(set) var status = Int32(PumpkinStopped)
    @Published private(set) var console = ""
    @Published var notice: String?
    @Published var sharedLog: SharedLog?

    private let documents = URL.documentsDirectory
    private let worker = DispatchQueue(label: "Pumpkin.Server", qos: .userInitiated)
    private var working = false
    private var stopRequested = false
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid

    private var logURL: URL {
        documents.appending(path: "logs/latest.log")
    }

    var canStart: Bool { !working }
    var canStop: Bool { status == Int32(PumpkinStarting) || status == Int32(PumpkinRunning) }
    var canSend: Bool { status == Int32(PumpkinRunning) }
    var statusText: String {
        switch status {
        case Int32(PumpkinStarting): "Starting"
        case Int32(PumpkinRunning): "Running"
        case Int32(PumpkinStopping): "Saving and stopping"
        case Int32(PumpkinFailed): "Failed"
        default: "Stopped"
        }
    }

    func start() {
        guard !working else { return }
        working = true
        stopRequested = false
        notice = nil
        status = Int32(PumpkinStarting)
        UIApplication.shared.isIdleTimerDisabled = true
        let path = documents.path
        worker.async {
            let result = path.withCString { pumpkin_ios_run($0) }
            DispatchQueue.main.async { self.finished(result) }
        }
    }

    func stop(_ reason: String) {
        guard working, !stopRequested else { return }
        stopRequested = true
        status = Int32(PumpkinStopping)
        if pumpkin_ios_stop() {
            reason.withCString { pumpkin_ios_log($0) }
        }
    }

    func enteredBackground() {
        guard working, backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Save Pumpkin world") {
            Task { @MainActor in
                "Background save time expired".withCString { pumpkin_ios_log($0) }
                self.endBackgroundTask()
            }
        }
        stop("App entered background. Requested graceful save.")
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private func finished(_ result: Int32) {
        working = false
        stopRequested = false
        UIApplication.shared.isIdleTimerDisabled = false
        endBackgroundTask()
        status = Int32(result == 0 ? PumpkinStopped : PumpkinFailed)
        if result != 0 {
            notice = "Pumpkin stopped with an error. Check the console or export the log."
        }
        refresh()
    }

    func send(_ command: String) -> Bool {
        guard canSend else { return false }
        let accepted = command.withCString { pumpkin_ios_command($0) }
        notice = accepted ? nil : "The server could not accept the command."
        return accepted
    }

    func refresh() {
        if working {
            if stopRequested {
                _ = pumpkin_ios_stop()
            } else {
                let actual = pumpkin_ios_status()
                if actual == Int32(PumpkinStarting) || actual == Int32(PumpkinRunning) || actual == Int32(PumpkinStopping) {
                    status = actual
                }
            }
        }

        guard let file = try? FileHandle(forReadingFrom: logURL) else { return }
        defer { try? file.close() }
        do {
            let size = try file.seekToEnd()
            let limit: UInt64 = 48 * 1024
            try file.seek(toOffset: size > limit ? size - limit : 0)
            let data = try file.read(upToCount: Int(limit)) ?? Data()
            let text = String(decoding: data, as: UTF8.self)
            if console != text { console = text }
        } catch {
            notice = "Could not read latest.log: \(error.localizedDescription)"
        }
    }

    func exportLogs() {
        do {
            let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let snapshot = directory.appending(path: "latest.log")
            do {
                try FileManager.default.copyItem(at: logURL, to: snapshot)
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
            sharedLog = SharedLog(url: snapshot)
        } catch {
            notice = "Could not export latest.log: \(error.localizedDescription)"
        }
    }
}

struct SharedLog: Identifiable {
    let url: URL
    var id: URL { url }
}

struct SystemShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct LauncherView: View {
    @ObservedObject var launcher: Launcher
    @State private var command = ""
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Pumpkin").font(.title.bold())
            Text(launcher.statusText).font(.headline)
            HStack {
                Button("Start Server", action: launcher.start)
                    .disabled(!launcher.canStart)
                Button("Stop Server") { launcher.stop("Stop Server requested") }
                    .disabled(!launcher.canStop)
                Button("Export Logs", action: launcher.exportLogs)
            }
            .buttonStyle(.bordered)

            ScrollViewReader { proxy in
                ScrollView {
                    Text(verbatim: launcher.console)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(8)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                .onChange(of: launcher.console) { proxy.scrollTo("end", anchor: .bottom) }
            }
            HStack {
                TextField("Server command", text: $command)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.send)
                    .onSubmit(send)
                Button("Send", action: send)
                    .disabled(command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .disabled(!launcher.canSend)
            if let notice = launcher.notice {
                Text(notice).font(.footnote)
            }
        }
        .padding()
        .sheet(item: $launcher.sharedLog) { SystemShareSheet(url: $0.url) }
        .onChange(of: scenePhase) {
            if scenePhase == .background { launcher.enteredBackground() }
        }
        .task {
            while !Task.isCancelled {
                launcher.refresh()
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
    }

    private func send() {
        if launcher.send(command) { command = "" }
    }
}
