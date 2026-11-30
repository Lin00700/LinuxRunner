import Foundation

// Canonical Ubuntu Base ARM64. SHA-256 is pinned from Ubuntu's signed
// 24.04.5 SHA256SUMS (CD image signing key 843938DF228D22F7B3742BC0D94AA3F0EFE21092).
// APT retains the image's official signed Ubuntu repositories.
enum UbuntuImage {
    static let version = "24.04.5"
    static let filename = "ubuntu-base-24.04.5-base-arm64.tar.gz"
    static let url = URL(string: "https://cdimage.ubuntu.com/ubuntu-base/releases/24.04/release/" + filename)!
    static let bytes: Int64 = 29_936_675
    static let sha256 = "a91d5a93010193712d346d761372b7c9db6dfcf093893161c64ca107f05914f2"

    static func verify(_ file: URL) throws {
        var file = file
        file.removeAllCachedResourceValues()
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true,
              Int64(info.fileSize ?? -1) == bytes,
              try DebianInstaller.sha256(file) == sha256 else {
            throw UbuntuInstallError.failure("Ubuntu 镜像校验失败，未导入任何文件系统。请重试以下载镜像。")
        }
    }
}

/// Ubuntu-based distributions installed from the same verified Ubuntu Base
/// image; their own signed repositories are layered at first desktop setup
/// (GUISupport.bundle/initialize-<id>.sh). distributionID stays "ubuntu" so
/// every Ubuntu code path applies; `flavor` records which one it is.
enum UbuntuFlavor: String, CaseIterable {
    case pop, zorin
    var name: String { switch self { case .pop: return "Pop!_OS"; case .zorin: return "Zorin OS" } }
    var version: String { switch self { case .pop: return "24.04"; case .zorin: return "18" } }
    var vendor: String { switch self { case .pop: return "System76 签名的 Pop!_OS 软件源"; case .zorin: return "Zorin OS 签名的 Launchpad 软件源" } }
}

enum UbuntuInstallError: LocalizedError {
    case failure(String)
    var errorDescription: String? { switch self { case .failure(let text): return text } }
}

private final class UbuntuCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    func cancel() { lock.lock(); stopped = true; lock.unlock() }
    func check() -> Bool { lock.lock(); defer { lock.unlock() }; return stopped }
}

@MainActor final class UbuntuInstaller: ObservableObject {
    @Published var message = "Ubuntu Linux \(UbuntuImage.version) ARM64 · 官方镜像"
    @Published var fraction = 0.0 { didSet { if let longTask { LongTaskCenter.shared.update(longTask, detail: message, fraction: fraction) } } }
    private var longTask: String?
    private func trackLongTask(_ title: String) {
        if running { longTask = LongTaskCenter.shared.begin(title: title, detail: message, userStarted: true) }
        else if let token = longTask { longTask = nil; LongTaskCenter.shared.end(token, success: failure == nil, message: failure ?? message) }
    }
    @Published var running = false {
        didSet { if running != oldValue { running ? LRRuntimeBridge.beginAwake("ubuntu-install") : LRRuntimeBridge.endAwake("ubuntu-install"); trackLongTask("正在安装 Ubuntu Linux") } }
    }
    @Published var failure: String?
    private static var installing = false
    private var operation: Task<Void, Never>?
    private var cancellation = UbuntuCancellation()
    func cancel() { cancellation.cancel(); operation?.cancel() }

    /// nil installs Ubuntu itself.
    var flavor: UbuntuFlavor?
    private var displayName: String { flavor.map { "\($0.name) \($0.version)" } ?? "Ubuntu Linux \(UbuntuImage.version)" }

