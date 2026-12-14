//
//  InstallAppOperation.swift
//  AltStore
//
//  Created by Riley Testut on 6/19/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

import UserNotifications
import UIKit
import Foundation
import Network
import CoreData
import SideSign

final class InstallAppOperation: BasePipelineOperation<InstallAppOperationContext, InstalledApp>, @unchecked Sendable {
    let storeApp: StoreApp?
    
    init(context: InstallAppOperationContext, app: any AppProtocol) throws {
        self.storeApp = app as? StoreApp
        try super.init(context: context)
        self.progress.totalUnitCount = 100
    }
    
    override func execute(parentProgress: Progress?) async throws -> InstalledApp {
        let startTime = CFAbsoluteTimeGetCurrent()
        debugLog("[InstallAppOperation] execute() started")
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            debugLog("[InstallAppOperation] execute() took: \(String(format: "%.3fs", elapsed))")
        }
        try await super.executePreconditionCheck(parentProgress: parentProgress)
        
        defer {
            self.removeRefreshedIPA()
        }
        
        guard
            let certificate = context.targetSigningCertificate,
            let resignedAppBundle = context.resignedAppBundle,
            let provisioningProfiles = context.provisioningProfiles
        else {
            throw OperationError.invalidParameters(
                "InstallAppOperation.execute: self.context.targetSigningCertificate or self.context.resignedAppBundle or self.context.provisioningProfiles is nil"
            )
        }

        #if !targetEnvironment(simulator)
        guard resignedAppBundle.provisioningProfile != nil else {
            throw OperationError.missingProvisioningProfile(reason: "Resigned app bundle '\(resignedAppBundle.bundleIdentifier)' is missing its embedded provisioning profile.")
        }
        #endif

        @Managed var appVersion = context.appVersion
        let storeBuildVersion = $appVersion.buildVersion
        
        let backgroundContext = self.context.dbBackgroundContext
        
