// AppFreezer: pause (SIGSTOP) and resume (SIGCONT) running apps,
// like `killall -STOP "App"` / `killall -CONT "App"`, but covering every
// process the app runs from inside its bundle (e.g. Chrome/Electron helpers).
import AppKit
import Combine
import Darwin
import SwiftUI

// MARK: - Process helpers

/// Reads the real process state from the kernel, so the UI stays correct
/// even if the app was stopped/continued from Terminal.
func isStopped(_ pid: pid_t) -> Bool {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return false }
    return Int32(info.kp_proc.p_stat) == SSTOP
}

/// Executable path of every process we can see.
func allProcessPaths() -> [(pid: pid_t, path: String)] {
    let estimate = proc_listallpids(nil, 0)
    guard estimate > 0 else { return [] }
    var pids = [pid_t](repeating: 0, count: Int(estimate) + 64)
    let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    guard count > 0 else { return [] }
    var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    var result: [(pid: pid_t, path: String)] = []
    for pid in pids.prefix(Int(count)) where pid > 1 {
        if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 {
            result.append((pid, String(cString: buffer)))
        }
    }
    return result
}

/// Memory of one process, in bytes.
struct MemoryUsage: Equatable {
    /// Physical footprint: what Activity Monitor's "Memory" column shows.
    /// Counts private resident pages plus the process's compressed and
    /// swapped pages, so it is the best single "how much does this cost" number.
    var footprint: UInt64 = 0
    /// Pages actually in RAM right now (RSS).
    var resident: UInt64 = 0

    static func + (a: MemoryUsage, b: MemoryUsage) -> MemoryUsage {
        MemoryUsage(footprint: a.footprint + b.footprint, resident: a.resident + b.resident)
    }
}

/// Reads memory use from the kernel; works for stopped processes too.
func memoryUsage(_ pid: pid_t) -> MemoryUsage? {
    var usage = rusage_info_v4()
    let rc = withUnsafeMutablePointer(to: &usage) {
        $0.withMemoryRebound(to: (rusage_info_t?).self, capacity: 1) {
            proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
        }
    }
    guard rc == 0 else { return nil }
    return MemoryUsage(footprint: usage.ri_phys_footprint, resident: usage.ri_resident_size)
}

func formatBytes(_ bytes: UInt64) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .memory
    return formatter.string(fromByteCount: Int64(bytes))
}

// MARK: - Appearance

enum Appearance: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var icon: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .light: "sun.max"
        case .dark: "moon"
        }
    }
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

enum SortOrder: String, CaseIterable, Identifiable {
    case name, memory
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var icon: String {
        switch self {
        case .name: "textformat.abc"
        case .memory: "memorychip"
        }
    }
}

// MARK: - Model

struct AppRow: Identifiable {
    let id: pid_t            // main process
    let name: String
    let icon: NSImage?
    let menuIcon: NSImage?
    let bundlePath: String?  // resolved .app path; nil for apps without a bundle
    let pids: [pid_t]        // main process + helpers inside the bundle
    let paused: Bool
    let memory: MemoryUsage? // main process + helpers; nil until first sample
}

final class Model: ObservableObject {
    static let shared = Model()

    @Published var apps: [AppRow] = []
    @Published var error: String?
    @Published var search = ""
    @Published var hovered: pid_t?
    @Published var appearance = Appearance(rawValue: UserDefaults.standard.string(forKey: "appearance") ?? "") ?? .system {
        didSet {
            UserDefaults.standard.set(appearance.rawValue, forKey: "appearance")
            applyAppearance()
        }
    }
    @Published var sortOrder = SortOrder(rawValue: UserDefaults.standard.string(forKey: "sortOrder") ?? "") ?? .name {
        didSet {
            UserDefaults.standard.set(sortOrder.rawValue, forKey: "sortOrder")
            apps = sorted(apps)
        }
    }
    /// PIDs this app paused; resumed automatically when AppFreezer quits.
    private var pausedByUs = Set<pid_t>()
    private var timer: Timer?
    /// Memory is sampled every `memoryInterval` seconds (and when AppFreezer
    /// becomes active), not on every 2 s refresh: it is a syscall per process.
    private let memoryInterval: TimeInterval = 10
    private var memoryByPid: [pid_t: MemoryUsage] = [:]
    private var lastMemorySample = Date.distantPast
    private var observers: [NSObjectProtocol] = []