    func install(completion: @escaping (LinuxEnvironment) -> Void) {
        guard !running else { return }
        guard !Self.installing else { failure = "Ubuntu 安装已在进行中。"; return }
        Self.installing = true
        running = true; failure = nil; fraction = 0; cancellation = UbuntuCancellation()
        let token = cancellation
        UserDefaults.standard.set(true, forKey: "InstallerActive")
        operation = Task {
            defer { Self.installing = false; running = false; UserDefaults.standard.set(false, forKey: "InstallerActive") }
            do {
                let fm = FileManager.default
                let cache = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("UbuntuInstaller-v1", isDirectory: true)
                try fm.createDirectory(at: cache, withIntermediateDirectories: true)
                let image = cache.appendingPathComponent(UbuntuImage.filename)
                let storage = try LRRuntimeBridge.managedStorageURL().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeSupportsCaseSensitiveNamesKey])
                let available = storage.volumeAvailableCapacityForImportantUsage ?? 0
                guard available >= 2_000_000_000 else { throw UbuntuInstallError.failure("Ubuntu 下载和导入至少需要 2 GB 可用空间。桌面软件包还需要额外空间。") }
                if storage.volumeSupportsCaseSensitiveNames == false {
                    throw UbuntuInstallError.failure("此存储卷无法区分仅大小写不同的 Linux 文件名，因此未安装 Ubuntu；现有环境均已保留。")
                }
                message = "正在检查缓存的 Ubuntu 镜像"
                let valid = await Task.detached(priority: .utility) { (try? UbuntuImage.verify(image)) != nil }.value
                if !valid {
                    message = "正在下载 Ubuntu Linux \(UbuntuImage.version) ARM64"
                    let partial = cache.appendingPathComponent(UbuntuImage.filename + ".partial")
                    try await FedoraImageDownload.fetch(from: UbuntuImage.url, bytes: UbuntuImage.bytes, to: partial, distributionName: "Ubuntu") { offset, retrying in
                        Task { @MainActor in
                            guard self.running, !token.check(), self.fraction < 0.7 else { return }
                            self.fraction = max(self.fraction, Double(offset) / Double(UbuntuImage.bytes) * 0.7)
                            self.message = retrying ? "正在重新连接 Ubuntu。已下载的分段已保存。" : "正在下载 Ubuntu Linux \(UbuntuImage.version) ARM64"
                        }
                    }
                    fraction = 0.7
                    message = "正在校验 Ubuntu 镜像"
                    do {
                        try await Task.detached(priority: .utility) { try UbuntuImage.verify(partial) }.value
                    } catch {
                        try? fm.removeItem(at: partial)
                        throw error
                    }
                    try Task.checkCancellation()
                    if fm.fileExists(atPath: image.path) { try fm.removeItem(at: image) }
                    try fm.moveItem(at: partial, to: image)
                }
                if token.check() { throw CancellationError() }
                let root = (flavor?.rawValue ?? "ubuntu") + "-" + UUID().uuidString.lowercased()
                let metadata = ["distributionID": "ubuntu", "distribution": "Ubuntu Linux", "version": UbuntuImage.version,
                                "packageManager": "apt", "defaultShell": "/bin/bash", "image": UbuntuImage.filename,
                                "imageSHA256": UbuntuImage.sha256, "source": UbuntuImage.url.absoluteString,
                                "flavor": flavor?.rawValue ?? ""]
                message = "正在解压独立的 Ubuntu 文件系统"; fraction = 0.7
                try await Task.detached(priority: .utility) {
                    try LRRuntimeBridge.importVerifiedEnvironment(image, root: root, sha256: UbuntuImage.sha256, metadata: metadata,
                        progress: { value, text in Task { @MainActor in
                            guard self.running, !token.check(), self.fraction < 1 else { return }
                            self.fraction = max(self.fraction, 0.7 + value * 0.3); self.message = text
                        } },
                        cancel: { token.check() })
                }.value
                var environment = LinuxEnvironment(name: "\(displayName) ARM64", rootfsName: root)
                environment.distribution = flavor?.name ?? "Ubuntu Linux"; environment.distributionID = "ubuntu"
                environment.flavor = flavor?.rawValue
                environment.rootfsVersion = UbuntuImage.version; environment.packageManager = "apt"; environment.defaultShell = "/bin/bash"
                environment.installationState = "已导入；等待首次启动校验"
                environment.guiAvailability = "未安装"; environment.desktopAvailability = "未安装"
                completion(environment)
                fraction = 1; message = flavor == nil ? "Ubuntu 已导入。请重新启动以校验基础文件系统并创建账户。" : "\(displayName) 基础系统已导入。请重新启动以创建账户；桌面设置期间会添加 \(flavor!.vendor)。"
                LRRuntimeBridge.logCategory("INSTALL", event: "Ubuntu 镜像导入完成")
            } catch {
                failure = error is CancellationError || token.check() ? "安装已取消。已保存的下载分段会保留以便重试；现有环境均已保留。" : error.localizedDescription
                LRRuntimeBridge.logCategory("INSTALL", event: failure ?? "Ubuntu 安装失败")
            }
        }
    }
}

