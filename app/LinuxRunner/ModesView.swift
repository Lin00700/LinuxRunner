import SwiftUI
import UIKit
import CoreImage

// MARK: - LinuxRunner Modes (Settings › Modes)
// Opt-in ways to use the active distribution. Nothing installs or starts
// until the user taps it; modes.sh (GUISupport) runs the services and
// desktop-profile.sh mode-* installs them from the distribution's packages.

private struct ModeTerminal: Identifiable { let id = UUID(); let controller: TerminalViewController }

struct LRMode: Identifiable {
    let id: String              // agent | rdp | ssh
    let title: String
    let tagline: String
    let symbol: String
    let colors: [Color]
    let installMode: String     // desktop-profile.sh verb
}

struct ModesView: View {
    @State private var status: [String: String] = [:]
    @State private var installing: String?
    @State private var progress: String?
    @State private var busy: String?
    @State private var failure: [String: String] = [:]
    @State private var terminal: ModeTerminal?
    @State private var copied: String?
    @State private var running = LRRuntimeBridge.isRunning()
    @State private var ticks = 0
    @State private var cpuSample: [String: (Double, Date)] = [:]
    @State private var cpuPercent: [String: Double] = [:]
    @State private var folderEditor: LRMode?
    @State private var folderText = ""
    @State private var confirmUninstall: LRMode?
    @State private var logMode: LRMode?
    private let refreshTimer = Timer.publish(every: 3, on: .main, in: .common).autoconnect()

    static let modes: [LRMode] = [
        LRMode(id: "agent", title: "智能代理模式", tagline: "在 Linux 终端里运行 AI 编程代理",
               symbol: "sparkles", colors: [Color(red: 0.85, green: 0.45, blue: 0.25), .pink], installMode: "mode-agent"),
        LRMode(id: "rdp", title: "RDP 模式", tagline: "从 PC 或 Mac 使用这个桌面",
               symbol: "display.2", colors: [.blue, .indigo], installMode: "mode-rdp"),
        LRMode(id: "ssh", title: "SSH 模式", tagline: "终端、VS Code 远程开发和文件传输",
               symbol: "terminal.fill", colors: [.green, .teal], installMode: "mode-ssh"),
        LRMode(id: "liftoff", title: "Liftoff", tagline: "开发网页应用并在 Safari 中预览",
               symbol: "paperplane.fill", colors: [.purple, .orange], installMode: "mode-liftoff"),
        LRMode(id: "pocket", title: "口袋云", tagline: "把 iPhone 当作 Wi-Fi 文件服务器",
               symbol: "externaldrive.fill.badge.wifi", colors: [.cyan, .blue], installMode: "mode-pocket"),
        LRMode(id: "tailscale", title: "Tailscale", tagline: "随处私密访问你的各种模式",
               symbol: "point.3.connected.trianglepath.dotted", colors: [Color(red: 0.25, green: 0.25, blue: 0.3), Color(red: 0.45, green: 0.45, blue: 0.55)], installMode: "mode-tailscale"),
        LRMode(id: "arcadia", title: "Arcadia", tagline: "用 RetroArch 搭建怀旧游戏实验室",
               symbol: "gamecontroller.fill", colors: [.pink, .purple], installMode: "mode-arcadia"),
    ]