    var pausedCount: Int { apps.filter(\.paused).count }
    var totalMemory: MemoryUsage { apps.compactMap(\.memory).reduce(MemoryUsage(), +) }

    init() {
        refresh()
        // .common mode keeps it ticking while the menu bar menu is open.
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        // Fresh numbers whenever the user comes back to the window.
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.refresh(sampleMemory: true) })
    }

    func applyAppearance() {
        NSApp.appearance = appearance.nsAppearance
    }

    func refresh(sampleMemory: Bool = false) {
        let me = ProcessInfo.processInfo.processIdentifier
        let processes = allProcessPaths()
        let sampleMemory = sampleMemory || Date().timeIntervalSince(lastMemorySample) >= memoryInterval
        if sampleMemory { lastMemorySample = Date() }
        var memoryByPid = sampleMemory ? [:] : self.memoryByPid
        let rows = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != me }
            .map { app -> AppRow in
                let pid = app.processIdentifier
                let bundle = app.bundleURL?.resolvingSymlinksInPath().path
                let pids = [pid] + helperPids(of: bundle, main: pid, in: processes)
                let menuIcon = app.icon?.copy() as? NSImage
                menuIcon?.size = NSSize(width: 16, height: 16)
                var memory: MemoryUsage?
                for pid in pids {
                    if sampleMemory { memoryByPid[pid] = memoryUsage(pid) }
                    if let usage = memoryByPid[pid] { memory = (memory ?? MemoryUsage()) + usage }
                }
                return AppRow(id: pid,
                              name: app.localizedName ?? "pid \(pid)",
                              icon: app.icon,
                              menuIcon: menuIcon,
                              bundlePath: bundle,
                              pids: pids,
                              paused: isStopped(pid),
                              memory: memory)
            }
        apps = sorted(rows)
        self.memoryByPid = memoryByPid
        let alive = Set(apps.flatMap(\.pids))
        pausedByUs.formIntersection(alive)
    }

    /// Every process running from inside the app bundle, except the main one.
    private func helperPids(of bundle: String?, main: pid_t, in processes: [(pid: pid_t, path: String)]) -> [pid_t] {
        guard let bundle else { return [] }
        let me = ProcessInfo.processInfo.processIdentifier
        let prefix = bundle + "/"
        return processes.filter { $0.pid != main && $0.pid != me && $0.path.hasPrefix(prefix) }.map(\.pid)
    }

    private func sorted(_ rows: [AppRow]) -> [AppRow] {
        rows.sorted {
            if sortOrder == .memory, $0.memory?.footprint != $1.memory?.footprint {
                return ($0.memory?.footprint ?? 0) > ($1.memory?.footprint ?? 0)
            }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    func setHover(_ id: pid_t, _ inside: Bool) {
        if inside { hovered = id } else if hovered == id { hovered = nil }
    }

    func toggle(_ app: AppRow) {
        // Decide from the kernel's state right now, not the last 2 s snapshot:
        // the app may have been stopped or continued from Terminal in between.
        isStopped(app.id) ? resume(app) : pause(app)
        refresh()
    }

    func resumeAll() {
        for app in apps where app.paused { resume(app) }
        refresh()
    }

    /// Called on quit: never leave an app frozen after AppFreezer exits.
    func resumeOurs() {
        for pid in pausedByUs { kill(pid, SIGCONT) }
        pausedByUs.removeAll()
    }

    private func pause(_ app: AppRow) {
        // Helpers first, then the main process.
        var failure: Int32?
        for pid in app.pids.reversed() {
            if kill(pid, SIGSTOP) == 0 { pausedByUs.insert(pid) } else { failure = failure ?? errno }
        }
        report(app, failure, stillWrong: !isStopped(app.id))
    }

    private func resume(_ app: AppRow, attempt: Int = 1) {
        // Re-scan instead of trusting the snapshot: helpers spawned (or respawned)
        // since the last refresh are stopped too, and one left behind keeps the
        // app hung even though its main process got SIGCONT.
        let pids = app.pids + helperPids(of: app.bundlePath, main: app.id, in: allProcessPaths())
            .filter { !app.pids.contains($0) }
        // Main process first, so the app is never waiting on a frozen parent.
        var failure: Int32?
        for pid in pids {
            if kill(pid, SIGCONT) == 0 { pausedByUs.remove(pid) } else { failure = failure ?? errno }
        }
        // The kernel flips p_stat asynchronously; check a moment later and
        // send SIGCONT again if the app is still stopped. A long-frozen app
        // sometimes needs a second nudge.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            let stuck = isStopped(app.id)
            if stuck, attempt < 3 {
                resume(app, attempt: attempt + 1)
            } else {
                report(app, failure, stillWrong: stuck)
                refresh()
            }
        }
    }

    private func report(_ app: AppRow, _ failure: Int32?, stillWrong: Bool) {
        if let failure {
            error = "\(app.name): \(String(cString: strerror(failure)))"
        } else if stillWrong {
            error = "\(app.name): still \(isStopped(app.id) ? "frozen" : "running"), try again"
        } else {
            error = nil
        }
    }
}

