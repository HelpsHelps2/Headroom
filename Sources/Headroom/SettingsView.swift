import SwiftUI
import HeadroomCore

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 0) {
            TopBar {
                IconButton(symbol: "chevron.left", help: "Back") { withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { model.screen = .main } }
                    .keyboardShortcut(.cancelAction)
            } title: {
                Text("Settings").font(.sans(13, .semibold)).foregroundStyle(theme.ink)
            } trailing: { Color.clear.frame(width: 24) }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    SectionLabel(text: "Watched folders")
                    Card {
                        VStack(spacing: 0) {
                            ForEach(model.preferences.roots) { root in
                                HStack(spacing: 8) {
                                    Image(systemName: "folder").font(.sans(11)).foregroundStyle(theme.muted)
                                    Text(Format.home(root.path)).font(.mono(11.5)).lineLimit(1).truncationMode(.middle)
                                    Spacer(minLength: 6)
                                    if model.preferences.scheduled {
                                        Text("auto").font(.mono(10)).foregroundStyle(theme.dim)
                                        Switch(isOn: root.automatic, label: "Automatic cleanup in \(root.path)") { model.toggleAutomatic(root) }
                                    }
                                    IconButton(symbol: "xmark", help: "Stop watching") { model.removeRoot(root) }.disabled(model.demo)
                                }
                                .frame(height: 30)
                                .hairline(.bottom)
                            }
                            Button { model.addFolder() } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "plus").font(.sans(10, .bold))
                                    Text("Add folder…")
                                    Spacer()
                                }
                                .font(.sans(12, .medium)).foregroundStyle(theme.accent).frame(height: 30).contentShape(Rectangle())
                            }
                            .buttonStyle(PressStyle())
                            .disabled(model.demo)
                        }
                    }
                    SectionLabel(text: "Automatic cleanup").padding(.top, 10)
                    Card {
                        VStack(alignment: .leading, spacing: 10) {
                            setting("Clean automatically", detail: "Deletes eligible output without a review") {
                                Switch(isOn: model.preferences.scheduled, label: "Clean automatically") { model.requestSchedule(!model.preferences.scheduled) }
                            }
                            if model.preferences.automaticHasNoFolders {
                                Text("Nothing will be cleaned: no folder is set to auto. Turn on auto for a folder above.")
                                    .font(.sans(10.5, .medium)).foregroundStyle(theme.accent)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            choices("Clean when unused for", detail: "No builds, installs, or open files for this long",
                                    [1, 2, 6, 12, 24, 72], selected: model.preferences.keepHours) { model.setKeepHours($0) }
                            choices("Clean at most every", detail: "Cleans once a folder qualifies, at most this often",
                                    [1, 2, 6, 12, 24, 48], selected: model.preferences.intervalHours) { model.setInterval($0) }
                                .disabled(!model.preferences.scheduled).opacity(model.preferences.scheduled ? 1 : 0.5)
                            setting("Pause", detail: "Keeps watching, stops deleting") {
                                Switch(isOn: model.preferences.paused, label: "Pause automatic cleanup") { model.togglePaused() }
                            }
                            .disabled(!model.preferences.scheduled).opacity(model.preferences.scheduled ? 1 : 0.5)
                        }
                        .padding(.vertical, 3)
                    }
                    if let docker = model.docker, docker.state != .notInstalled { dockerCard(docker) }
                    SectionLabel(text: "Low disk space").padding(.top, 10)
                    Card {
                        VStack(alignment: .leading, spacing: 10) {
                            choices("Alert when free space is under", detail: "Sends a notification if cleanup doesn't fix it",
                                    [0, 25, 50, 100, 200], selected: model.preferences.lowSpaceGB,
                                    format: { $0 == 0 ? "Off" : "\(Int($0)) GB" }) { model.setLowSpace($0) }
                            if let problem = model.notificationProblem {
                                Text(problem)
                                    .font(.sans(10.5, .medium)).foregroundStyle(theme.accent)
                            }
                            let line = LowSpace.displayLine(model.preferences)
                            Text("The menu bar ring turns amber under \(Format.glance(line * 2)) and red under \(Format.glance(line)).")
                                .font(.sans(10.5)).foregroundStyle(theme.muted)
                            let canClean = model.preferences.scheduled && model.preferences.lowSpaceGB > 0
                            setting("Clean right away when low", detail: canClean
                                    ? "Skips the wait between cleanups, largest first, until \(Int(model.preferences.lowSpaceGB * 2)) GB is free. Same auto folders, unused time, and protections."
                                    : "Needs Clean automatically and an alert level") {
                                Switch(isOn: model.preferences.cleansWhenLow, label: "Clean right away when low") { model.toggleCleansWhenLow() }
                            }
                            .disabled(!canClean).opacity(canClean ? 1 : 0.5)
                        }
                        .padding(.vertical, 3)
                    }
                    SectionLabel(text: "General").padding(.top, 10)
                    Card {
                        setting("Open at login", detail: "Lives in the menu bar") {
                            Switch(isOn: model.opensAtLogin, label: "Open at login") { model.toggleLogin() }
                        }
                        .padding(.vertical, 3)
                    }
                    if Updates.shared.enabled { updatesCard }
                    SectionLabel(text: "Never touched").padding(.top, 10)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Source, branches, and lockfiles, unless you review and remove a merged worktree. Shared caches:")
                            .font(.sans(11)).foregroundStyle(theme.muted).padding(.bottom, 2)
                        ForEach(model.inventory.protectedCaches.isEmpty ? defaultCaches : model.inventory.protectedCaches, id: \.self) {
                            Text(Format.home($0)).font(.mono(10.5)).foregroundStyle(theme.dim)
                        }
                    }
                    .padding(.horizontal, 2)
                }
                .padding(14)
            }
            .scrollIndicators(.never)
        }
        // Only here: the report makes Docker measure every volume, which isn't worth doing each time the window opens.
        .onAppear { model.refreshDocker() }
    }

    @ViewBuilder private func dockerCard(_ docker: DockerReport) -> some View {
        let running = docker.state == .ready, bytes = model.dockerBytes
        SectionLabel(text: "Docker").padding(.top, 10)
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(running ? "\(Format.bytes(bytes)) unused" : docker.state == .unreadable ? "Docker didn't report its disk use" : "Docker isn't running")
                            .font(.sans(12, .medium))
                        Text(docker.state == .unreadable ? "It couldn't be reached, or its answer was late or unreadable. Nothing is cleaned until it reports."
                             : !running ? "Headroom never starts it. Nothing is cleaned while it's stopped."
                             : model.preferences.docker.thorough ? "Everything Docker reports unused, except named volumes"
                             : "Untagged images, anonymous volumes, and build cache nothing uses")
                            .font(.sans(10.5)).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button { model.requestDockerClean() } label: {
                        Text(model.cleaningDocker ? "Cleaning…" : "Clean…")
                            .font(.sans(11.5, .semibold)).foregroundStyle(theme.accent).contentShape(Rectangle())
                    }
                    .buttonStyle(PressStyle())
                    .disabled(!running || bytes == 0 || model.cleaningDocker)
                    .opacity(running && bytes > 0 ? 1 : 0.5)
                }
                setting("Clean with automatic cleanup", detail: model.preferences.scheduled
                        ? "Same schedule, after \(Format.hours(model.preferences.keepHours)) unused"
                        : "Needs Clean automatically") {
                    Switch(isOn: model.preferences.docker.automatic, label: "Clean Docker with automatic cleanup") { model.requestDockerAutomatic() }
                }
                .disabled(!model.preferences.scheduled).opacity(model.preferences.scheduled ? 1 : 0.5)
                setting("Include containers and images", detail: "Stopped containers lose their own files. Unused images are pulled or built again.") {
                    Switch(isOn: model.preferences.docker.thorough, label: "Include stopped containers and unused images") { model.toggleDockerThorough() }
                }
                Text(docker.namedVolumes > 0
                     ? "Named volumes are never removed. \(Format.bytes(docker.namedVolumes)) of them are unused right now."
                     : "Named volumes are never removed.")
                    .font(.sans(10.5)).foregroundStyle(theme.muted)
            }
            .padding(.vertical, 3)
        }
    }

    @ViewBuilder private var updatesCard: some View {
        let updates = Updates.shared
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        SectionLabel(text: "Updates").padding(.top, 10)
        Card {
            VStack(alignment: .leading, spacing: 10) {
                setting("Install updates automatically", detail: "Downloads in the background, installs when idle") {
                    Switch(isOn: updates.installsAutomatically, label: "Install updates automatically") { updates.setInstallsAutomatically(!updates.installsAutomatically) }
                }
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Headroom \(version)").font(.sans(12, .medium))
                        Text(updates.ready.map { "\($0) is ready to install" } ?? updates.available.map { "\($0) is available" } ?? "Checks once a day")
                            .font(.sans(10.5)).foregroundStyle(updates.ready != nil || updates.available != nil ? theme.accent : theme.muted)
                    }
                    Spacer()
                    Button {
                        if updates.ready != nil { updates.restart() } else { updates.checkForUpdates() }
                    } label: {
                        Text(updates.ready != nil ? "Restart" : updates.available != nil ? "Update…" : "Check now")
                            .font(.sans(11.5, .semibold)).foregroundStyle(theme.accent).contentShape(Rectangle())
                    }
                    .buttonStyle(PressStyle())
                    .disabled(updates.ready == nil && !updates.canCheck)
                }
            }
            .padding(.vertical, 3)
        }
    }

    private var defaultCaches: [String] { ["~/.cargo", "~/.npm", "~/.bun", "~/Library/pnpm", "~/Library/Caches/Yarn", "sccache"] }

    private func setting<Control: View>(_ title: String, detail: String, @ViewBuilder control: () -> Control) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.sans(12, .medium))
                Text(detail).font(.sans(10.5)).foregroundStyle(theme.muted)
            }
            Spacer()
            control()
        }
    }

    private func choices(_ title: String, detail: String, _ hours: [Double], selected: Double, format: @escaping (Double) -> String = Format.hours,
                         action: @escaping (Double) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.sans(12, .medium))
                Text(detail).font(.sans(10.5)).foregroundStyle(theme.muted)
            }
            HStack(spacing: 0) {
                ForEach(hours, id: \.self) { value in
                    Button { action(value) } label: {
                        Text(format(value)).font(.mono(10.5, .medium))
                            .foregroundStyle(selected == value ? theme.ink : theme.muted)
                            .frame(maxWidth: .infinity).frame(height: 20)
                            .background(selected == value ? theme.segmentOn : .clear, in: RoundedRectangle(cornerRadius: 5))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(theme.segment, in: RoundedRectangle(cornerRadius: 7))
        }
    }
}