    /// Self-hosted servers (Settings › Modes › Self-Hosting): real upstream
    /// builds, run as the Linux user, each on its own port.
    static let services: [LRMode] = [
        LRMode(id: "jellyfin", title: "Jellyfin", tagline: "串流你的电影、剧集和音乐",
               symbol: "play.tv.fill", colors: [Color(red: 0.45, green: 0.3, blue: 0.85), Color(red: 0.0, green: 0.6, blue: 0.9)], installMode: "mode-jellyfin"),
        LRMode(id: "audiobookshelf", title: "Audiobookshelf", tagline: "有声书和播客，支持进度同步",
               symbol: "books.vertical.fill", colors: [Color(red: 0.95, green: 0.6, blue: 0.2), Color(red: 0.75, green: 0.35, blue: 0.2)], installMode: "mode-audiobookshelf"),
        LRMode(id: "codeserver", title: "Code Server", tagline: "在 Safari 中运行在这台 iPhone 上的 VS Code",
               symbol: "chevron.left.forwardslash.chevron.right", colors: [Color(red: 0.0, green: 0.48, blue: 0.8), Color(red: 0.13, green: 0.6, blue: 0.95)], installMode: "mode-codeserver"),
        LRMode(id: "plex", title: "Plex Media Server", tagline: "为 Plex 应用提供你的媒体库",
               symbol: "play.rectangle.on.rectangle.fill", colors: [Color(red: 0.9, green: 0.63, blue: 0.05), Color(red: 0.75, green: 0.45, blue: 0.0)], installMode: "mode-plex"),
        LRMode(id: "filebrowser", title: "File Browser", tagline: "从任意浏览器管理你的 Linux 文件",
               symbol: "folder.fill.badge.gearshape", colors: [.teal, .cyan], installMode: "mode-filebrowser"),
        LRMode(id: "syncthing", title: "Syncthing", tagline: "让文件夹与你的电脑保持同步",
               symbol: "arrow.triangle.2.circlepath.circle.fill", colors: [Color(red: 0.1, green: 0.55, blue: 0.85), .blue], installMode: "mode-syncthing"),
        LRMode(id: "pihole", title: "Pi-hole", tagline: "为整个 Wi-Fi 网络拦截广告和跟踪器",
               symbol: "shield.lefthalf.filled", colors: [Color(red: 0.6, green: 0.0, blue: 0.1), Color(red: 0.85, green: 0.15, blue: 0.2)], installMode: "mode-pihole"),
    ]
    static let servicePorts = ["jellyfin": "8096", "audiobookshelf": "13378", "filebrowser": "8082", "syncthing": "8384", "codeserver": "8090", "plex": "32400", "pihole": "8053"]
    static let serviceFolders = ["jellyfin": "Media", "audiobookshelf": "Audiobooks", "filebrowser": "", "syncthing": "Sync", "pocket": "口袋云", "codeserver": "Projects", "plex": "Media"]
    private func isService(_ mode: LRMode) -> Bool { Self.servicePorts[mode.id] != nil }
    private func folder(_ mode: LRMode) -> String {
        UserDefaults.standard.string(forKey: "LinuxRunnerModes.folder.\(mode.id)") ?? Self.serviceFolders[mode.id] ?? ""
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                hero
                if !running {
                    notice("请先在主屏幕启动 Linux，然后安装或使用模式。", symbol: "power", color: .orange)
                }
                ForEach(Self.modes) { mode in card(mode) }
                Text("自托管").font(.title3.weight(.bold)).padding(.top, 8).padding(.horizontal, 4)
                Text("为家庭网络提供媒体、有声书和文件服务器。LinuxRunner 打开时它们会运行；开启“在后台保持 Linux 运行”后也会在后台运行，但 iOS 仍可能暂停它们。")
                    .font(.footnote).foregroundColor(.secondary).padding(.horizontal, 4).fixedSize(horizontal: false, vertical: true)
                ServerModeCard()
                ForEach(Self.services) { mode in card(mode) }
                Text("各种模式在你启动前不会运行，Linux 停止时也会停止。安装使用 \(DesktopCatalog.distributionName(DesktopCatalog.activeDistribution())) 自带的软件包（需要联网一次）。网络模式仅在 LinuxRunner 打开或在后台运行时，可被同一 Wi-Fi 下的设备访问。")
                    .font(.footnote).foregroundColor(.secondary).padding(.horizontal, 4)
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("模式")
        .onAppear { refresh(runStatus: true) }
        .onReceive(refreshTimer) { _ in ticks += 1; refresh(runStatus: ticks % 3 == 0 && busy == nil) }
        .fullScreenCover(item: $terminal, onDismiss: { refresh(runStatus: true) }) { item in TerminalScreen(controller: item.controller) }
        .sheet(item: $folderEditor) { mode in
            NavigationView {
                Form {
                    Section {
                        HStack(spacing: 4) {
                            Text("~/").foregroundColor(.secondary)
                            TextField(Self.serviceFolders[mode.id].map { $0.isEmpty ? "整个主目录" : $0 } ?? "", text: $folderText)
                                .autocapitalization(.none).disableAutocorrection(true)
                        }
                    } footer: {
                        Text("Linux 主目录中的一个文件夹，例如 Media 或 Music/Films，或在“设置 › 文件共享”中共享的外接磁盘（/mnt/…）。主目录中的文件夹不存在时会自动创建；在下次启动 \(mode.title) 时使用。")
                    }
                    let drives = LRRuntimeBridge.sharedFolders().compactMap { $0["mountPoint"] }
                    if !drives.isEmpty {
                        Section("外接磁盘与共享文件夹") {
                            ForEach(drives, id: \.self) { mount in
                                Button { folderText = mount } label: { Label(mount, systemImage: "externaldrive.fill") }
                            }
                        }
                    }
                }
                .navigationTitle("文件夹").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { folderEditor = nil } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存") {
                            let external = folderText.hasPrefix("/mnt/")
                            let clean = external ? folderText.trimmingCharacters(in: .whitespaces) : folderText.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
                            let valid = !clean.contains("..") && clean.allSatisfy { $0.isLetter || $0.isNumber || " ._/-".contains($0) } && clean.allSatisfy(\.isASCII)
                            UserDefaults.standard.set(valid ? clean : (Self.serviceFolders[mode.id] ?? ""), forKey: "LinuxRunnerModes.folder.\(mode.id)")
                            folderEditor = nil
                        }
                    }
                }
            }
        }
        .alert("Uninstall \(confirmUninstall?.title ?? "")?", isPresented: Binding(get: { confirmUninstall != nil }, set: { if !$0 { confirmUninstall = nil } })) {
            Button("取消", role: .cancel) { }
            Button("卸载", role: .destructive) { if let mode = confirmUninstall { command(["uninstall", mode.id], mode) } }
        } message: { Text("移除服务器程序。你的媒体、资料库、设置和主目录中的文件夹都会保留，再次安装时可继续使用。") }
        .sheet(item: $logMode) { mode in
            NavigationView {
                ScrollView { Text(LRRuntimeBridge.modesLog(mode.id)).font(.system(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding() }
                    .navigationTitle("\(mode.title) Log").navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { logMode = nil } } }
            }
        }
    }

    // MARK: Hero
    private var hero: some View {
        HStack(spacing: 14) {
            ZStack {
                ForEach(Array(Self.modes.filter { ["agent", "liftoff", "arcadia"].contains($0.id) }.enumerated()), id: \.offset) { index, mode in
                    LRIconTile(symbol: mode.symbol, colors: mode.colors, size: 38)
                        .rotationEffect(.degrees(Double(index - 1) * 12))
                        .offset(x: CGFloat(index - 1) * 14, y: index == 1 ? -4 : 4)
                        .shadow(color: .black.opacity(0.18), radius: 4, y: 2)
                }
            }
            .frame(width: 84, height: 64)
            VStack(alignment: .leading, spacing: 4) {
                Text("LinuxRunner 模式").font(.title3.weight(.bold))
                Text("需要时把 \(DesktopCatalog.distributionName(DesktopCatalog.activeDistribution())) 变成 AI 工作站、远程桌面、网页实验室、文件服务器或怀旧游戏机。")
                    .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous)
            .fill(LinearGradient(colors: [Color.purple.opacity(0.22), Color.blue.opacity(0.12), Color(.secondarySystemGroupedBackground)],
                                 startPoint: .topLeading, endPoint: .bottomTrailing)))
    }

    // MARK: Cards
    private func installed(_ mode: LRMode) -> Bool {
        switch mode.id {
        case "agent": return !(status["agents"] ?? "").trimmingCharacters(in: .whitespaces).isEmpty
        case "rdp": return status["rdp_installed"] == "1"
        case "ssh": return status["ssh_installed"] == "1"
        default: return status["\(mode.id)_installed"] == "1"
        }
    }
    private func active(_ mode: LRMode) -> Bool { status[mode.id] == "running" }
    private func failed(_ mode: LRMode) -> Bool { status[mode.id] == "failed" }

    private func pill(_ mode: LRMode) -> (String, Color) {
        if installing == mode.id { return ("正在安装", .orange) }
        if active(mode) { return ("运行中", .green) }
        if failed(mode) { return ("因错误而停止", .orange) }
        if installed(mode) { return ("就绪", .accentColor) }
        return ("未安装", .secondary)
    }

    @ViewBuilder private func card(_ mode: LRMode) -> some View {
        let state = pill(mode)
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                LRIconTile(symbol: mode.symbol, colors: mode.colors, size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(mode.title).font(.headline)
                    Text(mode.tagline).font(.caption).foregroundColor(.secondary)
                }
                Spacer(minLength: 4)
                HStack(spacing: 5) {
                    if active(mode) { Circle().fill(Color.green).frame(width: 7, height: 7) }
                    LRStatusPill(text: state.0, color: state.1)
                }
            }
            details(mode)
            if installing == mode.id {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(progress ?? "正在启动").font(.footnote).foregroundColor(.secondary).lineLimit(2)
                }
            }
            if let message = failure[mode.id] { notice(message, symbol: "exclamationmark.triangle.fill", color: .orange) }
            actions(mode)
            LRMoreInfo(title: "工作原理") { Text(help(mode)) }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous)
            .stroke(LinearGradient(colors: mode.colors.map { $0.opacity(active(mode) ? 0.8 : 0) }, startPoint: .leading, endPoint: .trailing), lineWidth: 1.5))
        .animation(.easeOut(duration: 0.2), value: status)
    }

    @ViewBuilder private func details(_ mode: LRMode) -> some View {
        switch mode.id {
        case "agent":
            HStack(spacing: 8) {
                ForEach([("claude", "Claude Code"), ("codex", "Codex CLI"), ("opencode", "OpenCode")], id: \.0) { command, name in
                    let present = (status["agents"] ?? "").split(separator: " ").contains(Substring(command))
                    HStack(spacing: 4) {
                        Image(systemName: present ? "checkmark.circle.fill" : "circle.dashed").font(.caption2)
                        Text(name).font(.caption2.weight(.semibold)).lineLimit(1)
                    }
                    .foregroundColor(present ? .primary : .secondary)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(Capsule().fill(Color(.tertiarySystemGroupedBackground)))
                }
            }
        case "rdp" where active(mode):
            connectionBox(rows: [("Computer", "\(Self.wifiAddress() ?? "iPhone Wi-Fi address"):\(status["rdp.port"] ?? "3389")"),
                                 ("密码", LRRuntimeBridge.desktopSessionPassword() ?? "请先打开桌面")])
            Text("用任意远程桌面应用连接，然后在出现的 LinuxRunner 登录界面输入此密码（应用自身的用户名和密码留空）。每次启动桌面时密码都会变化。")
                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
        case "rdp" where installed(mode) && status["desktop"] != "running":
            notice("请先打开桌面；RDP 模式共享正在运行的桌面。", symbol: "macwindow", color: .blue)
        case "ssh" where active(mode):
            let user = LRRuntimeBridge.defaultLinuxUser()
            connectionBox(rows: [("Command", "ssh -p \(status["ssh.port"] ?? "2222") \(user == "root" || user.isEmpty ? "user" : user)@\(Self.wifiAddress() ?? "iPhone-IP")"),
                                 ("密码", "你的 Linux 用户密码")])
        case "liftoff" where active(mode):
            let port = status["liftoff.port"] ?? "8080"
            let lan = "http://\(Self.wifiAddress() ?? "iPhone-IP"):\(port)"
            HStack(alignment: .top, spacing: 12) {
                connectionBox(rows: [("这台 iPhone", "http://localhost:\(port)"), ("Wi-Fi", lan)])
                if let qr = Self.qrCode(lan) {
                    Image(uiImage: qr).interpolation(.none).resizable().frame(width: 84, height: 84)
                        .padding(6).background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white))
                        .accessibilityLabel("QR code for \(lan)")
                }
            }
        case "pocket" where active(mode):
            let ip = Self.wifiAddress() ?? "iPhone-IP"
            if status["pocket_smb"] == "running" {
                Text("Finder、Windows 和“文件”（SMB）").font(.caption.weight(.semibold)).foregroundColor(.secondary)
                connectionBox(rows: [("Server", "smb://\(ip)"), ("User", status["pocket_smb.user"] ?? "你的 Linux 用户"), ("密码", status["pocket.password"] ?? "…")])
            }
            Text("网页浏览器和 WebDAV 应用").font(.caption.weight(.semibold)).foregroundColor(.secondary)
            connectionBox(rows: [("Address", "http://\(ip):\(status["pocket.port"] ?? "8081")"),
                                 ("User", status["pocket.user"] ?? "linuxrunner"),
                                 ("密码", status["pocket.password"] ?? "…")])
            HStack(spacing: 8) {
                metric("folder", Self.folderLabel((status["pocket.folder"] ?? folder(mode)).replacingOccurrences(of: "+", with: " ")))
                metric("internaldrive", Self.freeSpace().map { "\($0) free" } ?? "–")
            }
            Button { _ = LRRuntimeBridge.modesCommand(["pocket-password"]); command(["start", mode.id], mode) } label: {
                Label("新密码", systemImage: "key.fill").font(.caption)
            }.buttonStyle(.borderless)
        case "pocket" where installed(mode):
            Button { folderText = folder(mode); folderEditor = mode } label: {
                HStack {
                    Image(systemName: "folder").foregroundColor(.secondary)
                    Text("共享文件夹").font(.footnote).foregroundColor(.secondary)
                    Spacer()
                    Text(Self.folderLabel(folder(mode))).font(.footnote.weight(.semibold)).foregroundColor(.primary)
                    Image(systemName: "pencil").font(.caption).foregroundColor(.secondary)
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(.tertiarySystemGroupedBackground)))
            }.buttonStyle(.plain)
        case "tailscale" where active(mode):
            if status["tailscale_net"] == "connected" {
                connectionBox(rows: [("Tailnet IP", status["tailscale_net.ip"] ?? "…"), ("Name", status["tailscale_net.name"] ?? "…")])
                let ip = status["tailscale_net.ip"] ?? ""
                let running = (Self.modes + Self.services).filter { active($0) && $0.id != "tailscale" }
                if !running.isEmpty {
                    Text("从 tailnet 中的任意设备").font(.caption.weight(.semibold)).foregroundColor(.secondary)
                    connectionBox(rows: running.compactMap { m in
                        guard let port = status["\(m.id).port"] ?? Self.servicePorts[m.id] else { return nil }
                        return (m.title, m.id == "ssh" ? "ssh -p \(port) \(ip)" : m.id == "pocket" ? "smb://\(ip)" : "http://\(ip):\(port)")
                    })
                }
            } else if let url = status["tailscale_net.url"].flatMap(URL.init(string:)) {
                Button { UIApplication.shared.open(url) } label: {
                    Label("登录 Tailscale", systemImage: "person.badge.key.fill").font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 10)
                }.buttonStyle(.borderedProminent)
                Text("在 Safari 中登录 Tailscale 账户并批准这台 iPhone，它就会加入你的 tailnet。").font(.caption).foregroundColor(.secondary)
            } else {
                HStack { ProgressView(); Text("正在连接 Tailscale…").font(.footnote).foregroundColor(.secondary) }
            }
        case "jellyfin", "audiobookshelf", "filebrowser", "syncthing", "pihole":
            serviceDetails(mode)
        case "arcadia" where installed(mode):
            HStack(spacing: 8) {
                ForEach(["NES", "Game Boy", "GBA"], id: \.self) { system in
                    Text(system).font(.caption2.weight(.semibold)).padding(.horizontal, 8).padding(.vertical, 5)
                        .background(Capsule().fill(Color(.tertiarySystemGroupedBackground)))
                }
            }
        default: EmptyView()
        }
    }

    @ViewBuilder private func serviceDetails(_ mode: LRMode) -> some View {
        let port = status["\(mode.id).port"] ?? Self.servicePorts[mode.id] ?? ""
        if active(mode) {
            connectionBox(rows: serviceRows(mode, port: port))
            HStack(spacing: 8) {
                metric("memorychip", status["\(mode.id).rss_mb"].flatMap { $0 == "0" ? nil : "\($0) MB" } ?? "– MB")  // LinuxRunner's /proc reports no per-process memory yet
                metric("cpu", cpuPercent[mode.id].map { String(format: "%.0f%% CPU", $0) } ?? "– CPU")
                if mode.id == "pihole" {
                    metric("shield", status["pihole_login.blocklist"].flatMap { Int($0) }.map { "\($0) blocked" } ?? (status["pihole_login.blocklist"] == "updating" ? "列表更新中" : "暂无列表"))
                } else {
                    metric("folder", Self.folderLabel((status["\(mode.id).folder"] ?? folder(mode)).replacingOccurrences(of: "+", with: " ")))
                }
            }
            if mode.id == "pihole" {
                if status["pihole_login.dns"] == "refused" {
                    notice("iOS 不允许 LinuxRunner 在 53 端口应答 DNS，因此其他设备无法把这个 Pi-hole 当作 DNS 服务器。网页界面仍可使用。", symbol: "exclamationmark.triangle", color: .orange)
                } else if status["pihole_login.dns"] == "listening" {
                    Text("要在某台设备上拦截广告，请把它的 DNS 服务器设为此 iPhone 的 Wi-Fi 地址（Wi-Fi 设置 › 配置 DNS › 手动）。请开启“在后台保持 Linux 运行”，以便持续应答。").font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if mode.id == "jellyfin" {
                if status["jellyfin_transcoding"] == "software-h264" {
                    Text("转码：软件方式（CPU 上的 FFmpeg）。LinuxRunner 不会给 Linux 提供视频硬件，因此建议客户端直接播放文件。").font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                } else if status["jellyfin_transcoding"] == "unavailable" {
                    notice("FFmpeg 无法在此编码视频：Jellyfin 只能直接播放文件（不支持转码）。", symbol: "film", color: .orange)
                }
            }
        } else if installed(mode) && mode.id != "pihole" {
            Button { folderText = folder(mode); folderEditor = mode } label: {
                HStack {
                    Image(systemName: "folder").foregroundColor(.secondary)
                    Text(mode.id == "filebrowser" ? "共享" : mode.id == "syncthing" ? "同步文件夹" : "资料库文件夹").font(.footnote).foregroundColor(.secondary)
                    Spacer()
                    Text(Self.folderLabel(folder(mode))).font(.footnote.weight(.semibold)).foregroundColor(.primary)
                    Image(systemName: "pencil").font(.caption).foregroundColor(.secondary)
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(.tertiarySystemGroupedBackground)))
            }.buttonStyle(.plain)
        }
    }
    private func serviceRows(_ mode: LRMode, port: String) -> [(String, String)] {
        var rows: [(String, String)] = [("这台 iPhone", "http://localhost:\(port)"), ("Wi-Fi", "http://\(Self.wifiAddress() ?? "iPhone-IP"):\(port)")]
        if mode.id == "filebrowser" { rows += [("用户名", "admin"), ("密码", status["filebrowser_login.password"] ?? "…")] }
        if mode.id == "syncthing", let password = status["syncthing_login.password"] { rows += [("用户名", "linuxrunner"), ("密码", password)] }
        if mode.id == "codeserver", let password = status["codeserver_login.password"] { rows += [("密码", password)] }
        if mode.id == "pihole" {
            rows[0].1 += "/admin"; rows[1].1 += "/admin"
            rows += [("DNS 服务器", Self.wifiAddress() ?? "iPhone-IP"), ("密码", status["pihole_login.password"] ?? "…")]
        }
        if mode.id == "plex" { rows[0].1 += "/web"; rows[1].1 += "/web" }
        return rows
    }
    private func metric(_ symbol: String, _ value: String) -> some View {
        Label(value, systemImage: symbol).font(.caption2.weight(.semibold).monospacedDigit()).lineLimit(1).minimumScaleFactor(0.7)
            .padding(.horizontal, 8).padding(.vertical, 5).frame(maxWidth: .infinity)
            .background(Capsule().fill(Color(.tertiarySystemGroupedBackground)))
    }

    private func connectionBox(rows: [(String, String)]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                HStack {
                    Text(row.0).font(.caption).foregroundColor(.secondary).frame(width: 74, alignment: .leading)
                    Text(row.1).font(.system(.footnote, design: .monospaced).weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7).textSelection(.enabled)
                    Spacer(minLength: 4)
                    Button {
                        UIPasteboard.general.string = row.1
                        withAnimation { copied = row.1 }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if copied == row.1 { withAnimation { copied = nil } } }
                    } label: {
                        Image(systemName: copied == row.1 ? "checkmark" : "doc.on.doc").font(.caption.weight(.semibold))
                    }.buttonStyle(.borderless)
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
                if index < rows.count - 1 { Divider().padding(.leading, 12) }
            }
        }
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(.tertiarySystemGroupedBackground)))
    }

    @ViewBuilder private func actions(_ mode: LRMode) -> some View {
        let disabled = !running || installing != nil || busy != nil
        HStack(spacing: 10) {
            if !installed(mode) {
                primary("安装", symbol: "arrow.down.circle.fill", colors: mode.colors) { install(mode) }.disabled(disabled)
            } else if mode.id == "arcadia" {
                primary("Play", symbol: "gamecontroller.fill", colors: mode.colors) { launchArcadia() }.disabled(!running)
                secondary("更新", symbol: "arrow.triangle.2.circlepath") { install(mode) }.disabled(disabled)
            } else if mode.id == "liftoff" && active(mode) {
                primary("在 Safari 中打开", symbol: "safari.fill", colors: mode.colors) {
                    if let url = URL(string: "http://localhost:\(status["liftoff.port"] ?? "8080")") { UIApplication.shared.open(url) }
                }
                secondary(busy == mode.id ? "正在停止…" : "停止", symbol: "stop.fill") { command(["stop", mode.id], mode) }.disabled(disabled)
            } else if isService(mode) && active(mode) {
                primary("打开", symbol: "safari.fill", colors: mode.colors) {
                    if let url = URL(string: "http://localhost:\(status["\(mode.id).port"] ?? Self.servicePorts[mode.id] ?? "")" + (mode.id == "plex" ? "/web" : "")) { UIApplication.shared.open(url) }
                }
                secondary("Restart", symbol: "arrow.clockwise") { command(["start", mode.id], mode) }.disabled(disabled)
                secondary(busy == mode.id ? "…" : "停止", symbol: "stop.fill") { command(["stop", mode.id], mode) }.disabled(disabled)
            } else if isService(mode) {
                primary(busy == mode.id ? "正在启动…" : "Start", symbol: "play.fill", colors: mode.colors) { command(["start", mode.id], mode) }.disabled(disabled)
                Menu {
                    Button { logMode = mode } label: { Label("显示日志", systemImage: "doc.text") }
                    Button { install(mode) } label: { Label("更新", systemImage: "arrow.triangle.2.circlepath") }
                    Button(role: .destructive) { confirmUninstall = mode } label: { Label("卸载", systemImage: "trash") }
                } label: {
                    Image(systemName: "ellipsis").font(.subheadline.weight(.semibold)).frame(width: 44, height: 42)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(.tertiarySystemGroupedBackground)))
                }.disabled(disabled)
            } else if mode.id == "agent" {
                primary("打开代理终端", symbol: "terminal.fill", colors: mode.colors) { openAgent() }.disabled(!running)
                secondary("更新", symbol: "arrow.triangle.2.circlepath") { install(mode) }.disabled(disabled)
            } else if active(mode) {
                primary(busy == mode.id ? "正在停止…" : "停止", symbol: "stop.fill", colors: [.red, .orange]) { command(["stop", mode.id], mode) }.disabled(disabled)
            } else {
                primary(busy == mode.id ? "正在启动…" : "Start", symbol: "play.fill", colors: mode.colors) { command(["start", mode.id], mode) }
                    .disabled(disabled || (mode.id == "rdp" && status["desktop"] != "running"))
            }
        }
    }

    private func primary(_ title: String, symbol: String, colors: [Color], action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol).font(.subheadline.weight(.semibold)).foregroundColor(.white)
                .frame(maxWidth: .infinity).padding(.vertical, 11)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)))
        }.buttonStyle(.plain)
    }
    private func secondary(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol).font(.subheadline.weight(.semibold))
                .padding(.vertical, 11).padding(.horizontal, 14)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(.tertiarySystemGroupedBackground)))
        }.buttonStyle(.plain)
    }
    private func notice(_ text: String, symbol: String, color: Color) -> some View {
        Label(text, systemImage: symbol).font(.footnote).foregroundColor(color)
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(color.opacity(0.12)))
    }

    private func help(_ mode: LRMode) -> String {
        switch mode.id {
        case "agent":
            return "安装 Node.js、git、ripgrep 和 Python，然后从 npm 安装 Claude Code、Codex CLI 和 OpenCode。“打开代理终端”会显示已安装代理的菜单，并以你的 Linux 用户身份在 ~/Projects 中启动它们。首次使用时每个代理都会要求你用自己的账户登录；LinuxRunner 不会看到或保存你的密钥。代理运行在 LinuxRunner 的解释器上，启动比在电脑上慢。"
        case "rdp":
            return "把 LinuxRunner 中打开的桌面共享给远程桌面客户端：Windows 远程桌面连接、Mac/iPad/Android 上的 Microsoft Windows App，或 Linux 上的 Remmina。在同一 Wi-Fi 的设备上连接到“计算机”地址；出现 LinuxRunner 登录界面时在其中输入密码（不要在应用自身的登录框中输入）。每次启动桌面时密码都会变化。iPhone 和电脑看到并控制同一个桌面。"
        case "liftoff":
            return "安装 Python、Node.js 和 git。“启动”会把你的 Linux 用户的 ~/Sites 文件夹发布到 8080 端口（首次会创建起始页面）。可在这台 iPhone 的 Safari 中打开，或用同一 Wi-Fi 下的其他手机/电脑扫描二维码。你在终端中绑定 0.0.0.0 启动的任何开发服务器（npm run dev -- --host、Flask、Django）都可通过各自的端口以同样方式访问。"
        case "pocket":
            return "把这台 iPhone 变成同一 Wi-Fi 下其他设备的文件服务器（NAS）。Mac：访达 › 前往 › 连接服务器 › smb://地址（或在访达侧边栏选择 LinuxRunner）。Windows：在文件资源管理器输入 \\\\地址。iPhone/iPad：“文件” › … › 连接服务器 › smb://地址。任意浏览器：用 WebDAV 地址查看和下载文件。请用显示的用户名和密码登录；在你轻点“新密码”前密码保持不变。文件存放在你的 Linux 用户的共享文件夹中，也可在“文件 › LinuxRunner”中看到。开启“在后台保持 Linux 运行”后，使用其他 App 时也能继续提供访问。"
        case "jellyfin":
            return "从 repo.jellyfin.org 安装官方 Jellyfin 服务器、网页客户端和适用于 ARM64 的 Jellyfin FFmpeg（适用于 Debian、Ubuntu 及其衍生版）。“启动”会以你的 Linux 用户身份运行；打开后创建账户并添加资料库文件夹（默认 ~/Media；可通过“文件 › LinuxRunner”放入文件）。转码在 CPU 上以软件方式运行，因此直接播放效果最好。首次启动会准备数据库，可能需要几分钟。"
        case "audiobookshelf":
            return "安装官方 Audiobookshelf 服务器及其预构建网页界面（来自项目的 ARM64 发布镜像），以及 Node.js 和 FFmpeg。“启动”会以你的 Linux 用户身份运行；打开后创建管理员账户，并为 ~/Audiobooks 和 ~/Podcasts 添加资料库。iPhone 和 Android 的 Audiobookshelf 应用可连接到该 Wi-Fi 地址。"
        case "codeserver":
            return "安装 Code Server（Coder 官方发布的浏览器版 VS Code ARM64 构建）。“启动”会把这台 iPhone 的 Safari 中的 VS Code 打开到你的 Projects 文件夹（默认 ~/Projects），也可在同一 Wi-Fi 的电脑上用显示的密码访问。扩展来自 Open VSX。它比桌面版 VS Code 轻得多（后者要运行整个浏览器引擎）；其中的终端就是你的 Linux shell。"
        case "plex":
            return "安装 Plex Media Server（Plex 官方 Linux ARMv8 软件包；Plex 为专有软件，需要免费的 Plex 账户）。首次设置：在这台 iPhone 上轻点“打开”，登录 Plex 并在其中认领服务器（Plex 只允许从设备本身完成设置），然后添加资料库文件夹（默认 ~/Media）。随后电视、电脑或手机上的 Plex 应用即可在 Wi-Fi 中找到它。转码在 CPU 上运行，因此直接播放效果最好。"
        case "filebrowser":
            return "安装 File Browser（官方 ARM64 构建）。“启动”会把你的 Linux 主目录或选定文件夹发布到 8082 端口：可从任意浏览器上传、下载、重命名、编辑和分享文件。请用显示的管理员密码登录；密码在此设备上生成，卸载前保持不变。"
        case "syncthing":
            return "从你的发行版安装 Syncthing。“启动”会以你的 Linux 用户身份运行，网页界面位于 8384 端口（用户名为 linuxrunner，密码见下方）。把你的电脑添加为设备，并共享 ~/Sync 或任意文件夹。仅在 LinuxRunner 运行时同步。"
        case "pihole":
            return "从官方发布版安装 Pi-hole（ARM64 的 FTL DNS 服务器、网页界面和拦截列表脚本），并使用 Steven Black 的统一 hosts 列表。“启动”会运行它，网页界面在 8053 端口（密码见下方），DNS 在 53 端口。把某台设备的 DNS 指向此 iPhone 的 Wi-Fi 地址，即可在该设备上拦截广告和跟踪器。首次启动会下载拦截列表，需要几分钟。DHCP 保持关闭，仍由你的路由器分配地址。"
        case "tailscale":
            return "安装 Tailscale（官方 ARM64 构建），以用户空间网络模式把这台 iPhone 加入你的 tailnet，无需 VPN 描述文件。用 Tailscale 账户登录一次后，所有运行中的模式（口袋云、Jellyfin、Plex、Code Server、SSH 等）都能从你其他 Tailscale 设备在任何地方通过显示的 tailnet 地址端到端加密访问。仅在 LinuxRunner 运行时有效；开启“在后台保持 Linux 运行”可保持可达。"
        case "arcadia":
            return "安装 RetroArch 及你的发行版提供的经典主机模拟核心：Debian 上有 NES、Game Boy/Color 和 Game Boy Advance；其他发行版可能更多（SNES、Mega Drive）。“游玩”会在 LinuxRunner 桌面中打开 RetroArch；可连接蓝牙手柄或使用键盘。不包含游戏：请从“文件”App 载入你自己合法获得的游戏文件。较老的主机运行效果最好；LinuxRunner 的解释器会限制速度。"
        default:
            return "在 2222 端口启动 OpenSSH 服务器。在同一 Wi-Fi 的电脑上运行所示命令，或用 VS Code（Remote - SSH）、scp、rsync 或 SFTP 应用连接。请用 Linux 用户及其密码登录（可在“设置 › Linux 用户”中设置密码）；拒绝 root 登录。"
        }
    }

    // MARK: Actions
    private func refresh(runStatus: Bool) {
        running = LRRuntimeBridge.isRunning()
        if runStatus && running && installing == nil { _ = LRRuntimeBridge.modesCommand(["status"]) }
        status = LRRuntimeBridge.modesStatus()
        PocketBonjour.shared.update(smb: status["pocket_smb"] == "running", webdavPort: status["pocket"] == "running" ? Int(status["pocket.port"] ?? "") : nil)
        // CPU use from successive CPU-second totals of each service.
        let now = Date()
        for mode in Self.services {
            guard active(mode), let seconds = status["\(mode.id).cpu_s"].flatMap(Double.init) else { cpuSample[mode.id] = nil; cpuPercent[mode.id] = nil; continue }
            if let (previous, at) = cpuSample[mode.id], now.timeIntervalSince(at) >= 5, seconds >= previous {
                cpuPercent[mode.id] = (seconds - previous) / now.timeIntervalSince(at) * 100
                cpuSample[mode.id] = (seconds, now)
            } else if cpuSample[mode.id] == nil { cpuSample[mode.id] = (seconds, now) }
        }
    }

    private func install(_ mode: LRMode) {
        failure[mode.id] = nil; installing = mode.id; progress = "正在启动"
        LRRuntimeBridge.installDesktop(mode.installMode, progress: { progress = $0 }) { error in
            installing = nil; progress = nil
            if let error { failure[mode.id] = error.localizedDescription }
            refresh(runStatus: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { refresh(runStatus: false) }
        }
    }

    private func command(_ arguments: [String], _ mode: LRMode) {
        failure[mode.id] = nil; busy = mode.id
        var arguments = arguments
        if arguments.first == "start" && (["liftoff", "pocket"].contains(mode.id) || isService(mode)) {
            let user = LRRuntimeBridge.defaultLinuxUser()
            arguments.append(user.isEmpty ? "root" : user)
            if isService(mode) || mode.id == "pocket" { arguments.append(folder(mode)) }
        }
        guard LRRuntimeBridge.modesCommand(arguments) != nil else {
            busy = nil; failure[mode.id] = "LinuxRunner 无法启动该命令。请重启 Linux 后重试。"; return
        }
        // Server Mode restarts the services that were running after a relaunch.
        if arguments.first == "start" && (isService(mode) || ["liftoff", "pocket", "ssh", "rdp", "tailscale"].contains(mode.id)) {
            ServerMode.shared.noteStarted(mode.id, arguments: arguments)
        } else if arguments.first == "stop" || arguments.first == "uninstall" { ServerMode.shared.noteStopped(mode.id) }
        // modes.sh rewrites modes-status when it finishes (a few seconds).
        var checks = 0
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { timer in
            checks += 1
            status = LRRuntimeBridge.modesStatus()
            let wanted = arguments[0] == "start" ? "running" : arguments[0] == "uninstall" ? "uninstalled" : "stopped"
            let reached = wanted == "uninstalled" ? !installed(mode) : status[mode.id] == wanted
            // Servers prepare databases on first start: allow them longer.
            let limit = isService(mode) && arguments[0] == "start" ? 300 : 15
            if reached || checks >= limit || (arguments[0] == "start" && failed(mode)) {
                timer.invalidate(); busy = nil
                if !reached {
                    failure[mode.id] = arguments[0] == "start"
                        ? "\(mode.title) did not start. Show Log in its menu explains why; the Desktop Report (Settings › Storage & Maintenance) includes it."
                        : "\(mode.title) did not finish yet. Try again."
                }
            }
        }
    }

    /// RetroArch opens inside the LinuxRunner desktop (ManagerView presents it).
    private func launchArcadia() {
        NotificationCenter.default.post(name: Notification.Name("LinuxRunnerLaunchGraphicalApplication"), object: nil,
                                        userInfo: ["executable": "retroarch", "arguments": [String](), "directory": "/root"])
    }

    static func folderLabel(_ folder: String) -> String { folder.hasPrefix("/") ? folder : "~/" + folder }
    /// Free space on this device for the shared folder.
    static func freeSpace() -> String? {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        guard let bytes = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func qrCode(_ text: String) -> UIImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage"); filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let image = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 6, y: 6)),
              let cg = CIContext().createCGImage(image, from: image.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    private func openAgent() {
        let user = LRRuntimeBridge.defaultLinuxUser()
        guard let controller = LRRuntimeBridge.modesCommand(["agent", user.isEmpty ? "root" : user]) else { return }
        terminal = ModeTerminal(controller: controller)
    }

    /// The iPhone's Wi-Fi IPv4 address (en0), for connection instructions.
    static func wifiAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var cursor = list
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  String(cString: entry.pointee.ifa_name) == "en0" else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 { return String(cString: host) }
        }
        return nil
    }
}