// Void Linux ARM64 (glibc) ROOTFS. SHA-256 pinned from Void's sha256sum.txt for
// the 20250202 release, whose minisign signature was verified against Void's
// release key void-release-20250202.pub (key id 4D56E70F102AF9F9). xbps keeps
// the image's signed repository configuration.
enum VoidImage {
    static let version = "20250202"
    static let filename = "void-aarch64-ROOTFS-20250202.tar.xz"
    static let url = URL(string: "https://repo-default.voidlinux.org/live/20250202/" + filename)!
    static let bytes: Int64 = 45_789_416
    static let sha256 = "01a30f17ae06d4d5b322cd579ca971bc479e02cc284ec1e5a4255bea6bac3ce6"

    static func verify(_ file: URL) throws {
        var file = file
        file.removeAllCachedResourceValues()
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true,
              Int64(info.fileSize ?? -1) == bytes,
              try DebianInstaller.sha256(file) == sha256 else {
            throw UbuntuInstallError.failure("Void Linux 镜像校验失败，未导入任何文件系统。请重试以下载镜像。")
        }
    }
}

@MainActor final class VoidInstaller: ObservableObject {
    @Published var message = "Void Linux ARM64 · 官方 ROOTFS"
    @Published var fraction = 0.0 { didSet { if let longTask { LongTaskCenter.shared.update(longTask, detail: message, fraction: fraction) } } }
    private var longTask: String?
    @Published var running = false {
        didSet {
            guard running != oldValue else { return }
            running ? LRRuntimeBridge.beginAwake("void-install") : LRRuntimeBridge.endAwake("void-install")
            if running { longTask = LongTaskCenter.shared.begin(title: "正在安装 Void Linux", detail: message, userStarted: true) }
            else if let token = longTask { longTask = nil; LongTaskCenter.shared.end(token, success: failure == nil, message: failure ?? message) }
        }
    }
    @Published var failure: String?
    private var operation: Task<Void, Never>?
    private var cancellation = UbuntuCancellation()
    func cancel() { cancellation.cancel(); operation?.cancel() }

