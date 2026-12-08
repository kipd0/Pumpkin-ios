import SwiftUI
import UIKit
import Darwin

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
    @Published private(set) var uptimeStart: TimeInterval?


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
        guard !working, pumpkin_ios_prepare() else { return }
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
        uptimeStart = nil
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
            if !stopRequested {
                let actual = pumpkin_ios_status()
                if actual == Int32(PumpkinStarting) || actual == Int32(PumpkinRunning) || actual == Int32(PumpkinStopping) {
                    if actual == Int32(PumpkinRunning) && uptimeStart == nil { uptimeStart = ProcessInfo.processInfo.systemUptime }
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
    @State private var showMonitor = false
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
                Button("Monitor") { showMonitor = true }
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
                ConsoleCommandField(text: $command, enabled: launcher.canSend, submit: send)
                    .frame(height: 36)
                Button("Send", action: send)
                    .disabled(command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .disabled(!launcher.canSend)
            if let notice = launcher.notice {
                Text(notice).font(.footnote)
            }
        }
        .padding()
        .sheet(isPresented: $showMonitor) { MonitorView(launcher: launcher) }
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

struct MonitorView: View {
    @ObservedObject var launcher: Launcher
    @Environment(\.dismiss) private var dismiss
    @State private var memory: Double?
    @State private var cpu: Double?
    @State private var tps: Double?
    @State private var mspt: Double?
    @State private var previous: PumpkinMonitorSample?
    @State private var previousTime: TimeInterval?
    @State private var previousCPU: Double?
    @State private var now = ProcessInfo.processInfo.systemUptime

    private func sample() {
        let time = ProcessInfo.processInfo.systemUptime
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        memory = result == KERN_SUCCESS ? Double(info.phys_footprint) / 1048576 : nil
        var usage = rusage()
        let valid = getrusage(RUSAGE_SELF, &usage) == 0
        let total = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6
            + Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6
        let current = pumpkin_ios_metrics()
        if let last = previousTime, time > last {
            let elapsed = time - last
            cpu = valid ? previousCPU.map { max(0, (total - $0) / elapsed * 100) } : nil
            if launcher.canSend, let old = previous, current.ticks >= old.ticks, current.nanos >= old.nanos {
                let ticks = current.ticks - old.ticks
                tps = Double(ticks) / elapsed
                mspt = ticks > 0 ? Double(current.nanos - old.nanos) / Double(ticks) / 1e6 : nil
            } else {
                tps = nil
                mspt = nil
            }
        }
        previous = launcher.canSend ? current : nil
        previousTime = time
        previousCPU = valid ? total : nil
        now = time
    }

    private func formatted(_ value: Double?, unit: String) -> String {
        guard let value else { return "—" }
        return String(format: "%.1f", value) + " " + unit
    }

    private var thermal: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "Normal"
        case .fair: return "Fair"
        case .serious: return "Serious"
        case .critical: return "Critical"
        @unknown default: return "Unknown"
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Server") {
                    LabeledContent("Status", value: launcher.statusText)
                    LabeledContent("TPS", value: formatted(tps, unit: "ticks/s"))
                    LabeledContent("MSPT", value: formatted(mspt, unit: "ms"))
                    LabeledContent("Uptime", value: launcher.uptimeStart.map {
                        Duration.seconds(max(0, now - $0)).formatted(.time(pattern: .hourMinuteSecond))
                    } ?? "—")
                }
                Section("Resources") {
                    LabeledContent("App RAM footprint", value: formatted(memory, unit: "MiB"))
                    LabeledContent("Device RAM", value: formatted(Double(ProcessInfo.processInfo.physicalMemory) / 1048576, unit: "MiB"))
                    LabeledContent("App CPU", value: formatted(cpu, unit: "%"))
                    LabeledContent("Thermal state", value: thermal)
                    Text("CPU is measured across all app threads; 100% equals one fully used core. Device RAM is not the app's memory limit.").font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Performance")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .task {
            while !Task.isCancelled {
                sample()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

private struct ConsoleCommandField: UIViewRepresentable {
    @Binding var text: String
    let enabled: Bool
    let submit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.placeholder = "Server command"
        field.borderStyle = .roundedRect
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.returnKeyType = .send
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.parent = self
        if field.text != text { field.text = text }
        field.isEnabled = enabled
        if !enabled && field.isFirstResponder { field.resignFirstResponder() }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: ConsoleCommandField
        init(_ parent: ConsoleCommandField) { self.parent = parent }

        @objc func changed(_ field: UITextField) {
            parent.text = field.text ?? ""
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            guard parent.enabled else { return false }
            parent.submit()
            // Returning false prevents UIKit from dismissing the keyboard.
            return false
        }
    }
}
