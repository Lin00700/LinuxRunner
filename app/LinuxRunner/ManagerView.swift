import SwiftUI
import Combine
import UniformTypeIdentifiers
import GameController
import AVFoundation
import Network
import Darwin

// One process-wide gate: scenes and desktop File Sharing own separate managers.
// Each native viewer owns a token, including while its external transport is
// retained after dismissal. Releasing one viewer cannot unpause another one.
@MainActor @objc(LRGraphicalActivity) final class GraphicalActivity: NSObject {
    @objc static let shared = GraphicalActivity()
    @Published private(set) var active = false
    private var sources = Set<UUID>()

    @objc(setActive:forSource:) func setActive(_ active: Bool, forSource source: UUID) {
        if active { sources.insert(source) } else { sources.remove(source) }
        let next = !sources.isEmpty
        if next != self.active { self.active = next }
    }
}


@MainActor final class EnvironmentManager: ObservableObject {
    @Published var environments: [LinuxEnvironment] = []
    @Published var storage: [UUID: Int64] = [:]
    @Published var error: String?
    // Environment create/import/remove/install in progress (also keeps the screen awake).
    @Published var busy = false { didSet { if busy != oldValue { busy ? LRRuntimeBridge.beginAwake("environment-operation") : LRRuntimeBridge.endAwake("environment-operation") } } }
    @Published var detected: [LinuxApplication] = []
    @Published var graphical: [LinuxApplication] = []
    @Published var discovering = false
    @Published var applicationIcons: [String: UIImage] = [:]
    @Published var logs: [String] = []
    private var lastStorageMeasurement = Date.distantPast
    private var measuringStorage = false
    private var storageMeasurement: Task<Void, Never>?
    private var storageGeneration = UUID()
    private var graphicalForeground = false
    private var graphicalActivityObserver: AnyCancellable?
    private var catalogWritable = true
    private var observers: [NSObjectProtocol] = []

    init() {
        do {
            let url = LRRuntimeBridge.catalogURL()
            if FileManager.default.fileExists(atPath: url.path) {
                environments = try EnvironmentCatalog.read(url).environments
            }
            for root in LRRuntimeBridge.rootNames() where !environments.contains(where: { $0.rootfsName == root }) {
                var recovered = LinuxEnvironment(name: root == "default" ? "Alpine Linux" : "Alpine Linux · \(root.prefix(8))", rootfsName: root)
                if let data = try? Data(contentsOf: LRRuntimeBridge.rootURL(root).appendingPathComponent("environment-install.json")),
                   let metadata = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
                    recovered.distributionID = metadata["distributionID"]; recovered.distribution = metadata["distribution"] ?? recovered.distribution
                    recovered.name = recovered.distribution; recovered.rootfsVersion = metadata["version"] ?? recovered.rootfsVersion
                    recovered.packageManager = metadata["packageManager"]; recovered.defaultShell = metadata["defaultShell"]
                    recovered.installationState = "已导入"
                }
                environments.append(recovered)
            }
            if let index = environments.firstIndex(where: { $0.rootfsName == LRRuntimeBridge.activeRootName() }), LRRuntimeBridge.isRunning() {
                environments[index].lastBootedAt = Date()
            }
            storage = Dictionary(uniqueKeysWithValues: environments.compactMap { environment in
                environment.storageBytes.map { (environment.id, $0) }
            })
            try persist()
        } catch { catalogWritable = false; self.error = error.localizedDescription }
        observers.append(NotificationCenter.default.addObserver(forName: NSNotification.Name("ProcessExitedNotification"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        })
        graphicalActivityObserver = GraphicalActivity.shared.$active.sink { [weak self] in self?.setGraphicalForeground($0) }
        refresh()
    }
    deinit { storageMeasurement?.cancel(); observers.forEach(NotificationCenter.default.removeObserver) }
    func persist() throws {
        guard catalogWritable else { throw EnvironmentError.invalidMetadata }
        try EnvironmentCatalog(environments: environments).write(LRRuntimeBridge.catalogURL())
    }
    func refresh() {
        if !discovering {
            discovering = true
            let root = LRRuntimeBridge.activeRootName()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let commands = LRRuntimeBridge.isRunning() ? LRRuntimeBridge.discoverApplications() : []
                let entries = LRRuntimeBridge.isRunning() ? LRRuntimeBridge.discoverGraphicalApplications() : []
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.discovering = false
                    guard root == LRRuntimeBridge.activeRootName() else { return }
                    self.detected = commands.compactMap { item in
                        guard let name = item["name"], let command = item["command"] else { return nil }
                        return LinuxApplication(name: name, command: command)
                    }
                    var icons: [String: UIImage] = [:]
                    self.graphical = entries.compactMap { item in
                        guard let name = item["name"] as? String, let executable = item["executable"] as? String,
                              let args = item["arguments"] as? [String], let directory = item["directory"] as? String else { return nil }
                        var app = LinuxApplication(name: name, command: executable, arguments: args)
                        app.workingDirectory = directory
                        app.genericName = item["genericName"] as? String; app.comment = item["comment"] as? String
                        app.icon = item["icon"] as? String; app.categories = item["categories"] as? [String]
                        app.displayMode = (item["terminal"] as? Bool) == true ? .terminal : .application
                        guard (try? app.validate()) != nil else { return nil }
                        if let data = item["iconPNG"] as? Data, let image = UIImage(data: data), image.size.width <= 512, image.size.height <= 512 {
                            icons[app.launchKey] = image
                        }
                        return app
                    }
                    self.applicationIcons = icons
                }
            }
        }
        logs = LRRuntimeBridge.logLines()
        // A rootfs can contain hundreds of thousands of files. Its storage
        // accounting must not compete with an interactive Linux GUI.
        // A full walk of a NixOS store is hundreds of thousands of files: every
        // 30 s kept the CPU busy in the background (iOS CPU-usage report on an
        // iPhone 15 Pro). Every 5 minutes, and never while a distribution is
        // being installed (the walk would race the extraction).
        guard !graphicalForeground, !measuringStorage, !UserDefaults.standard.bool(forKey: "InstallerActive"),
              Date().timeIntervalSince(lastStorageMeasurement) >= 300 else { return }; measuringStorage = true
        let items = environments.map { ($0.id, LRRuntimeBridge.rootURL($0.rootfsName), LRRuntimeBridge.exchangeURL($0.rootfsName)) }
        let generation = storageGeneration
        storageMeasurement = Task.detached(priority: .background) { [weak self] in
            guard let measured = EnvironmentStorage.measure(items), !Task.isCancelled else { return }
            await self?.setStorage(measured, generation: generation)
        }
    }
    private func setGraphicalForeground(_ active: Bool) {
        guard active != graphicalForeground else { return }
        graphicalForeground = active
        if active {
            storageGeneration = UUID()
            storageMeasurement?.cancel(); storageMeasurement = nil; measuringStorage = false
        } else { refresh() }
    }
    private func setStorage(_ measured: [UUID: Int64], generation: UUID) {
        guard generation == storageGeneration, !graphicalForeground else { return }
        storage = measured; measuringStorage = false; storageMeasurement = nil
        lastStorageMeasurement = Date()
        for index in environments.indices {
            environments[index].storageBytes = measured[environments[index].id]
            if active(environments[index]) {
                environments[index].lastBootResult = "运行时正在运行；应用验收另行记录"
                if ["debian", "ubuntu", "arch", "fedora", "kali", "steamos"].contains(environments[index].distributionID ?? "") {
                    environments[index].installationState = FileManager.default.fileExists(atPath: LRRuntimeBridge.rootURL(environments[index].rootfsName).appendingPathComponent("data/var/lib/linuxrunner/initialized").path) ? "基础软件包已配置" : "首次启动配置未完成；安装设置可能需要修复"
                    let support = LRRuntimeBridge.exchangeURL(environments[index].rootfsName).appendingPathComponent(".linuxrunner/gui")
                    if let profile = try? String(contentsOf: support.appendingPathComponent("profile-check.result"), encoding: .utf8) {
                        let first = profile.components(separatedBy: .newlines).first ?? ""
                        environments[index].desktopAvailability = first == "ready" ? "组件已验证；会话启动另行检查" : first
                        environments[index].guiAvailability = first == "ready" ? "X11 组件已验证" : "桌面配置需要修复"
                    }
                }
            }
        }
        try? persist()
    }

    func acceptInstalled(_ environment: LinuxEnvironment) {
        do { environments.append(environment); try persist(); refresh() } catch { self.error = error.localizedDescription }
    }
    func create(name: String) {
        guard !busy else { return }
        busy = true
        let root = UUID().uuidString.lowercased()
        LRRuntimeBridge.createEnvironment(root) { [weak self] failure in
            Task { @MainActor in
            guard let self else { return }
            self.busy = false
            if let failure { self.error = failure.localizedDescription; return }
            do {
                try FileManager.default.createDirectory(at: LRRuntimeBridge.exchangeURL(root), withIntermediateDirectories: true)
                self.environments.append(LinuxEnvironment(name: name.isEmpty ? "Alpine Linux" : name, rootfsName: root))
                try self.persist()
                self.refresh()
            } catch { self.error = error.localizedDescription }
            }
        }
    }
    func add(application: LinuxApplication, to environment: LinuxEnvironment) {
        do {
            try application.validate()
            guard let index = environments.firstIndex(where: { $0.id == environment.id }) else { return }
            let previous = environments
            environments[index].applications.append(application)
            do { try persist() } catch { environments = previous; throw error }
        } catch { self.error = error.localizedDescription }
    }
    func active(_ environment: LinuxEnvironment) -> Bool {
        environment.rootfsName == LRRuntimeBridge.activeRootName() && LRRuntimeBridge.isRunning()
    }
    func delete(_ environment: LinuxEnvironment) {
        guard !busy else { return }
        do { try persist() } catch { self.error = error.localizedDescription; return }
        busy = true
        LRRuntimeBridge.deleteEnvironment(environment.rootfsName) { [weak self] failure in
            Task { @MainActor in
            guard let self else { return }
            defer { self.busy = false }
            if let failure {
                self.error = failure.localizedDescription
                if LRRuntimeBridge.rootNames().contains(environment.rootfsName) { return }
            }
            self.environments.removeAll { $0.id == environment.id }
            self.storage.removeValue(forKey: environment.id)
            do { try self.persist() } catch { self.error = "发行版文件已删除，但无法保存环境列表：\(error.localizedDescription)" }
            self.refresh()
            }
        }
    }
    func size(_ environment: LinuxEnvironment) -> String {
        storage[environment.id].map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "正在计算…"
    }
}

private enum EnvironmentStorage {
    static func measure(_ items: [(UUID, URL, URL)]) -> [UUID: Int64]? {
        var sizes: [UUID: Int64] = [:]
        for (id, root, exchange) in items {
            guard let rootSize = StorageUsage.measuredBytes(root, isCancelled: { Task.isCancelled }),
                  let exchangeSize = StorageUsage.measuredBytes(exchange, isCancelled: { Task.isCancelled }) else { return nil }
            sizes[id] = rootSize + exchangeSize
        }
        return sizes
    }
}

@MainActor @objc(LinuxRunnerShell) final class LinuxRunnerShell: NSObject {
    @objc static func makeController(terminal: TerminalViewController) -> UIViewController {
        UIHostingController(rootView: ManagerView(terminal: terminal))
    }
    @objc(makeDesktopSettingsWithController:) static func makeDesktopSettings(controller: LRGUIViewController) -> UIViewController { UIHostingController(rootView: DesktopControlSettings(controller: controller)) }
    @objc(makeDesktopLogsController) static func makeDesktopLogsController() -> UIViewController { UIHostingController(rootView: DesktopLogsScreen()) }
    @objc(makeTaskManagerController) static func makeTaskManagerController() -> UIViewController {
        let host = UIHostingController(rootView: TaskManagerView())
        host.overrideUserInterfaceStyle = .dark
        return host
    }
}

// Password entry stays in the distribution's passwd PTY. Native state contains
// account names only; /etc/shadow and password bytes never enter SwiftUI.
private struct PasswordTarget: Identifiable { let name: String; var id: String { name } }
// Native password change: hashed in the app, set with chpasswd -e.
private struct SetPasswordSheet: View {
    let name: String
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var confirmation = ""
    @State private var working: String?
    @State private var problem: String?
    var body: some View {
        NavigationView {
            Form {
                SecureField("新密码", text: $password).textContentType(.newPassword)
                SecureField("确认密码", text: $confirmation).textContentType(.newPassword)
                if !confirmation.isEmpty && password != confirmation { Text("两次输入的密码不一致。").foregroundStyle(.orange) }
                if let working { HStack(spacing: 10) { ProgressView(); Text(working) } }
                if let problem { Text(problem).foregroundStyle(.red) }
            }
            .navigationTitle("为 \(name) 设置密码")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(working != nil) }
                ToolbarItem(placement: .confirmationAction) { Button("保存") {
                    working = "Preparing"; problem = nil
                    LRRuntimeBridge.setLinuxPassword(name, password: password, progress: { working = $0 }) { error in
                        working = nil
                        if let error { problem = error.localizedDescription } else { dismiss() }
                    }
                }.disabled(password.isEmpty || password != confirmation || working != nil) }
            }
        }.navigationViewStyle(.stack)
    }
}

private struct LinuxUsersView: View {
    @State private var accounts: [[String: String]] = []
    @State private var selected = "root"
    @State private var username = ""
    @State private var session: TerminalPresentation?
    @State private var error: String?
    @State private var confirmCreate = false
    @State private var confirmRemove = false
    @State private var removeName = ""
    @State private var newPassword = ""
    @State private var newConfirmation = ""
    @State private var newAdministrator = false
    @State private var creating: String?
    @State private var passwordFor: PasswordTarget?
    private var running: Bool { LRRuntimeBridge.isRunning() }
    private func createNative() {
        error = nil; creating = "Preparing"
        LRRuntimeBridge.createLinuxUser(username, password: newPassword, administrator: newAdministrator, progress: { creating = $0 }) { failure in
            creating = nil
            if let failure { error = failure.localizedDescription; return }
            newPassword = ""; newConfirmation = ""; username = ""; refresh()
        }
    }

    var body: some View {
        List {
            Section("当前 Linux 环境") {
                Text(LRRuntimeBridge.activeRootName()).font(.caption).foregroundColor(.secondary)
                Text("新建的普通终端会通过发行版的 su 以所选用户身份登录。已打开的终端、托管桌面以及管理或软件包操作保持原有身份。").font(.footnote)
                Text("Linux UID 权限只在 LinuxRunner 内部生效，这些账户不会生成独立的 iOS 安全身份。").font(.footnote).foregroundColor(.secondary)
            }
            Section("默认 Linux 会话用户") {
                Picker("登录账户", selection: $selected) {
                    ForEach(accounts, id: \.self) { account in
                        Text("\(account["name"] ?? "") · UID \(account["uid"] ?? "")").tag(account["name"] ?? "")
                    }
                    if !accounts.contains(where: { $0["name"] == selected }) {
                        Text(selected + "（不可用）").tag(selected)
                    }
                }
                Button("用于新会话") {
                    do { _ = try LRRuntimeBridge.setDefaultLinuxUser(selected) }
                    catch { self.error = error.localizedDescription }
                }.disabled(!running || !accounts.contains(where: { $0["name"] == selected }))
                Button("打开登录终端") {
                    do { session = TerminalPresentation(controller: try LRRuntimeBridge.terminal(forLinuxUser: selected)) }
                    catch { self.error = error.localizedDescription }
                }.disabled(!running || !accounts.contains(where: { $0["name"] == selected }))
            }
            Section("创建 Linux 用户") {
                TextField("用户名", text: $username).autocorrectionDisabled().textInputAutocapitalization(.never).textContentType(.username)
                SecureField("密码", text: $newPassword).textContentType(.newPassword)
                SecureField("确认密码", text: $newConfirmation).textContentType(.newPassword)
                Toggle("管理员（可使用 sudo）", isOn: $newAdministrator)
                Button("创建账户") { createNative() }
                    .disabled(!running || creating != nil || username.isEmpty || newPassword.isEmpty || newPassword != newConfirmation)
                if let creating { HStack(spacing: 10) { ProgressView(); Text(creating) } }
                Text("如果环境中缺少账户工具（管理员还会补装 sudo），会自动安装。LinuxRunner 只发送 Linux 自身的密码哈希，不保存密码。").font(.caption).foregroundColor(.secondary)
            }
            Section("管理账户") {
                ForEach(accounts, id: \.self) { account in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(account["name"] ?? "").font(.headline)
                        Text("UID \(account["uid"] ?? "") · GID \(account["gid"] ?? "") · \(account["home"] ?? "")").font(.caption)
                        Button("设置密码…") { passwordFor = PasswordTarget(name: account["name"] ?? "") }.disabled(!running)
                        if (Int(account["uid"] ?? "") ?? 0) >= 1000 {
                            Button("删除账户（保留主目录）…", role: .destructive) {
                                removeName = account["name"] ?? ""
                                confirmRemove = true
                            }.disabled(!running || account["name"] == LRRuntimeBridge.defaultLinuxUser())
                        }
                    }
                }
                Button("刷新账户", action: refresh).disabled(!running)
                Text("将省略没有登录 shell 的系统用户。删除账户会保留其主目录和文件，文件的数字属主不变。系统账户和默认登录账户受保护。").font(.caption).foregroundColor(.secondary)
            }
            if let error { Section("账户操作") { Text(error).foregroundColor(.red) } }
        }
        .navigationTitle("Linux 用户")
        .onAppear(perform: refresh)
        .sheet(item: $passwordFor) { target in SetPasswordSheet(name: target.name) }
        .confirmationDialog("在当前 Linux 环境中创建 \(username)？", isPresented: $confirmCreate, titleVisibility: .visible) {
            Button("创建用户") {
                do { session = TerminalPresentation(controller: try LRRuntimeBridge.createLinuxUser(username)) }
                catch { self.error = error.localizedDescription }
            }
        }
        .confirmationDialog("删除 \(removeName) 并保留其主目录？", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("删除账户（保留主目录）", role: .destructive) {
                do { session = TerminalPresentation(controller: try LRRuntimeBridge.removeLinuxUserKeepingHome(removeName)) }
                catch { self.error = error.localizedDescription }
            }
        } message: {
            Text("发行版会更新自己的账户数据库。主目录和文件保留，数字属主不变。请先关闭该用户的会话。不会强制结束进程。")
        }
        .sheet(item: $session, onDismiss: refresh) { item in
            TerminalScreen(controller: item.controller)
        }
    }
    private func refresh() {
        accounts = LRRuntimeBridge.linuxAccounts()
        selected = LRRuntimeBridge.defaultLinuxUser()
    }
}

private struct TerminalPresentation: Identifiable {
    let id = UUID()
    let controller: TerminalViewController
}