/// Announces Pocket Cloud on the local network (Finder's sidebar, Files'
/// Connect to Server suggestions) while it runs.
final class PocketBonjour {
    static let shared = PocketBonjour()
    private var smb: NetService?
    private var webdav: NetService?
    func update(smb running: Bool, webdavPort: Int?) {
        if running, smb == nil {
            let service = NetService(domain: "local.", type: "_smb._tcp.", name: "\(UIDevice.current.name) 上的 LinuxRunner", port: 445)
            service.publish(); smb = service
        } else if !running, let service = smb { service.stop(); smb = nil }
        if let port = webdavPort, webdav == nil {
            let service = NetService(domain: "local.", type: "_webdav._tcp.", name: "\(UIDevice.current.name) 上的 LinuxRunner", port: Int32(port))
            service.setTXTRecord(NetService.data(fromTXTRecord: ["path": Data("/".utf8)]))
            service.publish(); webdav = service
        } else if webdavPort == nil, let service = webdav { service.stop(); webdav = nil }
    }
}

// MARK: - Server Mode (24/7)
// For an iPhone kept on a charger as a home server: the screen stays awake (iOS
// never suspends an app that is on screen), Linux keeps running if the app is
// left anyway, services that were running start again after LinuxRunner
// restarts, and a dark screensaver with moving, dim text protects OLED panels
// from burn-in, at the lowest brightness. Battery and temperature are watched.

