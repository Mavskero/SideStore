import SwiftUI
import SideSign

struct InstallationSettingsView: View {
    @AppStorage(InstallationMethod.key) private var method = InstallationMethod.ota
    @AppStorage(InnerRotationLimit.key) private var rotation = InnerRotationLimit.defaultValue
    @Environment(\.scenePhase) private var phase
    @State private var certificateName = ""
    @State private var trusted = false
    @State private var working = false
    @State private var message: String?
    @State private var udid = ""
    @State private var needsUDID = false

    var body: some View {
        GeometryReader { proxy in
            if #available(iOS 27.1, *), let band = proxy.reservedRegions(kind: .division).first?.frame,
               band.width < band.height, band.minX >= 300, proxy.size.width - band.maxX >= 300 {
                HStack(spacing: band.width) {
                    Form { installation }.frame(width: band.minX)
                    Form { orientation }
                }
            } else if #available(iOS 27.1, *), let band = proxy.reservedRegions(kind: .division).first?.frame,
                      band.height < band.width, band.minY >= 280, proxy.size.height - band.maxY >= 280 {
                VStack(spacing: band.height) {
                    Form { installation }.frame(height: band.minY)
                    Form { orientation }
                }
            } else {
                Form {
                    installation
                    orientation
                }
            }
        }
        .onAppear(perform: checkTrust)
        .onChange(of: phase) { if $0 == .active { checkTrust() } }
        .alert("安装与屏幕", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            SwiftUI.Button("好") { message = nil }
        } message: { Text(message ?? "") }
    }

    @ViewBuilder private var installation: some View {
        Section(header: Text("安装方式"), footer: Text(method == .ota
            ? "在前台逐个确认安装，全部刷新时最后更新 SideStore。后台和快捷指令刷新已停用。移除 App、备份及 JIT 仍需配对与 VPN。"
            : "先连接 LocalDevVPN 或 StosVPN。配对文件可在高级设置中管理。")) {
            Picker("安装方式", selection: $method) {
                Text("OTA（无需 VPN）").tag(InstallationMethod.ota)
                Text("配对／VPN").tag(InstallationMethod.pairing)
            }
            .pickerStyle(.segmented)
            .disabled(working || AppManager.shared.isActivelyManagingAnyApp)
            .onChange(of: method) { value in
                if value == .pairing { startPairing() }
            }
        }
        if method == .ota {
            Section(header: Text("本机 HTTPS 证书"), footer: Text("证书只用于本机回环地址。安装包和清单不会上传。根证书私钥在生成后即丢弃。")) {
                Label(trusted ? "已信任" : "尚未信任", systemImage: trusted ? "checkmark.shield.fill" : "shield")
                    .foregroundColor(trusted ? .green : .secondary)
                if !certificateName.isEmpty {
                    Text(certificateName).font(.footnote.monospaced()).textSelection(.enabled)
                }
                if !trusted {
                    SwiftUI.Button("下载本机 OTA 证书", action: downloadProfile).disabled(working)
                    Text("允许浏览器下载后，在系统「设置 → 通用 → VPN 与设备管理」里核对上方名称并安装。再到「通用 → 关于本机 → 证书信任设置」开启完全信任，返回这里检查。")
                        .font(.footnote)
                }
                SwiftUI.Button("检查信任状态", action: checkTrust).disabled(working)
            }
            if needsUDID {
                Section(header: Text("开发者设备注册"), footer: Text("仅当无法唯一识别设备时填写。本机 UDID 必须与这份 SideStore 描述文件中的设备匹配。")) {
                    TextField("本机 UDID", text: $udid)
                        .textInputAutocapitalization(.never).disableAutocorrection(true)
                    SwiftUI.Button("保存到钥匙串") {
                        let value = udid.trimmingCharacters(in: .whitespacesAndNewlines)
                        let devices = ALTApplication(fileURL: Bundle.main.bundleURL)?.provisioningProfile?.deviceIDs ?? []
                        guard let id = devices.first(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) else {
                            message = "请核对本机 UDID 和 SideStore 的描述文件。"
                            return
                        }
                        Keychain.shared.deviceUDID = id
                        needsUDID = false
                        udid = ""
                    }
                }
            }
        }
    }

    @ViewBuilder private var orientation: some View {
        if #available(iOS 26, *) {
            Section(header: Text("内屏自动旋转"), footer: Text(InnerRotationLimit.footer)) {
                Picker("内屏自动旋转", selection: $rotation) {
                    ForEach(InnerRotationLimit.allCases) { choice in
                        Text(choice.title).tag(choice)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                .onChange(of: rotation) { _ in InnerScreenRotation.refreshAll() }
            }
        }
    }

    private func checkTrust() {
        Task {
            let result = await Task.detached { () -> (String, Bool, Bool) in
                let identity = try? OTAIdentity.load()
                let devices = ALTApplication(fileURL: Bundle.main.bundleURL)?.provisioningProfile?.deviceIDs ?? []
                return (identity?.name ?? "", (try? identity?.trustedIdentity()) != nil,
                        devices.count > 1 && (try? DeviceRegistrationFlow.otaDeviceUDID()) == nil)
            }.value
            (certificateName, trusted, needsUDID) = result
        }
    }

    private func startPairing() {
        working = true
        Task {
            defer { working = false }
            guard let file = PairingFileManager.shared.fetchPairingFile() else {
                message = "请在高级设置 → Pairing File Management 导入配对文件并连接本地 VPN。"
                return
            }
            do { try await AppBootManager.shared.startMinimuxer(pairingFile: file) }
            catch { message = error.localizedDescription }
        }
    }

    private func downloadProfile() {
        working = true
        Task {
            defer { working = false }
            do {
                let identity = try await Task.detached { try OTAIdentity.load(create: true) }.value
                certificateName = identity.name
                let server = try OTALoopbackServer(.certificate(identity))
                let task = UIApplication.shared.beginBackgroundTask(withName: "OTA configuration") { server.stop() }
                defer {
                    server.stop()
                    if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
                }
                let url = try await server.start()
                guard await UIApplication.shared.open(url) else { throw OTAError.rejected }
                // Safari takes over and presents the configuration profile download.
                try await Task.sleep(nanoseconds: 20_000_000_000)
                checkTrust()
            } catch { message = error.localizedDescription }
        }
    }
}