struct ManagerView: View {
    @StateObject private var manager = EnvironmentManager()
    let terminal: TerminalViewController
    @State private var selectedTab = 0
    @State private var desktopSummary: [String: Any] = [:]
    @State private var confirmStopDesktop = false
    @State private var startingRuntime = false
    @State private var showTaskManager = false
    /// Startup recovery: why Linux was not started (safe mode) or why it stopped.
    @State private var recoveryReason: String? = LRRuntimeBridge.safeModeReason()
    @State private var autoStartRuntime = LRRuntimeBridge.autoStart()
    @AppStorage("LinuxRunner.developerMode") private var developerMode = false
    @AppStorage("LinuxRunner.keepScreenAwake") private var keepScreenAwake = true
    @AppStorage(BackgroundRunner.defaultsKey) private var keepRunningInBackground = false
    @ObservedObject private var backgroundRunner = BackgroundRunner.shared
    @ObservedObject private var updates = UpdateChecker.shared
    @AppStorage("LinuxRunner.experimentalMemoryPCFusion") private var memoryPCFusion = true
    @AppStorage("LinuxRunner.appearance") private var appearance = "dark"
    // One shared timer: a publisher stored on the view struct is rebuilt with
    // every re-render and its subscription was being dropped.
    private static let sharedSessionTimer = Timer.publish(every: 3, on: .main, in: .common).autoconnect()
    private var sessionTimer: Publishers.Autoconnect<Timer.TimerPublisher> { Self.sharedSessionTimer }
    /// What the full-screen graphical cover shows. The request is the cover's
    /// item, so its content receives the request itself: separate @State
    /// flags read only inside the content closure were captured stale, and
    /// Open Desktop showed the Standalone GUI Test (IPA 889–891 device reports).
    @State private var graphical: GraphicalRequest?
    @State private var desktopAfterSetup = false
    @State private var setup = false
    @AppStorage("LinuxRunnerSetup.step") private var setupStep = "welcome"
    @State private var diagnostics = false
    @State private var desktopSettings = false
    @State private var settings = false
    @State private var importer = false
    @State private var session: TerminalPresentation?
    @State private var share: ExportItem?
    @State private var importRoot: String?
    @State private var selectedEnvironment: LinuxEnvironment?
    @State private var pendingDistributionDeletion: LinuxEnvironment?
    @State private var showDetail = false
    @State private var showFiles = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        TabView(selection: $selectedTab) {
            NavigationView { home }.navigationViewStyle(.stack)
                .tabItem { Label("主目录", systemImage: "house") }.tag(0)
            NavigationView { distributions }.navigationViewStyle(.stack)
                .tabItem { Label("发行版", systemImage: "square.stack.3d.up") }.tag(1)
            NavigationView { preferences }.navigationViewStyle(.stack)
                .tabItem { Label("设置", systemImage: "slider.horizontal.3") }.tag(3)
        }
        .overlay(alignment: .bottom) { InstallProgressCard() }
        .accentColor(Color(red: 0.36, green: 0.68, blue: 0.98))
        .preferredColorScheme(appearance == "system" ? nil : appearance == "light" ? .light : .dark)
        .onAppear {
            LongTaskCenter.shared.start()
            InstallScreensaver.shared.start()
            // Settings › JIT › Enable at Launch (built-in helper), after the UI is up.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { BuiltInJIT.shared.enableAtLaunchIfConfigured() }
            IPhoneBridge.shared.start()   // the `iphone` command in Linux
            desktopSummary = LRRuntimeBridge.desktopSessionSummary()
            // First launch without Linux, or setup waiting for its relaunch/account step.
            // Once per launch, so "Later" is respected.
            // Only when there is no Linux at all, or a setup the user started is
            // waiting for its restart; never for an existing, usable installation.
            if !SetupAutoPresentation.shown && !simulatorSuppressesSetup && (manager.environments.isEmpty || (setupStep == "relaunch" && LRRuntimeBridge.isRunning() && LRRuntimeBridge.activeRootName() == UserDefaults.standard.string(forKey: "LinuxRunnerSetup.root"))) { SetupAutoPresentation.shown = true; setup = true }
        }
        #if targetEnvironment(simulator)
        .onAppear { SimulatorWorkflow.start(desktop: openDesktop, guiTest: openGUITest, manager: manager,
                                            terminal: { if let environment = activeEnvironment { openTerminal(environment) } },
                                            type: { terminal.sendSessionInput($0) }, tab: { selectedTab = $0 }) }
        #endif
        // Opening the desktop from the wizard waits until the wizard's cover is
        // gone: a cover presented while another is dismissing is dropped.
        .fullScreenCover(isPresented: $setup, onDismiss: { if desktopAfterSetup { desktopAfterSetup = false; openDesktop() } }) {
            SetupWizardView(manager: manager, openDesktop: { desktopAfterSetup = true })
        }
        .onReceive(sessionTimer) { _ in if phase == .active { desktopSummary = LRRuntimeBridge.desktopSessionSummary() } }
        .alert("删除发行版？", isPresented: Binding(get: { pendingDistributionDeletion != nil }, set: { if !$0 { pendingDistributionDeletion = nil } })) {
            Button("取消", role: .cancel) { pendingDistributionDeletion = nil }
            Button("删除发行版", role: .destructive) {
                if let environment = pendingDistributionDeletion { manager.delete(environment) }
                pendingDistributionDeletion = nil
            }
        } message: {
            Text("永久删除 \(pendingDistributionDeletion?.name ?? "此发行版")，包括其软件包、Linux 主目录文件和交换文件？请先导出需要的内容。iOS“文件”中的 Shared 文件夹、已链接的外部文件夹和其他发行版都会保留。")
        }
        .alert("停止桌面？", isPresented: $confirmStopDesktop) {
            Button("取消", role: .cancel) { }
            Button("停止", role: .destructive) { LRRuntimeBridge.stopDesktopSession(); desktopSummary = LRRuntimeBridge.desktopSessionSummary() }
        } message: { Text("请先保存文档。这会关闭桌面所拥有的应用程序；持久文件和终端环境仍然保留。") }
        .fullScreenCover(item: $graphical, onDismiss: { desktopSummary = LRRuntimeBridge.desktopSessionSummary() }) { request in NativeController(controller: presentedController(request)) }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("LinuxRunnerRuntimeHalted"))) { _ in
            let halt = LRRuntimeBridge.lastHalt() ?? [:]
            let status = (halt["status"] as? Int) ?? 0
            let how = status & 0x7f != 0 ? "因信号 \(status & 0x7f) 而终止" : "以状态 \((status >> 8) & 255) 退出"
            recoveryReason = "\(halt["name"] as? String ?? "Linux") 已停止：其 init \(how)。LinuxRunner 会保持打开；请关闭并重新打开它以再次启动 Linux。"
            manager.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("LinuxRunnerLaunchGraphicalApplication"))) { note in
            // Modes (Arcadia): open an application inside the desktop.
            guard LRRuntimeBridge.isRunning(), let info = note.userInfo, let executable = info["executable"] as? String else { return }
            _ = LRRuntimeBridge.desktopTraceBegin("modes launch")
            graphical = GraphicalRequest(desktop: true, launch: ["requestID": UUID().uuidString, "executable": executable,
                                                                 "arguments": info["arguments"] as? [String] ?? [], "directory": info["directory"] as? String ?? "/root",
                                                                 "environment": [String: String]()])
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("LinuxRunnerGraphicalDismissRequested"))) { _ in
            // Return to Home from inside the desktop: close the cover through SwiftUI.
            graphical = nil
            desktopSummary = LRRuntimeBridge.desktopSessionSummary()
        }
        .sheet(isPresented: $diagnostics) { DeveloperDiagnosticsView() }
        .sheet(isPresented: $desktopSettings) {
            if let navigation = LRRuntimeBridge.desktopController() as? UINavigationController,
               let viewer = navigation.viewControllers.first as? LRGUIViewController {
                DesktopControlSettings(controller: viewer, openDesktop: openDesktop)
            }
        }
        .fullScreenCover(item: $session) { item in
            TerminalScreen(controller: item.controller)
        }
        .sheet(item: $share) { item in ShareView(item: item) }
        .fileImporter(isPresented: $importer, allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
            guard let root = importRoot else { return }
            transfer(result: result, root: root)
        }
        .alert("LinuxRunner", isPresented: Binding(get: { manager.error != nil }, set: { if !$0 { DispatchQueue.main.async { manager.error = nil } } })) {
            Button("确定") { manager.error = nil }
        } message: { Text(manager.error ?? "") }
        .onChange(of: phase) { _ in manager.refresh() }
    }
    private var activeEnvironment: LinuxEnvironment? { manager.environments.first(where: manager.active) }
    @AppStorage("LinuxRunnerGraphics.mode") private var graphicsMode = "mesa-metal-resident"
    /// Requested renderer, refined by what the latest session actually reported.
    private var graphicsStatus: String {
        // The Linux GPU device (Metal, virgl) when this run actually has it.
        if LRRuntimeBridge.virglActive() { return "Metal GPU · 实验性" }
        let requested = graphicsMode == "mesa-metal-resident" ? "GPU 驻留 Metal" : graphicsMode == "mesa-metal-verify" ? "Metal 校验" : "软件"
        guard let routing = LRRuntimeBridge.graphicsSummary()["routing"] as? String else { return requested }
        if routing.contains("reason=") { return requested + " · 已回退到软件渲染" }
        return routing.contains("active=mesa ") || routing.hasSuffix("active=mesa") ? "软件" : requested + " · 生效中"
    }
    private func statusRow(_ title: String, systemImage: String, value: String, color: Color) -> some View {
        HStack { Label(title, systemImage: systemImage); Spacer(); Text(value).font(.callout).foregroundColor(color).lineLimit(1) }
    }
    private var desktopAlive: Bool { desktopSummary["alive"] as? Bool == true }
    private var recentApplications: [LinuxApplication] {
        let keys = UserDefaults.standard.stringArray(forKey: "LinuxRunner.launcher." + LRRuntimeBridge.activeRootName() + ".recent") ?? []
        return keys.prefix(6).compactMap { key in manager.graphical.first { $0.launchKey == key } }
    }
    private func openDesktop() { _ = LRRuntimeBridge.desktopTraceBegin("open-desktop button"); graphical = GraphicalRequest(desktop: true, launch: nil) }
    private func openGUITest() { LRRuntimeBridge.desktopTrace("gui-test", result: "info", detail: "已打开独立 GUI 测试"); graphical = GraphicalRequest(desktop: false, launch: nil) }
    /// Built when the full-screen cover presents; records which controller the
    /// presentation actually received (desktop or GUI Test) for the timeline.
    private func presentedController(_ request: GraphicalRequest) -> UIViewController {
        // SwiftUI rebuilds the content on every refresh; record each request once.
        if GraphicalRequest.lastTraced != request.id {
            GraphicalRequest.lastTraced = request.id
            LRRuntimeBridge.desktopTrace("02 view", result: "info", detail: "full-screen content built desktop=\(request.desktop) application=\(request.launch != nil)")
        }
        return request.desktop ? (request.launch.map { LRRuntimeBridge.desktopController(withConfiguration: $0) } ?? LRRuntimeBridge.desktopController()) : LRRuntimeBridge.guiController()
    }
    private func startRuntime() {
        guard !startingRuntime, LRRuntimeBridge.canStartRuntime() else { return }
        startingRuntime = true
        // Yield once so the native loading state can be drawn before the
        // existing serialized boot path initializes the runtime.
        DispatchQueue.main.async {
            let result = LRRuntimeBridge.startRuntime()
            if LRRuntimeBridge.isRunning() {
                if terminal.sessionTerminalUUID == nil {
                    terminal.loadViewIfNeeded()
                    terminal.startNewSession()
                }
            } else {
                manager.error = "运行时初始化失败（\(result)）。" + LRRuntimeBridge.runtimeStatus()
            }
            startingRuntime = false
            desktopSummary = LRRuntimeBridge.desktopSessionSummary()
            manager.refresh()
        }
    }
    /// Desktop state as the session reports it: Ready only after the window
    /// manager, panel and desktop surface checks pass and a frame was painted.
    private var desktopPhase: HomeStatus.Phase {
        guard LRRuntimeBridge.isRunning() else { return startingRuntime ? .starting : .off }
        let state = desktopSummary["state"] as? String ?? "已停止"
        if state.hasPrefix("就绪") { return state.contains("degraded") ? .degraded : .ready }
        return desktopAlive ? .starting : .stopped
    }
    private var home: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("LinuxRunner").font(.system(size: 30, weight: .bold, design: .rounded))
                        Text(activeEnvironment?.name ?? "未选择 Linux").font(.subheadline).foregroundColor(.secondary).lineLimit(1)
                    }
                    Spacer()
                    HomeStatus(phase: desktopPhase, open: LRRuntimeBridge.isRunning() ? openDesktop : nil, stop: desktopAlive ? { confirmStopDesktop = true } : nil)
                }
                DesktopPreviewCard(phase: desktopPhase, stateText: desktopSummary["state"] as? String ?? "", open: LRRuntimeBridge.isRunning() ? openDesktop : startRuntime)
                primaryAction
                if let reason = recoveryReason {
                    RecoveryCard(reason: reason, halted: LRRuntimeBridge.runtimeHalted(), canStart: LRRuntimeBridge.canStartRuntime(),
                                 environments: manager.environments.map { ($0.name, $0.rootfsName) }, next: LRRuntimeBridge.nextRootName(),
                                 start: { LRRuntimeBridge.clearSafeMode(); recoveryReason = nil; startRuntime() },
                                 choose: { root in LRRuntimeBridge.setNextRootName(root); manager.refresh() },
                                 manage: activeEnvironment.map { AnyView(environmentDetail($0)) },
                                 showDiagnostics: { diagnostics = true },
                                 dismiss: { LRRuntimeBridge.clearSafeMode(); recoveryReason = nil })
                }
                if let warning = desktopUserWarning {
                    Label(warning, systemImage: "person.crop.circle.badge.exclamationmark").font(.footnote).foregroundColor(.orange)
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading).background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.orange.opacity(0.12)))
                }
                HStack(spacing: 14) {
                    homeTile("Terminal", "terminal.fill", [.gray, .black], large: true, enabled: activeEnvironment != nil) { if let environment = activeEnvironment { openTerminal(environment) } }
                    NavigationLink(destination: AppStoreView(manager: manager, run: run)) { HomeTile(title: "应用商店", symbol: "bag.fill", colors: [.blue, .indigo], large: true) }
                        .buttonStyle(HomeTileStyle()).disabled(activeEnvironment == nil).accessibilityIdentifier("应用商店")
                }
                // System tools, as large cards with Terminal and App Store.
                HStack(spacing: 14) {
                    NavigationLink(destination: SystemResourcesView()) { HomeTile(title: "CPU 与内存", symbol: "memorychip.fill", colors: [.purple, .indigo], large: true) }
                        .buttonStyle(HomeTileStyle()).accessibilityIdentifier("CPU 与内存")
                    homeTile("任务管理器", "chart.line.uptrend.xyaxis", [.yellow, .orange], large: true, enabled: LRRuntimeBridge.isRunning()) { showTaskManager = true }
                }
                .fullScreenCover(isPresented: $showTaskManager) { TaskManagerView() }
                // A plain row, not a LazyVGrid: navigation links inside lazily
                // recycled grid cells stop responding after repeated push/pop
                // (the whole row "froze" going GPU -> back -> Devices).
                HStack(alignment: .top, spacing: 14) {
                    if let environment = activeEnvironment {
                        NavigationLink(destination: files(environment)) { HomeTile(title: "文件", symbol: "folder.fill", colors: [.cyan, .blue]) }.buttonStyle(HomeTileStyle())
                    } else { HomeTile(title: "文件", symbol: "folder.fill", colors: [.cyan, .blue]).opacity(0.4) }
                    NavigationLink(destination: GraphicsSettingsView()) { HomeTile(title: "GPU", symbol: "cpu.fill", colors: [.green, .teal], badge: gpuInUse) }.buttonStyle(HomeTileStyle())
                    NavigationLink(destination: DevicesView()) { HomeTile(title: "设备", symbol: "cable.connector", colors: [.orange, .red]) }.buttonStyle(HomeTileStyle())
                    NavigationLink(destination: GuestCrashListView()) { HomeTile(title: "诊断", symbol: "stethoscope", colors: [.pink, .purple]) }.buttonStyle(HomeTileStyle())
                }
                HomeTasks(center: LongTaskCenter.shared)
                if !LRRuntimeBridge.isRunning() && !startingRuntime {
                    Text(LRRuntimeBridge.runtimeStatus()).font(.footnote).foregroundColor(.secondary)
                }
            }.padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 96)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationBarHidden(true)
        .refreshable { manager.refresh(); desktopSummary = LRRuntimeBridge.desktopSessionSummary() }
    }
    @ViewBuilder private var primaryAction: some View {
        let running = LRRuntimeBridge.isRunning()
        Button(action: running ? openDesktop : startRuntime) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.18)).frame(width: 44, height: 44)
                    if startingRuntime { ProgressView().tint(.white) } else { Image(systemName: running ? "desktopcomputer" : "power").font(.title3.weight(.semibold)) }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(running ? (desktopAlive ? "继续桌面" : "打开桌面") : startingRuntime ? "正在启动 Linux…" : "启动 Linux").font(.headline)
                    Text(running ? (desktopPhase == .starting ? "正在启动桌面" : desktopAlive ? "继续你的 Linux 会话" : "启动图形会话") : "启动 Linux 运行时").font(.caption).opacity(0.85)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.headline).opacity(0.7)
            }
            .foregroundColor(.white).padding(16)
            .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(LinearGradient(colors: [Color(red: 0.16, green: 0.42, blue: 0.85), Color(red: 0.36, green: 0.24, blue: 0.80)], startPoint: .topLeading, endPoint: .bottomTrailing)))
        }
        .buttonStyle(HomeTileStyle())
        .disabled(running ? false : (startingRuntime || !LRRuntimeBridge.canStartRuntime()))
        .accessibilityIdentifier(running ? "打开桌面" : "启动 Linux 运行时")
    }
    /// Green only when applications really use Metal: the last session routed
    /// them to the Metal bridge, or GPU mode on a distribution whose Mesa
    /// passed the bridge contract (others run on Mesa). The virgl device alone
    /// serves only the Hyprland/Wayfire compositors, so it does not count here.
    private var gpuInUse: Bool {
        if let routing = LRRuntimeBridge.graphicsSummary()["routing"] as? String { return routing.contains("active=mesa-metal") }
        return graphicsMode != "mesa" && ["debian", "ubuntu", "kali", "fedora", "arch", "archarm"].contains(LRRuntimeBridge.activeDistributionID() ?? "")
    }
    private var desktopUserWarning: String? {
        guard desktopAlive, let user = desktopSummary["user"] as? String else { return nil }
        if user == "root" { return "此桌面以 root 身份运行，需要普通用户的应用会拒绝启动。请在设置中选择 Linux 用户，然后启动新的桌面。" }
        if user != LRRuntimeBridge.defaultLinuxUser() { return "所选 Linux 用户已更改。请先停止此桌面，再以新用户身份启动应用。" }
        return nil
    }
    private func homeTile(_ title: String, _ symbol: String, _ colors: [Color], large: Bool = false, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) { HomeTile(title: title, symbol: symbol, colors: colors, large: large) }
            .buttonStyle(HomeTileStyle()).disabled(!enabled).accessibilityIdentifier(title)
    }
    private func desktopName(_ environment: LinuxEnvironment) -> String? {
        guard let id = UserDefaults.standard.string(forKey: "LinuxRunnerDesktop.environment." + environment.rootfsName) else { return nil }
        return DesktopCatalog.option(id).title
    }
    private func startSetup(_ distribution: String) {
        UserDefaults.standard.set(distribution, forKey: "LinuxRunnerSetup.distribution")
        setupStep = "install"; setup = true
    }
    private var distributions: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("已安装").font(.title3.weight(.semibold))
                    if manager.environments.isEmpty {
                        Text("还没有 Linux 发行版，请在下方选择一个。").font(.subheadline).foregroundColor(.secondary)
                            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 14)], spacing: 14) {
                        ForEach(manager.environments) { environment in
                            NavigationLink(destination: environmentDetail(environment)) {
                                InstalledDistributionCard(name: environment.name, distributionID: environment.flavor ?? environment.distributionID,
                                    version: environment.rootfsVersion, size: manager.size(environment), desktop: desktopName(environment),
                                    active: manager.active(environment), nextLaunch: LRRuntimeBridge.nextRootName() == environment.rootfsName && !manager.active(environment))
                            }
                            .buttonStyle(HomeTileStyle())
                            .contextMenu {
                                if !manager.active(environment) { Button { LRRuntimeBridge.setNextRootName(environment.rootfsName); manager.refresh() } label: { Label("下次启动时使用", systemImage: "arrow.uturn.right") } }
                                Button(role: .destructive) { pendingDistributionDeletion = environment } label: { Label("删除…", systemImage: "trash") }
                                    .disabled(manager.busy || LRRuntimeBridge.environmentDeletionUnavailableReason(environment.rootfsName) != nil)
                            }
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 12) {
                    Text("添加发行版").font(.title3.weight(.semibold))
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 158), spacing: 14)], spacing: 14) {
                        ForEach(CatalogDistribution.all) { item in
                            Button { startSetup(item.id) } label: {
                                CatalogDistributionCard(item: item, installed: manager.environments.contains { ($0.flavor ?? $0.distributionID) == item.id })
                            }
                            .buttonStyle(HomeTileStyle()).disabled(manager.busy).accessibilityIdentifier("Install \(item.name)")
                        }
                    }
                    if manager.busy { ProgressView("正在准备环境…") }
                }
                Text("每个发行版都有自己的软件包和文件。同一时间只运行一个；切换将在重新打开 LinuxRunner 后生效。")
                    .font(.footnote).foregroundColor(.secondary)
            }
            .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 96)
            .frame(maxWidth: 980).frame(maxWidth: .infinity)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("发行版")
        .toolbar { Button { manager.refresh() } label: { Image(systemName: "arrow.clockwise") }.accessibilityLabel("刷新发行版") }
    }
    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        return "版本 \(info?["CFBundleShortVersionString"] as? String ?? "?")（\(info?["CFBundleVersion"] as? String ?? "?")）"
    }
    private var preferences: some View {
        List {
            Section {
                HStack(spacing: 14) {
                    DistroBadge(distributionID: activeEnvironment?.flavor ?? activeEnvironment?.distributionID, size: 56)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("LinuxRunner").font(.title3.weight(.semibold))
                        Text(appVersion).font(.subheadline).foregroundColor(.secondary)
                        Text(activeEnvironment.map { "\($0.name) · ARM64" } ?? "Linux 未运行").font(.caption).foregroundColor(.secondary)
                    }
                }.padding(.vertical, 6)
            }
            Section {
                NavigationLink(destination: ModesView()) {
                    HStack {
                        SettingsLabel("LinuxRunner 模式", "sparkles", .purple)
                        Spacer()
                        Text("智能代理 · RDP · SSH · 更多").font(.caption).foregroundColor(.secondary)
                    }
                }
                Picker(selection: $appearance) { Text("深色").tag("dark"); Text("浅色").tag("light"); Text("System").tag("system") } label: { SettingsLabel("外观", "circle.lefthalf.filled", .indigo) }
                Toggle(isOn: $keepScreenAwake) { SettingsLabel("保持屏幕常亮", "sun.max.fill", .orange) }
                Toggle(isOn: Binding(get: { LongTaskCenter.notificationsEnabled }, set: { LongTaskCenter.notificationsEnabled = $0 })) { SettingsLabel("任务完成时通知", "bell.badge.fill", .red) }
                Toggle(isOn: $keepRunningInBackground) { SettingsLabel("在后台保持 Linux 运行", "infinity", .green) }
                    .onChange(of: keepRunningInBackground) { BackgroundRunner.shared.apply($0) }
                Picker(selection: Binding(get: { InstallScreensaver.minutes }, set: { InstallScreensaver.minutes = $0 })) {
                    Text("关闭").tag(0); Text("3 分钟").tag(3); Text("4 分钟").tag(4); Text("5 分钟").tag(5)
                } label: { SettingsLabel("安装屏保", "moon.zzz.fill", .purple) }
            } header: { Text("通用") }
            Section("桌面与显示") {
                Button { desktopSettings = true } label: { SettingsLabel("桌面设置", "display", .blue) }.foregroundColor(.primary)
                NavigationLink(destination: DesktopEnvironmentView()) { SettingsLabel("桌面环境", "macwindow.on.rectangle", .teal) }
                NavigationLink(destination: DesktopPreferencesView()) { SettingsLabel("显示与手势", "hand.tap.fill", .cyan) }
                NavigationLink(destination: AudioSettingsView()) { SettingsLabel("音频", "speaker.wave.2.fill", .pink) }
            }
            Section("图形与性能") {
                NavigationLink(destination: GraphicsSettingsView()) { SettingsLabel("图形", "cpu.fill", .green) }
                NavigationLink(destination: SystemResourcesView()) { SettingsLabel("CPU 与内存", "speedometer", .indigo) }
                if LRRuntimeBridge.jitCompiledIn() {
                    NavigationLink(destination: ExecutionEngineView()) {
                        HStack {
                            SettingsLabel("JIT", "bolt.fill", .yellow)
                            Spacer()
                            Text(JITPresentation(report: LRRuntimeBridge.jitStatusReport() as? [String: Any] ?? [:]).state.title).font(.caption).foregroundColor(.secondary)
                        }
                    }
                }
            }
            Section("输入与控制") {
                NavigationLink(destination: TerminalSettingsView()) { SettingsLabel("终端与键盘", "keyboard.fill", .gray) }
            }
            Section("Linux 环境") {
                NavigationLink(destination: LinuxUsersView()) { SettingsLabel("Linux 用户", "person.2.fill", .blue) }
                NavigationLink(destination: ApplicationGridView(manager: manager, run: run)) { SettingsLabel("应用启动器", "square.grid.2x2.fill", .indigo) }
                NavigationLink(destination: FileSharingView(environment: activeEnvironment, manager: manager, share: $share)) { SettingsLabel("文件共享", "folder.fill", .cyan) }
                NavigationLink(destination: DevicesView()) { SettingsLabel("设备", "cable.connector", .orange) }
                NavigationLink(destination: NetworkDiagnosticsView()) { SettingsLabel("网络", "network", .blue) }
            }
            Section("存储与维护") {
                NavigationLink(destination: StorageManagementView(environments: manager.environments)) { SettingsLabel("存储", "internaldrive.fill", .gray) }
                Button { LRRuntimeBridge.exportDesktopReport { url in if let url { share = ExportItem(url: url) } } } label: { SettingsLabel("导出桌面报告", "doc.text.magnifyingglass", .brown) }.foregroundColor(.primary)
            }
            Section {
                Toggle(isOn: $developerMode) { SettingsLabel("开发者模式", "hammer.fill", .gray) }
                if developerMode {
                    Toggle(isOn: $autoStartRuntime) { SettingsLabel("启动时启动运行时", "power", .green) }.onChange(of: autoStartRuntime) { UserDefaults.standard.set($0, forKey: "LinuxRunnerRuntimeAutoStart") }
                    NavigationLink(destination: ExecutionEngineView()) { SettingsLabel("执行引擎（JIT）", "bolt.fill", .yellow) }
                    Toggle(isOn: $memoryPCFusion) { SettingsLabel("内存分派融合", "memorychip.fill", .teal) }
                    Button { diagnostics = true } label: { SettingsLabel("运行时诊断", "stethoscope", .pink) }.foregroundColor(.primary)
                    Button(action: openGUITest) { SettingsLabel("独立 GUI 测试", "rectangle.dashed", .gray) }.foregroundColor(.primary).disabled(!LRRuntimeBridge.isRunning())
                }
            } header: { Text("高级") } footer: {
                if developerMode { Text("内存分派融合：自 build 884 起默认开启。完全关闭并重新打开 LinuxRunner 后生效。使用同一 Asbestos 引擎，但每次内存访问的分派步骤更少（Mac 上 Python 和 Node 启动快 4-5%，ABI 测试和浏览器测试均通过）。若某个应用出现异常，可关闭它以恢复原有的内存分派路径。") }
            }
            Section("关于") {
                NavigationLink(destination: UpdatesView()) {
                    HStack {
                        SettingsLabel("更新", "arrow.down.circle.fill", .blue)
                        Spacer()
                        if updates.updateAvailable {
                            Text(updates.release?.version ?? "New").font(.caption.weight(.semibold)).foregroundColor(.white)
                                .padding(.horizontal, 8).padding(.vertical, 3).background(Capsule().fill(Color.red))
                        }
                    }
                }
                NavigationLink(destination: LinuxRunnerAboutView()) { SettingsLabel("关于 LinuxRunner", "info.circle.fill", .blue) }
            }
        }.listStyle(.insetGrouped).navigationTitle("设置")
        .onAppear { updates.checkIfDue() }
    }
    private func openTerminal(_ environment: LinuxEnvironment) {
        guard manager.active(environment) else { return }
        if terminal.sessionTerminalUUID == nil { terminal.loadViewIfNeeded(); terminal.startNewSession() }
        session = TerminalPresentation(controller: terminal)
    }
    private func run(_ application: LinuxApplication) {
        do {
            try application.validate()
            guard LRRuntimeBridge.isRunning() else { manager.error = LRRuntimeBridge.runtimeStatus(); return }
            if application.displayMode == .application {
                _ = LRRuntimeBridge.desktopTraceBegin("应用启动器")
                let launch: [String: Any] = ["requestID": UUID().uuidString, "executable": application.command, "arguments": application.arguments,
                    "directory": application.workingDirectory, "environment": application.environment ?? [:]]
                graphical = GraphicalRequest(desktop: true, launch: launch)
                return
            }
            let controller = LRRuntimeBridge.terminal(forCommand:[application.command] + application.arguments, directory: application.workingDirectory)
            session = TerminalPresentation(controller: controller)
        } catch { manager.error = error.localizedDescription }
    }
    private func environmentDetail(_ environment: LinuxEnvironment) -> some View {
        let active = manager.active(environment)
        return List {
            Section {
                HStack(spacing: 14) {
                    DistroBadge(distributionID: environment.flavor ?? environment.distributionID, size: 54)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(environment.name).font(.title3.weight(.semibold))
                        Text("\(environment.distribution) \(environment.rootfsVersion) · ARM64").font(.subheadline).foregroundColor(.secondary)
                        HStack(spacing: 6) {
                            if active { StatusChip(text: "Active", color: .green) }
                            else if LRRuntimeBridge.nextRootName() == environment.rootfsName { StatusChip(text: "下次启动", color: .accentColor) }
                            else { StatusChip(text: "已安装", color: .secondary) }
                            Text(manager.size(environment)).font(.caption).foregroundColor(.secondary)
                        }
                    }
                }.padding(.vertical, 4)
                if active {
                    Button { openTerminal(environment) } label: { Label("打开终端", systemImage: "terminal") }
                } else {
                    Button {
                        LRRuntimeBridge.setNextRootName(environment.rootfsName)
                        manager.error = "\(environment.name) 将在下次启动。请从应用切换器中关闭 LinuxRunner，然后重新打开。文件会保留。"
                    } label: { Label("下次启动时使用", systemImage: "arrow.uturn.right.circle") }
                }
            }
            Section("管理") {
                if active {
                    NavigationLink(destination: DesktopEnvironmentView()) {
                        Label { HStack { Text("桌面"); Spacer(); Text(desktopName(environment) ?? "LinuxRunner 桌面").foregroundColor(.secondary) } } icon: { Image(systemName: "macwindow") }
                    }
                    NavigationLink(destination: PackageView(environment: environment, manager: manager, run: run)) { Label("应用与软件包", systemImage: "shippingbox") }
                    NavigationLink(destination: LinuxUsersView()) { Label("Linux 用户", systemImage: "person.2") }
                }
                NavigationLink(destination: files(environment)) { Label("文件", systemImage: "folder") }
                NavigationLink(destination: StorageManagementView(environments: manager.environments)) { Label("存储", systemImage: "internaldrive") }
                if !active { Text("此发行版运行期间可以管理桌面、软件包和用户。").font(.caption).foregroundColor(.secondary) }
            }
            Section {
                Button {
                    UserDefaults.standard.set(environment.distributionID ?? "alpine", forKey: "LinuxRunnerSetup.distribution")
                    UserDefaults.standard.set(environment.rootfsName, forKey: "LinuxRunnerSetup.root")
                    LRRuntimeBridge.setNextRootName(environment.rootfsName)
                    setupStep = active ? "account" : "relaunch"
                    setup = true
                } label: { Label("继续安装 / 修复", systemImage: "wrench.and.screwdriver") }
            } footer: { Text("重新运行账户和桌面设置，不会删除文件。软件包检查在“应用与软件包”中。") }
            Section("高级") {
                DisclosureGroup("安装详情") {
                    detailRow("主目录", environment.homePath)
                    if let state = environment.installationState { detailRow("安装", state) }
                    if let result = environment.lastBootResult { detailRow("上次启动结果", result) }
                    if let gui = environment.guiAvailability { detailRow("图形", gui) }
                    if let desktop = environment.desktopAvailability { detailRow("桌面", desktop) }
                    detailRow("Created", environment.createdAt.formatted(date: .abbreviated, time: .shortened))
                    if let last = environment.lastBootedAt { detailRow("上次启动", last.formatted(date: .abbreviated, time: .shortened)) }
                }
                DisclosureGroup("Launchers") {
                    ForEach(manager.environments.first(where: { $0.id == environment.id })?.applications ?? []) { app in
                        Button { run(app) } label: { VStack(alignment: .leading) { Text(app.name); Text(([app.command] + app.arguments).joined(separator: " ")).font(.caption).foregroundColor(.secondary) } }
                            .disabled(!active).accessibilityIdentifier("run-\(app.name)")
                    }
                    NavigationLink("创建启动器", destination: LauncherEditor { manager.add(application: $0, to: environment) })
                    if active && !manager.detected.isEmpty { ForEach(manager.detected) { app in Button(app.name) { run(app) } } }
                }
            }
            Section {
                Button(role: .destructive) { pendingDistributionDeletion = environment } label: { Label("删除发行版…", systemImage: "trash") }
                    .disabled(manager.busy || LRRuntimeBridge.environmentDeletionUnavailableReason(environment.rootfsName) != nil)
            } footer: {
                Text(LRRuntimeBridge.environmentDeletionUnavailableReason(environment.rootfsName) ?? "删除此发行版的软件包和文件。请先导出重要文件。")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(environment.name).navigationBarTitleDisplayMode(.inline)
    }
    private func detailRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) { Text(title).foregroundColor(.secondary); Spacer(); Text(value).multilineTextAlignment(.trailing).textSelection(.enabled) }.font(.callout)
    }
    private func files(_ environment: LinuxEnvironment) -> some View {
        ExchangeFilesView(environment: environment, manager: manager, share: $share)
    }
    private func transfer(result: Result<[URL], Error>, root: String) {
        do {
            guard let source = try result.get().first else { return }
            manager.busy = true
            Task.detached {
                do { try LRRuntimeBridge.importSharedFile(source, relative: "", root: root, control: LRTransferControl()) }
                catch { await MainActor.run { manager.error = error.localizedDescription } }
                await MainActor.run { manager.busy = false; manager.refresh() }
            }
        } catch { manager.error = error.localizedDescription }
    }
}

struct GraphicalRequest: Identifiable {
    static var lastTraced: UUID?
    let id = UUID()
    let desktop: Bool
    let launch: [String: Any]?
}

/// Embeds a long-lived UIKit controller (the desktop viewer, the terminal) in
/// SwiftUI. The same controller is shown again after its cover was dismissed
/// (Home, then back to the desktop). Handing SwiftUI that instance directly
/// left it attached to the torn-down previous container, and UIKit showed a
/// black screen instead of it. A fresh container per presentation detaches it
/// from any earlier parent first and embeds it as a proper child.
struct NativeController: UIViewControllerRepresentable {
    let controller: UIViewController
    func makeUIViewController(context: Context) -> UIViewController { NativeContainer(embedding: controller) }
    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        (uiViewController as? NativeContainer)?.embedIfNeeded()
    }
    static func dismantleUIViewController(_ uiViewController: UIViewController, coordinator: ()) {
        (uiViewController as? NativeContainer)?.release()
    }
}

final class NativeContainer: UIViewController {
    private let child: UIViewController
    init(embedding child: UIViewController) { self.child = child; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        embedIfNeeded()
    }
    func embedIfNeeded() {
        guard isViewLoaded, child.parent !== self else { return }
        if child.parent != nil || child.view.superview != nil {
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
        }
        addChild(child)
        child.view.frame = view.bounds
        child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(child.view)
        child.didMove(toParent: self)
    }
    func release() {
        guard child.parent === self else { return }
        child.willMove(toParent: nil)
        child.view.removeFromSuperview()
        child.removeFromParent()
    }
    override var childForStatusBarHidden: UIViewController? { child }
    override var childForStatusBarStyle: UIViewController? { child }
    override var childForHomeIndicatorAutoHidden: UIViewController? { child }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { child.supportedInterfaceOrientations }
}

struct TerminalScreen: View {
    let controller: TerminalViewController
    @Environment(\.dismiss) private var dismiss
    private var distributionName: String {
        let root = LRRuntimeBridge.activeRootName()
        let catalog = try? EnvironmentCatalog.read(LRRuntimeBridge.catalogURL())
        return catalog?.environments.first(where: { $0.rootfsName == root })?.name ?? "Linux"
    }
    var body: some View {
        // Minimal chrome: true black and one blue Done (font size is in Settings).
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button("完成") { dismiss() }.font(.body.weight(.semibold)).foregroundColor(.accentColor)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            NativeController(controller: controller)
        }.background(Color.black.ignoresSafeArea())
         .onAppear { currentTerminalViewController = controller }
         .onDisappear {
             if currentTerminalViewController === controller { currentTerminalViewController = nil }
         }
    }
}

enum SetupAutoPresentation { static var shown = false }

struct CreateEnvironmentView: View {
    var create: (String) -> Void
    @State private var name = "Alpine Linux"
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationView {
            Form {
                TextField("环境名称", text: $name)
                Text("来自已验证内置镜像的 Alpine 3.24.2 ARM64。")
                Button("创建环境") { create(name.trimmingCharacters(in: .whitespacesAndNewlines)); dismiss() }
            }.navigationTitle("新建环境").toolbar { Button("取消") { dismiss() } }
        }.navigationViewStyle(.stack)
    }
}

struct LauncherEditor: View {
    var save: (LinuxApplication) -> Void
    @State private var name = ""
    @State private var command = "/usr/bin/python3"
    @State private var arguments = "[]"
    @State private var directory = "/root"
    @State private var displayMode = LinuxDisplayMode.terminal
    @State private var environment = "{}"
    @State private var graphicsMode = ""
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        Form {
            TextField("名称", text: $name)
            TextField("可执行文件的绝对路径", text: $command).autocorrectionDisabled().textInputAutocapitalization(.never)
            TextField("以 JSON 数组表示的参数", text: $arguments).autocorrectionDisabled().textInputAutocapitalization(.never)
            Text("示例：[\"--version\"]。每个字符串是一个参数；不会进行 shell 展开。").font(.caption)
            TextField("工作目录", text: $directory).autocorrectionDisabled().textInputAutocapitalization(.never)
            Picker("打开方式", selection: $displayMode) {
                Text("原生终端").tag(LinuxDisplayMode.terminal)
                Text("Linux 图形窗口").tag(LinuxDisplayMode.application)
            }
            if displayMode == .application {
                TextField("以 JSON 对象表示的环境变量", text: $environment).autocorrectionDisabled().textInputAutocapitalization(.never)
                Text("每个图形会话都会设置 DISPLAY 和 Xauthority。启动 X11 应用前请先安装 GUI 支持。").font(.caption)
                Picker("渲染器", selection: $graphicsMode) {
                    Text("设置默认").tag("")
                    Text("软件渲染（Mesa）").tag("software")
                    Text("GPU 驻留 Metal · 实验性").tag("mesa-metal-resident")
                    Text("Metal 校验 · 诊断").tag("mesa-metal-verify")
                }
                Text("“跟随设置”会使用“设置 › 图形”中的选项。GPU 模式适用于 Debian、Fedora 和 Arch Linux ARM；不支持的操作仍由软件渲染，无法启动的 GPU 模式会自动回退到软件渲染。").font(.caption)
            }
            Button("保存启动器") {
                do {
                    let args = try JSONDecoder().decode([String].self, from: Data(arguments.utf8))
                    var app = LinuxApplication(name: name, command: command, arguments: args, workingDirectory: directory)
                    app.displayMode = displayMode
                    if displayMode == .application {
                        app.environment = try JSONDecoder().decode([String: String].self, from: Data(environment.utf8))
                        var launchEnvironment = app.environment ?? [:]
                        // Empty: follow the session default chosen in Settings › Graphics.
                        launchEnvironment["LR_GUI_GPU_MODE"] = graphicsMode.isEmpty ? nil : graphicsMode
                        app.environment = launchEnvironment
                    }
                    try app.validate(); save(app); dismiss()
                } catch { self.error = error.localizedDescription }
            }
            if let error { Text(error).foregroundColor(.red) }
        }.navigationTitle("创建启动器")
    }
}