    func install(completion: @escaping (LinuxEnvironment) -> Void) {
        guard !running else { return }
        running = true; failure = nil; fraction = 0; cancellation = UbuntuCancellation()
        let token = cancellation
        UserDefaults.standard.set(true, forKey: "InstallerActive")
        operation = Task {
            defer { running = false; UserDefaults.standard.set(false, forKey: "InstallerActive") }
            do {
                let fm = FileManager.default
                let cache = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("VoidInstaller-v1", isDirectory: true)
                try fm.createDirectory(at: cache, withIntermediateDirectories: true)
                let image = cache.appendingPathComponent(VoidImage.filename)
                let storage = try LRRuntimeBridge.managedStorageURL().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeSupportsCaseSensitiveNamesKey])
                guard (storage.volumeAvailableCapacityForImportantUsage ?? 0) >= 1_500_000_000 else { throw UbuntuInstallError.failure("Void Linux 下载和导入至少需要 1.5 GB 可用空间。桌面软件包还需要额外空间。") }
                if storage.volumeSupportsCaseSensitiveNames == false {
                    throw UbuntuInstallError.failure("此存储卷无法区分仅大小写不同的 Linux 文件名，因此未安装 Void Linux；现有环境均已保留。")
                }
                message = "正在检查缓存的 Void Linux 镜像"
                let valid = await Task.detached(priority: .utility) { (try? VoidImage.verify(image)) != nil }.value
                if !valid {
                    message = "正在下载 Void Linux ARM64"
                    let partial = cache.appendingPathComponent(VoidImage.filename + ".partial")
                    try await FedoraImageDownload.fetch(from: VoidImage.url, bytes: VoidImage.bytes, to: partial, distributionName: "Void Linux") { offset, retrying in
                        Task { @MainActor in
                            guard self.running, !token.check(), self.fraction < 0.7 else { return }
                            self.fraction = max(self.fraction, Double(offset) / Double(VoidImage.bytes) * 0.7)
                            self.message = retrying ? "正在重新连接 Void Linux。已下载的分段已保存。" : "正在下载 Void Linux ARM64"
                        }
                    }
                    fraction = 0.7; message = "正在校验 Void Linux 镜像"
                    do { try await Task.detached(priority: .utility) { try VoidImage.verify(partial) }.value }
                    catch { try? fm.removeItem(at: partial); throw error }
                    try Task.checkCancellation()
                    if fm.fileExists(atPath: image.path) { try fm.removeItem(at: image) }
                    try fm.moveItem(at: partial, to: image)
                }
                if token.check() { throw CancellationError() }
                let root = "void-" + UUID().uuidString.lowercased()
                let metadata = ["distributionID": "void", "distribution": "Void Linux", "version": VoidImage.version,
                                "packageManager": "xbps", "defaultShell": "/bin/bash", "image": VoidImage.filename,
                                "imageSHA256": VoidImage.sha256, "source": VoidImage.url.absoluteString]
                message = "正在解压独立的 Void Linux 文件系统"; fraction = 0.7
                try await Task.detached(priority: .utility) {
                    try LRRuntimeBridge.importVerifiedEnvironment(image, root: root, sha256: VoidImage.sha256, metadata: metadata,
                        progress: { value, text in Task { @MainActor in
                            guard self.running, !token.check(), self.fraction < 1 else { return }
                            self.fraction = max(self.fraction, 0.7 + value * 0.3); self.message = text
                        } },
                        cancel: { token.check() })
                }.value
                var environment = LinuxEnvironment(name: "Void Linux ARM64", rootfsName: root)
                environment.distribution = "Void Linux"; environment.distributionID = "void"
                environment.rootfsVersion = VoidImage.version; environment.packageManager = "xbps"; environment.defaultShell = "/bin/bash"
                environment.installationState = "已导入；等待首次启动校验"
                environment.guiAvailability = "未安装"; environment.desktopAvailability = "未安装"
                completion(environment)
                fraction = 1; message = "Void Linux 已导入。请重新启动以校验基础文件系统并创建账户。"
                LRRuntimeBridge.logCategory("INSTALL", event: "Void Linux 镜像导入完成")
            } catch {
                failure = error is CancellationError || token.check() ? "安装已取消。已保存的下载分段会保留以便重试；现有环境均已保留。" : error.localizedDescription
                LRRuntimeBridge.logCategory("INSTALL", event: failure ?? "Void Linux 安装失败")
            }
        }
    }
}

// MARK: - Distributions from one official image (NixOS, openSUSE)

/// An official root filesystem image, checked by size and SHA-256 before
/// import. Same steps as Void Linux's installer, for further distributions.
struct ImageDistribution {
    let id: String, name: String
    var version: String
    var filename: String, url: URL, bytes: Int64, sha256: String
    let packageManager: String, defaultShell: String
    let minimumFree: Int64
    let source: String       // shown before installing
    /// Official container image (registry, repository, tag) whose single
    /// ARM64 layer is the root filesystem; resolved when installing, because
    /// the distribution updates it continuously. Its digest is the SHA-256.
    var container: (registry: String, repository: String, tag: String)? = nil
    /// Gentoo autobuild directory: its latest-<name>.txt names the current
    /// stage3 and size, the file's .sha256 its digest. Resolved when
    /// installing, because Gentoo publishes a new stage3 every week.
    var stage3: (directory: String, name: String)? = nil

    /// Manjaro ARM: the official root filesystem release (manjaro-arm/rootfs).
    static let manjaro = ImageDistribution(
        id: "manjaro", name: "Manjaro ARM", version: "20261102",
        filename: "Manjaro-ARM-aarch64-20261102.tar.gz",
        url: URL(string: "https://github.com/manjaro-arm/rootfs/releases/download/20261102/Manjaro-ARM-aarch64-latest.tar.gz")!,
        bytes: 211_568_965, sha256: "9840d044552f5af222d040fd444361fbbb6406d9a9bcbe9f7d08263875686b26",
        packageManager: "pacman", defaultShell: "/bin/bash", minimumFree: 2_000_000_000,
        source: "Manjaro ARM 官方根文件系统（版本 20261102），已用 SHA-256 校验；软件包来自 Manjaro 的签名软件源，使用 pacman。适用 Arch Linux ARM 的桌面。镜像中为空的 root 密码会在首次启动时锁定；随后由你创建自己的账户。")