// MARK: - Main window

struct ContentView: View {
    @ObservedObject var model = Model.shared
    private var search: String { model.search }

    private var filtered: [AppRow] {
        search.isEmpty ? model.apps
            : model.apps.filter { $0.name.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if filtered.isEmpty {
                ContentUnavailableView.search(text: search)
            } else {
                CardsView(apps: filtered)
            }
            if let error = model.error {
                Divider()
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
            }
        }
        .background(.background)
        .frame(minWidth: 560, minHeight: 480)
    }

    private var header: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "snowflake")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(
                        LinearGradient(colors: [.cyan, .blue], startPoint: .top, endPoint: .bottom),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("AppFreezer").font(.title3.bold())
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(model.pausedCount == 0 ? Color.secondary : Color.cyan)
                }
                Spacer()
                Menu {
                    Picker("Sort by", selection: $model.sortOrder) {
                        ForEach(SortOrder.allCases) { Label($0.title, systemImage: $0.icon).tag($0) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Sort by: \(model.sortOrder.title)")
                Menu {
                    Picker("Appearance", selection: $model.appearance) {
                        ForEach(Appearance.allCases) { Label($0.title, systemImage: $0.icon).tag($0) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Image(systemName: model.appearance.icon)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Appearance: \(model.appearance.title)")
                Button {
                    model.resumeAll()
                } label: {
                    Label("Resume All", systemImage: "play.fill")
                }
                .controlSize(.large)
                .disabled(model.pausedCount == 0)
            }
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search apps", text: $model.search)
                    .textFieldStyle(.plain)
                    .onExitCommand { model.search = "" }
                if !search.isEmpty {
                    Button { model.search = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .padding(16)
    }

    private var subtitle: String {
        let apps = model.pausedCount == 0
            ? "\(model.apps.count) apps running"
            : "\(model.pausedCount) of \(model.apps.count) apps frozen"
        let total = model.totalMemory.footprint
        return total == 0 ? apps : "\(apps) · \(formatBytes(total))"
    }
}

// MARK: - Shared pieces

func processCount(_ app: AppRow) -> String {
    app.pids.count == 1 ? "1 process" : "\(app.pids.count) processes"
}

/// Card subtitle: "Frozen · 4 processes · 1.2 GB".
func cardDetail(_ app: AppRow) -> String {
    var parts = [processCount(app)]
    if app.paused { parts.insert("Frozen", at: 0) }
    if let memory = app.memory { parts.append(formatBytes(memory.footprint)) }
    return parts.joined(separator: " · ")
}

/// Tooltip: what a click does, plus where the memory number comes from.
func cardHelp(_ app: AppRow) -> String {
    var lines = [app.paused ? "Click to resume \(app.name)" : "Click to freeze \(app.name)"]
    if let memory = app.memory {
        lines.append("Memory \(formatBytes(memory.footprint)) across \(processCount(app))"
                     + " (footprint, as in Activity Monitor: includes compressed and swapped pages)")
        lines.append("In RAM now: \(formatBytes(memory.resident))")
    }
    return lines.joined(separator: "\n")
}

struct AppIconView: View {
    let app: AppRow
    let size: CGFloat

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if let icon = app.icon {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: size, height: size)
                    .saturation(app.paused ? 0 : 1)
                    .opacity(app.paused ? 0.55 : 1)
            }
            if app.paused {
                Image(systemName: "snowflake.circle.fill")
                    .font(.system(size: size * 0.45))
                    .foregroundStyle(.white, .cyan)
                    .offset(x: 3, y: 3)
            }
        }
    }
}

// MARK: - App grid: two columns of cards; clicking a card toggles it

struct CardsView: View {
    let apps: [AppRow]
    @ObservedObject var model = Model.shared

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                      spacing: 8) {
                ForEach(apps) { AppCard(app: $0, hovered: model.hovered == $0.id) }
            }
            .padding(12)
        }
    }
}