/// Curated applications with their real Debian package names. Status reflects recorded
/// test evidence only (docs/reports); nothing here is advertised beyond what was tested.
struct CatalogApplication: Identifiable {
    enum Evidence: String { case verified = "已在 Mac 上验证", partial = "部分可用", experimental = "实验性", untested = "未测试"
        var color: Color { switch self { case .verified: return .green; case .partial: return .orange; case .experimental: return .blue; case .untested: return .secondary } } }
    let package: String, name: String, executable: String, category: String, summary: String, evidence: Evidence, note: String
    var id: String { package }
    static let debian: [CatalogApplication] = [
        .init(package: "blender", name: "Blender", executable: "blender", category: "图形", summary: "三维创作套件", evidence: .experimental, note: "可在 iPhone 15 Pro 上启动（首次启动需要几分钟）。可尝试“设置 › 图形 › GPU 驻留 Metal”。"),
        .init(package: "firefox-esr", name: "Firefox ESR", executable: "firefox-esr", category: "Internet", summary: "网页浏览器", evidence: .experimental, note: "Mac 上多标签浏览通过测试；Firefox 偶尔在退出时异常中止。使用软件渲染。"),
        .init(package: "geany", name: "Geany", executable: "geany", category: "Development", summary: "轻量级 IDE", evidence: .verified, note: "在自动化 Mac 测试中可打开、编辑和保存。"),
        .init(package: "mousepad", name: "Mousepad", executable: "mousepad", category: "Accessories", summary: "文本编辑器", evidence: .verified, note: ""),
        .init(package: "featherpad", name: "FeatherPad", executable: "featherpad", category: "Accessories", summary: "Qt 文本编辑器", evidence: .verified, note: ""),
        .init(package: "xfce4-terminal", name: "Xfce 终端", executable: "xfce4-terminal", category: "System", summary: "终端模拟器", evidence: .verified, note: ""),
        .init(package: "thunar", name: "Thunar", executable: "thunar", category: "System", summary: "文件管理器", evidence: .verified, note: ""),
        .init(package: "gnumeric", name: "Gnumeric", executable: "gnumeric", category: "Office", summary: "Spreadsheet", evidence: .verified, note: ""),
        .init(package: "abiword", name: "AbiWord", executable: "abiword", category: "Office", summary: "文字处理器", evidence: .partial, note: "可启动和编辑；退出尚未完全验证。"),
        .init(package: "zathura", name: "Zathura", executable: "zathura", category: "Office", summary: "文档查看器", evidence: .verified, note: ""),
        .init(package: "qpdfview", name: "qpdfview", executable: "qpdfview", category: "Office", summary: "PDF 查看器", evidence: .verified, note: ""),
        .init(package: "qalculate-qt", name: "Qalculate!", executable: "qalculate-qt", category: "Accessories", summary: "Calculator", evidence: .verified, note: ""),
        .init(package: "galculator", name: "Galculator", executable: "galculator", category: "Accessories", summary: "Calculator", evidence: .partial, note: "可用；关闭窗口尚未完全验证。"),
        .init(package: "ristretto", name: "Ristretto", executable: "ristretto", category: "图形", summary: "图像查看器", evidence: .partial, note: "可用；关闭窗口尚未完全验证。"),
        .init(package: "feh", name: "feh", executable: "feh", category: "图形", summary: "图像查看器", evidence: .verified, note: ""),
        .init(package: "libreoffice", name: "LibreOffice", executable: "libreoffice", category: "Office", summary: "办公套件", evidence: .untested, note: "安装体积较大；尚未纳入自动测试。"),
        .init(package: "gimp", name: "GIMP", executable: "gimp", category: "图形", summary: "图像编辑器", evidence: .untested, note: "尚未纳入自动测试。"),
        .init(package: "inkscape", name: "Inkscape", executable: "inkscape", category: "图形", summary: "矢量图形编辑器", evidence: .untested, note: "尚未纳入自动测试。"),
    ]
}
private struct CatalogRow: View {
    let item: CatalogApplication
    let installed: LinuxApplication?
    let enabled: Bool
    var install: () -> Void
    var launch: (LinuxApplication) -> Void
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) { Text(item.name).font(.headline); Text(item.evidence.rawValue).font(.caption2.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 2).foregroundColor(item.evidence.color).overlay(Capsule().stroke(item.evidence.color.opacity(0.6))) }
                Text(item.category + " · " + item.summary).font(.caption).foregroundColor(.secondary)
                if !item.note.isEmpty { Text(item.note).font(.caption2).foregroundColor(.secondary) }
            }
            Spacer()
            if let app = installed { Button("打开") { launch(app) }.buttonStyle(.borderedProminent) }
            else { Button("安装", action: install).buttonStyle(.bordered).disabled(!enabled) }
        }.padding(.vertical, 4).accessibilityElement(children: .combine)
    }
}
struct PackageView: View {
    let environment: LinuxEnvironment
    @ObservedObject var manager: EnvironmentManager
    var run: (LinuxApplication) -> Void
    @State private var query = ""
    @State private var packages: [LinuxPackageRecord] = []
    @State private var previousResult = ""
    @State private var resultReadID: UUID?
    @State private var resultsVisible = false
    @State private var details = ""
    @State private var log = ""
    @State private var status = "未请求软件包操作"
    @State private var pendingOperation: String?
    @State private var showConfirmation = false
    @State private var error: String?
    @State private var share: ExportItem?
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    private var enabled: Bool { manager.active(environment) }
    private var apps: [LinuxApplication] { enabled ? manager.graphical : [] }
    private var support: URL { LRRuntimeBridge.exchangeURL(environment.rootfsName).appendingPathComponent(".linuxrunner/gui") }
    var body: some View {
        Form {
            Section("发行版") {
                Text(environment.distribution + " · " + environment.architecture)
                Text(enabled ? "所有操作都使用当前运行环境真实的软件包管理器。" : "将此环境设为下次启动使用的环境，然后重新打开 LinuxRunner。").font(.caption)
                Text(status).font(.caption).textSelection(.enabled)
                if environment.distributionID == "steamos" { Text("实验性 SteamOS 镜像：可以查看已安装的软件包，但未启用软件源更新和软件包变更。").font(.caption) }
            }
            if environment.distributionID == "debian" {
                Section {
                    ForEach(CatalogApplication.debian.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.package.contains(query.lowercased()) }) { item in
                        CatalogRow(item: item, installed: apps.first { ($0.command as NSString).lastPathComponent == item.executable }, enabled: enabled,
                                   install: { query = item.package; confirm("install") }, launch: run)
                    }
                } header: { Text("应用目录") } footer: {
                    Text("已验证：通过 LinuxRunner 的自动化 Mac 测试。部分可用：存在已知缺口但可用。实验性：测试中可用，仍有未解决问题。未测试：尚无测试证据。安装会在 Linux 终端中使用发行版自身的软件包管理器。")
                }
            }
            Section("软件包") {
                Button("已安装软件包") { execute("installed") }
                Button("刷新软件源索引") { execute("update") }
                Button("可用更新") { execute("updates") }
                TextField("软件包名称或搜索关键词", text: $query).autocorrectionDisabled().textInputAutocapitalization(.never)
                Button("搜索") { execute("search") }.disabled(environment.distributionID == "steamos" || !PackageOperation.validName(query))
                Button("软件包详情") { execute("details") }.disabled(!PackageOperation.validName(query))
                Button("安装软件包") { confirm("install") }.disabled(environment.distributionID == "steamos" || !PackageOperation.validName(query))
                Button("查看软件包升级") { confirm("upgrade") }.disabled(environment.distributionID == "steamos" || !PackageOperation.validName(query))
                Button("查看卸载", role: .destructive) { confirm("remove") }.disabled(environment.distributionID == "steamos" || !PackageOperation.validName(query))
                Text("输出、依赖方案和进度会在 Linux 终端中显示。卸载会在终端中请求确认。完成后关闭终端，再刷新已安装列表。配置过程中取消可能需要使用修复中心。").font(.caption)
            }.disabled(!enabled)
            if !packages.isEmpty {
                Section("软件包操作结果") {
                    ForEach(packages) { package in
                        Button { query = package.name; execute("details") } label: {
                            VStack(alignment: .leading) {
                                Text(package.name).font(.headline)
                                Text([package.version, package.architecture, package.status].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption)
                                if !package.summary.isEmpty { Text(package.summary).font(.caption) }
                            }
                        }.disabled(!enabled)
                    }
                }
            }
            if !details.isEmpty { Section("软件包详情") { Text(details).font(.caption).textSelection(.enabled) } }
            Section("已安装的图形应用") {
                Button("刷新应用") { loadApplications() }
                if manager.discovering { ProgressView("正在刷新应用…") }
                ForEach(apps) { app in Button("启动 " + app.name) { run(app) } }
                Text("从此环境的桌面快捷方式中检测到；被检测到并不保证运行时兼容。没有桌面快捷方式的程序请使用“创建启动器”。").font(.caption)
            }.disabled(!enabled)
            Section("修复中心") {
                Button("诊断软件包状态") { execute("diagnose") }
                Button("检查依赖") { execute("dependencies") }
                if environment.distributionID == "debian" { Button("配置中断的 Debian 软件包") { confirm("configure") } }
                Button("检查 / 修复软件包状态") { confirm("repair") }.disabled(environment.distributionID == "steamos")
                Button("重置图形会话") { LRRuntimeBridge.resetGraphicalSessions(); manager.refresh() }
                Text("修复会运行发行版原生的维护者脚本，并在 Linux 内保存软件包数据库的元数据检查点。它不是完整快照，也不会自动回滚。APT 依赖修复会在更改软件包前请求确认。安全的诊断方式：先执行“诊断”和“检查依赖”，再修复。").font(.caption)
            }.disabled(!enabled)
            Section("诊断") {
                if !log.isEmpty { Text(log).font(.system(.caption, design: .monospaced)).textSelection(.enabled) }
                Button("导出诊断报告") {
                    do { share = ExportItem(url: try LRRuntimeBridge.exportFullDiagnosticBundle()) } catch { self.error = error.localizedDescription }
                }
            }
            if let error { Text(error).foregroundColor(.red) }
        }.navigationTitle("Linux 应用管理器")
        .onAppear { resultsVisible = true; readResults(); loadApplications() }.onReceive(timer) { _ in readResults() }
        .onDisappear { resultsVisible = false; resultReadID = nil }
        .onChange(of: environment.rootfsName) { _ in
            resultReadID = nil; packages = []; details = ""; log = ""; previousResult = ""
            status = "未请求软件包操作"; readResults(); loadApplications()
        }
        .confirmationDialog("确认软件包操作", isPresented: $showConfirmation, titleVisibility: .visible) {
            Button("在 Linux 终端中继续") { if let operation = pendingOperation { execute(operation) } }
            Button("取消", role: .cancel) {}
        } message: {
            Text(pendingOperation == "install" ? "将 \(query) 及其依赖安装到 \(environment.name)？Arch 还会同步并升级整个系统以保持滚动依赖一致，终端中会另有 pacman 确认。" : pendingOperation == "upgrade" ? "查看 \(query) 及其依赖的升级。Arch 需要一致的系统升级，并会在确认前于 pacman 中显示该事务；Debian、Fedora 和 Alpine 只升级指定的软件包。" : pendingOperation == "remove" ? "查看在 \(environment.name) 中卸载 \(query)。终端会列出受影响的软件包并在删除前询问。不会执行 purge 或 autoremove。" : environment.distributionID == "fedora" ? "重新检查 Fedora RPM 数据库和依赖关系。此检查只报告仍存在的不一致，不会自动重建数据库或替换软件包。" : "在 \(environment.name) 中运行软件包配置/修复。维护者脚本可能会修改系统配置。会先保存元数据检查点；这不会还原任意的文件系统改动。")
        }
        .sheet(item: $share) { ShareView(item: $0) }
    }
    private func confirm(_ operation: String) { pendingOperation = operation; showConfirmation = true }
    private func execute(_ operation: String) {
        do {
            guard enabled, LRRuntimeBridge.activeRootName() == environment.rootfsName else { throw EnvironmentError.invalidMetadata }
            _ = try LRRuntimeBridge.prepareApplicationSupport()
            let command = try PackageOperation.command(operation, value: query)
            LRRuntimeBridge.logCategory("PACKAGE", event: "operation=\(operation) root=\(environment.rootfsName) requested")
            run(LinuxApplication(name: "软件包 " + operation, command: command[0], arguments: Array(command.dropFirst()), workingDirectory: "/root"))
        } catch { self.error = error.localizedDescription }
    }
    private func loadApplications() {
        // Reuse the root-scoped asynchronous discovery shared by the library.
        // Do not rescan guest desktop files/icons on the UI thread here.
        manager.refresh()
    }
    private func readResults() {
        guard resultsVisible && resultReadID == nil else { return }
        let request = UUID(), folder = support
        resultReadID = request
        DispatchQueue.global(qos: .utility).async {
            func read(_ name: String, _ bytes: UInt) -> String {
                LRRuntimeBridge.boundedDiagnosticTail(folder.appendingPathComponent(name), maxBytes: bytes)
            }
            let records = LinuxPackageRecord.parse(read("package-state.tsv", 262144))
            let detailText = read("package-details.txt", 16384)
            let logText = LRRuntimeBridge.redactDiagnosticText(read("package-operation.log", 8192), application: false)
            let code = read("package-result", 128).trimmingCharacters(in: .whitespacesAndNewlines)
            #if targetEnvironment(simulator)
            NotificationCenter.default.post(name: Notification.Name("LRSimulatorPackageResultRead"), object: nil, userInfo: ["mainThread": Thread.isMainThread, "records": records.count])
            #endif
            DispatchQueue.main.async {
                // Closing the screen or changing its environment invalidates
                // old reads; they cannot publish results into another view.
                guard resultReadID == request else { return }
                resultReadID = nil; packages = records; details = detailText; log = logText
                if code != previousResult { previousResult = code; if code == "0" { loadApplications() } }
                if code == "running" { status = "操作正在运行或已中断；请查看终端或“诊断软件包状态”。" }
                else if !code.isEmpty { status = code == "0" ? "上次软件包操作已完成（退出码 0）" : "上次操作失败（退出码 \(code)）；请查看日志和修复中心。" }
            }
        }
    }
}

struct ExportItem: Identifiable { let id = UUID(); let url: URL }
struct ShareView: UIViewControllerRepresentable {
    let item: ExportItem
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [item.url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in LRRuntimeBridge.deleteExport(item.url) }
        return controller
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// One entry point reuses both the guarded exchange and existing Files bookmarks.
private struct FileSharingView: View {
    let environment: LinuxEnvironment?
    @ObservedObject var manager: EnvironmentManager
    @Binding var share: ExportItem?
    @State private var folders: [[String: String]] = LRRuntimeBridge.sharedFolders()
    @State private var picking = false
    @State private var message: String?
    @State private var pendingRemoval: [String: String]?
    @State private var checks: [String: String] = [:]
    @State private var checking: String?
    @Environment(\.openURL) private var openURL
    private static let appFolderKey = "\u{1}app"

    /// One line from a check: whether Linux and iOS read, wrote and saw the same files.
    private func verdict(_ summary: String) -> (ok: Bool, text: String) {
        if summary.contains("未运行") { return (false, "启动 Linux 后检查") }
        let failed = summary.contains("=failed") || summary.contains("=NO") || summary.contains("未完成") || summary.contains("exists=0")
        return failed ? (false, "发现问题，请查看详情") : (true, "双向读取、写入和重命名均正常")
    }
    private func checkButton(_ key: String, run: @escaping (@escaping (String) -> Void) -> Void) -> some View {
        Button {
            checking = key
            run { summary in checks[key] = summary; checking = nil }
        } label: {
            Label(checking == key ? "正在检查…" : "Check", systemImage: "checkmark.shield")
        }
        .disabled(checking != nil || !LRRuntimeBridge.isRunning())
    }
    @ViewBuilder private func result(_ key: String) -> some View {
        if let summary = checks[key] {
            let v = verdict(summary)
            Label(v.text, systemImage: v.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill").font(.footnote.weight(.medium)).foregroundColor(v.ok ? .green : .orange)
            if !v.ok { LRMoreInfo(title: "详情") { Text(summary).font(.caption.monospaced()).textSelection(.enabled) } }
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                if let environment {
                    // The app's own shared folder, visible in the Files app and in Linux.
                    let iosURL = LRRuntimeBridge.sharedExchangeURL(environment.rootfsName)
                    LRCard(title: "LinuxRunner 共享", symbol: "folder.fill", colors: [.cyan, .blue], value: LRRuntimeBridge.isRunning() ? "Mounted" : "Linux 运行时") {
                        VStack(alignment: .leading, spacing: 8) {
                            Label { Text("/mnt/LinuxRunnerShared  ·  ~/Shared").font(.caption.monospaced()).textSelection(.enabled) } icon: { Image(systemName: "terminal") }
                            Label { Text("文件 › 我的 iPhone › LinuxRunner › Shared › \(environment.rootfsName)").font(.caption).textSelection(.enabled) } icon: { Image(systemName: "folder") }
                        }.foregroundStyle(.secondary)
                        HStack(spacing: 10) {
                            Button {
                                try? FileManager.default.createDirectory(at: iosURL, withIntermediateDirectories: true)
                                if let url = URL(string: "shareddocuments://" + iosURL.path) { openURL(url) }
                            } label: { Label("文件", systemImage: "arrow.up.forward.app").lineLimit(1) }
                            .accessibilityLabel("在“文件”中打开")
                            .buttonStyle(.borderedProminent)
                            NavigationLink(destination: ExchangeFilesView(environment: environment, manager: manager, share: $share)) { Label("浏览", systemImage: "list.bullet") }
                                .buttonStyle(.bordered)
                            checkButton(Self.appFolderKey) { done in LRRuntimeBridge.checkAppSharedFolder(done) }.buttonStyle(.bordered)
                        }.font(.subheadline.weight(.semibold)).controlSize(.small)
                        result(Self.appFolderKey)
                    }
                } else {
                    LRCard(title: "LinuxRunner 共享", symbol: "folder.fill", colors: [.cyan, .blue]) {
                        Text("请先安装或选择一个 Linux 环境。").font(.subheadline).foregroundStyle(.secondary)
                    }
                }

                // Folders from the Files app: iCloud Drive, On My iPhone, USB drives, servers.
                LRCard(title: "来自“文件”的文件夹", symbol: "externaldrive.fill.badge.plus", colors: [.orange, .pink], value: folders.isEmpty ? nil : "\(folders.count)") {
                    if folders.isEmpty {
                        Text("从“文件”App 关联任意文件夹（iCloud 云盘、U 盘、服务器）。Linux 中可在 /mnt/<名称> 访问。").font(.subheadline).foregroundStyle(.secondary)
                    }
                    ForEach(folders, id: \.self) { folder in
                        let name = folder["name"] ?? "", available = folder["available"] == "yes"
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                Image(systemName: available ? "folder.fill" : "exclamationmark.triangle.fill").foregroundColor(available ? .accentColor : .orange)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(folder["displayName"] ?? name).font(.subheadline.weight(.semibold))
                                    Text(folder["mountPoint"] ?? "").font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                                }
                                Spacer()
                                LRStatusPill(text: available ? "Linked" : "Unavailable", color: available ? .green : .orange)
                            }
                            if !available { Text("文件夹已移动、已断开或访问权限被撤销。请重新连接，或移除后再次添加。").font(.caption).foregroundStyle(.orange) }
                            HStack(spacing: 10) {
                                checkButton(name) { done in LRRuntimeBridge.checkSharedFolder(name, completion: done) }
                                Button(role: .destructive) { pendingRemoval = folder } label: { Label("删除", systemImage: "minus.circle") }
                            }.buttonStyle(.bordered).controlSize(.small).font(.caption.weight(.semibold))
                            result(name)
                        }
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(.tertiarySystemGroupedBackground)))
                    }
                    Button { picking = true } label: { Label("添加文件夹…", systemImage: "folder.badge.plus").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent).disabled(!LRRuntimeBridge.isRunning())
                    if !LRRuntimeBridge.isRunning() { Text("启动 Linux 后即可添加文件夹。").font(.caption).foregroundStyle(.secondary) }
                    if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                    LRMoreInfo { Text("Linux 程序会在“文件”允许的范围内读写该文件夹；新文件属于默认 Linux 用户。iCloud 文件在打开时会下载。移除链接绝不会删除文件。") }
                }

                if let environment {
                    LRCard(title: "导入与导出", symbol: "arrow.up.arrow.down", colors: [.green, .mint]) {
                        VStack(spacing: 6) {
                            NavigationLink(destination: ExchangeFilesView(environment: environment, manager: manager, share: $share)) {
                                LRNavRow(title: "导入文件", subtitle: "将 iOS 中的文件复制到 Linux", symbol: "square.and.arrow.down", colors: [.blue, .cyan])
                            }
                            Divider()
                            NavigationLink(destination: ExchangeFilesView(environment: environment, manager: manager, share: $share)) {
                                LRNavRow(title: "导出文件", subtitle: "将 Linux 文件或文件夹（ZIP）保存到“文件”", symbol: "square.and.arrow.up", colors: [.purple, .indigo])
                            }
                        }.buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 12).padding(.bottom, 96)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("文件共享").navigationBarTitleDisplayMode(.inline)
        .onAppear { folders = LRRuntimeBridge.sharedFolders() }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                do { try LRRuntimeBridge.addSharedFolder(url); folders = LRRuntimeBridge.sharedFolders(); message = "链接于 " + (folders.first { $0["path"] == url.path }?["mountPoint"] ?? "/mnt") + "." }
                catch { message = error.localizedDescription }
            case .failure(let error): message = error.localizedDescription
            }
        }
        .alert("移除链接的文件夹？", isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })) {
            Button("取消", role: .cancel) { pendingRemoval = nil }
            Button("删除", role: .destructive) { if let name = pendingRemoval?["name"] { LRRuntimeBridge.removeSharedFolder(name) }; pendingRemoval = nil; folders = LRRuntimeBridge.sharedFolders() }
        } message: { Text("Linux 程序将无法访问 \(pendingRemoval?["mountPoint"] ?? "此文件夹")。文件夹中的文件不会被删除。") }
    }
}
private struct DesktopFileSharingDestination: View {
    @StateObject private var manager = EnvironmentManager()
    @State private var share: ExportItem?
    var body: some View { FileSharingView(environment: manager.environments.first { $0.rootfsName == LRRuntimeBridge.activeRootName() }, manager: manager, share: $share).sheet(item: $share) { ShareView(item: $0) } }
}

private struct SharedFileEntry: Identifiable {
    let name: String
    let directory: Bool
    let bytes: Int64
    var id: String { name }
}
private struct SaveToFilesPicker: UIViewControllerRepresentable {
    let url: URL
    let complete: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(complete) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let complete: () -> Void
        init(_ complete: @escaping () -> Void) { self.complete = complete }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { complete() }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { complete() }
    }
}
struct ExchangeFilesView: View {
    let environment: LinuxEnvironment
    @ObservedObject var manager: EnvironmentManager
    @Binding var share: ExportItem?
    let relative: String
    @State private var entries: [SharedFileEntry] = []
    @State private var importer = false
    @State private var creatingFolder = false
    @State private var folderName = ""
    @State private var failure: String?
    @State private var operation: LRTransferControl?
    @State private var progress: [String: NSNumber] = [:]
    @State private var save: ExportItem?
    @State private var snapshot: URL?
    @State private var selected: SharedFileEntry?
    private let tick = Timer.publish(every: 0.3, on: .main, in: .common).autoconnect()
    init(environment: LinuxEnvironment, manager: EnvironmentManager, share: Binding<ExportItem?>, relative: String = "") {
        self.environment = environment; self.manager = manager; _share = share; self.relative = relative
    }
    private var guestPath: String { "/mnt/LinuxRunnerShared" + (relative.isEmpty ? "" : "/" + relative) }
    private func refresh() {
        Task.detached {
            do {
                let records = try LRRuntimeBridge.sharedEntries(relative, root: environment.rootfsName)
                let values = records.compactMap { item -> SharedFileEntry? in
                    guard let record = item as? [String: Any], let name = record["name"] as? String else { return nil }
                    return SharedFileEntry(name: name, directory: record["directory"] as? Bool == true, bytes: (record["bytes"] as? NSNumber)?.int64Value ?? 0)
                }
                await MainActor.run { entries = values }
            } catch { await MainActor.run { failure = error.localizedDescription } }
        }
    }
    private func export(_ entry: SharedFileEntry) {
        guard !manager.busy else { return }; let control = LRTransferControl(); operation = control; manager.busy = true; failure = nil
        Task.detached {
            do {
                let url = try LRRuntimeBridge.exportSharedItem(entry.name, relative: relative, root: environment.rootfsName, control: control)
                await MainActor.run { snapshot = url; save = ExportItem(url: url) }
            } catch { await MainActor.run { failure = error.localizedDescription } }
            await MainActor.run { operation = nil; manager.busy = false; refresh() }
        }
    }
    private func imported(_ result: Result<URL, Error>) {
        do {
            let source = try result.get(); let control = LRTransferControl(); operation = control; manager.busy = true; failure = nil
            Task.detached {
                do { try LRRuntimeBridge.importSharedFile(source, relative: relative, root: environment.rootfsName, control: control) }
                catch { await MainActor.run { failure = error.localizedDescription } }
                await MainActor.run { operation = nil; manager.busy = false; refresh() }
            }
        } catch { failure = error.localizedDescription }
    }
    var body: some View {
        List {
            Section("Linux 中的目标位置") {
                Text(guestPath).font(.system(.subheadline, design: .monospaced)).textSelection(.enabled)
                Text("如果名称未被占用，所选 Linux 用户还会获得 ~/Shared。在 iOS“文件”中：我的 iPhone/iPad → LinuxRunner → Shared → \(environment.rootfsName)。每个环境都有自己的文件夹。").font(.caption).foregroundColor(.secondary)
                Button("将文件导入此处") { importer = true }.disabled(manager.busy)
                Button("新建文件夹") { folderName = ""; creatingFolder = true }.disabled(manager.busy)
                if let operation {
                    let bytes = progress["bytes"]?.int64Value ?? 0, total = progress["total"]?.int64Value ?? 0
                    if total > 0 { ProgressView(value: Double(bytes), total: Double(total)) }
                    Text("已传输 \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))").font(.caption)
                    Button("取消传输", role: .cancel) { operation.cancel() }
                }
                if let failure { Text(failure).font(.footnote).foregroundColor(.orange).textSelection(.enabled) }
            }
            Section("文件") {
                ForEach(entries) { entry in
                    if entry.directory {
                        NavigationLink(destination: ExchangeFilesView(environment: environment, manager: manager, share: $share, relative: relative.isEmpty ? entry.name : relative + "/" + entry.name)) {
                            Label(entry.name, systemImage: "folder")
                        }.contextMenu { Button("将文件夹导出为 ZIP") { export(entry) } }
                    } else {
                        Button { selected = entry } label: {
                            HStack { Label(entry.name, systemImage: "doc"); Spacer(); Text(ByteCountFormatter.string(fromByteCount: entry.bytes, countStyle: .file)).font(.caption).foregroundColor(.secondary) }
                        }.disabled(manager.busy)
                    }
                }
                if entries.isEmpty { Text("此文件夹中没有可见文件。").foregroundColor(.secondary) }
            }
            if !relative.isEmpty { Section { Button("将此文件夹导出为 ZIP") { let leaf = (relative as NSString).lastPathComponent; exportParent(leaf) }.disabled(manager.busy) } }
            if relative.isEmpty {
                Section("已有文件") { NavigationLink("旧的下载交换目录", destination: LegacyExchangeFilesView(environment: environment, manager: manager, share: $share)) }
            }
            Section { Text("传输可流式处理最大 512 MiB 的数据。已有文件名的文件会保留。导出目录会生成 ZIP；链接和特殊文件会被拒绝。导出其他应用正在编辑的文件前请先保存。").font(.caption).foregroundColor(.secondary) }
        }.navigationTitle(relative.isEmpty ? "共享文件" : (relative as NSString).lastPathComponent)
            .onAppear(perform: refresh).toolbar { Button("刷新", action: refresh) }
            .onReceive(tick) { _ in if let operation { progress = operation.snapshot() as? [String: NSNumber] ?? [:] } }
            .fileImporter(isPresented: $importer, allowedContentTypes: [.data], onCompletion: imported)
            .sheet(item: $save, onDismiss: { if let snapshot { LRRuntimeBridge.deleteExport(snapshot) }; snapshot = nil }) { item in SaveToFilesPicker(url: item.url) { save = nil } }
            .confirmationDialog("导出文件", isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } })) {
                if let selected { Button("存储到“文件”…") { export(selected); self.selected = nil } }
                Button("取消", role: .cancel) { selected = nil }
            }
            .alert("新建文件夹", isPresented: $creatingFolder) {
                TextField("文件夹名称", text: $folderName).autocorrectionDisabled().textInputAutocapitalization(.never)
                Button("取消", role: .cancel) { }
                Button("创建") { do { try LRRuntimeBridge.createSharedDirectory(folderName, relative: relative, root: environment.rootfsName); refresh() } catch { failure = error.localizedDescription } }
            }
    }
    private func exportParent(_ leaf: String) {
        // The current directory is explicitly selected, but the native archive
        // API still opens it fd-relative to its parent and refuses symbolic links.
        guard !manager.busy else { return }; let parent = (relative as NSString).deletingLastPathComponent
        let control = LRTransferControl(); operation = control; manager.busy = true; failure = nil
        Task.detached {
            do { let url = try LRRuntimeBridge.exportSharedItem(leaf, relative: parent == "." ? "" : parent, root: environment.rootfsName, control: control); await MainActor.run { snapshot = url; save = ExportItem(url: url) } }
            catch { await MainActor.run { failure = error.localizedDescription } }
            await MainActor.run { operation = nil; manager.busy = false }
        }
    }
}

private struct LegacyExchangeFilesView: View {
    let environment: LinuxEnvironment
    @ObservedObject var manager: EnvironmentManager
    @Binding var share: ExportItem?
    @State private var leaves: [String] = []
    @State private var importer = false
    var body: some View {
        List {
            Section {
                Text("共享文件夹：/home/mobile/Downloads").font(.subheadline).textSelection(.enabled)
                Text("在 Linux 中把文件复制到这里即可导出。导入支持最大 512 MiB 的普通文件，并保留已有文件。").font(.caption)
                Button("导入文件") { importer = true }.disabled(manager.busy)
            }
            Section("文件 — 轻点即可导出") {
                ForEach(leaves, id: \.self) { leaf in
                    Button(leaf) {
                        manager.busy = true
                        Task.detached {
                            do {
                                let url = try LRRuntimeBridge.exportFile(leaf, root: environment.rootfsName)
                                await MainActor.run { share = ExportItem(url: url) }
                            } catch { await MainActor.run { manager.error = error.localizedDescription } }
                            await MainActor.run { manager.busy = false }
                        }
                    }.disabled(manager.busy)
                }
                if leaves.isEmpty { Text("共享文件夹中没有文件。").foregroundColor(.secondary) }
            }
        }.navigationTitle("文件")
         .onAppear(perform: refresh)
         .toolbar { Button("刷新", action: refresh) }
         .fileImporter(isPresented: $importer, allowedContentTypes: [.data]) { result in
             do {
                 let source = try result.get()
                 manager.busy = true
                 Task.detached {
                     do { try LRRuntimeBridge.importFile(source, root: environment.rootfsName) }
                     catch { await MainActor.run { manager.error = error.localizedDescription } }
                     await MainActor.run { manager.busy = false; refresh(); manager.refresh() }
                 }
             } catch { manager.error = error.localizedDescription }
         }
    }
    private func refresh() {
        leaves = ((try? FileManager.default.contentsOfDirectory(at: LRRuntimeBridge.exchangeURL(environment.rootfsName), includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])) ?? []).filter {
            guard !$0.lastPathComponent.hasPrefix("."), let info = try? $0.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
            return info.isRegularFile == true && info.isSymbolicLink != true
        }.map(\.lastPathComponent).sorted()
    }
}

struct DiagnosticsView: View {
    @ObservedObject var manager: EnvironmentManager
    @Binding var share: ExportItem?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationView {
            List {
                Section("运行时") {
                    Text("应用：\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")（\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?")）")
                    Text("源码：\(Bundle.main.infoDictionary?["LinuxRunnerSourceCommit"] as? String ?? "unknown") · 基于 iSH 的运行时")
                    Text("客户机：ARM64 · " + ((LRRuntimeBridge.jitStatusReport() as? [String: Any])?["state"] as? String ?? "解释器运行中"))
                    Text("主机：\(UIDevice.current.systemName) \(UIDevice.current.systemVersion) · ARM64")
                    Text(LRRuntimeBridge.runtimeStatus())
                    ForEach(manager.environments.filter(manager.active)) { env in
                        Text("\(env.distribution) \(env.rootfsVersion) · \(manager.size(env))")
                    }
                }
                Section("诊断") {
                    Text("类别：EXEC、SYSCALL、FS、MEMORY、SIGNAL、NETWORK、LOADER、UI。此导出包含应用事件和指令错误元数据。详细的系统调用跟踪属于开发者构建选项。").font(.caption)
                    Button("导出诊断") {
                        do {
                            let url = try LRRuntimeBridge.exportLogs()
                            dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { share = ExportItem(url: url) }
                        } catch { manager.error = error.localizedDescription }
                    }
                    ForEach(Array(manager.logs.enumerated()), id: \.offset) { _, line in Text(line).font(.system(.caption, design: .monospaced)).textSelection(.enabled) }
                }
            }.navigationTitle("诊断").toolbar { Button("完成") { dismiss() } }
        }.navigationViewStyle(.stack)
    }
}