    /// openSUSE Tumbleweed: the official container image from registry.opensuse.org.
    static let opensuse = ImageDistribution(
        id: "opensuse", name: "openSUSE Tumbleweed", version: "Tumbleweed",
        filename: "opensuse-tumbleweed-arm64.tar.gz", url: URL(string: "https://registry.opensuse.org/")!, bytes: 0, sha256: "",
        packageManager: "zypper", defaultShell: "/bin/bash", minimumFree: 1_500_000_000,
        source: "来自 registry.opensuse.org 的 openSUSE Tumbleweed 官方 ARM64 容器镜像，对照其公布的 SHA-256 摘要校验；软件包来自 openSUSE 的签名软件源，使用 zypper。滚动发行版。",
        container: ("registry.opensuse.org", "opensuse/tumbleweed", "latest"))

    /// Gentoo: the official arm64 OpenRC stage3 from distfiles.gentoo.org.
    static let gentoo = ImageDistribution(
        id: "gentoo", name: "Gentoo", version: "stage3",
        filename: "gentoo-stage3-arm64.tar.xz", url: URL(string: "https://distfiles.gentoo.org/")!, bytes: 0, sha256: "",
        packageManager: "emerge", defaultShell: "/bin/bash", minimumFree: 3_000_000_000,
        source: "Gentoo 官方 arm64 stage3（OpenRC），来自 distfiles.gentoo.org，已对照其公布的 SHA-256 校验。软件包来自 Gentoo 的签名二进制包服务器，因此大多数为预编译；其余会在设备上编译，速度较慢。首次启动会下载 ebuild 树（约 50 MB）。不会启动 OpenRC 服务。",
        stage3: ("https://distfiles.gentoo.org/releases/arm64/autobuilds/current-stage3-arm64-openrc", "stage3-arm64-openrc"))

    /// The current Gentoo stage3: name and size from latest-*.txt, digest from its .sha256.
    private func resolvedStage3(_ stage3: (directory: String, name: String)) async throws -> ImageDistribution {
        func text(_ url: String) async throws -> String {
            let (data, response) = try await URLSession.shared.data(for: URLRequest(url: URL(string: url)!, timeoutInterval: 30))
            guard (response as? HTTPURLResponse)?.statusCode == 200, let body = String(data: data, encoding: .utf8) else {
                throw UbuntuInstallError.failure("\(name) 的下载服务器无响应。请检查网络后重试。")
            }
            return body
        }
        let pattern = "^(\(stage3.name)-[0-9TZ]+\\.tar\\.xz) ([0-9]+)$"
        let latest = try await text("\(stage3.directory)/latest-\(stage3.name).txt")
        guard let line = latest.split(separator: "\n").map(String.init).first(where: { $0.range(of: pattern, options: .regularExpression) != nil }) else {
            throw UbuntuInstallError.failure("\(name) 未列出当前的 arm64 stage3。")
        }
        let parts = line.split(separator: " ").map(String.init)
        guard parts.count == 2, let size = Int64(parts[1]), size > 0 else { throw UbuntuInstallError.failure("无法读取 \(name) 的 stage3 列表。") }
        let sums = try await text("\(stage3.directory)/\(parts[0]).sha256")
        guard let digest = sums.split(separator: "\n").map({ $0.split(separator: " ", omittingEmptySubsequences: true).map(String.init) })
                .first(where: { $0.count == 2 && $0[1] == parts[0] && $0[0].count == 64 && $0[0].allSatisfy(\.isHexDigit) })?[0] else {
            throw UbuntuInstallError.failure("\(name) 的 stage3 未公布 SHA-256；LinuxRunner 未安装。")
        }
        var copy = self
        copy.sha256 = digest.lowercased(); copy.bytes = size; copy.filename = parts[0]
        copy.version = String(parts[0].dropFirst(stage3.name.count + 1).prefix(8))
        copy.url = URL(string: "\(stage3.directory)/\(parts[0])")!
        return copy
    }