        self.setProgress(10)
        let authTeam = try await AuthManager.shared.getAuthenticatedTeam()
        do {
            let installedApp = try await installApp(
                in: backgroundContext,
                certificate: certificate,
                resignedAppBundle: resignedAppBundle,
                provisioningProfiles: provisioningProfiles,
                storeBuildVersion: storeBuildVersion,
                authTeam: authTeam
            )
            self.context.installedApp = installedApp
            await CellularRefreshManager.shared.turnOnDataIfNeeded()
            return installedApp
        } catch {
            await CellularRefreshManager.shared.turnOnDataIfNeeded()
            throw error
        }
    }
    
    private func removeRefreshedIPA() {
        guard let fileURL = self.context.installedApp?.refreshedIPAURL else { return }
        
        if FileManager.default.fileExists(atPath: fileURL.path) {
            do {
                try FileManager.default.removeItem(at: fileURL)
                debugLog("[InstallAppOperation] Removed refreshed IPA")
            } catch {
                debugLog("[InstallAppOperation] Failed to remove refreshed .ipa: \(error)")
            }
        }
    }
    
    private func installApp(in backgroundContext: NSManagedObjectContext,
                            certificate: ALTCertificate,
                            resignedAppBundle: ALTApplication,
                            provisioningProfiles: [String: ALTProvisioningProfile],
                            storeBuildVersion: String?,
                            authTeam: ALTTeam) async throws -> InstalledApp
    {
        let otaSelfUpdate = context.usesOTA && resignedAppBundle.bundleIdentifier == Bundle.main.bundleIdentifier
        if context.usesOTA {
            let existingID: String? = await backgroundContext.perform { () -> String? in
                if let id = self.context.installedApp?.objectID,
                   let app = backgroundContext.object(with: id) as? InstalledApp { return app.resignedBundleIdentifier }
                let target = self.context.targetBundleIdentifier
                let predicate = NSPredicate(format: "resignedBundleIdentifier == %@ OR customBundleIdentifier == %@ OR (bundleIdentifier == %@ AND customBundleIdentifier == nil)",
                                            resignedAppBundle.bundleIdentifier, target, target)
                return InstalledApp.first(satisfying: predicate, in: backgroundContext)?.resignedBundleIdentifier
            }
            if let existingID, existingID != resignedAppBundle.bundleIdentifier { throw OTAError.changedID }
            if context.isOTACachedResign,
               Set(resignedAppBundle.appExtensions.map(\.bundleIdentifier)) != Set(context.otaExtensions.values) {
                throw OTAError.changedID
            }
            // Defer all InstalledApp/extension changes and profile assignments until
            // LaunchServices confirms the new installation. Self-update must stage first.
            if !otaSelfUpdate {
                try await installOverHTTPS(resignedAppBundle, existing: existingID != nil, selfUpdate: false)
            }
        }

        let (installedApp, isDifferentSideStore, bundleID, isSelfReinstall, isSideBackup) = try await backgroundContext.perform {
            let utis = resignedAppBundle.infoPlist[Bundle.Info.exportedUTIs] as? [[String: Any]]
            let isSideBackup = utis?.first?["UTTypeDescription"] as? String == "SideStore Backup App"
            
            if isSideBackup {
                let installedApp = try self.context.installedApp.flatMap { app in
                    backgroundContext.object(with: app.objectID) as? InstalledApp
                } ?? self.fetchOrCreateApp(
                    in: backgroundContext,
                    certificate: certificate,
                    resignedAppBundle: resignedAppBundle,
                    storeBuildVersion: storeBuildVersion,
                    authTeam: authTeam
                )
                return (installedApp, false, self.context.targetBundleIdentifier, false, true)
            }

            /* App */
            let installedApp = try self.fetchOrCreateApp(
                in: backgroundContext,
                certificate: certificate,
                resignedAppBundle: resignedAppBundle,
                storeBuildVersion: storeBuildVersion,
                authTeam: authTeam
            )
            
            let isDifferentSideStore = Self.isDifferentSideStoreContainer(installedApp, resignedAppBundle)
            if isDifferentSideStore {
                self.debugLog("""
                [WARN] Skipped inserting/updating into InstalledApp table for SideStore:
                    - Resigned Bundle ID: '\(resignedAppBundle.bundleIdentifier)'
                    - Active Container Bundle ID: '\(installedApp.resignedBundleIdentifier)'
                    Reason: A different bundle ID installs SideStore as a new app container which initializes its own database upon launch.
                            Hence we do not perist current change to prevent corruption of current sidestore's database entry.
                    
                """)
            } else {
                /* App Extensions */
                let installedExtensions = try self.fetchOrCreateExtensions(
                    for: resignedAppBundle,
                    installedApp: installedApp,
                    in: backgroundContext
                )
                installedApp.appExtensions = installedExtensions
                self.context.beginInstallationHandler?(installedApp)
                self.updateActiveAppsStatus(
                    for: installedApp,
                    provisioningProfiles: provisioningProfiles,
                    in: backgroundContext
                )
            }
            
            // Self-installation terminates SideStore before the normal Core Data save.
            let isSelfReinstall = otaSelfUpdate || (!isDifferentSideStore &&
                installedApp.storeApp?.bundleIdentifier.range(of: Bundle.Info.appbundleIdentifier) != nil)
            if isSelfReinstall {
                installedApp.refreshedDate = Date()
                if let appGroup = Bundle.main.altstoreAppGroup,
                   let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup),
                   let data = installedApp.serialize(format: .json),
                   var staged = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    staged["lastBundlePath"] = Bundle.main.bundlePath
                    let url = container.appendingPathComponent("StagedSelfReinstall.json")
                    if otaSelfUpdate {
                        staged["otaBuild"] = resignedAppBundle.buildVersion
                        staged["otaVersion"] = resignedAppBundle.version
                        staged["otaProfile"] = resignedAppBundle.provisioningProfile?.uuid.uuidString
                        try JSONSerialization.data(withJSONObject: staged).write(to: url, options: .atomic)
                    } else {
                        try? JSONSerialization.data(withJSONObject: staged).write(to: url, options: .atomic)
                    }
                } else if otaSelfUpdate {
                    throw OperationError.invalidParameters("无法暂存 SideStore 自更新记录，请检查共享容器。")
                }
            }

            return (installedApp, isDifferentSideStore, self.context.targetBundleIdentifier, isSelfReinstall, false)
        }
        
        if !context.usesOTA { setProgress(30) }

        if otaSelfUpdate {
            do {
                try await installOverHTTPS(resignedAppBundle, existing: true, selfUpdate: true)
            } catch {
                if let group = Bundle.main.altstoreAppGroup,
                   let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) {
                    try? FileManager.default.removeItem(at: container.appendingPathComponent("StagedSelfReinstall.json"))
                }
                BackgroundServiceManager.ensureBackgroundServicesStarted()
                throw error
            }
        } else if !context.usesOTA {
            if isSelfReinstall { handleSelfReinstallation(for: installedApp) }
            if UserDefaults.standard.preferResignedIPA {
                try await installIPA(bundleID)
            } else {
                try await installAppBundle(bundleID, appName: resignedAppBundle.fileURL.lastPathComponent)
            }
        }
        
        self.setProgress(90)
        
        // Phase 3: Post-install CoreData write — update refreshedDate
        if !isDifferentSideStore && !isSelfReinstall && !isSideBackup {
            await backgroundContext.perform {
                installedApp.refreshedDate = Date()
            }
        }
        
        self.setProgress(100)
        return installedApp
    }
    
    private func installOverHTTPS(_ bundle: ALTApplication, existing: Bool, selfUpdate: Bool) async throws {
        guard let ipa = context.ipaURL else { throw OperationError.invalidParameters("Missing signed IPA") }
        let package = OTAPackage(file: ipa, bundleID: bundle.bundleIdentifier, build: bundle.buildVersion, name: bundle.name)
        setProgress(30)
        try await OTAInstaller.install(package, existing: existing, selfUpdate: selfUpdate, progress: progress,
                                       handler: context.handler.installAppHandler)
    }

    private static func isDifferentSideStoreContainer(_ installedApp: InstalledApp, _ resignedAppBundle: ALTApplication) -> Bool {
        return ((installedApp.bundleIdentifier == StoreApp.altstoreAppID) || resignedAppBundle.isAltStoreApp) &&
                (resignedAppBundle.bundleIdentifier != installedApp.resignedBundleIdentifier)
    }

    private func fetchOrCreateApp(in backgroundContext: NSManagedObjectContext,
                                  certificate: ALTCertificate,
                                  resignedAppBundle: ALTApplication,
                                  storeBuildVersion: String?,
                                  authTeam: ALTTeam) throws -> InstalledApp
    {
        guard let appBundleFingerprint = self.context.appBundleFingerprint else {
            throw OperationError.invalidParameters("InstallAppOperation: context.appBundleFingerprint is nil. CacheAppOperation must guarantee a fingerprint reference.")
        }
        
        let target = self.context.targetBundleIdentifier
        let predicate = NSPredicate(
            format: "(%K == %@) OR (%K == %@)",
            #keyPath(InstalledApp.customBundleIdentifier), target,
            #keyPath(InstalledApp.resignedBundleIdentifier), resignedAppBundle.bundleIdentifier
        )
        let customCertSerial = self.context.overrideSigningCertificate?.serialNumber
        let existingInContext = self.context.installedApp.flatMap {
            backgroundContext.object(with: $0.objectID) as? InstalledApp
        }
        let installedApp = try existingInContext
                            ?? InstalledApp.first(
                                satisfying: predicate,
                                in: backgroundContext
                            ) ?? InstalledApp(
                                resignedAppBundle: resignedAppBundle,
                                originalBundleIdentifier: self.context.bundleIdentifier,
                                certificateSerialNumber: customCertSerial,
                                storeBuildVersion: storeBuildVersion,
                                context: backgroundContext
                            )
        if !Self.isDifferentSideStoreContainer(installedApp, resignedAppBundle) {
            installedApp.update(
                resignedAppBundle: resignedAppBundle,
                certificateSerialNumber: customCertSerial,
                storeBuildVersion: context.isOTACachedResign ? installedApp.storeBuildVersion : storeBuildVersion
            )
            installedApp.certificateStatus = self.context.targetCertStatus ?? installedApp.certificateStatus
            installedApp.customBundleIdentifier = context.customBundleIdentifier
            installedApp.useMainProfile = context.useMainProfile
            installedApp.appBundleFingerprint = appBundleFingerprint
            let teamPredicate = NSPredicate(format: "%K == %@", #keyPath(Team.identifier), authTeam.identifier)
            if let team = Team.first(satisfying: teamPredicate, in: backgroundContext) {
                installedApp.team = team
            }
            if let storeApp {
                let storeAppInContext = backgroundContext.object(with: storeApp.objectID) as? StoreApp
                installedApp.storeApp = storeAppInContext
                
                if let contextTrack = self.context.releaseTrack {
                    // 1. If we downloaded a version with a known release track, overwrite the track record
                    installedApp.releaseTrack = contextTrack
                } else if installedApp.releaseTrack == nil {
                    // 2. Backward compatibility: if track was empty, initialize it with the store's active track
                    if let trackEntity = storeAppInContext?.latestSupportedVersion?.releaseTrack {
                        installedApp.releaseTrack = trackEntity
                    }
                }
            }
            // update alternate icon
            switch context.alternateIconMode {
                case .set(let alternateIconURL):
                    guard FileManager.default.fileExists(atPath: alternateIconURL.path) else { break }
                    installedApp.hasAlternateIcon = true
                    guard alternateIconURL != installedApp.alternateIconURL else { break }
                    do {
                        try FileManager.default.copyItem(
                            at: alternateIconURL,
                            to: installedApp.alternateIconURL,
                            shouldReplace: true
                        )
                        self.debugLog("[InstallAppOperation] Copied alternate icon at: \(alternateIconURL) to: \(installedApp.alternateIconURL)")
                    } catch {
                        self.debugLog("[InstallAppOperation] Failed to copy alternate icon: \(error)")
                    }
                case .remove:
                    try? FileManager.default.removeItem(at: installedApp.alternateIconURL)
                    installedApp.hasAlternateIcon = false
                case .preserve:
                    break
            }

            if let overrideProfile = self.context.overrideProvisioningProfile {
                ProfileManager.shared.assignProfile(uuid: overrideProfile.uuid, for: installedApp.bundleIdentifier)
                self.debugLog("[InstallAppOperation] Assigned profile '\(overrideProfile.name)' to installed app '\(installedApp.bundleIdentifier)'")
            }
        }

        return installedApp
    }

    private func fetchOrCreateExtensions(for resignedAppBundle: ALTApplication,
                                         installedApp: InstalledApp,
                                         in backgroundContext: NSManagedObjectContext) throws -> Set<InstalledExtension>
    {
        guard let targetAppBundle = self.context.targetAppBundle else {
            throw OperationError.invalidParameters("InstallAppOperation: targetAppBundle is missing in context.")
        }

        let originalExtensionsByFilename = Dictionary(
            targetAppBundle.appExtensions.map { ($0.fileURL.lastPathComponent, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var installedExtensions = Set<InstalledExtension>()
        
        for resignedAppExtensionBundle in resignedAppBundle.appExtensions {
            let filename = resignedAppExtensionBundle.fileURL.lastPathComponent
            guard let originalExtension = originalExtensionsByFilename[filename] else {
                throw OperationError.invalidParameters("InstallAppOperation: extension '\(filename)' not found in targetAppBundle.")
            }
            
            let targetParentBundleID = context.targetBundleIdentifier
            let resignedParentBundleID = resignedAppBundle.bundleIdentifier
            
            let originalAppExBundleID = originalExtension.bundleIdentifier
            let resignedBundleID = resignedAppExtensionBundle.bundleIdentifier
            var customAppExBundleID: String? = nil
            if context.customBundleIdentifier != nil {
                customAppExBundleID = resignedBundleID.replacingOccurrences(of: resignedParentBundleID, with: targetParentBundleID)
            }
            
            self.debugLog("""
            [InstallAppOperation] Extension Bundle Mapping:
              • targetParentBundleID   : \(targetParentBundleID)
              • resignedParentBundleID : \(resignedParentBundleID)
              • originalAppExBundleID  : \(originalAppExBundleID)
              • customAppExBundleID    : \(customAppExBundleID ?? "nil")
              • resignedAppExBundleID  : \(resignedBundleID)
            """)
            
            let installedExtension = try installedApp.appExtensions
                                            .first(where: { $0.resignedBundleIdentifier == resignedBundleID })
                                        ?? InstalledExtension(
                                            resignedAppExtensionBundle: resignedAppExtensionBundle,
                                            originalBundleIdentifier: originalAppExBundleID,
                                            context: backgroundContext
                                        )
            installedExtension.customBundleIdentifier = customAppExBundleID
            installedExtension.update(resignedAppExtensionBundle: resignedAppExtensionBundle)
            installedExtensions.insert(installedExtension)
        }

        return installedExtensions
    }

    private func updateActiveAppsStatus(for installedApp: InstalledApp,
                                        provisioningProfiles: [String: ALTProvisioningProfile],
                                        in backgroundContext: NSManagedObjectContext
    ){
        if let sideloadedAppsLimit = UserDefaults.standard.activeAppsLimit,
               provisioningProfiles.contains(where: { $1.isFreeProvisioningProfile == true })
        {
            // When installing these new profiles, AltServer will remove all non-active profiles to ensure we remain under limit.
            let fetchRequest = InstalledApp.activeAppsFetchRequest()
            fetchRequest.includesPendingChanges = false
            
            // Only free-cert-signed apps count against the free limit
            var activeApps = InstalledApp.fetch(fetchRequest, in: backgroundContext)
                                         .filter { ($0.team?.type ?? .unknown) == .free }
            
            if !activeApps.contains(installedApp) {
                let activeAppsCount = activeApps.map { $0.requiredActiveSlots }.reduce(0, +)
                
                let availableActiveApps = max(sideloadedAppsLimit - activeAppsCount, 0)
                if installedApp.requiredActiveSlots <= availableActiveApps {
                    // This app has not been explicitly activated, but there are enough slots available,
                    // so implicitly activate it.
                    installedApp.isActive = true
                    activeApps.append(installedApp)
                } else {
                    installedApp.isActive = false
                }
            }
        } else {
            installedApp.isActive = true
        }
    }
        
    private func suspendToHomeScreen() async {
        let handler = self.context.handler.installAppHandler
        await handler.suspendToHomeScreen()
    }

    private func handleSelfReinstallation(for installedApp: InstalledApp) {
        // Stop keepalive background services unconditionally so the process can suspend cleanly
        BackgroundServiceManager.stop()

        // Reinstalling ourself will hang until we leave the app, so we need to exit it without force closing
        Task.detached {
            let bgTaskID = await MainActor.run {
                UIApplication.shared.beginBackgroundTask(withName: "SelfReinstall", expirationHandler: nil)
            }
            defer {
                if bgTaskID != .invalid {
                    Task { @MainActor in UIApplication.shared.endBackgroundTask(bgTaskID) }
                }
            }

            try? await Task.sleep(nanoseconds: AppConstants.Installation.selfInstallSuspendDelayNs)

            let handler = self.context.handler.installAppHandler
            guard await handler.isAppInForeground() else {
                self.debugLog("[InstallAppOperation] We are not in the foreground, let's not do anything")
                return
            }
            
            let delaySeconds = AppConstants.Installation.selfInstallSuspendDelayNs / 1_000_000_000
            self.debugLog("[InstallAppOperation] We are still installing after \(delaySeconds) seconds")
            
            await self.suspendToHomeScreen()

            // #if !os(tvOS)
            // let settings = await UNUserNotificationCenter.current().notificationSettings()
            // switch settings.authorizationStatus {
            //     case .authorized, .ephemeral, .provisional:
            //         self.verboseLog("[InstallAppOperation] Notifications are enabled")
            //
            //         let content = UNMutableNotificationContent()
            //         content.title = "Refreshing..."
            //         content.body = "SideStore will automatically move to the homescreen to finish refreshing!"
            //         let notification = UNNotificationRequest(identifier: Bundle.Info.appbundleIdentifier + ".FinishRefreshNotification", content: content, trigger: UNTimeIntervalNotificationTrigger(timeInterval: 2, repeats: false))
            //         try? await UNUserNotificationCenter.current().add(notification)
            //         
            //         await self.suspendToHomeScreen()
            //
            //     default:
            //         self.verboseLog("[InstallAppOperation] Notifications are not enabled")
            //
            //         await withTaskGroup(of: Void.self) { group in
            //             group.addTask { await handler.requestBackgroundSuspension() }
            //             group.addTask { try? await Task.sleep(nanoseconds: 5_000_000_000) }
            //             _ = await group.next()
            //             group.cancelAll()
            //         }
            //         await self.suspendToHomeScreen()
            //     }
            // #else
            // NotificationCenter.default.post(name: NSNotification.Name("TVTopShelfItemsDidChangeNotification"), object: nil)
            // await handler.requestBackgroundSuspension()
            // await self.suspendToHomeScreen()
            // #endif
        }
    }
    

}
