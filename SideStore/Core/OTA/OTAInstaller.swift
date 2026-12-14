import CoreServices
import UIKit
import UniformTypeIdentifiers

enum InstallationMethod: String {
    case ota, pairing
    static let key = "installation.method"
    static var current: Self {
        #if os(tvOS)
        return .pairing
        #else
        return Self(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .ota
        #endif
    }
}

// The app-specific UTI is already exported by ResignAppOperation. The declaring
// bundle's container changes even on a refresh of the exact same version, but iOS 27
// does not always show a third-party process the new path, and fork updates often keep
// the build number. LaunchServices bumps its registration stamp on every install, so
// compare that too. Needs proper testing on device across iOS versions.
struct OTARegistration: Equatable, CustomStringConvertible {
    var path: String?
    var build: String?
    var short: String?
    var stamp: String?
    var declared: Bool
    var placeholder: Bool

    var description: String {
        "path=\(path ?? "-") build=\(build ?? "-") short=\(short ?? "-") stamp=\(stamp ?? "-") declared=\(declared) placeholder=\(placeholder)"
    }

    func confirmsReplacement(of old: Self, expectedBuild: String, existing: Bool) -> Bool {
        guard !placeholder, declared, build == nil || build == expectedBuild else { return false }
        if let path, let previous = old.path, path != previous { return true }
        if let stamp, let previous = old.stamp, stamp != previous { return true }
        if let build, let previous = old.build, build != previous { return true }
        if let short, let previous = old.short, short != previous { return true }
        return !existing && !old.declared && old.path == nil
    }

    static func read(_ id: String) -> Self {
        let uti = InstalledApp.installedAppUTI(forBundleIdentifier: id)
        let url = UTTypeCopyDeclaringBundleURL(uti as CFString)?.takeRetainedValue() as URL?
        // LaunchServices is private and varies by OS. Fail closed if iOS hides
        // registration, rather than treating download completion as installation.
        let selector = NSSelectorFromString("applicationProxyForIdentifier:")
        var proxy: NSObject?
        if let cls = NSClassFromString("LSApplicationProxy") as? NSObject.Type, cls.responds(to: selector) {
            proxy = cls.perform(selector, with: id)?.takeUnretainedValue() as? NSObject
        }
        func field(_ key: String) -> Any? {
            guard let proxy, proxy.responds(to: NSSelectorFromString(key)) else { return nil }
            return proxy.value(forKey: key)
        }
        let stamp = ["sequenceNumber", "registeredDate", "bundleModTime", "cacheGUID"]
            .compactMap { key in field(key).map { "\(key):\($0)" } }
        return Self(path: (field("bundleURL") as? URL ?? url)?.standardizedFileURL.path,
                    build: field("bundleVersion") as? String,
                    short: field("shortVersionString") as? String,
                    stamp: stamp.isEmpty ? nil : stamp.joined(separator: ","),
                    declared: UTType(uti)?.isDeclared == true,
                    placeholder: field("isPlaceholder") as? Bool ?? false)
    }
}

@MainActor
enum OTAInstaller {
    private static var busy = false
    private(set) static var awaitingSelfReplacement = false

    static func install(_ package: OTAPackage, existing: Bool, selfUpdate: Bool, progress: Progress,
                        handler: InstallAppHandler) async throws {
        // Different UI actions can launch independent RefreshGroups.
        while busy {
            if progress.isCancelled { throw CancellationError() }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        busy = true
        defer {
            awaitingSelfReplacement = false
            busy = false
        }
        try Task.checkCancellation()
        guard UIApplication.shared.applicationState == .active else { throw OTAError.foreground }

        let server = try await Task.detached {
            try OTALoopbackServer(.package(package, OTAIdentity.load().trustedIdentity()))
        }.value
        defer { server.stop() }
        let manifest = try await server.start()
        try Task.checkCancellation()
        if progress.isCancelled { throw CancellationError() }
        guard UIApplication.shared.applicationState == .active else { throw OTAError.foreground }
        let before = OTARegistration.read(package.bundleID)
        debugLog("[OTAInstaller] \(package.bundleID) before: \(before)")
        guard let escaped = manifest.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
              let link = URL(string: "itms-services://?action=download-manifest&url=" + escaped),
              await UIApplication.shared.open(link) else { throw OTAError.rejected }

        let started = Date()
        var firstPayload: Date?
        var delivered: Date?
        var suspended = false
        var cancelNotice: ToastView?
        defer { cancelNotice?.dismiss() }
        var confirmed: OTARegistration?
        var lastLogged: OTARegistration?
        var confirmationTime: Date?
        while true {
            try Task.checkCancellation()
            if progress.isCancelled { throw CancellationError() }
            let status = server.status
            if status.failed { throw OTAError.listener }
            let now = Date()
            let active = UIApplication.shared.applicationState == .active
            // iOS reports opening the URL, but has no callback for the Install/Cancel
            // choice. Let the user stop the batch if they dismissed the system prompt.
            if active, !status.payloadStarted, cancelNotice == nil, now.timeIntervalSince(started) > 5,
               let presenter = UIApplication.shared.topViewController() {
                let notice = ToastView(text: "等待系统安装「\(package.name)」", detailText: "若已取消系统提示，点此停止等待和后续安装。")
                notice.addAction(UIAction { _ in progress.cancel() }, for: .touchUpInside)
                notice.preferredDuration = 0
                notice.show(in: presenter)
                cancelNotice = notice
            }
            if status.payloadStarted && firstPayload == nil {
                cancelNotice?.dismiss()
                firstPayload = now
                progress.completedUnitCount = 55
            }
            if status.delivered && delivered == nil { delivered = now; progress.completedUnitCount = 80 }
            if let delivered {
                if selfUpdate {
                    // The process is killed on success. AppDelegate reconciles the staged
                    // record at next launch. Never suspend while iOS is still fetching.
                    if !suspended && now.timeIntervalSince(delivered) > 1 {
                        awaitingSelfReplacement = true
                        BackgroundServiceManager.stop()
                        suspended = true
                        if active { await handler.suspendToHomeScreen() }
                    }
                } else {
                    let record = OTARegistration.read(package.bundleID)
                    if record != lastLogged {
                        debugLog("[OTAInstaller] \(package.bundleID) now: \(record)")
                        lastLogged = record
                    }
                    if record.confirmsReplacement(of: before, expectedBuild: package.build, existing: existing) {
                        if confirmed != record { confirmed = record; confirmationTime = now }
                        if active, let confirmationTime, now.timeIntervalSince(confirmationTime) >= 1 { return }
                    } else { confirmed = nil }
                }
                // An app may sit suspended while iOS finishes. Re-check a changed
                // registration on foregrounding before applying the timeout.
                if active, confirmed == nil, now.timeIntervalSince(delivered) > 180 {
                    debugLog("[OTAInstaller] \(package.bundleID) unconfirmed after delivery; last: \(lastLogged.map(String.init(describing:)) ?? "-")")
                    throw OTAError.unconfirmed
                }
            } else if let firstPayload {
                if now.timeIntervalSince(firstPayload) > 600 { throw OTAError.unconfirmed }
            } else if now.timeIntervalSince(started) > (status.manifestRequested ? 120 : 35) {
                throw OTAError.unconfirmed
            }
            try await Task.sleep(nanoseconds: 400_000_000)
        }
    }
}