@objc(LRServerMode) @MainActor final class ServerMode: NSObject, ObservableObject {
    @objc static let shared = ServerMode()
    static let enabledKey = "LinuxRunner.serverMode"
    static let saverKey = "LinuxRunner.serverMode.screensaverMinutes"
    static let dimKey = "LinuxRunner.serverMode.dimScreensaver"
    static let autostartKey = "LinuxRunner.serverMode.autostart"
    static let restartKey = "LinuxRunner.serverMode.restartServices"

    @Published private(set) var batteryLevel: Float = -1
    @Published private(set) var batteryState: UIDevice.BatteryState = .unknown
    @Published private(set) var thermal: ProcessInfo.ThermalState = .nominal
    @Published private(set) var autostartStatus = ""

    private var timer: Timer?
    private var window: UIWindow?
    private var savedBrightness: CGFloat?
    private var lastActivity = Date()
    private var attached = Set<ObjectIdentifier>()

    var enabled: Bool { UserDefaults.standard.bool(forKey: Self.enabledKey) }
    /// Minutes without a touch before the screensaver: 0 = off. Default 2.
    static var screensaverMinutes: Int {
        get { UserDefaults.standard.object(forKey: saverKey) as? Int ?? 2 }
        set { UserDefaults.standard.set(newValue, forKey: saverKey) }
    }
    static var dimScreensaver: Bool {
        get { UserDefaults.standard.object(forKey: dimKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: dimKey) }
    }
    static var restartServices: Bool {
        get { UserDefaults.standard.object(forKey: restartKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: restartKey) }
    }