struct AppCard: View {
    let app: AppRow
    let hovered: Bool

    var body: some View {
        Button {
            Model.shared.toggle(app)
        } label: {
            HStack(spacing: 10) {
                AppIconView(app: app, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(app.name).font(.callout.weight(.medium)).lineLimit(1)
                    Text(cardDetail(app))
                        .font(.caption)
                        .foregroundStyle(app.paused ? Color.cyan : Color.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                glyph.font(.system(size: 20)).frame(width: 24)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(fill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(stroke, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { Model.shared.setHover(app.id, $0) }
        .help(cardHelp(app))
        .animation(.easeOut(duration: 0.12), value: hovered)
    }

    @ViewBuilder private var glyph: some View {
        if hovered {
            Image(systemName: app.paused ? "play.circle.fill" : "pause.circle.fill")
                .foregroundStyle(.white, app.paused ? Color.green : Color.accentColor)
        } else if app.paused {
            Image(systemName: "snowflake").foregroundStyle(.cyan)
        } else {
            Color.clear
        }
    }

    private var fill: Color {
        app.paused ? .cyan.opacity(hovered ? 0.22 : 0.13) : .primary.opacity(hovered ? 0.09 : 0.04)
    }

    private var stroke: Color {
        if app.paused { return .cyan.opacity(0.5) }
        return hovered ? Color.accentColor.opacity(0.6) : .primary.opacity(0.06)
    }
}

// MARK: - Menu bar

struct MenuBarContent: View {
    @ObservedObject var model = Model.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(model.pausedCount == 0 ? "No apps frozen" : "\(model.pausedCount) frozen · click to toggle")
        ForEach(model.apps) { app in
            Toggle(isOn: Binding(get: { app.paused }, set: { _ in model.toggle(app) })) {
                if let icon = app.menuIcon {
                    Label { Text(app.name) } icon: { Image(nsImage: icon) }
                } else {
                    Text(app.name)
                }
            }
        }
        Divider()
        Button("Resume All") { model.resumeAll() }
            .disabled(model.pausedCount == 0)
        Button("Open AppFreezer…") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Divider()
        Button("Quit AppFreezer") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) { Model.shared.applyAppearance() }
    // Keep running in the menu bar after the window is closed.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) { Model.shared.resumeOurs() }
}

@main
struct AppFreezerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @ObservedObject private var model = Model.shared

    var body: some Scene {
        Window("AppFreezer", id: "main") { ContentView() }
            .defaultSize(width: 620, height: 620)
            .windowResizability(.contentMinSize)
        MenuBarExtra {
            MenuBarContent()
        } label: {
            Image(systemName: model.pausedCount == 0 ? "snowflake" : "snowflake.circle.fill")
        }
    }
}