    /// The current layer of `container` (index → ARM64 manifest → layer).
    func resolved() async throws -> ImageDistribution {
        if let stage3 { return try await resolvedStage3(stage3) }
        guard let container else { return self }
        func json(_ path: String, _ accept: String) async throws -> [String: Any] {
            var request = URLRequest(url: URL(string: "https://\(container.registry)/v2/\(container.repository)/\(path)")!, timeoutInterval: 30)
            request.setValue(accept, forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200, let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw UbuntuInstallError.failure("\(name) 的镜像仓库无响应。请检查网络后重试。")
            }
            return object
        }
        var manifest = try await json("manifests/\(container.tag)", "application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json")
        if let list = manifest["manifests"] as? [[String: Any]] {
            guard let arm = list.first(where: { ($0["platform"] as? [String: Any])?["architecture"] as? String == "arm64" }), let digest = arm["digest"] as? String else {
                throw UbuntuInstallError.failure("\(name) 目前没有 ARM64 镜像。")
            }
            manifest = try await json("manifests/\(digest)", "application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json")
        }
        guard let layers = manifest["layers"] as? [[String: Any]], layers.count == 1, let digest = layers[0]["digest"] as? String, digest.hasPrefix("sha256:"),
              let size = (layers[0]["size"] as? NSNumber)?.int64Value, size > 0 else {
            throw UbuntuInstallError.failure("\(name) 的镜像不是单一根文件系统层；LinuxRunner 未安装。")
        }
        var copy = self
        copy.sha256 = String(digest.dropFirst(7)); copy.bytes = size
        copy.filename = "\(id)-\(copy.sha256.prefix(12)).tar.gz"
        copy.url = URL(string: "https://\(container.registry)/v2/\(container.repository)/blobs/\(digest)")!
        return copy
    }

    /// NixOS 26.05: the official NixOS container tarball for aarch64 built by
    /// NixOS's Hydra (job nixos.containerTarball.aarch64-linux, release-26.05).
    static let nixos = ImageDistribution(
        id: "nixos", name: "NixOS", version: "26.05",
        filename: "nixos-image-lxc-26.05.14894.ab5c18fdedfc-aarch64-linux.tar.xz",
        url: URL(string: "https://hydra.nixos.org/build/354337463/download/1/nixos-image-lxc-26.05.14894.ab5c18fdedfc-aarch64-linux.tar.xz")!,
        bytes: 208_841_952, sha256: "640073b7a262dde6a8ca4ad554e7790df0482f53c516a4a618b027e25d51c924",
        packageManager: "nix", defaultShell: "/run/current-system/sw/bin/bash", minimumFree: 2_500_000_000,
        source: "NixOS 26.05 官方 ARM64 系统镜像，来自 NixOS 构建农场（Hydra），已对照其公布的 SHA-256 校验。LinuxRunner 运行 NixOS 自身的激活流程而非 systemd：Nix 包管理器、nix-env、nix-shell 和 NixOS 用户环境可用；NixOS 服务（systemd 单元）和 nixos-rebuild switch 不可用。")

    func verify(_ file: URL) throws {
        var file = file
        file.removeAllCachedResourceValues()
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true, Int64(info.fileSize ?? -1) == bytes,
              try DebianInstaller.sha256(file) == sha256 else {
            throw UbuntuInstallError.failure("\(name) 镜像校验失败，未导入任何文件系统。请重试以下载镜像。")
        }
    }
}

@MainActor final class ImageDistroInstaller: ObservableObject {
    let image: ImageDistribution
    @Published var message: String
    @Published var fraction = 0.0 { didSet { if let longTask { LongTaskCenter.shared.update(longTask, detail: message, fraction: fraction) } } }
    @Published var failure: String?
    private var longTask: String?
    @Published var running = false {
        didSet {
            guard running != oldValue else { return }
            running ? LRRuntimeBridge.beginAwake("\(image.id)-install") : LRRuntimeBridge.endAwake("\(image.id)-install")
            if running { longTask = LongTaskCenter.shared.begin(title: "正在安装 \(image.name)", detail: message, userStarted: true) }
            else if let token = longTask { longTask = nil; LongTaskCenter.shared.end(token, success: failure == nil, message: failure ?? message) }
        }
    }
    private var operation: Task<Void, Never>?
    private var cancellation = UbuntuCancellation()
    init(_ image: ImageDistribution) { self.image = image; message = "\(image.name) \(image.version) ARM64 · 官方镜像 · 实验性" }
    func cancel() { cancellation.cancel(); operation?.cancel() }