struct DeveloperDiagnosticsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [[String: Any]] = []
    @State private var health: [String: Any] = [:]
    @State private var search = ""
    @State private var category = "All"
    @State private var severity = "All"
    @State private var pid = ""
    @State private var syscall = ""
    @State private var level = UserDefaults.standard.object(forKey: "DiagnosticLevel") == nil ? 2 : UserDefaults.standard.integer(forKey: "DiagnosticLevel")
    @State private var retention = UserDefaults.standard.object(forKey: "DiagnosticRetention") == nil ? 4 : UserDefaults.standard.integer(forKey: "DiagnosticRetention")
    @State private var share: ExportItem?
    @State private var failure: String?
    private let tick = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    private var filtered: [[String: Any]] { entries.filter { entry in
        (category == "All" || entry["category"] as? String == category) &&
        (severity == "All" || entry["level"] as? String == severity) &&
        (pid.isEmpty || (entry["pid"] as? Int) == Int(pid) || (entry["tid"] as? Int) == Int(pid)) &&
        (search.isEmpty || String(describing: entry["message"] ?? "").localizedCaseInsensitiveContains(search))
    } }
    var body: some View {
        NavigationView {
            List {
                Section("运行时健康状况") { ForEach(health.keys.sorted(), id: \.self) { key in HStack { Text(key); Spacer(); Text(String(describing: health[key] ?? "unavailable")).foregroundColor(.secondary).textSelection(.enabled) } } }
                Section("日志") {
                    Picker("级别", selection: $level) { ForEach(DiagnosticLevel.allCases, id: \.rawValue) { Text($0.label).tag($0.rawValue) } }
                    Text("TRACE 会记录成功的调用，开销较大。日志达到 1 MiB 时轮转。").font(.caption)
                    Stepper("保留日志文件数：\(retention)", value: $retention, in: 1...16).onChange(of: retention) { value in DiagnosticCenter.setRetention(value) }
                    TextField("客户机 PID/TID（可选）", text: $pid).keyboardType(.numberPad)
                    TextField("系统调用编号（可选）", text: $syscall).keyboardType(.numberPad)
                    Button("应用跟踪筛选") { LRRuntimeBridge.configureDiagnostics(Int32(level), process: Int32(pid) ?? -1, syscall: Int32(syscall) ?? -1, errorsOnly: level < 4) }
                }
                Section("实时日志") {
                    Picker("类别", selection: $category) { Text("All").tag("All"); ForEach(Array(Set(entries.compactMap { $0["category"] as? String })).sorted(), id: \.self) { Text($0).tag($0) } }
                    Picker("严重程度", selection: $severity) { Text("All").tag("All"); ForEach(DiagnosticLevel.allCases, id: \.rawValue) { Text($0.label).tag($0.label) } }
                    TextField("搜索消息", text: $search)
                    ForEach(Array(filtered.enumerated()), id: \.offset) { _, entry in
                        VStack(alignment: .leading) {
                            Text("\(entry["level"] ?? "") · \(entry["category"] ?? "") · PID \(entry["pid"] ?? 0)").font(.caption).foregroundColor(.secondary)
                            Text(entry["message"] as? String ?? "").font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        }
                    }
                }
                Section {
                    Button("复制筛选后的日志") { UIPasteboard.general.string = filtered.map { String(describing: $0["message"] ?? "") }.joined(separator: "\n") }
                    Button("导出完整诊断包") {
                        Task.detached {
                            do { let url = try LRRuntimeBridge.exportFullDiagnosticBundle(); await MainActor.run { share = ExportItem(url: url) } }
                            catch { await MainActor.run { failure = error.localizedDescription } }
                        }
                    }
                    Text("导出内容包含已脱敏的诊断记录和最近的显示日志。浏览器配置、Cookie、密钥、输入内容和任意应用输出均不包含。").font(.caption)
                    if let failure { Text(failure).foregroundColor(.red) }
                }
            }.navigationTitle("开发者诊断").toolbar { Button("完成") { dismiss() } }
        }.navigationViewStyle(.stack).onAppear(perform: refresh).onReceive(tick) { _ in refresh() }.sheet(item: $share) { ShareView(item: $0) }
    }
    private func refresh() { entries = LRRuntimeBridge.diagnosticEntries().compactMap { $0 as? [String: Any] }; health = LRRuntimeBridge.healthSummary() as? [String: Any] ?? [:] }
}

struct StorageManagementView: View {
    let environments: [LinuxEnvironment]
    @State private var usage: [String: Int64] = [:]
    @State private var free: Int64?
    @State private var cleaning = false
    var body: some View {
        List {
            Section("持久存储") { ForEach(usage.keys.sorted(), id: \.self) { key in HStack { Text(key); Spacer(); Text(ByteCountFormatter.string(fromByteCount: usage[key] ?? 0, countStyle: .file)) } } }
            Section { if let free { Text("可用空间：\(ByteCountFormatter.string(fromByteCount: free, countStyle: .file))") }
                Button("清理临时文件") { cleaning = true }
                Text("仅删除 LinuxRunner 中已不活跃的安装暂存文件。用户文件、环境、软件包和浏览器配置均保留。").font(.caption)
            }
        }.navigationTitle("存储").onAppear(perform: measure)
        .confirmationDialog("删除已不活跃的临时安装文件？", isPresented: $cleaning) { Button("清理临时文件") {
            let staging = LRRuntimeBridge.managedStorageURL().appendingPathComponent("installer-temporary")
            // Installer creates this namespace exclusively; no rootfs/exchange paths.
            if !UserDefaults.standard.bool(forKey: "InstallerActive") { try? FileManager.default.removeItem(at: staging) }
            measure()
        } }
    }
    private func measure() {
        let items = environments
        Task.detached(priority: .utility) {
            var values: [String: Int64] = [:]
            for e in items { values["\(e.name) 系统文件"] = StorageUsage.bytes(LRRuntimeBridge.rootURL(e.rootfsName)); values["\(e.name) 共享文件"] = StorageUsage.bytes(LRRuntimeBridge.exchangeURL(e.rootfsName)); values["\(e.name) 软件包缓存（属于系统文件）"] = StorageUsage.bytes(LRRuntimeBridge.rootURL(e.rootfsName).appendingPathComponent("data/var/cache")) }
            let base = LRRuntimeBridge.managedStorageURL()
            values["诊断"] = StorageUsage.bytes(base.deletingLastPathComponent().appendingPathComponent("LinuxRunnerDiagnostics"))
            values["安装下载"] = StorageUsage.bytes(base.appendingPathComponent("downloads"))
            values["安装暂存"] = StorageUsage.bytes(base.appendingPathComponent("installer-temporary"))
            values["持久容器总计"] = StorageUsage.bytes(base)
            values["内置应用"] = StorageUsage.bytes(Bundle.main.bundleURL)
            let available = try? base.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
            await MainActor.run { usage = values; free = available }
        }
    }
}

/// User-facing JIT state, derived only from the runtime's report (which is
/// "JIT 已启用" only after generated code ran and guest code was installed).
struct JITPresentation {
    enum State { case off, setupRequired, available, activating, active, unavailable, failed
        var title: String {
            switch self {
            case .off: return "关闭"
            case .setupRequired: return "需要设置"
            case .available: return "可用"
            case .activating: return "正在激活"
            case .active: return "已启用"
            case .unavailable: return "不可用"
            case .failed: return "失败"
            }
        }
        var symbol: String {
            switch self {
            case .active: return "bolt.fill"
            case .available, .activating: return "bolt"
            case .setupRequired: return "wrench.and.screwdriver.fill"
            case .unavailable, .failed: return "exclamationmark.triangle.fill"
            case .off: return "cpu"
            }
        }
        var colors: [Color] {
            switch self {
            case .active: return [.yellow, .orange]
            case .available, .activating: return [.blue, .indigo]
            case .setupRequired: return [.gray, .blue]
            case .unavailable, .failed: return [.orange, .red]
            case .off: return [.gray, .secondary]
            }
        }
    }
    let report: [String: Any]
    var activating = false
    var state: State {
        guard report["compiled"] as? Bool ?? false else { return .unavailable }
        switch report["state"] as? String {
        case "JIT 已启用", "JIT 初始化中": return .active
        case "JIT 失败": return .failed
        case "JIT 不可用": return activating ? .activating : .unavailable
        case "JIT 可用": return activating ? .activating : .available
        case "解释器运行中": return .off
        default: return activating ? .activating : .setupRequired
        }
    }
}

struct ExecutionEngineView: View {
    @State private var confirmJITRetry = false
    @State private var status = LRRuntimeBridge.executionBackendStatus() as? [String: Any] ?? [:]
    @State private var report = LRRuntimeBridge.jitStatusReport() as? [String: Any] ?? [:]
    @State private var mode = LRRuntimeBridge.executionMode()
    private let ticker = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    @State private var requested = false
    @State private var message: String?
    @State private var copied = false
    @ObservedObject private var builtIn = BuiltInJIT.shared
    @ObservedObject private var pairing = OnDevicePairing.shared
    @State private var importingPairing = false
    private var builtInReady: Bool { BuiltInJIT.unavailableReason == nil && builtIn.hasPairingFile }
    private var compiled: Bool { status["compiled"] as? Bool ?? false }
    private var active: Bool { (status["active"] as? String) == "jit" }
    private var presentation: JITPresentation { JITPresentation(report: report, activating: requested || builtIn.busy == "Enabling") }
    private var stikDebugInstalled: Bool { URL(string: "stikdebug://").map(UIApplication.shared.canOpenURL) ?? false }
    private var vpnInstalled: Bool { URL(string: "localdevvpn://").map(UIApplication.shared.canOpenURL) ?? false }
    private var debugger: Bool { report["debugger"] as? Bool ?? false }
    private var txm: Bool { report["txm"] as? Bool ?? false }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                hero
                if compiled {
                    if presentation.state != .active { activationCard }
                    builtInCard
                    if !builtInReady && (presentation.state == .setupRequired || presentation.state == .unavailable || presentation.state == .failed) { setupCard }
                    modeCard
                    detailsCard
                } else {
                    infoCard("此版本仅使用解释器。支持 JIT 的 LinuxRunner 版本会在这里提供激活选项，那里也仍然可以使用解释器。")
                }
                compatibilityCard
            }
            .padding(.horizontal, 20).padding(.vertical, 12).padding(.bottom, 96)
            .animation(.easeOut(duration: 0.2), value: presentation.state.title)
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: pairing.phase)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("JIT").navigationBarTitleDisplayMode(.inline)
        .alert("重试 JIT 激活？", isPresented: $confirmJITRetry) {
            Button("取消", role: .cancel) { }
            Button("重试 JIT") { activate(retryQuarantined: true) }
        } message: {
            Text("上次激活在验证前就结束了。请先保存 Linux 中的工作：再次尝试可能会关闭 LinuxRunner。此操作会针对当前 iOS 版本重试一次；如果再次失败，自动重试仍会被阻止。")
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            if requested { activateWhenAttached() } else { refresh() }
        }
        .onReceive(ticker) { _ in refresh() }
        .fileImporter(isPresented: $importingPairing, allowedContentTypes: [.propertyList, .xml, .data]) { result in
            switch result {
            case .success(let url):
                do { try builtIn.importPairing(from: url) } catch { builtIn.lastOK = false; builtIn.lastMessage = error.localizedDescription }
            case .failure(let error): builtIn.lastOK = false; builtIn.lastMessage = error.localizedDescription
            }
        }
    }

    // MARK: Cards

    private var hero: some View {
        let state = presentation.state
        return VStack(spacing: 10) {
            LRIconTile(symbol: state.symbol, colors: state.colors, size: 60)
            Text(state == .active ? "JIT 已启用" : "JIT \(state.title)").font(.title3.weight(.semibold))
            Text(heroDetail).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            if compiled {
                HStack(spacing: 20) {
                    metric("运行中", active ? "JIT" : "解释器")
                    metric("Debugger", debugger ? "Attached" : "None")
                    metric("Translated", "\((report["blocks"] as? NSNumber)?.uint64Value ?? 0)")
                }.padding(.top, 4)
            }
        }
        .padding(20).frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
    }
    private var heroDetail: String {
        switch presentation.state {
        case .active: return (report["state"] as? String) == "JIT 初始化中"
            ? "代码区域已验证。Linux 一运行就会翻译客户机代码。" : "LinuxRunner 会运行翻译后的 ARM64 代码；无法翻译的代码仍由解释器执行。"
        case .available: return "已连接调试器。轻点“激活 JIT”进行验证并启用。"
        case .activating: return builtIn.busy != nil ? "正在 LinuxRunner 内启用 JIT…" : "正在等待 StikDebug。当它显示 JIT 已启用后，请返回 LinuxRunner。"
        case .setupRequired: return builtInReady ? "已准备好。请连接 LocalDevVPN，然后轻点“启用 JIT”。" : "JIT 需要一次性设置：配对文件和 LocalDevVPN。在此期间解释器仍可正常使用。"
        case .unavailable: return "无法启用 JIT。解释器正在运行。"
        case .failed: return "上次激活导致 LinuxRunner 结束，因此自动尝试已暂停。"
        case .off: return "当前选择的是解释器。在下方选择“自动”，即可在 iOS 允许时使用 JIT。"
        }
    }
    private func metric(_ label: String, _ value: String) -> some View {
        VStack(spacing: 2) { Text(label).font(.caption).foregroundStyle(.secondary); Text(value).font(.subheadline.weight(.semibold).monospacedDigit()) }
    }

    private var activationCard: some View {
        card("Activate", symbol: "bolt.circle.fill", colors: [.yellow, .orange]) {
            if builtInReady {
                Button { enableBuiltIn() } label: {
                    HStack(spacing: 8) {
                        if builtIn.busy != nil { ProgressView().tint(.white) }
                        Label(builtIn.busy == "Enabling" ? "正在启用…" : "启用 JIT", systemImage: "bolt.fill").font(.body.weight(.semibold))
                    }.frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent).tint(.orange)
                .disabled(builtIn.busy != nil)
                if stikDebugInstalled { Button("改用 StikDebug") { requestAttachment() }.font(.footnote).frame(maxWidth: .infinity) }
            } else {
                Button { requestAttachment() } label: {
                    Label(debugger ? "激活 JIT" : "通过 StikDebug 激活", systemImage: "bolt.fill").font(.body.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent).tint(.orange)
                .disabled(presentation.state == .activating)
            }
            Button("重新检查") {
                if report["activationQuarantined"] as? Bool == true { confirmJITRetry = true } else { activate() }
            }
            .frame(maxWidth: .infinity)
            if let message { Label(message, systemImage: "info.circle").font(.footnote).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            Text(txm
                 ? "此设备需要 StikDebug 的 universal.js 脚本。LinuxRunner 会向 StikDebug 请求该脚本，并在 StikDebug 保持连接期间准备自己的代码区域。"
                 : "StikDebug 会连接到 LinuxRunner 然后断开；随后 LinuxRunner 会检查 iOS 是否允许其代码区域。")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var builtInCard: some View {
        card("内置 JIT", symbol: "bolt.badge.checkmark.fill", colors: [.orange, .pink]) {
            if let reason = BuiltInJIT.unavailableReason {
                Text(reason).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("无需打开其他 App 即可在 LinuxRunner 内启用 JIT。需要这台 iPhone 的配对文件（只需一次），并在启用时连接 LocalDevVPN。")
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                step(1, "与这台 \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone") 配对", done: builtIn.hasPairingFile, detail: builtIn.hasPairingFile
                     ? "已配对。配对信息保存在此设备上。"
                     : OnDevicePairing.isSupported
                        ? "直接在此设备上配对：无需电脑。"
                        : "在设备上配对需要 iOS 27。请先在电脑上用 jitterbugpair 或 iloader 生成配对文件（或从 SideStore 导出），然后导入。")
                pairingPanel
                step(2, "LocalDevVPN", done: nil, detail: vpnInstalled ? "已安装。启用 JIT 前请先（通过 Wi-Fi）连接。" : "请从 App Store 安装 LocalDevVPN 并连接。iOS 的开发者服务通过它访问，数据不会离开这台 iPhone。")
                if vpnInstalled, let url = URL(string: "localdevvpn://enable") {
                    Button { UIApplication.shared.open(url) } label: { Label("打开 LocalDevVPN", systemImage: "network.badge.shield.half.filled").frame(maxWidth: .infinity, minHeight: 36) }.buttonStyle(.bordered)
                }
                step(3, "开发者模式", done: nil, detail: "如果 iOS 提供了该选项：设置 › 隐私与安全性 › 开发者模式。")
                step(4, "检查并启用", done: presentation.state == .active, detail: "“检查设置”首次会挂载 Apple 的开发者磁盘映像（约 20 MB 下载）。随后“启用 JIT”会进行连接，由 LinuxRunner 自行验证 JIT。")
                HStack(spacing: 10) {
                    Button { builtIn.prepare() } label: {
                        HStack(spacing: 6) { if builtIn.busy == "Preparing" { ProgressView() }; Text("检查设置") }.frame(maxWidth: .infinity, minHeight: 36)
                    }.buttonStyle(.bordered).disabled(!builtIn.hasPairingFile || builtIn.busy != nil)
                    Button { enableBuiltIn() } label: { Text("启用 JIT").frame(maxWidth: .infinity, minHeight: 36) }
                        .buttonStyle(.borderedProminent).tint(.orange).disabled(!builtIn.hasPairingFile || builtIn.busy != nil || presentation.state == .active)
                }
                if let text = builtIn.lastMessage {
                    Label(text, systemImage: builtIn.lastOK ? "checkmark.circle.fill" : (builtIn.busy != nil ? "hourglass" : "exclamationmark.triangle.fill"))
                        .font(.footnote).foregroundStyle(builtIn.lastOK ? .green : (builtIn.busy != nil ? .secondary : .orange)).fixedSize(horizontal: false, vertical: true)
                }
                Toggle(isOn: Binding(get: { builtIn.automatic }, set: { builtIn.automatic = $0 })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("启动时启用").font(.subheadline.weight(.medium))
                        Text("当 LocalDevVPN 已连接时，每次打开 LinuxRunner 都会启用 JIT。").font(.caption).foregroundStyle(.secondary)
                    }
                }.tint(.orange).disabled(!builtIn.hasPairingFile)
            }
        }
    }
    @ViewBuilder private var pairingPanel: some View {
        switch pairing.phase {
        case .waiting, .pin:
            VStack(spacing: 12) {
                if case .pin(let code) = pairing.phase {
                    Text("在“设置”中输入此代码").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        ForEach(Array(code.enumerated()), id: \.offset) { _, digit in
                            Text(String(digit)).font(.system(size: 30, weight: .bold, design: .rounded).monospacedDigit())
                                .frame(width: 40, height: 52)
                                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(.tertiarySystemGroupedBackground)))
                        }
                    }
                    .accessibilityElement(children: .ignore).accessibilityLabel("配对代码 \(code)")
                    Button { UIPasteboard.general.string = code } label: { Label("复制代码", systemImage: "doc.on.doc").font(.footnote) }
                } else {
                    ProgressView()
                    Text("正在等待“设置”").font(.subheadline.weight(.medium))
                }
                VStack(alignment: .leading, spacing: 6) {
                    pairingInstruction("1", "打开 设置 › 隐私与安全性 › 开发者模式。")
                    pairingInstruction("2", "轻点“配对设备”并选择 LinuxRunner。")
                    pairingInstruction("3", "输入此处显示的代码。LinuxRunner 会自行保存配对。")
                }
                HStack(spacing: 10) {
                    if let settings = URL(string: UIApplication.openSettingsURLString) {
                        Button { UIApplication.shared.open(settings) } label: { Label("打开设置", systemImage: "gear").frame(maxWidth: .infinity, minHeight: 36) }.buttonStyle(.borderedProminent).tint(.orange)
                    }
                    Button("取消", role: .cancel) { pairing.cancel() }.buttonStyle(.bordered)
                }
            }
            .padding(14).frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.orange.opacity(0.08)))
            .transition(.opacity.combined(with: .scale(scale: 0.97)))
        default:
            VStack(spacing: 8) {
                if case .paired(let device) = pairing.phase {
                    Label("已与 \(device) 配对", systemImage: "checkmark.seal.fill").font(.footnote.weight(.semibold)).foregroundStyle(.green)
                }
                if case .failed(let reason) = pairing.phase {
                    Label(reason, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 10) {
                    if OnDevicePairing.isSupported {
                        Button { pairing.start() } label: { Label(builtIn.hasPairingFile ? "重新配对" : "在此设备上配对", systemImage: "link.badge.plus").frame(maxWidth: .infinity, minHeight: 36) }
                            .buttonStyle(.borderedProminent).tint(builtIn.hasPairingFile ? .gray : .orange)
                    }
                    Button { importingPairing = true } label: { Label(OnDevicePairing.isSupported ? "Import" : (builtIn.hasPairingFile ? "替换文件" : "导入配对文件"), systemImage: "doc.badge.plus").frame(maxWidth: .infinity, minHeight: 36) }
                        .buttonStyle(.bordered)
                    if builtIn.hasPairingFile { Button(role: .destructive) { builtIn.removePairing() } label: { Image(systemName: "trash").frame(minHeight: 36) }.buttonStyle(.bordered).accessibilityLabel("移除配对") }
                }
            }
        }
    }
    private func pairingInstruction(_ number: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(number).font(.caption.weight(.bold)).foregroundColor(.white).frame(width: 18, height: 18).background(Circle().fill(Color.orange))
            Text(text).font(.footnote).fixedSize(horizontal: false, vertical: true)
        }
    }
    private func enableBuiltIn() {
        if mode == "interpreter" { mode = "automatic"; LRRuntimeBridge.setExecutionMode(mode) }
        message = nil
        builtIn.enable { ok, detail in message = ok ? nil : detail; refresh() }
    }

    private var setupCard: some View {
        card("或使用 StikDebug", symbol: "list.number", colors: [.blue, .indigo]) {
            step(1, "安装 StikDebug", done: stikDebugInstalled, detail: "免费，来自 stikdebug.xyz。无需越狱即可为 iPhone 上的应用启用 JIT。")
            step(2, "开启开发者模式", done: nil, detail: "设置 › 隐私与安全性 › 开发者模式。iOS 会重启一次。")
            step(3, "在 StikDebug 中导入配对文件", done: nil, detail: "在电脑上生成一次（StikDebug 中有说明）。配对文件保存在 iPhone 上。")
            step(4, "连接 LocalDevVPN", done: vpnInstalled ? nil : false, detail: "StikDebug 通过 Wi-Fi 上的本地 VPN 与 iOS 通信，数据不会离开 iPhone。")
            step(5, "轻点“通过 StikDebug 激活”", done: presentation.state == .active, detail: txm ? "StikDebug 会请求使用 universal.js：请允许。" : "StikDebug 完成后请返回 LinuxRunner。")
            if !stikDebugInstalled, let url = URL(string: "https://stikdebug.xyz") {
                Link(destination: url) { Label("获取 StikDebug", systemImage: "safari").frame(maxWidth: .infinity, minHeight: 40) }.buttonStyle(.bordered)
            }
        }
    }
    private func step(_ number: Int, _ title: String, done: Bool?, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle().fill(done == true ? Color.green : Color(.tertiarySystemGroupedBackground)).frame(width: 26, height: 26)
                if done == true { Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundColor(.white) }
                else { Text("\(number)").font(.caption.weight(.semibold)) }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var modeCard: some View {
        card("自动激活", symbol: "gearshape.2.fill", colors: [.indigo, .purple]) {
            Picker("模式", selection: $mode) {
                Text("解释器").tag("interpreter")
                Text("自动").tag("automatic")
                Text("JIT").tag("jit")
            }
            .pickerStyle(.segmented)
            .onChange(of: mode) { LRRuntimeBridge.setExecutionMode($0); refresh() }
            Text("“自动”会在每次回到 LinuxRunner 时检查，并在 iOS 允许后启用 JIT；在此之前由解释器运行。解释器从不使用 JIT。")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var detailsCard: some View {
        card("诊断", symbol: "stethoscope", colors: [.pink, .red]) {
            row("运行时状态", report["state"] as? String ?? "")
            row("原生代码", "\((report["code_kb"] as? NSNumber)?.uint64Value ?? 0) KB")
            row("原生代码段", "\((report["segments"] as? NSNumber)?.uint64Value ?? 0)")
            row("Method", txm ? "已准备区域（TXM，universal.js）" : "经典模式（调试器辅助）")
            row("StikDebug", stikDebugInstalled ? "已安装" : "未找到")
            row("内置助手", BuiltInJIT.unavailableReason == nil ? (builtIn.hasPairingFile ? "就绪" : "需要配对文件") : "Unavailable")
            row("iOS", report["os"] as? String ?? "")
            Text(report["detail"] as? String ?? "").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button { UIPasteboard.general.string = diagnosticsText; copied = true } label: {
                Label(copied ? "Copied" : "复制诊断信息", systemImage: copied ? "checkmark" : "doc.on.doc").font(.footnote)
            }
        }
    }
    private var diagnosticsText: String {
        (["LinuxRunner JIT 诊断", "应用：\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")（\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?")）",
          "设备：\(Self.machine)", "已安装 StikDebug：\(stikDebugInstalled)", "内置助手：\(BuiltInJIT.unavailableReason ?? "可用") 配对=\(builtIn.hasPairingFile)", "内置助手上次结果：\(builtIn.lastMessage ?? "-")", "已安装 LocalDevVPN：\(vpnInstalled)"]
         + report.keys.sorted().map { "\($0): \(report[$0] ?? "")" }).joined(separator: "\n")
    }
    private static var machine: String {
        var info = utsname(); uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    private var compatibilityCard: some View {
        card("Compatibility", symbol: "iphone.gen3", colors: [.teal, .green]) {
            Text("JIT 在 StikDebug 支持的 iOS 版本上可用；在 iOS 26 及更高版本上，较新的设备使用其 universal.js 脚本。激活时需要 Wi-Fi 和 LocalDevVPN；激活后会一直保持到 LinuxRunner 关闭。JIT 会把客户机代码翻译为原生 ARM64，无法处理的代码回退到解释器，因此两种方式下程序行为一致。实际提速幅度取决于工作负载。")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
    private func infoCard(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(.secondary).padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
    }
    private func card<Content: View>(_ title: String, symbol: String, colors: [Color], @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) { LRIconTile(symbol: symbol, colors: colors); Text(title).font(.headline) }
            content()
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
    }
    private func row(_ label: String, _ value: String) -> some View {
        HStack { Text(label).foregroundStyle(.secondary); Spacer(); Text(value).multilineTextAlignment(.trailing) }.font(.footnote)
    }

    // MARK: Actions

    private func refresh() {
        status = LRRuntimeBridge.executionBackendStatus() as? [String: Any] ?? [:]
        report = LRRuntimeBridge.jitStatusReport() as? [String: Any] ?? [:]
    }
    private func activate(retryQuarantined: Bool = false) {
        var detail: NSString?
        if mode == "interpreter" { mode = "automatic"; LRRuntimeBridge.setExecutionMode(mode) }
        let ok = retryQuarantined ? LRRuntimeBridge.retryJIT(afterFailure: &detail) : LRRuntimeBridge.activateJIT(&detail)
        message = ok ? nil : detail as String?
        refresh()
    }
    /// Back from StikDebug: its script may still be connecting. On TXM devices
    /// the region request is made only once a debugger is attached (polled for
    /// up to 30 s); asking earlier finds nobody to answer it.
    private func activateWhenAttached() {
        guard txm || LRRuntimeBridge.requiresPreparedJITRegion() else { activate(); requested = false; return }
        let started = Date()
        Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { timer in
            Task { @MainActor in
                guard requested else { timer.invalidate(); return }
                if LRRuntimeBridge.debuggerAttached() {
                    timer.invalidate(); activate(); requested = false
                } else if Date().timeIntervalSince(started) > 30 {
                    timer.invalidate(); requested = false
                    message = "StikDebug 未能保持与 LinuxRunner 的连接。请在 StikDebug 中确认 LocalDevVPN 已连接且配对文件有效，然后再次轻点“改用 StikDebug”（LinuxRunner 会自行把 universal.js 脚本发送给 StikDebug）。"
                    refresh()
                }
            }
        }
    }
    private func requestAttachment() {
        // Already attached (or Classic permission still valid): verify directly.
        if debugger && !txm { activate(); return }
        guard let url = LRRuntimeBridge.stikDebugRequestURL(), UIApplication.shared.canOpenURL(url) else {
            message = "未安装 StikDebug。请按下方步骤设置后重试。"
            return
        }
        requested = true; message = nil
        LRRuntimeBridge.logCategory("JIT", event: "已请求连接 StikDebug")
        UIApplication.shared.open(url, options: [:]) { opened in if !opened { requested = false; message = "无法打开 StikDebug。" } }
    }
}

private struct LabeledRow: View {
    let label: String, value: String
    init(_ label: String, _ value: String) { self.label = label; self.value = value }
    var body: some View { HStack { Text(label).foregroundColor(.secondary); Spacer(); Text(value).multilineTextAlignment(.trailing) }.font(.footnote) }
}

private struct ApplicationGridView: View {
    @ObservedObject var manager: EnvironmentManager
    let run: (LinuxApplication) -> Void
    @State private var selectedRoot = LRRuntimeBridge.activeRootName()
    @State private var search = ""
    @State private var category = "All"
    @State private var favorites = Set<String>()
    @State private var recent = [String]()
    private var environment: LinuxEnvironment? { manager.environments.first { $0.rootfsName == selectedRoot } }
    private var available: [LinuxApplication] {
        guard let environment, manager.active(environment) else { return [] }
        var seen = Set<String>()
        return (manager.graphical + environment.applications.filter { $0.displayMode == .application }).filter { seen.insert($0.launchKey).inserted }
    }
    private var categories: [String] { ["All", "Favorites", "Recent"] + Set(available.flatMap { $0.categories ?? [] }).sorted() }
    private var filtered: [LinuxApplication] {
        available.filter { app in
            (category == "All" || category == "Favorites" && favorites.contains(app.launchKey) || category == "Recent" && recent.contains(app.launchKey) || (app.categories ?? []).contains(category)) &&
            (search.isEmpty || [app.name, app.genericName ?? "", app.comment ?? ""].contains { $0.localizedCaseInsensitiveContains(search) })
        }.sorted { a, b in
            if category == "Recent" { return (recent.firstIndex(of: a.launchKey) ?? 999) < (recent.firstIndex(of: b.launchKey) ?? 999) }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
    private var preferenceKey: String { "LinuxRunner.launcher." + selectedRoot }
    private func loadPreferences() {
        favorites = Set(UserDefaults.standard.stringArray(forKey: preferenceKey + ".favorites") ?? [])
        recent = UserDefaults.standard.stringArray(forKey: preferenceKey + ".recent") ?? []
    }
    private func favorite(_ app: LinuxApplication) {
        if favorites.contains(app.launchKey) { favorites.remove(app.launchKey) } else { favorites.insert(app.launchKey) }
        UserDefaults.standard.set(Array(favorites).sorted(), forKey: preferenceKey + ".favorites")
    }
    private func launch(_ app: LinuxApplication) {
        guard let environment, manager.active(environment) else { return }
        recent.removeAll { $0 == app.launchKey }; recent.insert(app.launchKey, at: 0)
        recent = Array(recent.prefix(20)); UserDefaults.standard.set(recent, forKey: preferenceKey + ".recent")
        run(app)
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Picker("环境", selection: $selectedRoot) {
                    ForEach(manager.environments) { Text($0.name).tag($0.rootfsName) }
                }.pickerStyle(.menu)
                HStack {
                    Label(environment.map { manager.active($0) ? "运行时运行中" : "环境已停止" } ?? "没有环境", systemImage: "display")
                    Spacer()
                    if manager.discovering { ProgressView() }
                    Button { manager.refresh() } label: { Image(systemName: "arrow.clockwise") }.accessibilityLabel("刷新应用")
                }.font(.caption).foregroundColor(.secondary)
                if let environment, !manager.active(environment) {
                    Text("将此环境设为下次启动使用，然后重新打开 LinuxRunner。其已安装的软件包和文件都会保留。").font(.callout)
                    Button("下次启动时使用") { LRRuntimeBridge.setNextRootName(environment.rootfsName) }
                } else {
                    Picker("类别", selection: $category) { ForEach(categories, id: \.self) { Text($0).tag($0) } }.pickerStyle(.menu)
                    if filtered.isEmpty && !manager.discovering {
                        Text(available.isEmpty ? "没有找到图形桌面快捷方式。请通过应用管理器安装应用，或创建高级启动器。" : "没有符合此筛选条件的应用。").foregroundColor(.secondary)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 14)], spacing: 14) {
                        ForEach(filtered, id: \.launchKey) { app in
                            Button { launch(app) } label: {
                                VStack(spacing: 12) {
                                    if let image = manager.applicationIcons[app.launchKey] {
                                        Image(uiImage: image).resizable().scaledToFit().frame(width: 48, height: 48)
                                    } else {
                                        Image(systemName: "app.fill").font(.system(size: 38)).frame(width: 48, height: 48).foregroundColor(.accentColor)
                                    }
                                    Text(app.name).font(.headline).foregroundColor(.primary).lineLimit(2)
                                    Text(app.genericName ?? "Linux 应用").font(.caption).foregroundColor(.secondary).lineLimit(1)
                                    if favorites.contains(app.launchKey) { Image(systemName: "star.fill").font(.caption).foregroundColor(.yellow) }
                                }.frame(maxWidth: .infinity, minHeight: 142).padding(12)
                                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
                            }.buttonStyle(.plain).accessibilityIdentifier("launch-" + app.name)
                                .contextMenu {
                                    Button("启动") { launch(app) }
                                    Button(favorites.contains(app.launchKey) ? "取消收藏" : "添加收藏") { favorite(app) }
                                    Text(app.command)
                                }
                        }
                    }
                    Text("自动发现只识别已安装的启动器，并不保证应用兼容性。应用会在共享桌面中启动。回到 LinuxRunner 时窗口会保留；“停止桌面”会结束由其管理的会话。").font(.footnote).foregroundColor(.secondary)
                    if let environment {
                        NavigationLink("应用管理器", destination: PackageView(environment: environment, manager: manager, run: run))
                        NavigationLink("高级命令启动器", destination: LauncherEditor { manager.add(application: $0, to: environment) })
                    }
                }
            }.padding()
        }.background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("应用").searchable(text: $search, prompt: "搜索已安装的应用")
            .onAppear { loadPreferences(); manager.refresh() }
            .onChange(of: selectedRoot) { _ in category = "All"; loadPreferences(); manager.refresh() }
    }
}

// Desktop controls share the existing viewer/session; this handle never retains it.
@MainActor private final class DesktopControlHandle: ObservableObject {
    weak var controller: LRGUIViewController?
    init(_ controller: LRGUIViewController) { self.controller = controller }
}
private struct DesktopControlSettings: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var handle: DesktopControlHandle
    @State private var state: [String: Any] = [:]
    @State private var health: [String: Any] = [:]
    @State private var pending: String?
    @State private var sharedCapture = LRRuntimeBridge.desktopSharedImagesEnabled()
    @AppStorage("LinuxRunnerDesktop.externalDisplay") private var externalOutput = true
    @AppStorage("LinuxRunnerInput.touchpadGain") private var touchpadGain = 1.5
    @AppStorage("LinuxRunnerInput.mouseGain") private var mouseGain = 1.0
    @AppStorage("LinuxRunnerInput.scrollGain") private var scrollGain = 1.0
    @AppStorage("LinuxRunnerDesktop.portraitTouchpad") private var portraitTouchpad = true
    private let tick = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    let openDesktop: (() -> Void)?
    init(controller: LRGUIViewController, openDesktop: (() -> Void)? = nil) { _handle = StateObject(wrappedValue: DesktopControlHandle(controller)); self.openDesktop = openDesktop }
    private func action(_ name: String) {
        let controller = handle.controller
        dismiss()
        // Presenting another native sheet waits until this one is dismissed.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { if name == "start", let openDesktop { openDesktop() } else { controller?.performDesktopAction(name) } }
    }
    private func refresh() { state = handle.controller?.desktopControlState() as? [String: Any] ?? [:]; health = LRRuntimeBridge.healthSummary() as? [String: Any] ?? [:]; sharedCapture = LRRuntimeBridge.desktopSharedImagesEnabled() }
    private func value(_ key: String) -> String { state[key] as? String ?? "不可用" }
    private var alive: Bool { state["alive"] as? Bool == true }
    var body: some View {
        NavigationView {
            Form {
                Section("状态") {
                    LabeledContentRow("Session", value: value("state"))
                    LabeledContentRow("主机温度状态", value: health["host_thermal_state"] as? String ?? "未报告")
                    LabeledContentRow("发行版", value: LRRuntimeBridge.activeEnvironmentIsArch() ? "Arch Linux ARM" : LRRuntimeBridge.activeEnvironmentIsKali() ? "Kali Linux ARM64" : LRRuntimeBridge.activeEnvironmentIsUbuntu() ? "Ubuntu ARM64" : LRRuntimeBridge.activeEnvironmentIsDebian() ? "Debian ARM64" : LRRuntimeBridge.activeEnvironmentIsFedora() ? "Fedora ARM64" : "Alpine ARM64")
                    LabeledContentRow("桌面", value: value("desktopEnvironment"))
                    LabeledContentRow("Linux 用户", value: value("user"))
                    LabeledContentRow("显示服务器", value: value("displayServer"))
                    if health["memory_measured"] as? Bool == true, let bytes = health["host_resident_bytes"] as? NSNumber {
                        LabeledContentRow("应用内存", value: ByteCountFormatter.string(fromByteCount: bytes.int64Value, countStyle: .memory))
                        Text("宿主应用常驻内存，包括解释器和客户机负载。").font(.caption).foregroundColor(.secondary)
                    }
                }
                Section("显示") {
                    LabeledContentRow("接收的帧缓冲", value: value("framebuffer"))
                    NavigationLink("分辨率与查看器偏好", destination: DesktopPreferencesView())
                    Toggle("共享图像捕获", isOn: Binding(get: { sharedCapture }, set: { value in
                        UserDefaults.standard.set(value, forKey: "LinuxRunnerGUISharedImages")
                        sharedCapture = value
                    }))
                    Text("重启桌面后生效。关闭后使用套接字捕获。如果共享捕获不可用，会自动使用套接字捕获。").font(.caption).foregroundColor(.secondary)
                    HStack { Button("适应", action: { action("fit") }); Spacer(); Button("实际大小", action: { action("actual") }); Spacer(); Button("全屏", action: { action("fullscreen") }) }
                    Toggle("外接桌面输出", isOn: $externalOutput)
                    LabeledContentRow("外接场景", value: state["externalConnected"] as? Bool == true ? "Connected" : "未连接")
                    if let maximum = state["screenMaximumRefresh"] as? Int, maximum > 0 { Text("iOS 屏幕能力：最高 \(maximum) Hz。这不是实测的 Linux 帧率。").font(.caption).foregroundColor(.secondary) }
                    if let modes = state["screenModes"] as? [String], !modes.isEmpty { DisclosureGroup("iOS 屏幕模式 · 只读") { ForEach(modes, id: \.self) { Text($0).font(.caption) }; Text("这是宿主屏幕的能力，不是额外的客户机分辨率或刷新率控制项。").font(.caption).foregroundColor(.secondary) } }
                    Button("无线显示（AirPlay）…") { action("wireless") }
                    Text("“适应”会保持宽高比。客户机分辨率在下次启动桌面时生效；更改查看器缩放时会保留当前 Xvfb 会话。").font(.caption).foregroundColor(.secondary)
                }
                Section("输入") {
                    Button(state["touchpad"] as? Bool == true ? "在此设备上显示桌面" : state["trackpadRequested"] as? Bool == true ? "断开触控板连接" : "将 iPhone 用作触控板") { action("touchpad") }
                    if state["trackpadReady"] as? Bool != true { Text("当有独立显示器和桌面画面时，启用外接输出并打开触控板控制。").font(.caption).foregroundColor(.secondary) }
                    Toggle("竖屏时在桌面下方显示触控板", isOn: $portraitTouchpad)
                    Text("在 iPhone 竖屏时利用桌面下方的空间。键盘打开时会隐藏；横屏和外接显示器不受影响。").font(.caption).foregroundColor(.secondary)
                    Text("触控板灵敏度：\(touchpadGain, specifier: "%.2g")×").font(.caption)
                    Slider(value: $touchpadGain, in: 0.25...4, step: 0.25).accessibilityLabel("触控板灵敏度")
                    Text("鼠标灵敏度：\(mouseGain, specifier: "%.2g")×").font(.caption)
                    Slider(value: $mouseGain, in: 0.25...4, step: 0.25).accessibilityLabel("鼠标灵敏度")
                    Text("滚动灵敏度：\(scrollGain, specifier: "%.2g")×").font(.caption)
                    Slider(value: $scrollGain, in: 0.25...4, step: 0.25).accessibilityLabel("滚动灵敏度")
                    NavigationLink("键盘与终端", destination: TerminalSettingsView())
                    Button("粘贴剪贴板文本") { action("clipboard") }
                    Text("滑动移动、轻点单击、按住滑动拖动；触控板模式下双指滚动或轻点表示右键。剪贴板文本只在你请求时发送。").font(.caption).foregroundColor(.secondary)
                }
                Section("桌面会话") {
                    Button(alive ? "重新连接查看器" : "启动桌面") { action("start") }.disabled(!LRRuntimeBridge.isRunning())
                    Button("重启桌面") { pending = "restart" }.disabled(!alive)
                    Button("停止桌面", role: .destructive) { pending = "stop" }.disabled(!alive)
                    NavigationLink("桌面环境", destination: DesktopEnvironmentView())
                    Button("安装 / 修复桌面组件") { action("install") }.disabled(LRRuntimeBridge.installationRunning())
                    NavigationLink("桌面日志", destination: DesktopLogsContent())
                }
                Section { NavigationLink("文件共享", destination: DesktopFileSharingDestination()) }
                Section("高级") {
                    LabeledContentRow("Presentation", value: value("presenter"))
                    NavigationLink("客户机图形后端", destination: GraphicsSettingsView())
                    Text(value("statusDetail")).font(.caption).textSelection(.enabled)
                    Text("更改查看器不会替换 X11，也不会创建另一个 Linux 会话。连接状态不代表 GPU 占用或无线性能。").font(.caption).foregroundColor(.secondary)
                }
            }.navigationTitle("桌面设置").toolbar { Button("完成") { dismiss() } }
        }.navigationViewStyle(.stack).onAppear(perform: refresh).onReceive(tick) { _ in refresh() }
            .alert("\(pending == "restart" ? "重启" : "停止")桌面？", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } })) {
                Button("取消", role: .cancel) { pending = nil }
                Button("继续", role: .destructive) { let operation = pending; pending = nil; if let operation { action(operation) } }
            } message: { Text("请先保存文档。这会关闭此桌面中的应用程序。Linux 文件和其他终端会话仍保留。") }
    }
}
private struct LabeledContentRow: View {
    let title: String
    let value: String
    init(_ title: String, value: String) { self.title = title; self.value = value }
    var body: some View { HStack(alignment: .firstTextBaseline) { Text(title); Spacer(); Text(value).foregroundColor(.secondary).multilineTextAlignment(.trailing).textSelection(.enabled) } }
}
private struct DesktopLogsContent: View {
    @State private var entries: [[String: Any]] = []
    @State private var search = ""
    @State private var component = "All"
    @State private var severity = "All"
    @State private var loading = false
    @State private var failure: String?
    @State private var share: ExportItem?
    private var filtered: [[String: Any]] { entries.filter { entry in
        (component == "All" || entry["category"] as? String == component) &&
        (severity == "All" || entry["level"] as? String == severity) &&
        (search.isEmpty || (entry["message"] as? String ?? "").localizedCaseInsensitiveContains(search))
    } }
    private func refresh() {
        guard !loading else { return }; loading = true
        Task.detached {
            let records = LRRuntimeBridge.desktopDiagnosticEntries().compactMap { $0 as? [String: Any] }
            await MainActor.run { entries = records; loading = false }
        }
    }
    private func timestamp(_ entry: [String: Any]) -> String {
        let seconds = (entry["timestamp"] as? NSNumber)?.doubleValue ?? 0
        guard seconds > 0 else { return "时间不可用" }
        let time = Date(timeIntervalSince1970: seconds).formatted(date: .omitted, time: .standard)
        return entry["file_time"] as? Bool == true ? "文件更新于 " + time : time
    }
    private var copiedText: String { filtered.map { "\(timestamp($0)) · \($0["level"] ?? "") · \($0["category"] ?? "")\n\($0["message"] ?? "")" }.joined(separator: "\n\n") }
    var body: some View {
        List {
            Section("筛选") {
                Picker("组件", selection: $component) { Text("All").tag("All"); ForEach(Array(Set(entries.compactMap { $0["category"] as? String })).sorted(), id: \.self) { Text($0).tag($0) } }
                Picker("严重程度", selection: $severity) { Text("All").tag("All"); ForEach(["ERROR", "WARNING", "INFO", "DEBUG", "TRACE"], id: \.self) { Text($0).tag($0) } }
                if loading { ProgressView("正在读取诊断日志尾部…") }
                Text("应用输出已筛选并脱敏。日志尾部的时间戳是文件修改时间，而非逐行事件时间。").font(.caption).foregroundColor(.secondary)
            }
            Section("桌面诊断") {
                ForEach(Array(filtered.enumerated()), id: \.offset) { _, entry in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(timestamp(entry)) · \(entry["level"] ?? "") · \(entry["category"] ?? "")").font(.caption).foregroundColor(.secondary)
                        Text(entry["message"] as? String ?? "").font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    }
                }
                if !loading && filtered.isEmpty { Text("没有匹配的诊断记录。请启动桌面，或在出现故障后刷新。").foregroundColor(.secondary) }
            }
            Section("分享") {
                Button("复制筛选后的日志") { UIPasteboard.general.string = copiedText }
                Button("导出诊断包") {
                    Task.detached {
                        do { let url = try LRRuntimeBridge.exportFullDiagnosticBundle(); await MainActor.run { share = ExportItem(url: url) } }
                        catch { await MainActor.run { failure = error.localizedDescription } }
                    }
                }
                if let failure { Text(failure).foregroundColor(.orange) }
            }
        }.navigationTitle("桌面日志").searchable(text: $search, prompt: "搜索诊断消息")
            .toolbar { Button("刷新", action: refresh) }.onAppear(perform: refresh)
            .sheet(item: $share) { ShareView(item: $0) }
    }
}
private struct DesktopLogsScreen: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View { NavigationView { DesktopLogsContent().toolbar { Button("完成") { dismiss() } } }.navigationViewStyle(.stack) }
}