    /// Settings writes the flag and then calls apply.
    func apply(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.enabledKey)
        if on {
            LRRuntimeBridge.beginAwake("server-mode")
            if !BackgroundRunner.shared.enabled {
                UserDefaults.standard.set(true, forKey: BackgroundRunner.defaultsKey)
                BackgroundRunner.shared.apply(true)
            }
            UIDevice.current.isBatteryMonitoringEnabled = true
            lastActivity = Date()
            if timer == nil {
                timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in Task { @MainActor in self?.tick() } }
                timer?.tolerance = 2
                NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.noteActivity() }
                }
            }
            tick()
            LRRuntimeBridge.logCategory("SERVER", event: "服务器模式已开启（屏幕常亮、后台运行、屏保 \(Self.screensaverMinutes) 分钟）")
        } else {
            LRRuntimeBridge.endAwake("server-mode")
            timer?.invalidate(); timer = nil
            dismissSaver()
            LRRuntimeBridge.logCategory("SERVER", event: "服务器模式已关闭")
        }
    }

    /// At launch: resume, and start the services that were running before.
    @objc func restore() {
        guard enabled else { return }
        apply(true)
        guard Self.restartServices else { return }
        let commands = (UserDefaults.standard.array(forKey: Self.autostartKey) as? [[String]]) ?? []
        guard !commands.isEmpty else { return }
        autostartStatus = "正在等待 Linux 启动"
        var waited = 0
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] t in
            Task { @MainActor in
                guard let self else { t.invalidate(); return }
                waited += 5
                if LRRuntimeBridge.isRunning() {
                    t.invalidate()
                    for (index, arguments) in commands.enumerated() {
                        // One service at a time: each start is heavy on the interpreter.
                        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(index * 20)) {
                            _ = LRRuntimeBridge.modesCommand(arguments)
                            LRRuntimeBridge.logCategory("SERVER", event: "restarting \(arguments.dropFirst().first ?? "?") after launch")
                        }
                    }
                    self.autostartStatus = "Started \(commands.count) service\(commands.count == 1 ? "" : "s") after launch"
                } else if waited >= 1800 {
                    t.invalidate(); self.autostartStatus = "Linux 未启动；服务未重新启动"
                }
            }
        }
    }

    /// Modes calls these: started services are remembered (with their user and
    /// folder) to start again after LinuxRunner restarts; stopped ones are not.
    func noteStarted(_ id: String, arguments: [String]) {
        var commands = ((UserDefaults.standard.array(forKey: Self.autostartKey) as? [[String]]) ?? []).filter { $0.dropFirst().first != id }
        commands.append(arguments)
        UserDefaults.standard.set(commands, forKey: Self.autostartKey)
    }
    func noteStopped(_ id: String) {
        let commands = ((UserDefaults.standard.array(forKey: Self.autostartKey) as? [[String]]) ?? []).filter { $0.dropFirst().first != id }
        UserDefaults.standard.set(commands, forKey: Self.autostartKey)
    }
    var rememberedServices: [String] { ((UserDefaults.standard.array(forKey: Self.autostartKey) as? [[String]]) ?? []).compactMap { $0.dropFirst().first } }

    func noteActivity() {
        lastActivity = Date()
        if window != nil { dismissSaver() }
    }

    private func tick() {
        batteryLevel = UIDevice.current.batteryLevel
        batteryState = UIDevice.current.batteryState
        let state = ProcessInfo.processInfo.thermalState
        if state != thermal {
            thermal = state
            LRRuntimeBridge.logCategory("SERVER", event: "温度状态 \(state.rawValue)")
        }
        for scene in UIApplication.shared.connectedScenes {
            guard let scene = scene as? UIWindowScene else { continue }
            for w in scene.windows where w !== window && !attached.contains(ObjectIdentifier(w)) {
                let recognizer = ActivityRecognizer(target: nil, action: nil)
                recognizer.touched = { [weak self] in Task { @MainActor in self?.noteActivity() } }
                w.addGestureRecognizer(recognizer); attached.insert(ObjectIdentifier(w))
            }
        }
        guard window == nil, Self.screensaverMinutes > 0, UIApplication.shared.applicationState == .active,
              Date().timeIntervalSince(lastActivity) >= Double(Self.screensaverMinutes) * 60 else { return }
        presentSaver()
    }

    private func presentSaver() {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else { return }
        let w = UIWindow(windowScene: scene)
        w.windowLevel = .alert + 2
        let host = UIHostingController(rootView: ServerScreensaverView(server: self) { [weak self] in self?.noteActivity() })
        host.view.backgroundColor = .black
        w.rootViewController = host
        w.alpha = 0; w.isHidden = false
        UIView.animate(withDuration: 1) { w.alpha = 1 }
        window = w
        if Self.dimScreensaver { savedBrightness = UIScreen.main.brightness; UIScreen.main.brightness = 0 }
        LRRuntimeBridge.logCategory("SCREENSAVER", event: "无操作 \(Self.screensaverMinutes) 分钟后显示服务器屏保")
    }

    private func dismissSaver() {
        guard let w = window else { return }
        window = nil
        if let brightness = savedBrightness { UIScreen.main.brightness = brightness; savedBrightness = nil }
        UIView.animate(withDuration: 0.3, animations: { w.alpha = 0 }) { _ in w.isHidden = true }
    }

    var batteryText: String {
        guard batteryLevel >= 0 else { return "电量 –" }
        let percent = Int((batteryLevel * 100).rounded())
        switch batteryState {
        case .charging: return "\(percent)% charging"
        case .full: return "\(percent)% full"
        default: return "\(percent)% on battery"
        }
    }
    var thermalText: String {
        switch thermal {
        case .nominal: return "Normal"
        case .fair: return "Warm"
        case .serious: return "过热：iOS 正在降低 iPhone 性能"
        case .critical: return "过热"
        @unknown default: return "Unknown"
        }
    }
}