    func install(completion: @escaping (LinuxEnvironment) -> Void) {
        guard !running else { return }
        running = true; failure = nil; fraction = 0; cancellation = UbuntuCancellation()
        let token = cancellation, published = self.image
        UserDefaults.standard.set(true, forKey: "InstallerActive")
        operation = Task {
            defer { running = false; UserDefaults.standard.set(false, forKey: "InstallerActive") }
            do {
                if published.container != nil || published.stage3 != nil { message = "正在查找 \(published.name) 的当前镜像" }
                let image = try await published.resolved()
                let fm = FileManager.default
                let cache = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("\(image.id)-installer-v1", isDirectory: true)
                try fm.createDirectory(at: cache, withIntermediateDirectories: true)
                let file = cache.appendingPathComponent(image.filename)
                let storage = try LRRuntimeBridge.managedStorageURL().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeSupportsCaseSensitiveNamesKey])
                guard (storage.volumeAvailableCapacityForImportantUsage ?? 0) >= image.minimumFree else {
                    throw UbuntuInstallError.failure("\(image.name) 下载和导入至少需要 \(ByteCountFormatter.string(fromByteCount: image.minimumFree, countStyle: .file)) 可用空间。")
                }
                if storage.volumeSupportsCaseSensitiveNames == false {
                    throw UbuntuInstallError.failure("此存储卷无法区分仅大小写不同的 Linux 文件名，因此未安装 \(image.name)；现有环境均已保留。")
                }
                message = "正在检查缓存的 \(image.name) 镜像"
                let valid = await Task.detached(priority: .utility) { (try? image.verify(file)) != nil }.value
                if !valid {
                    message = "正在下载 \(image.name) ARM64"
                    let partial = cache.appendingPathComponent(image.filename + ".partial")
                    try await FedoraImageDownload.fetch(from: image.url, bytes: image.bytes, to: partial, distributionName: image.name) { offset, retrying in
                        Task { @MainActor in
                            guard self.running, !token.check(), self.fraction < 0.7 else { return }
                            self.fraction = max(self.fraction, Double(offset) / Double(image.bytes) * 0.7)
                            self.message = retrying ? "正在重新连接。已下载的分段已保存。" : "正在下载 \(image.name) ARM64"
                        }
                    }
                    fraction = 0.7; message = "正在校验 \(image.name) 镜像"
                    do { try await Task.detached(priority: .utility) { try image.verify(partial) }.value }
                    catch { try? fm.removeItem(at: partial); throw error }
                    try Task.checkCancellation()
                    if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
                    try fm.moveItem(at: partial, to: file)
                }
                if token.check() { throw CancellationError() }
                let root = image.id + "-" + UUID().uuidString.lowercased()
                let metadata = ["distributionID": image.id, "distribution": image.name, "version": image.version,
                                "packageManager": image.packageManager, "defaultShell": image.defaultShell, "image": image.filename,
                                "imageSHA256": image.sha256, "source": image.url.absoluteString]
                message = "正在解压独立的 \(image.name) 文件系统"; fraction = 0.7
                try await Task.detached(priority: .utility) {
                    try LRRuntimeBridge.importVerifiedEnvironment(file, root: root, sha256: image.sha256, metadata: metadata,
                        progress: { value, text in Task { @MainActor in
                            guard self.running, !token.check(), self.fraction < 1 else { return }
                            self.fraction = max(self.fraction, 0.7 + value * 0.3); self.message = text
                        } },
                        cancel: { token.check() })
                }.value
                var environment = LinuxEnvironment(name: "\(image.name) \(image.version) ARM64", rootfsName: root)
                environment.distribution = image.name; environment.distributionID = image.id
                environment.rootfsVersion = image.version; environment.packageManager = image.packageManager; environment.defaultShell = image.defaultShell
                environment.installationState = "已导入；等待首次启动校验"
                environment.guiAvailability = "未安装"; environment.desktopAvailability = "未安装"
                completion(environment)
                fraction = 1; message = "\(image.name) 已导入。请重新启动以完成首次启动并创建账户。"
                LRRuntimeBridge.logCategory("INSTALL", event: "\(image.name) 镜像导入完成")
            } catch {
                failure = error is CancellationError || token.check() ? "安装已取消。已保存的下载分段会保留以便重试；现有环境均已保留。" : error.localizedDescription
                LRRuntimeBridge.logCategory("INSTALL", event: failure ?? "\(image.name) 安装失败")
            }
        }
    }
}