private struct DesktopPreferencesView: View {
    @State private var resolution = 3
    @AppStorage("LinuxRunnerDesktop.autoFullscreen") private var autoFullscreen = true
    @State private var metalPresentation = false
    private var key: String { "LinuxRunnerDesktop.resolution." + LRRuntimeBridge.activeRootName() }
    var body: some View { Form {
        Section("下次启动桌面") {
            Picker("分辨率", selection: $resolution) { Text("640 × 480").tag(0); Text("800 × 600").tag(1); Text("1024 × 768").tag(2); Text("960 × 540 · 宽屏").tag(3); Text("适应屏幕").tag(4) }
            Toggle("沉浸式横屏", isOn: $autoFullscreen)
            Text("保存文档并停止当前桌面后生效。现有会话不会被调整大小或中断。").font(.caption)
        }
        Section("交互") {
            Text("横屏会利用可用显示区域并保持宽高比。双指缩放；放大时双指平移，适应屏幕时双指滚动。长按表示右键。")
            Text("“桌面设置”提供适应、实际大小和全屏。使用恢复按钮可重新显示控制项。")
        }
        Section("帧缓冲呈现") {
            Toggle("Metal 呈现 · 实验性", isOn: $metalPresentation)
            Text("重新打开查看器时生效。通过 Metal 呈现接收到的显示更新，并以 Core Graphics 作为回退。在 iPad 上、Linux Metal GPU 启用时，SteamOS 默认开启。Linux GPU 和执行引擎分别在“设置 › 图形”中选择。").font(.caption)
        }
        Section("执行") { Text("ARM64 解释器；不需要 JIT。Linux 应用的渲染器在“设置 › 图形”中选择。").font(.caption) }
    }.navigationTitle("显示与手势").onAppear { resolution = LRRuntimeBridge.desktopResolutionIndex(); metalPresentation = LRRuntimeBridge.desktopMetalPresentationEnabled() }.onChange(of: resolution) { UserDefaults.standard.set($0, forKey: key) }.onChange(of: metalPresentation) { UserDefaults.standard.set($0, forKey: "LinuxRunnerDesktop.metalPresentation") } }
}
/// Graphics renderer for Linux applications, plus live evidence of what actually ran on the GPU.
// Folders the user picks in Files (iPhone, iCloud Drive, other providers or an
// external drive) appear in Linux at /mnt/<name>. Access is security-scoped and
// remembered with a bookmark; only folders picked here are reachable.
// Public host information only: no SSID entitlement, scan, probe or namespace.
@MainActor private final class HostNetworkStatus: ObservableObject {
    @Published var status = "正在等待系统网络路径"
    @Published var connection = "Unknown"
    @Published var details = ""
    @Published var addresses: [String] = []
    @Published var availableInterfaces: [String] = []
    private var monitor: NWPathMonitor?
    private var generation: UInt64 = 0
    func start() {
        guard monitor == nil else { refreshAddresses(); return }
        generation &+= 1; let generation = self.generation
        let monitor = NWPathMonitor(); self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let names: [(NWInterface.InterfaceType, String)] = [(.wifi,"Wi-Fi"),(.cellular,"蜂窝网络"),(.wiredEthernet,"以太网"),(.loopback,"回环"),(.other,"其他 / VPN")]
            let used = names.filter { path.usesInterfaceType($0.0) }.map { $0.1 }.joined(separator: ", ")
            let state = path.status == .satisfied ? "可用" : path.status == .requiresConnection ? "需要连接" : "不可用"
            let interfaces = path.availableInterfaces.map { interface in "\(interface.name) · index \(interface.index) · \(names.first(where: { $0.0 == interface.type })?.1 ?? "其他")" }.sorted()
            let details = "IPv4: \(path.supportsIPv4 ? "是" : "否") · IPv6：\(path.supportsIPv6 ? "是" : "否") · DNS：\(path.supportsDNS ? "是" : "否")" + (path.isExpensive ? " · 按流量计费" : "") + (path.isConstrained ? " · 低数据模式" : "")
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.monitor != nil, self.generation == generation else { return }
                self.status = state; self.connection = used.isEmpty ? "未选择接口" : used
                self.details = details; self.availableInterfaces = interfaces; self.refreshAddresses()
            }
        }
        monitor.start(queue: DispatchQueue(label: "dev.linuxrunner.network-status"))
        refreshAddresses()
    }
    func stop() { generation &+= 1; monitor?.cancel(); monitor = nil }
    deinit { monitor?.cancel() }
    func refreshAddresses() {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { addresses = ["无法获取接口快照"]; return }
        defer { freeifaddrs(list) }
        var result = Set<String>(), cursor = list
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let name = entry.pointee.ifa_name, let address = entry.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) || address.pointee.sa_family == UInt8(AF_INET6) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                result.insert("\(String(cString: name)): \(String(cString: host))")
            }
        }
        addresses = result.sorted()
    }
}
private struct NetworkDiagnosticsView: View {
    @StateObject private var network = HostNetworkStatus()
    var body: some View {
        List {
            Section {
                HStack { Text("系统网络路径"); Spacer(); Text(network.status).foregroundStyle(.secondary) }
                HStack { Text("连接"); Spacer(); Text(network.connection).foregroundStyle(.secondary) }
                Text(network.details).font(.caption)
            } header: { Text("iOS 网络路径") } footer: { Text("路径可用并不代表某个服务器可访问，也不代表已获得本地网络权限。此屏幕打开期间，iOS 会报告变化。") }
            Section {
                ForEach(network.addresses, id: \.self) { Text($0).font(.caption.monospaced()).textSelection(.enabled) }
                Button("刷新地址", action: network.refreshAddresses)
            } header: { Text("主机接口地址") } footer: { Text("这些是真实的主机地址，与 iOS 和其他 App 共用；LinuxRunner 没有独立的网络命名空间。分享截图前请检查地址。此屏幕不会发送任何网络请求。") }
            Section("iOS 可用的接口") {
                ForEach(network.availableInterfaces, id: \.self) { Text($0).font(.caption.monospaced()) }
                Text("被 iOS 识别的以太网适配器可以通过主机路由承载 LinuxRunner 的连接。此列表不识别其 USB 芯片型号，也不会把适配器直接交给 Linux 独享。当前连接类型显示在上方。").font(.caption).foregroundColor(.secondary)
            }
            Section {
                Text("Linux 的 TCP 和 UDP 套接字使用主机套接字。Linux 的接口查询只提供只读的兼容视图。主机路由和本地网络权限仍由 iOS 控制。")
                Text("iOS 普通公开 API 不提供附近 Wi-Fi 扫描和原始接口控制。此屏幕不会请求定位权限或 Wi-Fi 权限。")
            } header: { Text("能力") }
        }.navigationTitle("网络").onAppear { network.start() }.onDisappear { network.stop() }
    }
}

// Linux programs' sound plays on the iPhone while a desktop or app session
// runs (PulseAudio in the session → loopback stream → AVAudioEngine).
// What external devices reach Linux, detected live through public iOS APIs.
// iOS gives apps no raw USB access, so each category says which path it uses.
private struct DevicesView: View {
    private struct Row: Identifiable { let id = UUID(); let name: String; let symbol: String; let detected: String; let linux: String; let works: Bool; let connected: Bool }
    @State private var rows: [Row] = []
    @State private var input: [String: Any] = [:]
    @AppStorage("LinuxRunnerInput.mouseMode") private var mouseMode = "auto"
    @AppStorage("LinuxRunnerDesktop.externalDisplay") private var externalOutput = true
    @State private var wirelessHelp = false
    @State private var selected: Row?
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    private func tile(_ row: Row) -> some View {
        Button { selected = row } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    LRIconTile(symbol: row.symbol, colors: row.works ? [.blue, .cyan] : [.gray, Color(.darkGray)], size: 34)
                    Spacer()
                    if row.connected { Circle().fill(Color.green).frame(width: 8, height: 8) }
                }
                Text(row.name).font(.subheadline.weight(.semibold)).foregroundColor(.primary).lineLimit(2).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                HStack(spacing: 6) {
                    LRStatusPill(text: row.works ? "Works" : "尚未", color: row.works ? .green : .secondary)
                    Text(row.detected).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                }
            }
            .padding(12).frame(maxWidth: .infinity, minHeight: 128, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
        }.buttonStyle(HomeTileStyle())
    }
    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                // Connected and supported devices; tap one for what Linux can do with it.
                let pairs = stride(from: 0, to: rows.count, by: 2).map { Array(rows[$0..<min($0 + 2, rows.count)]) }
                VStack(spacing: 12) {
                    ForEach(pairs.indices, id: \.self) { index in
                        HStack(spacing: 12) {
                            ForEach(pairs[index]) { tile($0) }
                            if pairs[index].count == 1 { Color.clear.frame(maxWidth: .infinity) }
                        }
                    }
                }

                LRCard(title: "开发板", symbol: "memorychip", colors: [.orange, .red]) {
                    VStack(spacing: 6) {
                        NavigationLink(destination: BluetoothSerialView()) { LRNavRow(title: "蓝牙串口", subtitle: "ESP32, Arduino BLE → /dev/ttyBLE", symbol: "dot.radiowaves.left.and.right", colors: [.blue, .indigo]) }
                        Divider()
                        NavigationLink(destination: USBSerialView()) { LRNavRow(title: "USB 串口适配器", subtitle: "Pico, ESP32-S3, Leonardo → /dev/ttyMIDI", symbol: "cable.connector", colors: [.teal, .green]) }
                        Divider()
                        NavigationLink(destination: EmbeddedCompatibilityView()) { LRNavRow(title: "可用功能", subtitle: "在 iPhone 上做嵌入式开发", symbol: "checklist", colors: [.purple, .pink]) }
                    }.buttonStyle(.plain)
                }

                LRCard(title: "鼠标与指针", symbol: "cursorarrow.rays", colors: [.indigo, .purple]) {
                    LRChoiceList(choices: [
                        LRChoice(id: "auto", title: "自动", subtitle: "连接鼠标或开启辅助触控时进入指针模式", symbol: "wand.and.stars"),
                        LRChoice(id: "touch", title: "触控手势", subtitle: "轻点单击，长按右键", symbol: "hand.tap"),
                        LRChoice(id: "pointer", title: "鼠标指针", subtitle: "在指针处单击；支持拖动和双击", symbol: "cursorarrow"),
                    ], selection: $mouseMode)
                    LRMoreInfo(title: "实时输入") {
                        ForEach(inputLines, id: \.self) { line in Text(line).font(.caption.monospaced()) }
                        Text("打开桌面并使用鼠标，然后返回此处查看 iOS 实际传递了哪些事件。")
                    }
                }

                LRCard(title: "外接显示器", symbol: "tv", colors: [.cyan, .blue]) {
                    Toggle("在已连接的显示器上显示桌面", isOn: $externalOutput).font(.subheadline)
                    Button { wirelessHelp = true } label: { Label("通过 AirPlay 连接", systemImage: "airplayvideo") }.font(.subheadline.weight(.semibold))
                    LRMoreInfo {
                        Text("USB-C 或 AirPlay 显示器会在独立窗口中显示桌面，输入仍留在此设备上。使用独立显示器时请选择“桌面 → 将此设备用作触控板”；仅镜像时两个屏幕显示相同内容。")
                        Text("分辨率在桌面启动时确定：更换显示器后请以“适应屏幕”重启桌面。软件渲染限制为 1600 × 1200。")
                        Text("Linux 无法直接控制原始 USB 设备；iOS 支持的设备可通过上述接口使用。")
                    }
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 12).padding(.bottom, 96)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("设备").navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: refresh).onReceive(timer) { _ in refresh() }
        .alert(selected?.name ?? "", isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } })) {
            Button("确定", role: .cancel) { selected = nil }
        } message: { Text(selected.map { "\($0.detected)\n\n\($0.linux)" } ?? "") }
        .alert("无线 Linux 桌面", isPresented: $wirelessHelp) {
            Button("确定", role: .cancel) { }
        } message: {
            Text("连接到与支持 AirPlay 的电视、Apple TV 或 Mac 相同的 Wi-Fi。打开 iOS 控制中心 → 屏幕镜像并选择该设备，然后打开 Linux 桌面。使用独立显示器时请用“外接桌面输出”；否则选择“桌面 → 无线显示 → 使用全屏桌面”。接收设备兼容性各不相同，仅支持 Miracast 的接收器无法使用。")
        }
    }
    private var inputLines: [String] {
        var lines = ["pointer mode: \(input["pointer_mode"] ?? "?")", "AssistiveTouch: \((input["assistive_touch"] as? Bool ?? false) ? "on" : "off")",
                     "GameController mice: \(input["gc_mice"] ?? "none")", "latency (event → X11): \(input["latency_ms"] ?? "none")"]
        if let counts = input["counts"] as? [String: NSNumber] { lines += counts.keys.sorted().map { "\($0): \(counts[$0]!)" } }
        return lines
    }
    private func refresh() {
        input = LRRuntimeBridge.inputDiagnostics() as? [String: Any] ?? [:]
        let folders = LRRuntimeBridge.sharedFolders()
        let available = folders.filter { $0["available"] == "yes" }.count
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portName }.joined(separator: ", ")
        let controllers = GCController.controllers().map { $0.vendorName ?? "Controller" }
        let keyboard = GCKeyboard.coalesced != nil, mouse = !GCMouse.mice().isEmpty
        rows = [
            Row(name: "键盘", symbol: "keyboard", detected: keyboard ? "Connected" : "None", linux: "USB 和蓝牙键盘的按键会发送到 Linux 桌面和终端。", works: true, connected: keyboard),
            Row(name: "鼠标与触控板", symbol: "computermouse", detected: mouse ? "Connected" : "None", linux: "通过 iOS 指针事件在桌面上移动指针、单击和滚动。在 iPhone 上，iOS 通过辅助触控提供指针。", works: true, connected: mouse),
            Row(name: "磁盘与文件夹", symbol: "externaldrive", detected: folders.isEmpty ? "未共享" : "\(available) of \(folders.count)", linux: "在“文件共享”中共享的文件夹（磁盘、iCloud 或“我的 iPhone”）会在 Linux 的 /mnt/<名称> 出现。", works: true, connected: available > 0),
            Row(name: "音频输出", symbol: "hifispeaker", detected: outputs.isEmpty ? "None" : outputs, linux: "Linux 的声音通过 iOS 当前的音频输出播放，包括 USB 声卡和耳机。", works: true, connected: !outputs.isEmpty),
            Row(name: "麦克风", symbol: "mic", detected: "—", linux: "此版本中 Linux 程序无法录制音频。", works: false, connected: false),
            Row(name: "游戏手柄", symbol: "gamecontroller", detected: controllers.isEmpty ? "None" : controllers.joined(separator: ", "), linux: "iOS 能识别，但尚未作为摇杆传递给 Linux 程序。", works: false, connected: !controllers.isEmpty),
            Row(name: "USB 串口与原始 USB", symbol: "cable.connector", detected: "—", linux: "iOS 不允许 App 以 USB 主机方式访问 CH340、CP210x 或 FTDI 芯片。请改用 USB 串口适配器（USB MIDI）、蓝牙串口或 Wi-Fi。", works: false, connected: false),
        ]
    }
}

// Terminal & Keyboard in LinuxRunner's own design, over the same stored
// terminal preferences the terminal reads (UserPreferences).
// Native screens opened from Objective-C (the terminal's settings button and
// Command-comma), replacing the inherited Linux iOS Kit settings storyboard.
@objc(LRNativeScreens) final class LRNativeScreens: NSObject {
    @objc static func terminalSettings() -> UIViewController {
        let host = UIHostingController(rootView: NavigationView { TerminalSettingsView() }.navigationViewStyle(.stack))
        host.modalPresentationStyle = .formSheet
        return host
    }
}