/// Black screen, dim grey text that moves every 20 s (no pixel stays lit for
/// long), lowest brightness. Touch returns.
struct ServerScreensaverView: View {
    @ObservedObject var server: ServerMode
    let wake: () -> Void
    @State private var position = CGPoint(x: 0.5, y: 0.4)
    @State private var now = Date()
    @State private var services: [String] = []
    private let move = Timer.publish(every: 20, tolerance: 5, on: .main, in: .common).autoconnect()
    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 6) {
                Text(now, style: .time).font(.system(size: 44, weight: .thin, design: .rounded).monospacedDigit())
                Text(services.isEmpty ? "没有正在运行的服务" : services.joined(separator: " · ")).font(.caption)
                if let ip = ModesView.wifiAddress() { Text(ip).font(.caption2.monospacedDigit()) }
                Text("\(server.batteryText) · \(server.thermalText)").font(.caption2)
                Text("轻点返回").font(.caption2).opacity(0.5)
            }
            .foregroundColor(Color(white: 0.32))
            .multilineTextAlignment(.center)
            .frame(maxWidth: min(320, geometry.size.width - 40))
            .position(x: position.x * geometry.size.width, y: position.y * geometry.size.height)
            .onAppear { refresh() }
            .onReceive(move) { _ in
                refresh()
                withAnimation(.easeInOut(duration: 4)) { position = CGPoint(x: .random(in: 0.25...0.75), y: .random(in: 0.15...0.85)) }
            }
        }
        .background(Color.black.ignoresSafeArea())
        .contentShape(Rectangle())
        .onTapGesture { wake() }
        .accessibilityElement(children: .combine)
        .accessibilityHint("双击返回 LinuxRunner")
        .statusBarHidden(true)
    }
    private func refresh() {
        now = Date()
        let status = LRRuntimeBridge.modesStatus()
        services = (ModesView.services + ModesView.modes).filter { status[$0.id] == "running" }.map(\.title)
    }
}