// Open-source components and their licenses (native; replaces the inherited
// About storyboard). Bundled notice files are shown verbatim.
private struct NoticesView: View {
    @Environment(\.dismiss) private var dismiss
    private let components: [(String, String)] = [
        ("iSH", "LinuxRunner 的运行时源自 iSH。GNU GPL 第 3 版（0e3a4144 之后的贡献也适用 GPL 第 2 版），iSH 应用商店条款见 LICENSE.IOS。"),
        ("ios-linuxkit (Rui Carmo)", "LinuxRunner 的直接上游，其本身也源自 iSH。许可证条款与 iSH 相同。"),
        ("Linux 内核头文件", "GNU GPL 第 2 版，附 Linux 系统调用说明。"),
        ("xterm.js, hterm, ghostty-web", "终端前端：MIT（xterm.js）、BSD 3-Clause（hterm，The Chromium OS Authors）、ghostty-web（见项目声明）。"),
        ("Fira Code and JetBrains Mono (Nerd Fonts)", "SIL Open Font License 1.1。"),
        ("Alpine Linux minirootfs 3.24.2 (bundled)", "BusyBox、apk-tools、alpine-baselayout、scanelf：GPL-2.0；musl：MIT；OpenSSL：Apache-2.0；zlib：Zlib；ca-certificates：MPL-2.0 和 MIT。来源：Alpine aports。"),
        ("libarchive", "BSD 2-Clause 许可证。"),
        ("glslang and SPIRV-Cross", "BSD 3-Clause / Apache 2.0（见下方声明）。"),
        ("Mesa (guest graphics, installed from Debian)", "MIT 许可证。"),
        ("Debian and Alpine packages", "从发行版官方软件源安装，遵循各软件包自身的许可证（Linux 中的 /usr/share/doc/<软件包>/copyright）。"),
    ]
    private var bundled: [(String, String)] {
        guard let support = Bundle.main.url(forResource: "GUISupport", withExtension: "bundle") else { return [] }
        return ["gpu-bridge-notice.txt", "shader-compiler-notices.txt", "mesa-demos-notice.txt", "terminal-notices.txt"].compactMap { name in
            (try? String(contentsOf: support.appendingPathComponent(name))).map { (name, $0) }
        }
    }
    var body: some View {
        NavigationView {
            List {
                Section { ForEach(components, id: \.0) { item in VStack(alignment: .leading, spacing: 4) { Text(item.0).font(.headline); Text(item.1).font(.footnote).foregroundStyle(.secondary) } } }
                ForEach(bundled, id: \.0) { item in Section(item.0) { Text(item.1).font(.caption.monospaced()).textSelection(.enabled) } }
            }
            .navigationTitle("声明与致谢")
            .toolbar { Button("完成") { dismiss() } }
        }.navigationViewStyle(.stack)
    }
}

private struct TerminalSettingsView: View {
    private let prefs = UserPreferences.shared()
    @State private var fontSize = 12.0
    @State private var cursor = 0
    @State private var blink = true
    @State private var scheme = 0
    @State private var capsLock = 0
    @State private var optionEscape = false
    @State private var backtickEscape = false
    @State private var controlSpace = false
    @State private var hideExtraKeys = false
    @AppStorage("LinuxRunnerTerminal.sharpness") private var sharpness = "sharp"
    var body: some View {
        Form {
            Section {
                Picker("文字清晰度", selection: $sharpness) { Text("清晰").tag("sharp"); Text("均衡").tag("balanced"); Text("省电").tag("battery") }
                    // Re-sending a preference makes open terminals apply the new density now.
                    .onChange(of: sharpness) { _ in prefs.fontSize = prefs.fontSize }
            } footer: { Text("“清晰”会以屏幕的完整分辨率绘制终端文字。“省电”每个点使用一个像素，与旧版 iPhone 一致：更省电，但在 Retina 屏幕上会模糊。") }
            Section("外观") {
                Stepper(value: $fontSize, in: 8...32, step: 1) { HStack { Text("字号"); Spacer(); Text("\(Int(fontSize)) pt").foregroundStyle(.secondary) } }
                    .onChange(of: fontSize) { prefs.fontSize = NSNumber(value: $0) }
                Picker("光标", selection: $cursor) { Text("方块").tag(0); Text("竖线").tag(1); Text("下划线").tag(2) }
                    .onChange(of: cursor) { if let v = CursorStyle(rawValue: $0) { prefs.cursorStyle = v } }
                Toggle("光标闪烁", isOn: $blink).onChange(of: blink) { prefs.blinkCursor = $0 }
                Picker("颜色", selection: $scheme) { Text("跟随系统").tag(0); Text("浅色").tag(1); Text("深色").tag(2) }
                    .onChange(of: scheme) { prefs.colorScheme = .init(rawValue: $0) ?? prefs.colorScheme }
            }
            Section {
                Picker("Caps Lock", selection: $capsLock) { Text("Caps Lock").tag(0); Text("Control").tag(1); Text("Escape").tag(2) }
                    .onChange(of: capsLock) { if let v = CapsLockMapping(rawValue: $0) { prefs.capsLockMapping = v } }
                Toggle("Option 键发送 Esc", isOn: $optionEscape).onChange(of: optionEscape) { prefs.optionMapping = $0 ? OptionMapEsc : OptionMapNone }
                Toggle("反引号键发送 Esc", isOn: $backtickEscape).onChange(of: backtickEscape) { prefs.backtickMapEscape = $0 }
                Toggle("Ctrl-空格 发送到 Linux", isOn: $controlSpace).onChange(of: controlSpace) { prefs.overrideControlSpace = $0 }
                Toggle("连接硬件键盘时隐藏额外按键", isOn: $hideExtraKeys).onChange(of: hideExtraKeys) { prefs.hideExtraKeysWithExternalKeyboard = $0 }
            } header: { Text("键盘") } footer: { Text("终端的按键栏在屏幕上提供 Esc、Tab、Ctrl、Alt 和方向键。更改会应用到已打开的终端。") }
        }
        .navigationTitle("终端与键盘")
        .onAppear {
            fontSize = prefs.fontSize.doubleValue; cursor = prefs.cursorStyle.rawValue; blink = prefs.blinkCursor; scheme = prefs.colorScheme.rawValue
            capsLock = prefs.capsLockMapping.rawValue; optionEscape = prefs.optionMapping == OptionMapEsc; backtickEscape = prefs.backtickMapEscape
            controlSpace = prefs.overrideControlSpace; hideExtraKeys = prefs.hideExtraKeysWithExternalKeyboard
        }
    }
}

private struct AudioSettingsView: View {
    @AppStorage("LinuxRunnerAudio.enabled") private var enabled = true
    @State private var audio: [String: Any] = [:]
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    var body: some View {
        List {
            Section {
                Toggle("Linux 声音", isOn: $enabled)
            } footer: { Text("通过 iPhone 播放 Linux 程序（浏览器、播放器、游戏）的声音，并与其他 App 混音。在下次桌面或应用会话中生效。LinuxRunner 进入后台时声音停止。") }
            Section("当前会话") {
                valueRow("状态", value: audio["state"] as? String ?? "没有正在运行的会话")
                if let played = audio["played_ms"] as? Int, played > 0 {
                    valueRow("Played", value: String(format: "%.1f s", Double(played) / 1000))
                    valueRow("为降低延迟而丢弃", value: String(format: "%.1f s", Double(audio["dropped_ms"] as? Int ?? 0) / 1000))
                    valueRow("Underruns", value: "\(audio["underruns"] as? Int ?? 0)")
                }
                if let error = audio["last_error"] as? String, !error.isEmpty { Text(error).font(.footnote).foregroundStyle(.orange) }
            }
            Section("麦克风") { Text("暂不可用：此版本中 Linux 程序无法从 iPhone 麦克风录音。").font(.footnote).foregroundStyle(.secondary) }
        }
        .navigationTitle("音频")
        .onAppear(perform: refresh).onReceive(timer) { _ in refresh() }
    }
    private func valueRow(_ title: String, value: String) -> some View { HStack { Text(title); Spacer(); Text(value).foregroundStyle(.secondary).multilineTextAlignment(.trailing) } }
    private func refresh() { audio = LRRuntimeBridge.desktopSessionSummary()["audio"] as? [String: Any] ?? [:] }
}

private struct SharedFoldersView: View {
    @State private var folders: [[String: String]] = LRRuntimeBridge.sharedFolders()
    @State private var picking = false
    @State private var message: String?
    @State private var pendingRemoval: [String: String]?
    @State private var checks: [String: String] = [:]
    @State private var checking: String?
    var body: some View {
        List {
            Section {
                Button { picking = true } label: { Label("添加文件夹…", systemImage: "folder.badge.plus") }.disabled(!LRRuntimeBridge.isRunning())
                if !LRRuntimeBridge.isRunning() { Text("启动 Linux 运行时后即可添加文件夹。").font(.footnote).foregroundStyle(.secondary) }
            } footer: { Text("Linux 程序可在所示路径访问每个文件夹，并在“文件”允许的范围内读写。新文件属于默认 Linux 用户。在此移除文件夹只会删除链接，文件仍留在原处。") }
            Section("共享文件夹") {
                if folders.isEmpty { Text("尚未共享文件夹。").foregroundStyle(.secondary) }
                ForEach(folders, id: \.self) { folder in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack { Image(systemName: folder["available"] == "yes" ? "folder.fill" : "exclamationmark.triangle.fill").foregroundStyle(folder["available"] == "yes" ? Color.accentColor : Color.orange); Text(folder["displayName"] ?? folder["name"] ?? "") }
                        Text(folder["mountPoint"] ?? "").font(.caption.monospaced()).textSelection(.enabled)
                        if folder["available"] != "yes" { Text("不可用：文件夹已移动、磁盘已断开或访问权限被撤销。请重新连接，或移除后再次添加。").font(.caption).foregroundStyle(.orange) }
                        if let result = checks[folder["name"] ?? ""] { Text(result).font(.caption.monospaced()).foregroundStyle(.secondary) }
                        Button(checking == folder["name"] ? "正在检查…" : "检查访问权限") {
                            let name = folder["name"] ?? ""; checking = name
                            LRRuntimeBridge.checkSharedFolder(name) { summary in checks[name] = summary; checking = nil }
                        }.font(.caption).buttonStyle(.borderless).disabled(checking != nil || !LRRuntimeBridge.isRunning())
                    }.swipeActions { Button("删除", role: .destructive) { pendingRemoval = folder } }
                }
            }
            if let message { Section { Text(message).font(.footnote) } }
        }
        .navigationTitle("共享文件夹")
        .onAppear { folders = LRRuntimeBridge.sharedFolders() }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                do { try LRRuntimeBridge.addSharedFolder(url); folders = LRRuntimeBridge.sharedFolders(); message = "共享于 " + (folders.first { $0["path"] == url.path }?["mountPoint"] ?? "/mnt") + "." }
                catch { message = error.localizedDescription }
            case .failure(let error): message = error.localizedDescription
            }
        }
        .alert("移除共享文件夹？", isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })) {
            Button("取消", role: .cancel) { pendingRemoval = nil }
            Button("删除", role: .destructive) { if let name = pendingRemoval?["name"] { LRRuntimeBridge.removeSharedFolder(name) }; pendingRemoval = nil; folders = LRRuntimeBridge.sharedFolders() }
        } message: { Text("Linux 程序将无法访问 \(pendingRemoval?["mountPoint"] ?? "此文件夹")。文件夹中的文件不会被删除。") }
    }
}

private struct DesktopEnvironmentView: View {
    @AppStorage private var environment: String
    @AppStorage private var hyprlandEffects: String
    init() {
        let key = "LinuxRunnerDesktop.environment." + LRRuntimeBridge.activeRootName()
        let previous = LRRuntimeBridge.activeEnvironmentIsDebian() && !LRRuntimeBridge.activeEnvironmentIsKali() && !LRRuntimeBridge.activeEnvironmentIsUbuntu() ? UserDefaults.standard.string(forKey: "LinuxRunnerDesktop.environment") : nil
        _environment = AppStorage(wrappedValue: previous ?? "linuxrunner", key)
        _hyprlandEffects = AppStorage(wrappedValue: "visual", "LinuxRunnerDesktop.hyprland.effects." + LRRuntimeBridge.activeRootName())
    }
    @State private var installed: [String: Bool] = [:]
    @State private var wayfireDisplayReady = LRRuntimeBridge.wayfireBridgeDependenciesInstalled()
    @State private var installing: String?
    @State private var progress: String?
    @State private var failure: String?
    @State private var pendingInstall: DesktopOption?
    private let distro = DesktopCatalog.activeDistribution()
    // Only desktops this distribution can install and start are listed.
    private var options: [DesktopOption] { DesktopCatalog.offered(distro) }
    private var current: DesktopOption { options.first { $0.id == environment } ?? DesktopCatalog.option("linuxrunner") }
    private func isInstalled(_ id: String) -> Bool { installed[id] ?? DesktopCatalog.isInstalled(id) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                hero
                Text("适用于 \(DesktopCatalog.distributionName(distro))".uppercased())
                    .font(.caption.weight(.semibold)).foregroundColor(.secondary).padding(.horizontal, 4)
                VStack(spacing: 10) {
                    ForEach(options) { option in
                        DesktopChoiceCard(option: display(option), distro: distro, selected: current.id == option.id,
                                          installed: isInstalled(option.id), progress: installing == option.id ? (progress ?? "正在启动") : nil,
                                          enabled: installing == nil && (isInstalled(option.id) || LRRuntimeBridge.isRunning())) { choose(option) }
                    }
                }
                if current.id == "hyprland" { hyprlandEffectsCard }
                if current.id == "wayfire" && isInstalled("wayfire") && !wayfireDisplayReady && ["debian", "arch", "fedora"].contains(distro) {
                    Button { install(DesktopCatalog.option("wayfire")) } label: {
                        Label(installing == "wayfire" ? "正在安装…" : "安装 Wayfire 显示组件", systemImage: "display.and.arrow.down")
                            .frame(maxWidth: .infinity).padding(12)
                            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
                    }.disabled(installing != nil || !LRRuntimeBridge.isRunning())
                }
                if let failure {
                    Label(failure, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundColor(.orange)
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.orange.opacity(0.12)))
                }
                Text(LRRuntimeBridge.isRunning()
                     ? "在下次启动桌面时生效；切换前请先停止正在运行的桌面。桌面组件从 \(DesktopCatalog.distributionName(distro)) 自带的软件源安装（需要联网一次）。LinuxRunner 桌面始终保留作为后备。"
                     : "启动 Linux 后即可安装桌面。已安装的桌面现在即可选择，并在下次启动桌面时生效。")
                    .font(.footnote).foregroundColor(.secondary).padding(.horizontal, 4)
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("桌面环境")
        .onAppear(perform: refresh)
        .confirmationDialog(pendingInstall.map { "安装 \($0.title)？" } ?? "", isPresented: Binding(get: { pendingInstall != nil }, set: { if !$0 { pendingInstall = nil } }), titleVisibility: .visible) {
            if let option = pendingInstall { Button("安装 \(option.title)") { install(option) } }
            Button("取消", role: .cancel) { pendingInstall = nil }
        } message: { Text("从 \(DesktopCatalog.distributionName(distro)) 的软件源下载 \(pendingInstall?.title ?? "该桌面")，并设为下次启动桌面时使用。") }
    }

    private var hero: some View {
        HStack(spacing: 16) {
            DesktopBadge(desktopID: current.id, size: 64)
            VStack(alignment: .leading, spacing: 4) {
                Text("“打开桌面”将启动").font(.caption.weight(.semibold)).foregroundColor(.secondary)
                Text(display(current).title).font(.title3.weight(.bold)).foregroundColor(.primary)
                HStack(spacing: 6) {
                    DistroBadge(distributionID: distro, size: 18)
                    Text(DesktopCatalog.distributionName(distro)).font(.caption).foregroundColor(.secondary)
                    if (LRRuntimeBridge.gpuStatus() as? [String: Any])?["device"] as? Bool == true {
                        StatusChip(text: "GPU", color: .green)
                    }
                }
            }
            Spacer()
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous)
            .fill(LinearGradient(colors: [Color.accentColor.opacity(0.22), Color(.secondarySystemGroupedBackground)], startPoint: .topLeading, endPoint: .bottomTrailing)))
    }

    private var hyprlandEffectsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Hyprland 特效").font(.subheadline.weight(.semibold))
            Picker("特效", selection: $hyprlandEffects) {
                Text("性能").tag("performance"); Text("均衡").tag("balanced"); Text("视觉").tag("visual")
            }.pickerStyle(.segmented)
            Text("在下次会话生效。“性能”关闭特效；“均衡”加入轻微阴影和动画；“视觉”加入模糊。软件渲染始终关闭特效。其他 Hyprland 设置会保留。")
                .font(.caption).foregroundColor(.secondary)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
    }

    /// Distribution-specific wording for the same desktop.
    private func display(_ option: DesktopOption) -> DesktopOption {
        switch (option.id, distro) {
        case ("linuxrunner", "arch"):
            return DesktopOption(id: option.id, title: option.title, detail: "Openbox 搭配 LXQt 面板和 PCManFM-Qt。启动最快、内存占用最低。", experimental: false, lightweight: true)
        case ("xfce", "kali"):
            return DesktopOption(id: option.id, title: "Kali 桌面（Xfce）", detail: "Kali 自带桌面（kali-desktop-xfce），包含 Kali 菜单、主题和壁纸。", experimental: false, lightweight: false)
        case ("gnome", "ubuntu") where LRRuntimeBridge.activeFlavor() == "zorin":
            return DesktopOption(id: option.id, title: "Zorin 桌面", detail: "Zorin OS 自带桌面：GNOME Shell 搭配 Zorin 菜单、任务栏、桌面图标、平铺和 Zorin 主题。需要普通用户和较大内存。", experimental: true, lightweight: false)
        case ("xfce", _):
            return DesktopOption(id: option.id, title: option.title, detail: "发行版自带的 Xfce 桌面：面板、Whisker 风格菜单、Thunar 文件管理器和设置。轻量且熟悉。", experimental: false, lightweight: true)
        case ("plasma", "arch"), ("plasma", "fedora"):
            return DesktopOption(id: option.id, title: option.title, detail: "KDE Plasma Wayland：KWin、Plasma 面板、Dolphin、Konsole 和系统设置。需要普通 Linux 用户，内存占用最高。", experimental: true, lightweight: false)
        default: return option
        }
    }

    private func refresh() {
        var state: [String: Bool] = [:]
        for option in options { state[option.id] = DesktopCatalog.isInstalled(option.id) }
        installed = state
        wayfireDisplayReady = LRRuntimeBridge.wayfireBridgeDependenciesInstalled()
        if !options.contains(where: { $0.id == environment }) { environment = "linuxrunner" }
    }

    private func choose(_ option: DesktopOption) {
        failure = nil
        if isInstalled(option.id) { withAnimation(.easeInOut(duration: 0.2)) { environment = option.id } }
        else { pendingInstall = option }
    }

    private func install(_ option: DesktopOption) {
        pendingInstall = nil
        guard let installer = DesktopCatalog.installer(option.id) else { environment = option.id; return }
        failure = nil; installing = option.id; progress = "正在启动"
        installer({ progress = $0 }) { error in
            installing = nil; progress = nil
            refresh()
            if let error { failure = error.localizedDescription }
            else if isInstalled(option.id) { withAnimation { environment = option.id } }
        }
    }
}
private struct GraphicsSettingsView: View {
    @AppStorage("LinuxRunnerGraphics.mode") private var mode = "mesa-metal-resident"
    @State private var gpuMode = LRRuntimeBridge.gpuMode()
    @State private var gpu = LRRuntimeBridge.gpuStatus() as? [String: Any] ?? [:]
    @State private var vulkan = LRRuntimeBridge.vulkanEnabled()
    @State private var vulkanInstall: String?
    @State private var vulkanFailure: String?
    @AppStorage("LinuxRunner.developerMode") private var developerMode = false
    @State private var summary: [String: Any] = [:]
    private let refresh = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    private var processes: [[String: String]] { (summary["processes"] as? [[String: String]]) ?? [] }
    private var deviceActive: Bool { gpu["device"] as? Bool ?? false }
    /// "Apple A17 Pro GPU" from ANGLE's renderer string; the raw detail otherwise.
    private var chipName: String? {
        let detail = gpu["detail"] as? String ?? ""
        guard let range = detail.range(of: #"Renderer: ([^,)]+)"#, options: .regularExpression) else { return nil }
        return String(detail[range]).replacingOccurrences(of: "Renderer: ", with: "")
    }
    private var restartNeeded: Bool { (gpu["restartNeeded"] as? Bool ?? false) || (gpuMode != "metal" && gpuMode != "automatic" && deviceActive) }
    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                // Status at a glance.
                HStack(spacing: 14) {
                    LRIconTile(symbol: deviceActive ? "bolt.fill" : "cpu", colors: deviceActive ? [.green, .teal] : [.gray, Color(.darkGray)], size: 56)
                    VStack(alignment: .leading, spacing: 4) {
                        let running = LRRuntimeBridge.isRunning()
                        Text(deviceActive ? "Metal GPU 已启用" : running ? "软件渲染" : "Linux 未运行").font(.title3.weight(.bold))
                        Text(chipName ?? (deviceActive ? "通过 ANGLE 的虚拟 GPU" : running ? "Linux 图形由 CPU 渲染" : "GPU 随 Linux 一起启动")).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                        HStack(spacing: 6) {
                            if deviceActive { LRStatusPill(text: "virgl", color: .green); LRStatusPill(text: "ANGLE", color: .teal); LRStatusPill(text: "Metal", color: .blue); LRStatusPill(text: "Experimental", color: .orange) }
                            else if running { LRStatusPill(text: "Mesa", color: .secondary) }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))

                if LRRuntimeBridge.virglCompiledIn() {
                    LRCard(title: "Linux GPU", symbol: "cpu.fill", colors: [.green, .teal], value: ["automatic": "自动", "metal": "Metal", "software": "软件"][gpuMode]) {
                        LRChoiceList(choices: [
                            LRChoice(id: "automatic", title: "自动", subtitle: "启动时使用 Metal GPU，否则使用软件渲染", symbol: "wand.and.stars"),
                            LRChoice(id: "metal", title: "Metal GPU", subtitle: "由 iPhone 图形芯片提供的虚拟 GPU", symbol: "bolt.fill"),
                            LRChoice(id: "software", title: "软件", subtitle: "仅 CPU；兼容性最好，速度最慢", symbol: "cpu"),
                        ], selection: $gpuMode)
                        .onChange(of: gpuMode) { LRRuntimeBridge.setGPUMode($0); gpu = LRRuntimeBridge.gpuStatus() as? [String: Any] ?? [:] }
                        if restartNeeded { Label("重新启动 LinuxRunner 后生效", systemImage: "arrow.clockwise.circle.fill").font(.footnote.weight(.medium)).foregroundColor(.orange) }
                        LRMoreInfo {
                            Text("Linux 通过 Mesa 的 virgl 驱动获得虚拟 GPU，并由 ANGLE 转换为 Metal。桌面、Hyprland、Plasma 和 SteamOS 用它进行合成；每个应用在下方选择自己的渲染器。如果 GPU 未能启动，LinuxRunner 会使用软件渲染并说明原因。")
                            if let detail = gpu["detail"] as? String, !detail.isEmpty { Text(detail).font(.caption.monospaced()).textSelection(.enabled) }
                        }
                    }
                }

                if LRRuntimeBridge.virglCompiledIn() {
                    LRCard(title: "Vulkan", symbol: "cube.transparent.fill", colors: [.purple, .pink],
                           value: !Self.vulkanDistribution ? "不适用于此发行版" : !LRRuntimeBridge.vulkanCompiledIn() ? "Unavailable" : LRRuntimeBridge.vulkanActive() ? "Active" : vulkan ? "开" : "关闭") {
                      if !Self.vulkanDistribution {
                        Text("Vulkan 和 OpenGL 4.6（Zink）适用于 Arch Linux ARM、Manjaro、Fedora、openSUSE 和 NixOS。\(DesktopCatalog.distributionName(DesktopCatalog.activeDistribution())) 的 Mesa 尚不能在 LinuxRunner 上运行它们；其应用仍使用下方的 GPU（Metal）。")
                            .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                      } else if !LRRuntimeBridge.vulkanCompiledIn() {
                        Text("此安装缺少 Vulkan 驱动（Frameworks/KosmicKrisp.framework）。如果重新签名了应用，签名时请保留其框架。")
                            .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                      } else {
                        Toggle(isOn: $vulkan) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Linux 的 Vulkan").font(.body.weight(.semibold))
                                Text("KosmicKrisp 上的 Venus（Metal 4）。实验性").font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        .onChange(of: vulkan) { LRRuntimeBridge.setVulkanEnabled($0) }
                        if vulkan != LRRuntimeBridge.vulkanActive() { Label("重新启动 LinuxRunner 后生效", systemImage: "arrow.clockwise.circle.fill").font(.footnote.weight(.medium)).foregroundColor(.orange) }
                        let status = LRRuntimeBridge.vulkanStatus()
                        if !status.isEmpty { Text(status).font(.footnote).foregroundStyle(.secondary) }
                        if let vulkanInstall { Label(vulkanInstall, systemImage: "arrow.down.circle").font(.footnote) }
                        if let vulkanFailure { Label(vulkanFailure, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundColor(.orange) }
                        LRMoreInfo {
                            Text("Linux 应用通过发行版自带的 Mesa Venus 驱动获得 Vulkan，由 KosmicKrisp（Mesa 在 Metal 上的 Vulkan 驱动）在 iPhone GPU 上运行。配合下方的 Vulkan（Zink），OpenGL 应用也能使用：OpenGL 4.6 而非 virgl。需要 Metal 4：A14 或更新的 GPU 以及 iOS 26。已在 Mac 上测试；iPhone 上的结果仍在收集。如果 Vulkan 未能启动，OpenGL 仍照常工作。")
                        }
                      }
                    }
                }

                LRCard(title: "应用", symbol: "square.stack.3d.up.fill", colors: [.blue, .indigo], value: mode == "mesa" ? "软件" : mode == "zink" ? "Vulkan" : "GPU") {
                    LRChoiceList(choices: [
                        LRChoice(id: "mesa-metal-resident", title: "GPU（Metal）", subtitle: "OpenGL 绘制在 GPU 上运行；推荐", symbol: "bolt.fill"),
                    ] + ((LRRuntimeBridge.vulkanActive() && Self.vulkanDistribution) || mode == "zink" ? [LRChoice(id: "zink", title: "Vulkan（Zink）", subtitle: "通过 GPU 上的 Vulkan 实现 OpenGL 4.6；实验性", symbol: "cube.transparent.fill")] : []) + [
                        LRChoice(id: "mesa", title: "软件渲染（Mesa）", subtitle: "所有绘制都由 CPU 完成；用于排查问题", symbol: "cpu"),
                    ] + (developerMode || mode == "mesa-metal-verify" ? [LRChoice(id: "mesa-metal-verify", title: "Metal 校验", subtitle: "将每次绘制与 Mesa 对比；仅供诊断", symbol: "checkmark.seal")] : []),
                    selection: $mode)
                    .onChange(of: mode) { if $0 == "zink" { installVulkanDriver() } }
                    LRMoreInfo { Text(description + " 在下次启动桌面时生效，也适用于从 LinuxRunner 打开的应用；浏览器仍使用软件渲染。") }
                }

                LRCard(title: "实时", symbol: "waveform.path.ecg", colors: [.pink, .orange], value: summary["session"] as? Bool == true ? "桌面运行中" : "Idle") {
                    if summary["session"] as? Bool == true {
                        Label(routingText, systemImage: "dot.radiowaves.left.and.right").font(.subheadline)
                    } else {
                        Text("启动桌面后可查看它使用的渲染器。").font(.subheadline).foregroundStyle(.secondary)
                    }
                    ForEach(processes.indices, id: \.self) { index in
                        ProcessGraphicsRow(values: processes[index])
                            .padding(10).background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(.tertiarySystemGroupedBackground)))
                    }
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 12).padding(.bottom, 96)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("图形").navigationBarTitleDisplayMode(.inline)
        .onAppear { summary = LRRuntimeBridge.graphicsSummary(); gpu = LRRuntimeBridge.gpuStatus() as? [String: Any] ?? [:] }
        .onReceive(refresh) { _ in summary = LRRuntimeBridge.graphicsSummary() }
    }
    /// Distributions whose Mesa ran Vulkan (Venus) and Zink on LinuxRunner (Mac
    /// fixtures, docs/development/ZINK_DISTROS_20261129.md). Debian 13's Mesa
    /// crashes in Zink; the others are untested.
    static var vulkanDistribution: Bool { ["arch", "manjaro", "fedora", "opensuse", "nixos"].contains(DesktopCatalog.activeDistribution()) }
    /// Zink needs the distribution's Venus driver; installed once, on choosing it.
    private func installVulkanDriver() {
        guard vulkanInstall == nil else { return }
        vulkanFailure = nil; vulkanInstall = "正在安装 Vulkan 驱动"
        LRRuntimeBridge.installDesktop("vulkan", progress: { vulkanInstall = $0 }) { error in
            vulkanInstall = nil
            if let error { vulkanFailure = "Vulkan 驱动：" + error.localizedDescription }
        }
    }
    private var description: String {
        switch mode {
        case "zink": return "OpenGL 应用通过 Venus Vulkan 上的 Zink 使用发行版自带的 Mesa，由 iPhone GPU 通过 KosmicKrisp 绘制。Vulkan 关闭或驱动缺失时回退到 GPU（Metal）。"
        case "mesa-metal-resident": return "支持的 OpenGL 绘制通过 Metal 在 iPhone GPU 上运行，绘制之间图像保留在 GPU 上。不支持的操作回退到软件 Mesa。已在 Mac 上用 Blender 测试；设备上的结果仍在收集。"
        case "mesa-metal-verify": return "开发诊断：每次 Metal 绘制都与 Mesa 对比。速度慢得多，仅用于排查渲染差异。"
        default: return "所有 Linux 图形都由 CPU 上的 Mesa 渲染。兼容性最好，3D 应用最慢。"
        }
    }
    private var routingText: String {
        guard let line = summary["routing"] as? String else { return "正在等待会话报告渲染器…" }
        let fields = Dictionary(uniqueKeysWithValues: line.split(separator: " ").compactMap { part -> (String, String)? in
            let pair = part.split(separator: "=", maxSplits: 1); return pair.count == 2 ? (String(pair[0]), String(pair[1])) : nil })
        let active = fields["active"] ?? "?"
        if let reason = fields["reason"] { return "请求 \(fields["requested"] ?? "?")，当前使用软件渲染：" + reason.replacingOccurrences(of: "-", with: " ") }
        return active == "mesa" ? "应用使用软件渲染（Mesa）" : (active == "mesa-metal-resident" ? "应用在 Metal GPU 上绘制" : "Metal 校验运行中")
    }
}
private struct ProcessGraphicsRow: View {
    let values: [String: String]
    private func number(_ key: String) -> Double { Double(values[key] ?? "") ?? 0 }
    var body: some View {
        let metal = number("metal_draws"), mesa = number("mesa_draws"), total = metal + mesa
        let age = Date().timeIntervalSince1970 - number("updated_unix")
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(values["command"] ?? "process").font(.subheadline.weight(.semibold)).lineLimit(1)
                Spacer()
                Text(age < 5 ? String(format: "%.0f fps", number("fps")) : "idle").font(.caption.monospacedDigit()).foregroundColor(.secondary)
            }
            ProgressView(value: total > 0 ? metal / total : 0).tint(.green)
            Text(String(format: "%.0f%% 的绘制在 GPU 上 · GPU %@，软件 %@", total > 0 ? 100 * metal / total : 0, format(metal), format(mesa))).font(.caption).foregroundColor(.secondary)
            if let reasons = values["reasons"], reasons != "none" { Text("软件回退：" + reasons.replacingOccurrences(of: ",", with: ", ")).font(.caption2).foregroundColor(.secondary).lineLimit(2) }
        }.accessibilityElement(children: .combine)
    }
    private func format(_ value: Double) -> String { value >= 10_000 ? String(format: "%.0fk", value / 1000) : String(format: "%.0f", value) }
}
private struct LinuxRunnerAboutView: View {
    @State private var notices = false
    var body: some View { List {
        Section { Text("LinuxRunner").font(.system(size: 30, weight: .bold, design: .rounded)); Text("适用于 iPhone 的本地 Linux ARM64 用户空间。").foregroundColor(.secondary) }
        Section("开发者版本") {
            Text("版本 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown")（\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown")）")
            Text("源码：" + (Bundle.main.object(forInfoDictionaryKey: "LinuxRunnerSourceCommit") as? String ?? "unknown")).font(.caption).textSelection(.enabled)
            Text("Linux 用户空间 → ARM64 解释器 → Linux ABI 兼容层 → iOS/XNU").font(.caption)
        }
        Section { Button("第三方声明与致谢") { notices = true }; Text("LinuxRunner 包含开源组件，其许可证和署名信息均予保留；不会启动内核或虚拟机。").font(.caption).foregroundColor(.secondary) }
    }.navigationTitle("关于").sheet(isPresented: $notices) { NoticesView() } }
}

struct GuestCrashListView: View {
    @State private var reports: [GuestCrashReport] = []
    var body: some View {
        List {
            if reports.isEmpty { Text("没有记录到客户机应用故障。").foregroundColor(.secondary) }
            ForEach(reports) { report in
                NavigationLink(destination: GuestCrashDetailView(report: report)) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(report.summary).font(.subheadline)
                        Text(report.timestamp, style: .date).font(.caption).foregroundColor(.secondary)
                        Text("PID \(report.metadata["pid"] ?? "?") · TID \(report.metadata["tid"] ?? "?")").font(.caption).foregroundColor(.secondary)
                    }
                }
            }
            Section { Text(GuestCrashCenter.storageStatus()).font(.footnote).foregroundColor(.secondary); Text("跨重启保留最近 20 次故障。已处理的客户机信号不算崩溃，非零退出会单独标注。报告不包含任意应用输出和网页内容。").font(.footnote).foregroundColor(.secondary) }
        }.navigationTitle("应用崩溃")
            .onAppear { reports = GuestCrashCenter.reports() }
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name("LRGuestCrashRecorded"))) { _ in reports = GuestCrashCenter.reports() }
    }
}
struct GuestCrashDetailView: View {
    let report: GuestCrashReport
    var dismissible = false
    @Environment(\.dismiss) private var dismiss
    @State private var share: ExportItem?
    @State private var error: String?
    var body: some View {
        List {
            Section {
                Text(report.summary).font(.headline).textSelection(.enabled)
                Button("复制错误") { UIPasteboard.general.string = report.summary }
                Button("复制完整报告") { UIPasteboard.general.string = report.fullText }
                Button("分享报告") { do { share = ExportItem(url: try GuestCrashCenter.export(report)) } catch { self.error = error.localizedDescription } }
                if let error = error { Text(error).foregroundColor(.red) }
            }
            Section("完整报告") { Text(report.fullText).font(.system(.caption, design: .monospaced)).textSelection(.enabled) }
        }.navigationTitle("崩溃详情")
            .toolbar { if dismissible { Button("完成") { dismiss() } } }
            .sheet(item: $share) { ShareView(item: $0) }
    }
}

/// Simulator layout runs (LR_SIM_NO_SETUP=1) open the tabs directly instead
/// of the first-run setup sheet. Always false on devices.
var simulatorSuppressesSetup: Bool {
    #if targetEnvironment(simulator)
    return ProcessInfo.processInfo.environment["LR_SIM_NO_SETUP"] == "1"
    #else
    return false
    #endif
}

#if targetEnvironment(simulator)
/// Simulator-only workflow driver for reproducing user sequences without
/// touches: LR_SIM_SCRIPT="wait:10;desktop;wait:60;report;close;guitest;…".
/// Calls the same functions as the buttons; never compiled for devices.
enum SimulatorWorkflow {
    private static var started = false
    private static var reports = 0
    private static var installer: DebianInstaller?
    private static var fedoraInstaller: FedoraInstaller?
    @MainActor private static func packageDiscoveryContract(_ manager: EnvironmentManager) async {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first,
              let environment = manager.environments.first(where: { manager.active($0) }) else { return }
        let root = LRRuntimeBridge.activeRootName()
        manager.refresh()
        for _ in 0..<300 {
            if !manager.discovering && !manager.graphical.isEmpty { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let context = LRRuntimeBridge.applicationDiscoveryContextContract()
        let sample = fm.temporaryDirectory.appendingPathComponent("lr-package-tail-" + UUID().uuidString)
        let link = sample.appendingPathExtension("link")
        var bounded: [String: Bool] = [:]
        do {
            guard !fm.fileExists(atPath: sample.path), fm.createFile(atPath: sample.path, contents: nil) else { throw EnvironmentError.invalidMetadata }
            defer { try? fm.removeItem(at: sample); try? fm.removeItem(at: link) }
            let handle = try FileHandle(forWritingTo: sample)
            let marker = Data("☃PACKAGE_TAIL_OK\n".utf8), size: UInt64 = 64 * 1024 * 1024
            try handle.truncate(atOffset: size); try handle.seek(toOffset: size - UInt64(marker.count))
            try handle.write(contentsOf: marker); try handle.close()
            bounded["large_log_tail"] = LRRuntimeBridge.boundedDiagnosticTail(sample, maxBytes: 18) == "PACKAGE_TAIL_OK\n"
            bounded["allocation_cap"] = LRRuntimeBridge.boundedDiagnosticTail(sample, maxBytes: UInt.max).utf8.count <= 262144
            try fm.createSymbolicLink(at: link, withDestinationURL: sample)
            bounded["symlink_refused"] = LRRuntimeBridge.boundedDiagnosticTail(link, maxBytes: 18).isEmpty
            bounded["directory_refused"] = LRRuntimeBridge.boundedDiagnosticTail(fm.temporaryDirectory, maxBytes: 18).isEmpty
        } catch { bounded["fixture_error"] = false }
        var scans: [[String: Any]] = []
        var reads: [[String: Any]] = []
        let observer = NotificationCenter.default.addObserver(forName: Notification.Name("LRSimulatorApplicationDiscovery"), object: nil, queue: .main) { note in
            if let values = note.userInfo as? [String: Any] { scans.append(values) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let readObserver = NotificationCenter.default.addObserver(forName: Notification.Name("LRSimulatorPackageResultRead"), object: nil, queue: .main) { note in
            if let values = note.userInfo as? [String: Any] { reads.append(values) }
        }
        defer { NotificationCenter.default.removeObserver(readObserver) }
        var gaps: [Double] = []
        var previous = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 0.02, repeats: true) { _ in
            let now = ProcessInfo.processInfo.systemUptime
            gaps.append((now - previous) * 1000); previous = now
        }
        RunLoop.main.add(timer, forMode: .common)
        defer { timer.invalidate() }
        var top = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        let page = PackageView(environment: environment, manager: manager, run: { _ in })
        let host = UIHostingController(rootView: NavigationView { page }.navigationViewStyle(.stack))
        host.overrideUserInterfaceStyle = .dark
        top?.present(host, animated: false)
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        // Cold Simulator presentation can defer onAppear; wait for actual
        // discovery/read events, rather than treating a fixed sleep as proof.
        let deadline = ProcessInfo.processInfo.systemUptime + 12
        while (scans.isEmpty || reads.isEmpty) && ProcessInfo.processInfo.systemUptime < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let mainScans = scans.filter { $0["mainThread"] as? Bool == true }
        let contextsRestored = context["terminal_context_restored"] as? Bool == true && context["graphical_context_restored"] as? Bool == true
        let readsOffMain = !reads.isEmpty && reads.allSatisfy { $0["mainThread"] as? Bool == false }
        let pass = mainScans.isEmpty && !scans.isEmpty && !manager.graphical.isEmpty && root == LRRuntimeBridge.activeRootName() && contextsRestored && readsOffMain && bounded.count == 4 && bounded.values.allSatisfy({ $0 })
        let value: [String: Any] = ["status": pass ? "PASS" : "FAIL", "context": context, "bounded_log": bounded, "result_reads": reads, "scope": "Actual native Package Center presentation and guest VFS discovery on Simulator; not physical iPad freeze qualification", "root": root, "cached_applications": manager.graphical.count, "scans": scans, "main_thread_scans": mainScans.count, "main_runloop_max_gap_ms": gaps.max() ?? 0, "main_runloop_samples": gaps.count, "physical_device": false]
        let path = docs.appendingPathComponent("Diagnostics/package-discovery-contract.json")
        try? fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: value, options: .prettyPrinted) { try? data.write(to: path, options: .atomic) }
        host.dismiss(animated: false)
    }
    @MainActor private static func desktopSessionContract(desktop: @escaping () -> Void) async {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let folder = docs.appendingPathComponent("诊断")
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let ack = folder.appendingPathComponent("desktop-host-probe.json")
        try? fm.removeItem(at: ack)
        for phase in 1...4 { try? fm.removeItem(at: folder.appendingPathComponent("desktop-native-state-\(phase).json")) }
        try? fm.removeItem(at: folder.appendingPathComponent("desktop-native-contract.json"))
        var checks: [String: Bool] = [:]
        func session() -> [AnyHashable: Any] { LRRuntimeBridge.desktopSessionSummary() }
        func record(_ phase: Int) {
            let value: [String: Any] = ["phase": phase, "session": session(), "input": LRRuntimeBridge.inputDiagnostics(), "application_state": UIApplication.shared.applicationState.rawValue, "graphics": LRRuntimeBridge.graphicsSummary(), "tasks": LRRuntimeBridge.taskSnapshot(), "physical_device": false, "timestamp": Date().timeIntervalSince1970]
            if let data = try? JSONSerialization.data(withJSONObject: value, options: .prettyPrinted) {
                try? data.write(to: folder.appendingPathComponent("desktop-native-state.json"), options: .atomic)
                try? data.write(to: folder.appendingPathComponent("desktop-native-state-\(phase).json"), options: .atomic)
            }
        }
        func waitFor(_ seconds: Int, _ predicate: () -> Bool) async -> Bool {
            let deadline = ProcessInfo.processInfo.systemUptime + Double(seconds)
            while ProcessInfo.processInfo.systemUptime < deadline {
                if predicate() { return true }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            return predicate()
        }
        func ready() -> Bool {
            let s = session()
            return s["alive"] as? Bool == true && s["connected"] as? Bool == true && (s["state"] as? String ?? "").hasPrefix("就绪")
        }
        desktop()
        checks["initial_ready_and_painted"] = await waitFor(300, ready)
        record(1)
        if checks["initial_ready_and_painted"] == true {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            NotificationCenter.default.post(name: Notification.Name("LRSimulatorClose"), object: nil)
            checks["viewer_detach_keeps_desktop"] = await waitFor(20) { session()["alive"] as? Bool == true && session()["connected"] as? Bool == false }
            record(2)
            // Host coordination only: the probe itself must prove typed guest
            // commands, real window movement and a fresh RFB connection.
            checks["host_probe_completed"] = await waitFor(180) { fm.fileExists(atPath: ack.path) }
            let result = (try? Data(contentsOf: ack)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            checks["real_pointer_keyboard_and_rfb_reconnect"] = result?["status"] as? String == "PASS"
            desktop()
            checks["native_reconnect_ready"] = await waitFor(60, ready)
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            record(3)
            // Public UIKit responder-chain test, after the host probe leaves a
            // real normal-user xterm focused. This is not physical HID input.
            let token = "keyboard-responder-" + UUID().uuidString.lowercased()
            let account = LRRuntimeBridge.linuxAccounts().first { $0["name"] == LRRuntimeBridge.defaultLinuxUser() }
            let home = account?["home"] ?? ""
            let before = LRRuntimeBridge.inputDiagnostics()
            let command = "printf 'UIKIT_RESPONDER_OK\\n' >~/\(token)\n"
            let accepted = UIApplication.shared.sendAction(NSSelectorFromString("insertText:"), to: nil, from: command, for: nil)
            let proof = LRRuntimeBridge.rootURL(LRRuntimeBridge.activeRootName()).appendingPathComponent("data" + home).appendingPathComponent(token)
            var executed = false
            if !home.isEmpty { executed = await waitFor(20) { (try? String(contentsOf: proof, encoding: .utf8)) == "UIKIT_RESPONDER_OK\n" } }
            let keyboard: [String: Any] = ["status": before["keyboard_first_responder"] as? Bool == true && accepted && executed ? "PASS" : "FAIL", "surface_first_responder": before["keyboard_first_responder"] as? Bool ?? false, "responder_action_accepted": accepted, "typed_guest_command_executed": executed, "physical_keyboard": false, "scope": "UIKit responder action through production text input and RFB to a normal-user X11 terminal"]
            if let data = try? JSONSerialization.data(withJSONObject: keyboard, options: .prettyPrinted) { try? data.write(to: folder.appendingPathComponent("keyboard-responder-contract.json"), options: .atomic) }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            LRRuntimeBridge.stopDesktopSession()
            checks["explicit_stop"] = await waitFor(60) { session()["alive"] as? Bool == false }
            record(4)
            let displayNames: Set<String> = ["Xvfb", "x11vnc", "openbox", "lxpanel", "pcmanfm", "xterm"]
            checks["owned_display_children_cleaned"] = !LRRuntimeBridge.taskSnapshot().contains { displayNames.contains($0["name"] as? String ?? "") && $0["state"] as? String != "Z" }
        }
        let value: [String: Any] = ["status": checks.values.allSatisfy({ $0 }) ? "PASS" : "FAIL", "checks": checks, "physical_device": false]
        if let data = try? JSONSerialization.data(withJSONObject: value, options: .prettyPrinted) {
            try? data.write(to: folder.appendingPathComponent("desktop-native-contract.json"), options: .atomic)
        }
    }
    @MainActor private static func fedoraContract(_ manager: EnvironmentManager) async {
        let fm = FileManager.default
        var checks: [String: Bool] = [:]
        var failure: String?
        let root = LRRuntimeBridge.activeRootName()
        let exchange = LRRuntimeBridge.exchangeURL(root)
        let proof = "fedora-native-" + UUID().uuidString.lowercased()
        do {
            guard LRRuntimeBridge.activeEnvironmentIsFedora() else { throw FedoraInstallError.failure("The active environment is not Fedora.") }
            checks["fedora_identity"] = true
            if let expected = ProcessInfo.processInfo.environment["LR_SIM_EXPECT_DEFAULT_USER"] {
                checks["default_user_survived_relaunch"] = LRRuntimeBridge.defaultLinuxUser() == expected
            }
            let initialized = LRRuntimeBridge.rootURL(root).appendingPathComponent("data/var/lib/linuxrunner/initialized")
            for _ in 0..<180 {
                if fm.fileExists(atPath: initialized.path) { break }
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
            checks["first_start_validated"] = fm.fileExists(atPath: initialized.path)
            guard checks["first_start_validated"] == true else { throw FedoraInstallError.failure("Fedora first-start validation did not complete.") }
            let user = "lrfedora902"
            if !LRRuntimeBridge.linuxAccounts().contains(where: { $0["name"] == user }) {
                let error: Error? = await withCheckedContinuation { continuation in
                    LRRuntimeBridge.createLinuxUser(user, password: "simulator-test-password", administrator: true, progress: { _ in }) { continuation.resume(returning: $0) }
                }
                if let error { throw error }
            }
            try LRRuntimeBridge.setDefaultLinuxUser(user)
            checks["default_user"] = LRRuntimeBridge.defaultLinuxUser() == user
            _ = try LRRuntimeBridge.prepareApplicationSupport()
            let script = """
            set -eu
            cd /home/mobile/Downloads/.linuxrunner/gui
            /bin/sh ./package-manager.sh diagnose
            /bin/sh ./package-manager.sh installed
            grep -q '^bash' package-state.tsv
            /bin/sh ./package-manager.sh search bash
            grep -q '^bash' package-state.tsv
            /bin/sh ./package-manager.sh details bash
            rpm -q bash
            curl --fail --silent --show-error --max-time 45 https://example.com/ >/home/mobile/Downloads/fedora-https.html
            printf 'PACKAGE_CHECKS_OK\\n' >/home/mobile/Downloads/\(proof)-packages.ok
            """
            let process = LRRuntimeBridge.terminal(forCommand: ["/bin/sh", "-ec", script], directory: "/")
            for _ in 0..<300 {
                if fm.fileExists(atPath: exchange.appendingPathComponent(proof + "-packages.ok").path) { break }
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
            _ = process
            checks["native_package_operations_and_https"] = (try? String(contentsOf: exchange.appendingPathComponent(proof + "-packages.ok"), encoding: .utf8)) == "PACKAGE_CHECKS_OK\n"
            let login = try LRRuntimeBridge.terminal(forLinuxUser: user)
            login.sendSessionInput("test \"$(id -u)\" -ge 1000 && printf 'NORMAL_USER_OK\\n' >\"$HOME/\(proof)-user.ok\"; exit\n")
            let userFile = LRRuntimeBridge.rootURL(root).appendingPathComponent("data/home/\(user)/\(proof)-user.ok")
            for _ in 0..<60 {
                if fm.fileExists(atPath: userFile.path) { break }
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
            _ = login
            checks["normal_user_interactive_login"] = (try? String(contentsOf: userFile, encoding: .utf8)) == "NORMAL_USER_OK\n"
            manager.refresh()
            checks["catalog_identity"] = manager.environments.contains { $0.rootfsName == root && $0.distributionID == "fedora" && $0.packageManager == "dnf" }
        } catch { failure = error.localizedDescription }
        let result: [String: Any] = ["status": failure == nil && !checks.isEmpty && checks.values.allSatisfy({ $0 }) ? "PASS" : "FAIL", "checks": checks, "error": failure ?? "", "physical_device": false]
        if let documents = fm.urls(for: .documentDirectory, in: .userDomainMask).first,
           let data = try? JSONSerialization.data(withJSONObject: result, options: .prettyPrinted) {
            let url = documents.appendingPathComponent("Diagnostics/fedora-native-contract.json")
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }
    @MainActor private static func deletionContract(_ manager: EnvironmentManager) async {
        let fm = FileManager.default
        let root = "delete-test-" + UUID().uuidString.lowercased()
        let original = Set(LRRuntimeBridge.rootNames())
        let next = LRRuntimeBridge.nextRootName()
        var checks: [String: Bool] = [:]
        do {
            let failure: Error? = await withCheckedContinuation { continuation in
                LRRuntimeBridge.createEnvironment(root) { continuation.resume(returning: $0) }
            }
            if let failure { throw failure }
            let environment = LinuxEnvironment(name: "Deletion contract fixture", rootfsName: root)
            manager.acceptInstalled(environment)
            let exchange = LRRuntimeBridge.exchangeURL(root)
            try fm.createDirectory(at: exchange, withIntermediateDirectories: true)
            let shared = fm.temporaryDirectory.appendingPathComponent(root + "-external")
            try fm.createDirectory(at: shared, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: shared) }
            let sentinel = shared.appendingPathComponent("keep.txt")
            try Data("USER_SHARED_DATA".utf8).write(to: sentinel)
            let appShared = LRRuntimeBridge.sharedExchangeURL(root)
            try fm.createDirectory(at: appShared, withIntermediateDirectories: true)
            let appSentinel = appShared.appendingPathComponent("keep.txt")
            try Data("APP_SHARED_DATA".utf8).write(to: appSentinel)
            defer { try? fm.removeItem(at: appShared) }
            try fm.createSymbolicLink(at: exchange.appendingPathComponent("linked-folder"), withDestinationURL: shared)
            try fm.createSymbolicLink(at: LRRuntimeBridge.rootURL(root).appendingPathComponent("data/linked-folder"), withDestinationURL: shared)
            checks["mounted_root_blocked"] = LRRuntimeBridge.environmentDeletionUnavailableReason(LRRuntimeBridge.activeRootName()) != nil
            checks["path_traversal_blocked"] = LRRuntimeBridge.environmentDeletionUnavailableReason("../" + root) != nil
            LRRuntimeBridge.setNextRootName(root)
            checks["selected_next_root_blocked"] = LRRuntimeBridge.environmentDeletionUnavailableReason(root) != nil
            LRRuntimeBridge.setNextRootName(next)
            checks["inactive_root_allowed"] = LRRuntimeBridge.environmentDeletionUnavailableReason(root) == nil
            manager.delete(environment)
            for _ in 0..<600 {
                if !manager.busy { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            checks["root_removed"] = !fm.fileExists(atPath: LRRuntimeBridge.rootURL(root).path)
            checks["exchange_removed"] = !fm.fileExists(atPath: exchange.path)
            checks["other_roots_kept"] = Set(LRRuntimeBridge.rootNames()) == original
            checks["shared_target_kept"] = (try Data(contentsOf: sentinel)) == Data("USER_SHARED_DATA".utf8)
            checks["ios_files_shared_folder_kept"] = (try Data(contentsOf: appSentinel)) == Data("APP_SHARED_DATA".utf8)
            checks["catalog_updated"] = !(try EnvironmentCatalog.read(LRRuntimeBridge.catalogURL())).environments.contains { $0.rootfsName == root }
            checks["repeated_delete_rejected"] = LRRuntimeBridge.environmentDeletionUnavailableReason(root) != nil
            checks["next_launch_preserved"] = LRRuntimeBridge.nextRootName() == next
        } catch { checks["exception_free"] = false }
        let result: [String: Any] = ["status": !checks.isEmpty && checks.values.allSatisfy({ $0 }) ? "PASS" : "FAIL", "checks": checks, "physical_device": false]
        if let documents = fm.urls(for: .documentDirectory, in: .userDomainMask).first,
           let data = try? JSONSerialization.data(withJSONObject: result, options: .prettyPrinted) {
            let url = documents.appendingPathComponent("Diagnostics/distribution-delete-contract.json")
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }
    static func start(desktop: @escaping () -> Void, guiTest: @escaping () -> Void, manager: EnvironmentManager,
                      terminal: @escaping () -> Void = {}, type: @escaping (String) -> Void = { _ in }, tab: @escaping (Int) -> Void = { _ in }) {
        guard !started, let script = ProcessInfo.processInfo.environment["LR_SIM_SCRIPT"] else { return }
        started = true
        var delay = 0.0
        for step in script.split(separator: ";").map(String.init) {
            if step.hasPrefix("wait:") { delay += Double(step.dropFirst(5)) ?? 0; continue }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                LRRuntimeBridge.desktopTrace("simulator", result: "info", detail: "workflow step \(step)")
                if step.hasPrefix("tab:") { tab(Int(step.dropFirst(4)) ?? 0); return }
                if step.hasPrefix("type:") { type(String(step.dropFirst(5)) + "\n"); return }
                switch step {
                case "distribution-delete-contract":
                    Task { @MainActor in await deletionContract(manager) }
                case "fedora-contract":
                    Task { @MainActor in await fedoraContract(manager) }
                case "fedora-desktop-install":
                    guard LRRuntimeBridge.activeEnvironmentIsFedora() else { break }
                    LRRuntimeBridge.prepareDesktopProfile({ stage in
                        LRRuntimeBridge.desktopTrace("simulator", result: "info", detail: "Fedora desktop: " + stage)
                    }) { error in
                        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
                        let result: [String: Any] = ["status": error == nil ? "PASS" : "FAIL", "error": error?.localizedDescription ?? "", "scope": "Production desktop profile installer; rendering tested separately", "physical_device": false]
                        let url = documents.appendingPathComponent("Diagnostics/fedora-desktop-install.json")
                        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        if let data = try? JSONSerialization.data(withJSONObject: result, options: .prettyPrinted) { try? data.write(to: url, options: .atomic) }
                    }
                case "network-contract":
                    let model = HostNetworkStatus(); LRRuntimeBridge.desktopTrace("network-test", result: "info", detail: "before start"); model.start(); LRRuntimeBridge.desktopTrace("network-test", result: "info", detail: "after start")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                        var result: [String: Any] = ["environment": "iOS Simulator native public Network/getifaddrs APIs", "status": model.status == "正在等待系统网络路径" || model.addresses.isEmpty ? "FAIL" : "PASS", "path": model.status, "connection": model.connection, "address_count": model.addresses.count, "available_interface_count": model.availableInterfaces.count, "details": model.details, "physical_device": false]
                        let abi = LRRuntimeBridge.networkABIContract(); result["linuxABI"] = abi
                        if abi["status"] as? String != "PASS" { result["status"] = "FAIL" }
                        LRRuntimeBridge.desktopTrace("network-test", result: "info", detail: "timer fired"); model.stop(); LRRuntimeBridge.desktopTrace("network-test", result: "info", detail: "monitor stopped")
                        if let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
                           let data = try? JSONSerialization.data(withJSONObject: result, options: .prettyPrinted) {
                            let url = documents.appendingPathComponent("Diagnostics/network-contract.json")
                            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                            try? data.write(to: url, options: .atomic)
                        }
                    }
                case "desktop-files-contract":
                    LRRuntimeBridge.runDesktopFilesContract { result in
                        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first, let data = try? JSONSerialization.data(withJSONObject: result, options: .prettyPrinted) else { return }
                        let url = documents.appendingPathComponent("Diagnostics/desktop-files-contract.json")
                        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try? data.write(to: url, options: .atomic)
                    }
                case "external-contract":
                    LRRuntimeBridge.runExternalDisplayContract { result in
                        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
                              let data = try? JSONSerialization.data(withJSONObject: result, options: .prettyPrinted) else { return }
                        let url = documents.appendingPathComponent("Diagnostics/external-display-contract.json")
                        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try? data.write(to: url, options: .atomic)
                        LRRuntimeBridge.desktopTrace("simulator", result: result["status"] as? String == "PASS" ? "ok" : "fail", detail: "external display component contract completed")
                    }
                case "terminal": terminal()
                case "taskmanager":
                    // The desktop menu's Task Manager, over whatever is in front.
                    var top = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.rootViewController
                    while let next = top?.presentedViewController { top = next }
                    top?.present(LinuxRunnerShell.makeTaskManagerController(), animated: true)
                case "jit-status", "gpu-status":
                    // Settings › Execution Engine or › Graphics, over whatever is in front.
                    var top = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.rootViewController
                    while let next = top?.presentedViewController { top = next }
                    let page: AnyView = step == "jit-status" ? AnyView(ExecutionEngineView()) : AnyView(GraphicsSettingsView())
                    let host = UIHostingController(rootView: NavigationView { page }.navigationViewStyle(.stack))
                    host.overrideUserInterfaceStyle = .dark
                    top?.present(host, animated: true)
                case "desktop": desktop()
                case "desktop-session-contract":
                    Task { @MainActor in await desktopSessionContract(desktop: desktop) }
                case "package-discovery-contract":
                    Task { @MainActor in await packageDiscoveryContract(manager) }
                case "desktop-stop": LRRuntimeBridge.stopDesktopSession()
                case "desktop-state":
                    if let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                        let result: [String: Any] = ["session": LRRuntimeBridge.desktopSessionSummary(), "graphics": LRRuntimeBridge.graphicsSummary(), "tasks": LRRuntimeBridge.taskSnapshot(), "physical_device": false, "timestamp": Date().timeIntervalSince1970]
                        let url = documents.appendingPathComponent("Diagnostics/desktop-native-state.json")
                        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        if let data = try? JSONSerialization.data(withJSONObject: result, options: .prettyPrinted) { try? data.write(to: url, options: .atomic) }
                    }
                case "guitest": guiTest()
                case "install-fedora":
                    let fedora = FedoraInstaller(); fedoraInstaller = fedora
                    fedora.install { environment in
                        manager.acceptInstalled(environment); LRRuntimeBridge.setNextRootName(environment.rootfsName)
                        LRRuntimeBridge.desktopTrace("simulator", result: "ok", detail: "fedora installed root=\(environment.rootfsName)")
                    }
                case "install-debian":
                    // The app's own Debian installer (download, verify, bootstrap), then
                    // selected for the next launch, as the setup wizard does.
                    let debian = DebianInstaller(); installer = debian
                    debian.install { environment in
                        manager.acceptInstalled(environment); LRRuntimeBridge.setNextRootName(environment.rootfsName)
                        LRRuntimeBridge.desktopTrace("simulator", result: "ok", detail: "debian installed root=\(environment.rootfsName)")
                    }
                case "close": NotificationCenter.default.post(name: Notification.Name("LRSimulatorClose"), object: nil)
                case "retry": NotificationCenter.default.post(name: Notification.Name("LRSimulatorRetry"), object: nil)
                case "share":
                    // Same call the Files picker result goes to (the picker UI itself is skipped).
                    if let path = ProcessInfo.processInfo.environment["LR_SIM_SHARE_PATH"] {
                        do { try LRRuntimeBridge.addSharedFolder(URL(fileURLWithPath: path, isDirectory: true)); LRRuntimeBridge.desktopTrace("simulator", result: "ok", detail: "shared \(path)") }
                        catch { LRRuntimeBridge.desktopTrace("simulator", result: "fail", detail: "share failed: \(error.localizedDescription)") }
                    }
                case "user":
                    // A normal default Linux user, as on the iPhone (account tools install if missing).
                    let name = ProcessInfo.processInfo.environment["LR_SIM_USER"] ?? "lrsim"
                    LRRuntimeBridge.createLinuxUser(name, password: "lrsim-password", administrator: false, progress: { _ in }) { error in
                        if let error { LRRuntimeBridge.desktopTrace("simulator", result: "fail", detail: "user failed: \(error.localizedDescription)"); return }
                        try? LRRuntimeBridge.setDefaultLinuxUser(name); LRRuntimeBridge.desktopTrace("simulator", result: "ok", detail: "default user \(name)")
                    }
                case "checkshare":
                    for folder in LRRuntimeBridge.sharedFolders() {
                        let name = folder["name"] ?? ""
                        LRRuntimeBridge.checkSharedFolder(name) { summary in
                            guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
                            let line = "\(folder["mountPoint"] ?? "") available=\(folder["available"] ?? "?")\n\(summary)\n"
                            let file = documents.appendingPathComponent("Diagnostics/share-check-\(name).txt")
                            try? line.write(to: file, atomically: true, encoding: .utf8)
                            LRRuntimeBridge.desktopTrace("simulator", result: "info", detail: "share check \(name) done")
                        }
                    }
                case "report":
                    LRRuntimeBridge.exportDesktopReport { url in
                        guard let url, let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
                        reports += 1
                        let destination = documents.appendingPathComponent("Diagnostics/simulator-report-\(reports).txt")
                        try? FileManager.default.removeItem(at: destination)
                        try? FileManager.default.copyItem(at: url, to: destination)
                    }
                default: break
                }
            }
            delay += 0.5
        }
    }
}
#endif

// MARK: - Installation progress (account tools, desktop components, KDE Plasma)
// LRRuntimeBridge posts LRInstallProgressNotification from the real installer
// state: stage lines, Debian's configured/total packages, apt's own percentages.
// The card shows a percentage only when the installer measured one.
final class InstallMonitor: ObservableObject {
    struct State {
        var title: String, stage: String, detail: String, fraction: Double, elapsed: Double, phase: String, error: String?, log: String?
        var steps: [String] = [], kind: String = ""
    }
    static let shared = InstallMonitor()
    @Published var state: State?
    private var hide: DispatchWorkItem?
    private init() {
        NotificationCenter.default.addObserver(forName: Notification.Name("LRInstallProgressNotification"), object: nil, queue: .main) { [weak self] note in
            guard let self, let info = note.userInfo else { return }
            let state = State(title: info["title"] as? String ?? "正在安装", stage: info["stage"] as? String ?? "",
                              detail: info["detail"] as? String ?? "", fraction: (info["fraction"] as? NSNumber)?.doubleValue ?? -1,
                              elapsed: (info["elapsed"] as? NSNumber)?.doubleValue ?? 0, phase: info["phase"] as? String ?? "running",
                              error: info["error"] as? String, log: info["log"] as? String,
                              steps: info["steps"] as? [String] ?? [], kind: info["kind"] as? String ?? "")
            self.hide?.cancel()
            self.state = state
            if state.phase == "succeeded" {
                let work = DispatchWorkItem { [weak self] in if self?.state?.phase == "succeeded" { self?.state = nil } }
                self.hide = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
            }
        }
    }
    func dismiss() { state = nil }
}

// Installation progress: a compact floating card. Collapsed it is one line
// (step, percentage ring); tap to expand for the package being processed,
// download/install segments and the finished steps. Every number comes from
// the package manager (see RuntimeBridge runSupportInstall); without one the
// bar shows activity instead of a guess.
struct InstallProgressCard: View {
    @ObservedObject private var monitor = InstallMonitor.shared
    @State private var expanded = false
    @State private var showLog = false
    @State private var sweep = false
    private func clock(_ seconds: Double) -> String { String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60) }
    private func tint(_ state: InstallMonitor.State) -> Color { state.phase == "failed" ? .orange : state.phase == "succeeded" ? .green : .accentColor }

    @ViewBuilder private func ring(_ state: InstallMonitor.State) -> some View {
        ZStack {
            Circle().stroke(tint(state).opacity(0.18), lineWidth: 4)
            if state.phase == "succeeded" {
                Image(systemName: "checkmark").font(.system(size: 14, weight: .bold)).foregroundColor(.green)
            } else if state.phase == "failed" {
                Image(systemName: "exclamationmark").font(.system(size: 15, weight: .bold)).foregroundColor(.orange)
            } else if state.fraction >= 0 {
                Circle().trim(from: 0, to: max(0.02, state.fraction)).stroke(tint(state), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90)).animation(.easeOut(duration: 0.4), value: state.fraction)
                Text("\(Int(state.fraction * 100))").font(.system(size: 11, weight: .semibold).monospacedDigit())
            } else {
                Circle().trim(from: 0, to: 0.28).stroke(tint(state), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(sweep ? 360 : 0))
                    .animation(.linear(duration: 1).repeatForever(autoreverses: false), value: sweep)
                    .onAppear { sweep = true }
            }
        }
        .frame(width: 34, height: 34)
    }

    // Download and install are separate phases with their own real percentage;
    // two segments show which one is running instead of a bar that restarts.
    @ViewBuilder private func bar(_ state: InstallMonitor.State) -> some View {
        let downloading = state.kind == "download", installing = state.kind == "install"
        HStack(spacing: 4) {
            segment(fill: installing ? 1 : downloading ? state.fraction : -1, label: "Download", active: downloading, done: installing)
            segment(fill: installing ? state.fraction : downloading ? 0 : -1, label: "安装", active: installing, done: false)
        }
    }
    @ViewBuilder private func segment(fill: Double, label: String, active: Bool, done: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    if fill >= 0 {
                        Capsule().fill(LinearGradient(colors: [.accentColor, .accentColor.opacity(0.7)], startPoint: .leading, endPoint: .trailing))
                            .frame(width: max(fill > 0 ? 6 : 0, geo.size.width * fill)).animation(.easeOut(duration: 0.4), value: fill)
                    }
                }
            }
            .frame(height: 6)
            HStack(spacing: 3) {
                if done { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)) }
                Text(label)
            }
            .font(.caption2.weight(active ? .semibold : .regular)).foregroundColor(active || done ? .primary : .secondary)
        }
    }