/// Settings › Modes › Server Mode.
struct ServerModeCard: View {
    @ObservedObject private var server = ServerMode.shared
    @State private var on = ServerMode.shared.enabled
    @State private var minutes = ServerMode.screensaverMinutes
    @State private var dim = ServerMode.dimScreensaver
    @State private var restart = ServerMode.restartServices
    @State private var expanded = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                LRIconTile(symbol: "server.rack", colors: [Color(red: 0.2, green: 0.25, blue: 0.35), Color(red: 0.35, green: 0.45, blue: 0.6)], size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text("服务器模式（24/7）").font(.headline)
                    Text("让这台 iPhone 全天候运行你的服务").font(.caption).foregroundColor(.secondary)
                }
                Spacer()
                Toggle("", isOn: $on).labelsHidden().onChange(of: on) { server.apply($0) }
            }
            if on {
                HStack(spacing: 8) {
                    Label(server.batteryText, systemImage: server.batteryState == .unplugged ? "battery.50" : "battery.100.bolt").font(.caption2.weight(.semibold))
                    Label(server.thermalText, systemImage: "thermometer.medium").font(.caption2.weight(.semibold))
                        .foregroundColor(server.thermal == .serious || server.thermal == .critical ? .orange : .primary)
                }
                if server.batteryState == .unplugged {
                    Text("请连接充电器：服务器会在几小时内耗尽电池。").font(.caption).foregroundColor(.orange)
                }
                if !server.autostartStatus.isEmpty { Text(server.autostartStatus).font(.caption).foregroundColor(.secondary) }
            }
            DisclosureGroup("设置", isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("屏保延迟", selection: $minutes) {
                        Text("关闭").tag(0); Text("1 分钟").tag(1); Text("2 分钟").tag(2); Text("5 分钟").tag(5); Text("10 分钟").tag(10)
                    }
                    .onChange(of: minutes) { ServerMode.screensaverMinutes = $0 }
                    Toggle("显示屏保时使用最低亮度", isOn: $dim).onChange(of: dim) { ServerMode.dimScreensaver = $0 }
                    Toggle("LinuxRunner 重启后重新启动运行中的服务", isOn: $restart).onChange(of: restart) { ServerMode.restartServices = $0 }
                    let remembered = server.rememberedServices
                    if !remembered.isEmpty { Text("启动后已重启：" + remembered.joined(separator: ", ")).font(.caption).foregroundColor(.secondary) }
                    Text("服务器模式在 LinuxRunner 打开时保持屏幕常亮（iOS 不会暂停正在显示的应用），并在你离开时开启“在后台保持 Linux 运行”。屏保为黑底暗字，每 20 秒移动一次，避免 OLED 屏幕上有固定亮点。对于长期插电的手机：开启 iOS 设置 › 电池 › 充电 › 80% 上限（或优化充电）以保护电池，把 iPhone 放在阴凉处并取下保护壳，并使用 Wi-Fi。“引导式访问”（iOS 设置 › 辅助功能）可让 LinuxRunner 保持在屏幕上。")
                        .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 6)
            }
            .font(.subheadline)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
    }
}