    var body: some View {
        if let state = monitor.state {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    ring(state)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(state.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Text(state.phase == "succeeded" ? "安装完成" : state.phase == "failed" ? "已停止：\(state.stage)"
                             : (state.stage == state.title && !state.detail.isEmpty) ? state.detail : state.stage)
                            .font(.caption).foregroundColor(.secondary).lineLimit(expanded ? 3 : 1)
                    }
                    Spacer(minLength: 4)
                    Text(clock(state.elapsed)).font(.caption.monospacedDigit()).foregroundColor(.secondary).accessibilityLabel("已用时 \(Int(state.elapsed)) 秒")
                    if state.phase != "succeeded" {
                        Image(systemName: "chevron.up").font(.caption.weight(.semibold)).foregroundColor(.secondary)
                            .rotationEffect(.degrees(expanded ? 180 : 0))
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { expanded.toggle() } }

                if state.phase == "running" && expanded {
                    if state.fraction >= 0 && !state.kind.isEmpty { bar(state) }
                    if !state.detail.isEmpty {
                        Label(state.detail, systemImage: state.kind == "download" ? "arrow.down.circle" : "shippingbox")
                            .font(.caption.monospacedDigit()).foregroundColor(.secondary).lineLimit(2)
                    }
                    let finished = state.steps.dropLast()
                    if !finished.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(finished.suffix(4).enumerated()), id: \.offset) { _, step in
                                Label(step, systemImage: "checkmark.circle.fill").font(.caption2).foregroundColor(.secondary).lineLimit(1)
                                    .labelStyle(TintedIconLabel(tint: .green))
                            }
                        }
                    }
                    Label("请保持 LinuxRunner 打开直到完成", systemImage: "iphone").font(.caption2).foregroundColor(.secondary)
                }
                if let error = state.error {
                    Text(error).font(.footnote).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 16) {
                        if let log = state.log, !log.isEmpty { Button(showLog ? "隐藏详情" : "显示详情") { showLog.toggle() } }
                        Button("关闭") { monitor.dismiss() }
                    }.font(.footnote.weight(.semibold))
                    if showLog, let log = state.log { ScrollView { Text(log).font(.caption2.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 160) }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color.primary.opacity(0.06)))
            .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
            .padding(.horizontal, 14).padding(.bottom, 92)
            .accessibilityElement(children: .contain)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .onChange(of: state.phase) { phase in if phase == "failed" { expanded = true } }
        }
    }
}
private struct TintedIconLabel: LabelStyle {
    let tint: Color
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) { configuration.icon.foregroundColor(tint); configuration.title }
    }
}

// MARK: - Task Manager
// Live guest processes from the runtime's own process table (LRRuntimeBridge
// taskSnapshot). CPU: change in each process's user+system time over the
// sampling interval, as a percentage of one CPU core (host-measured thread
// time). Memory: private anonymous guest pages per process (shared mappings
// are listed separately because every process mapping them would count them),
// plus the whole app's footprint as iOS accounts it. No value is estimated.
// The app's own dark style: black background, iOS dark grouped cards, white
// text and the app accent blue.
private enum TaskStyle {
    static let base = Color.black
    static let panel = Color(red: 0x1c / 255, green: 0x1c / 255, blue: 0x1e / 255)
    static let line = Color(red: 0x2c / 255, green: 0x2c / 255, blue: 0x2e / 255)
    static let text = Color.white
    static let dim = Color(red: 0x8e / 255, green: 0x8e / 255, blue: 0x93 / 255)
    static let frost = Color(red: 0.36, green: 0.68, blue: 0.98)
    static let blue = Color(red: 0.12, green: 0.30, blue: 0.52)
    static let green = Color(red: 0x30 / 255, green: 0xd1 / 255, blue: 0x58 / 255)
    static let yellow = Color(red: 0xff / 255, green: 0xd6 / 255, blue: 0x0a / 255)
    static let red = Color(red: 0xff / 255, green: 0x45 / 255, blue: 0x3a / 255)
}

private struct GuestProcess: Identifiable {
    let id: Int, ppid: Int, uid: Int, name: String, state: String, threads: Int
    let cpuMs: Int, privateKB: Int, sharedKB: Int, mappedKB: Int
    var cpuPercent: Double = 0
    init(_ d: [String: Any]) {
        id = d["pid"] as? Int ?? 0; ppid = d["ppid"] as? Int ?? 0; uid = d["uid"] as? Int ?? 0
        name = d["name"] as? String ?? "?"; state = d["state"] as? String ?? "?"; threads = d["threads"] as? Int ?? 0
        cpuMs = d["cpu_ms"] as? Int ?? 0; privateKB = d["anonymous_kb"] as? Int ?? 0
        sharedKB = d["shared_kb"] as? Int ?? 0; mappedKB = d["mapped_kb"] as? Int ?? 0
    }
    var stateName: String { ["R": "运行中", "S": "Sleeping", "T": "已停止", "Z": "Zombie"][state] ?? state }
}

@MainActor private final class TaskSampler: ObservableObject {
    @Published var processes: [GuestProcess] = []
    @Published var cpuHistory: [Double] = []
    @Published var memoryHistory: [Double] = []
    @Published var footprint: UInt64 = 0
    private var previous: [Int: Int] = [:]
    private var previousTime = Date()
    static let interval = 2.0
    func sample() {
        let now = Date(), elapsedMs = max(now.timeIntervalSince(previousTime) * 1000, 1)
        var list = LRRuntimeBridge.taskSnapshot().map(GuestProcess.init)
        for i in list.indices {
            if let before = previous[list[i].id] { list[i].cpuPercent = max(0, Double(list[i].cpuMs - before) / elapsedMs * 100) }
        }
        previous = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0.cpuMs) })
        previousTime = now
        processes = list
        footprint = LRRuntimeBridge.appFootprintBytes()
        cpuHistory = Array((cpuHistory + [list.reduce(0) { $0 + $1.cpuPercent }]).suffix(60))
        memoryHistory = Array((memoryHistory + [Double(list.reduce(0) { $0 + $1.privateKB }) / 1024]).suffix(60))
    }
}

/// Line chart with a soft gradient fill; scales to its own peak (minimum 1).
private struct AreaChart: View {
    let values: [Double]; let color: Color
    var body: some View {
        GeometryReader { geo in
            let top = max(values.max() ?? 1, 1)
            let points = values.enumerated().map { i, v in
                CGPoint(x: geo.size.width * CGFloat(i) / CGFloat(max(values.count - 1, 1)), y: geo.size.height * (1 - CGFloat(v / top)) )
            }
            ZStack {
                // Grid
                Path { p in for f in [0.25, 0.5, 0.75] { p.move(to: CGPoint(x: 0, y: geo.size.height * f)); p.addLine(to: CGPoint(x: geo.size.width, y: geo.size.height * f)) } }
                    .stroke(TaskStyle.line, style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
                if points.count > 1 {
                    Path { p in
                        p.move(to: CGPoint(x: points[0].x, y: geo.size.height)); points.forEach { p.addLine(to: $0) }
                        p.addLine(to: CGPoint(x: points[points.count - 1].x, y: geo.size.height)); p.closeSubpath()
                    }.fill(LinearGradient(colors: [color.opacity(0.35), color.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                    Path { p in p.move(to: points[0]); points.dropFirst().forEach { p.addLine(to: $0) } }
                        .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                    Circle().fill(color).frame(width: 7, height: 7).position(points[points.count - 1])
                }
            }
        }
    }
}

/// Circular gauge: fraction 0...1 of the ring, value text in the middle.
private struct RingGauge: View {
    let fraction: Double; let value: String; let label: String; let colors: [Color]
    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle().stroke(TaskStyle.line, lineWidth: 10)
                Circle().trim(from: 0, to: CGFloat(min(max(fraction, 0), 1)))
                    .stroke(AngularGradient(colors: colors + [colors[0]], center: .center), style: StrokeStyle(lineWidth: 10, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeInOut(duration: 0.6), value: fraction)
                Text(value).font(.system(.title3, design: .rounded).weight(.bold)).foregroundColor(TaskStyle.text).minimumScaleFactor(0.6).padding(12)
            }
            .frame(width: 104, height: 104)
            Text(label).font(.caption).foregroundColor(TaskStyle.dim).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
    }
}

/// Rounded tile identifying a process: a symbol for well-known programs,
/// otherwise its initial on a colour derived from the name.
private struct ProcessGlyph: View {
    let name: String
    private var symbol: String? {
        let n = name.lowercased()
        if ["bash", "sh", "zsh", "dash", "fish", "ash", "login", "su", "sudo"].contains(n) { return "terminal.fill" }
        if n.hasPrefix("xorg") || n.hasPrefix("xvfb") || n == "x11vnc" || n.hasPrefix("xwayland") { return "display" }
        if n.contains("firefox") || n.contains("chrom") || n.contains("browser") { return "globe" }
        if n.hasPrefix("python") || n.hasPrefix("node") || n.hasPrefix("ruby") || n.hasPrefix("perl") || n == "java" { return "chevron.left.forwardslash.chevron.right" }
        if n.contains("gnome-shell") || n.contains("kwin") || n.contains("plasma") || n.contains("openbox") || n.contains("xfwm") || n.contains("hyprland") || n.contains("wayfire") || n == "i3" { return "macwindow" }
        if n.contains("dbus") || n.contains("systemd") || n.contains("logind") { return "gearshape.2.fill" }
        if n.contains("pulse") || n.contains("pipewire") { return "speaker.wave.2.fill" }
        if n.contains("pcmanfm") || n.contains("nautilus") || n.contains("dolphin") || n.contains("thunar") { return "folder.fill" }
        if n == "apt" || n == "apt-get" || n == "dpkg" || n == "pacman" || n == "dnf" || n == "apk" { return "shippingbox.fill" }
        return nil
    }
    private var color: Color {
        let palette: [Color] = [TaskStyle.frost, TaskStyle.green, Color(red: 0.75, green: 0.45, blue: 1), Color(red: 1, green: 0.6, blue: 0.25), Color(red: 1, green: 0.4, blue: 0.55), Color(red: 0.3, green: 0.8, blue: 0.85)]
        return palette[name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xffff } % palette.count]
    }
    var body: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(color.opacity(0.18))
            .frame(width: 38, height: 38)
            .overlay(Group {
                if let symbol { Image(systemName: symbol).font(.system(size: 16, weight: .semibold)) }
                else { Text(String(name.prefix(1)).uppercased()).font(.system(size: 17, weight: .bold, design: .rounded)) }
            }.foregroundColor(color))
    }
}

struct TaskManagerView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var sampler = TaskSampler()
    @State private var tab = 0
    @State private var search = ""
    @State private var sort = 0   // 0 CPU, 1 memory, 2 PID, 3 name
    @State private var selected: GuestProcess?
    private let timer = Timer.publish(every: TaskSampler.interval, on: .main, in: .common).autoconnect()
    private let cores = Double(max(Int(ProcessInfo.processInfo.environment["LINUXRUNNER_CPU_CORES"] ?? "") ?? 4, 1))

    private var shown: [GuestProcess] {
        let filtered = search.isEmpty ? sampler.processes : sampler.processes.filter { $0.name.localizedCaseInsensitiveContains(search) || String($0.id) == search }
        switch sort {
        case 1: return filtered.sorted { $0.privateKB > $1.privateKB }
        case 2: return filtered.sorted { $0.id < $1.id }
        case 3: return filtered.sorted { $0.name.lowercased() < $1.name.lowercased() }
        default: return filtered.sorted { $0.cpuPercent > $1.cpuPercent }
        }
    }
    private var totalCPU: Double { sampler.cpuHistory.last ?? 0 }
    private var privateKB: Double { Double(sampler.processes.reduce(0) { $0 + $1.privateKB }) }
    private var memoryLimitKB: Double {
        let configured = Double(ProcessInfo.processInfo.environment["LINUXRUNNER_MEMORY_MB"] ?? "") ?? 0
        return (configured > 0 ? configured : 4096) * 1024
    }

    var body: some View {
        NavigationView {
            ZStack {
                TaskStyle.base.ignoresSafeArea()
                VStack(spacing: 12) {
                    tabBar
                    switch tab {
                    case 1: processList
                    case 2: performance
                    default: overview
                    }
                }.padding(.top, 8)
            }
            .navigationTitle("任务管理器").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
        .navigationViewStyle(.stack)
        .preferredColorScheme(.dark)
        .onAppear { sampler.sample() }
        .onReceive(timer) { _ in sampler.sample() }
        .sheet(item: $selected) { ProcessDetailView(process: $0, sampler: sampler) }
    }

    private var tabBar: some View {
        HStack(spacing: 6) {
            ForEach(Array(["Overview", "Processes", "性能"].enumerated()), id: \.offset) { index, title in
                Button { withAnimation(.easeInOut(duration: 0.2)) { tab = index } } label: {
                    Text(title).font(.subheadline.weight(.semibold))
                        .foregroundColor(tab == index ? .white : TaskStyle.dim)
                        .frame(maxWidth: .infinity).padding(.vertical, 9)
                        .background(Capsule().fill(tab == index ? TaskStyle.frost.opacity(0.35) : Color.clear))
                }.buttonStyle(.plain)
            }
        }
        .padding(4).background(Capsule().fill(TaskStyle.panel)).padding(.horizontal)
    }

    private func card<Content: View>(_ title: String, systemImage: String? = nil, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                if let systemImage { Image(systemName: systemImage).font(.caption.weight(.bold)).foregroundColor(TaskStyle.frost) }
                Text(title.uppercased()).font(.caption2.weight(.semibold)).foregroundColor(TaskStyle.dim)
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(16)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(TaskStyle.panel))
    }
    private func tile(_ value: String, _ label: String, _ systemImage: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: systemImage).font(.system(size: 15, weight: .semibold)).foregroundColor(color)
                .frame(width: 30, height: 30).background(Circle().fill(color.opacity(0.16)))
            Text(value).font(.system(.title3, design: .rounded).weight(.bold)).foregroundColor(TaskStyle.text).lineLimit(1).minimumScaleFactor(0.6)
            Text(label).font(.caption).foregroundColor(TaskStyle.dim).lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(TaskStyle.panel))
    }
    private static func bytes(_ kb: Double) -> String { kb >= 1024 * 1024 ? String(format: "%.1f GB", kb / 1048576) : kb >= 1024 ? String(format: "%.0f MB", kb / 1024) : String(format: "%.0f KB", kb) }

    private var overview: some View {
        let execution = LRRuntimeBridge.executionBackendStatus()
        let jit = (execution["active"] as? String) == "jit"
        let gpu = LRRuntimeBridge.gpuStatus() as? [String: Any] ?? [:]
        return ScrollView { VStack(spacing: 12) {
            card("Linux 当前状态", systemImage: "waveform.path.ecg") {
                HStack {
                    RingGauge(fraction: totalCPU / (cores * 100), value: String(format: "%.0f%%", totalCPU), label: String(format: "CPU · %.0f 核 = %.0f%%", cores, cores * 100), colors: [TaskStyle.frost, Color(red: 0.55, green: 0.45, blue: 1)])
                    RingGauge(fraction: privateKB / memoryLimitKB, value: Self.bytes(privateKB), label: "内存 · 共 \(Self.bytes(memoryLimitKB))", colors: [TaskStyle.green, Color(red: 0.3, green: 0.8, blue: 0.85)])
                }
            }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                tile("\(sampler.processes.count)", "Processes", "square.stack.3d.up.fill", TaskStyle.frost)
                tile("\(sampler.processes.reduce(0) { $0 + $1.threads })", "Threads", "point.3.connected.trianglepath.dotted", Color(red: 0.75, green: 0.45, blue: 1))
                tile(sampler.footprint > 0 ? Self.bytes(Double(sampler.footprint) / 1024) : "—", "应用内存（iOS）", "memorychip", TaskStyle.yellow)
                tile((gpu["device"] as? Bool ?? false) ? "Metal GPU" : "软件", "图形", "cube.transparent.fill", (gpu["device"] as? Bool ?? false) ? TaskStyle.green : TaskStyle.dim)
            }
            card("占用最高的进程", systemImage: "flame.fill") {
                ForEach(sampler.processes.sorted { $0.cpuPercent > $1.cpuPercent }.prefix(4)) { p in
                    Button { selected = p } label: { processRow(p, compact: true) }.buttonStyle(.plain)
                }
                if sampler.processes.isEmpty { Text("Linux 未运行。").font(.callout).foregroundColor(TaskStyle.dim) }
            }
            card("LinuxRunner", systemImage: "cpu") {
                row("发行版", LRRuntimeBridge.activeRootName() ?? "None")
                row("执行", (LRRuntimeBridge.jitStatusReport() as? [String: Any])?["state"] as? String ?? (jit ? "JIT" : "解释器"))
                row("渲染器", gpu["active"] as? String ?? "软件")
            }
        }.padding(.horizontal).padding(.bottom, 16) }
    }
    private func row(_ label: String, _ value: String) -> some View {
        HStack { Text(label).foregroundColor(TaskStyle.dim); Spacer(); Text(value).foregroundColor(TaskStyle.text).lineLimit(1) }.font(.callout)
    }

    private func processRow(_ p: GuestProcess, compact: Bool = false) -> some View {
        HStack(spacing: 12) {
            ProcessGlyph(name: p.name)
            VStack(alignment: .leading, spacing: 3) {
                Text(p.name).foregroundColor(TaskStyle.text).font(.body.weight(.medium)).lineLimit(1)
                if !compact { Text("PID \(p.id) · \(p.stateName) · \(p.threads) 个线程").font(.caption).foregroundColor(TaskStyle.dim) }
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(TaskStyle.line)
                        Capsule().fill(p.cpuPercent > 50 ? TaskStyle.yellow : TaskStyle.frost)
                            .frame(width: geo.size.width * CGFloat(min(p.cpuPercent / 100, 1)))
                    }
                }.frame(height: 4)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 3) {
                Text(String(format: "%.1f%%", p.cpuPercent)).foregroundColor(p.cpuPercent > 50 ? TaskStyle.yellow : TaskStyle.frost).font(.callout.monospacedDigit().weight(.semibold))
                Text(Self.bytes(Double(p.privateKB))).font(.caption.monospacedDigit()).foregroundColor(TaskStyle.dim)
            }
        }
        .padding(.vertical, compact ? 2 : 4)
        .contentShape(Rectangle())
    }

    private var processList: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundColor(TaskStyle.dim)
                TextField("搜索名称或 PID", text: $search).foregroundColor(TaskStyle.text).autocapitalization(.none).disableAutocorrection(true)
                if !search.isEmpty { Button { search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundColor(TaskStyle.dim) } }
            }
            .padding(10).background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(TaskStyle.panel)).padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(["CPU", "Memory", "PID", "名称"].enumerated()), id: \.offset) { index, title in
                        Button { sort = index } label: {
                            Text(title).font(.caption.weight(.semibold)).padding(.horizontal, 12).padding(.vertical, 6)
                                .foregroundColor(sort == index ? .black : TaskStyle.text)
                                .background(Capsule().fill(sort == index ? TaskStyle.frost : TaskStyle.panel))
                        }.buttonStyle(.plain)
                    }
                    Text("\(shown.count) / \(sampler.processes.count)").font(.caption).foregroundColor(TaskStyle.dim).padding(.leading, 4)
                }.padding(.horizontal)
            }
            List(shown) { p in
                Button { selected = p } label: { processRow(p) }
                    .listRowBackground(TaskStyle.panel)
            }
            .listStyle(.insetGrouped)
        }
    }

    private var performance: some View {
        ScrollView { VStack(spacing: 12) {
            card("CPU · 最近 2 分钟", systemImage: "cpu") {
                HStack(alignment: .firstTextBaseline) {
                    Text(String(format: "%.0f%%", totalCPU)).font(.system(.largeTitle, design: .rounded).weight(.bold)).foregroundColor(TaskStyle.frost)
                    Spacer()
                    Text(String(format: "峰值 %.0f%%", sampler.cpuHistory.max() ?? 0)).font(.caption).foregroundColor(TaskStyle.dim)
                }
                AreaChart(values: sampler.cpuHistory, color: TaskStyle.frost).frame(height: 120)
                Text(String(format: "100%% = 一个核心 · %.0f 个客户机核心", cores)).font(.caption).foregroundColor(TaskStyle.dim)
            }
            card("内存 · 最近 2 分钟", systemImage: "memorychip") {
                HStack(alignment: .firstTextBaseline) {
                    Text(String(format: "%.0f MB", sampler.memoryHistory.last ?? 0)).font(.system(.largeTitle, design: .rounded).weight(.bold)).foregroundColor(TaskStyle.green)
                    Spacer()
                    Text(String(format: "峰值 %.0f MB", sampler.memoryHistory.max() ?? 0)).font(.caption).foregroundColor(TaskStyle.dim)
                }
                AreaChart(values: sampler.memoryHistory, color: TaskStyle.green).frame(height: 120)
                Text("客户机私有内存（共享映射单独计算）").font(.caption).foregroundColor(TaskStyle.dim)
            }
            card("Notes", systemImage: "info.circle") {
                Text("iOS 公开 API 无法测量 GPU 占用，因此不显示。数值每 \(Int(TaskSampler.interval)) 秒刷新。").font(.caption).foregroundColor(TaskStyle.dim)
            }
        }.padding(.horizontal).padding(.bottom, 16) }
    }
}

private struct DetailRow: View {   // LabeledContent needs iOS 16
    let label: String, value: String
    init(_ label: String, value: String) { self.label = label; self.value = value }
    var body: some View { HStack { Text(label); Spacer(); Text(value).foregroundColor(.secondary) } }
}

private struct ProcessDetailView: View {
    let process: GuestProcess
    @ObservedObject var sampler: TaskSampler
    @Environment(\.dismiss) private var dismiss
    @State private var confirm: Bool?   // false: terminate, true: force
    @State private var result: String?
    var body: some View {
        NavigationView {
            List {
                Section("进程") {
                    DetailRow("名称", value: process.name); DetailRow("PID", value: "\(process.id)")
                    DetailRow("父进程 PID", value: "\(process.ppid)"); DetailRow("用户 ID", value: "\(process.uid)")
                    DetailRow("State", value: process.stateName); DetailRow("Threads", value: "\(process.threads)")
                }
                Section("资源") {
                    DetailRow("当前 CPU", value: String(format: "单核的 %.1f%%", process.cpuPercent))
                    DetailRow("CPU 时间", value: String(format: "%.1f s", Double(process.cpuMs) / 1000))
                    DetailRow("私有内存", value: "\(process.privateKB / 1024) MB")
                    DetailRow("共享映射", value: "\(process.sharedKB / 1024) MB")
                    DetailRow("映射地址空间", value: "\(process.mappedKB / 1024) MB")
                }
                Section {
                    Button("结束进程（SIGTERM）") { confirm = false }.disabled(process.id <= 1)
                    Button("强制结束（SIGKILL）", role: .destructive) { confirm = true }.disabled(process.id <= 1)
                    if let result { Text(result).font(.caption).foregroundColor(.secondary) }
                } footer: { Text(process.id <= 1 ? "PID 1 运行 Linux 会话，无法在此结束。" : "结束桌面组件（窗口管理器、面板、合成器）可能会关闭桌面会话。") }
            }
            .navigationTitle(process.name).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .confirmationDialog(confirm == true ? "强制结束 \(process.name)？" : "结束 \(process.name)？", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), titleVisibility: .visible) {
                Button(confirm == true ? "强制结束" : "结束进程", role: .destructive) {
                    let force = confirm == true
                    result = LRRuntimeBridge.terminateProcess(Int32(process.id), force: force) ? (force ? "已发送 SIGKILL。" : "已发送 SIGTERM。") : "进程已退出。"
                    sampler.sample()
                }
            } message: { Text(confirm == true ? "进程会立即停止，不会保存数据。" : "进程会收到退出请求，可能保存自身状态。") }
        }
    }
}


/// Safe mode / stopped-Linux card on the home screen. A failed distribution
/// start never locks the user out: Settings and environments stay reachable,
/// Linux starts only when the user asks, and diagnostics are one tap away.
private struct RecoveryCard: View {
    let reason: String
    let halted: Bool
    let canStart: Bool
    let environments: [(String, String)]
    let next: String?
    let start: () -> Void
    let choose: (String) -> Void
    let manage: AnyView?   // the environment's page: Continue Setup / Repair, Delete (each confirmed there)
    let showDiagnostics: () -> Void
    let dismiss: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(halted ? "Linux 已停止" : "安全模式", systemImage: halted ? "exclamationmark.octagon.fill" : "lifepreserver.fill")
                .font(.headline).foregroundColor(halted ? .red : .orange)
            Text(reason).font(.subheadline)
            Text(halted
                 ? "LinuxRunner 保持打开，文件会保留。请关闭并重新打开 LinuxRunner 以再次启动 Linux。如果 Linux 在启动过程中停止，下次启动会进入安全模式，以便先选择其他环境。"
                 : "Linux 未自动启动，以便你选择要做什么。文件会保留。")
                .font(.footnote).foregroundColor(.secondary)
            if environments.count > 1 {
                Menu {
                    ForEach(environments, id: \.1) { item in
                        Button { choose(item.1) } label: { Label(item.0, systemImage: next == item.1 ? "checkmark" : "circle") }
                    }
                } label: {
                    Label("启动方式：" + (environments.first { $0.1 == next }?.0 ?? "current"), systemImage: "arrow.triangle.swap").font(.subheadline)
                }
            }
            if let manage = manage {
                NavigationLink(destination: manage) { Label("修复或重置此环境", systemImage: "wrench.and.screwdriver").font(.subheadline) }
            }
            HStack(spacing: 10) {
                if canStart && !halted {
                    Button(action: start) { Label("启动 Linux", systemImage: "play.fill") }.buttonStyle(.borderedProminent)
                }
                Button(action: showDiagnostics) { Label("诊断", systemImage: "stethoscope") }.buttonStyle(.bordered)
                Spacer()
                if !halted { Button("关闭", action: dismiss).font(.footnote) }
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill((halted ? Color.red : Color.orange).opacity(0.12)))
        .accessibilityIdentifier("RecoveryCard")
    }
}
