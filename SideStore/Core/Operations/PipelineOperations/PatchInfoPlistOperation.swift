//
//  PatchInfoPlistOperation.swift
//  SideStore
//
//  Created by Magesh K on 13/9/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import SideSign

final class PatchInfoPlistOperation: BasePipelineOperation<InstallAppOperationContext, Void>, @unchecked Sendable {
    override func execute(parentProgress: Progress?) async throws {
        let startTime = CFAbsoluteTimeGetCurrent()
        debugLog("[PatchInfoPlistOperation] execute() started")
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            debugLog("[PatchInfoPlistOperation] execute() took: \(String(format: "%.3fs", elapsed))")
        }
        try await super.executePreconditionCheck(parentProgress: parentProgress)
        
        guard let targetAppBundle = self.context.targetAppBundle else {
            debugLog("[PatchInfoPlistOperation] No targetAppBundle found. Skipping.")
            return
        }

        for bundle in targetAppBundle.allAppBundles {
            let installedEntity = self.installedEntity(for: bundle)
            
            // 1. If not already in context, load from installedApp's cache
            if self.context.customInfoPlistByBundleID[bundle.bundleIdentifier] == nil {
                if let plistURL = installedEntity?.customInfoPlistURL,
                   let customParser = try? InfoPlistParser(plistURL: plistURL) {
                    var cached = customParser.rawDictionary
                    if context.isOTACachedResign {
                        // Cached plists contain the *signed* IDs. Keep original IDs until
                        // profile resolution, especially for team-suffixed widget extensions.
                        cached["CFBundleIdentifier"] = bundle.bundleIdentifier
                        if let types = cached[Bundle.Info.exportedUTIs] as? [[String: any Sendable]] {
                            cached[Bundle.Info.exportedUTIs] = types.filter {
                                !((($0["UTTypeIdentifier"] as? String) ?? "").hasPrefix("io.sidestore.Installed."))
                            }
                        }
                    }
                    self.context.customInfoPlistByBundleID[bundle.bundleIdentifier] = cached
                }
            }
            
            if self.context.customEntitlementsByBundleID[bundle.bundleIdentifier] == nil {
                if let customEntitlements = installedEntity?.customEntitlements {
                    // CacheResignedMetadataOperation also writes the whole profile here
                    // when no overrides exist. Recreate those capabilities from the original
                    // executable, not from a previous year's provisioning profile.
                    let fromProfile = context.isOTACachedResign && installedEntity?.customProvisioningProfile.map {
                        (customEntitlements as NSDictionary).isEqual(to: $0.entitlements)
                    } == true
                    if !fromProfile {
                        self.context.customEntitlementsByBundleID[bundle.bundleIdentifier] = customEntitlements
                    }
                }
            }

            // 2. Apply custom Info.plist if available
            if let customPlist = self.context.customInfoPlistByBundleID[bundle.bundleIdentifier] {
                do {
                    if !bundle.isExtension {
                        let customParser = InfoPlistParser(dictionary: customPlist)
                        if let customID = customParser.bundleIdentifier,
                           !customID.isEmpty,
                           customID != self.context.bundleIdentifier {
                            self.context.customBundleIdentifier = customID
                        }
                    }
                    
                    try bundle.updateInfoPlist(with: customPlist)
                    debugLog("[PatchInfoPlistOperation] Successfully patched Info.plist for \(bundle.bundleIdentifier)")
                } catch {
                    debugLog("[PatchInfoPlistOperation] Error applying custom Info.plist for \(bundle.bundleIdentifier): \(error)")
                    throw error
                }
            }

            // 3. Register custom entitlements if available
            if let customEntitlements = self.context.customEntitlementsByBundleID[bundle.bundleIdentifier] {
                if !bundle.isExtension && !context.isOTACachedResign {
                    for (key, value) in customEntitlements {
                        self.context.additionalEntitlements[ALTEntitlement(key)] = value
                    }
                }
                debugLog("[PatchInfoPlistOperation] Successfully loaded custom entitlements for \(bundle.bundleIdentifier)")
            }
        }
    }
    
    private func installedEntity(for bundle: ALTApplication) -> (any InstalledAppProtocol)? {
        if bundle.isExtension {
            let signed = context.otaExtensions[bundle.bundleIdentifier]
            return context.installedApp?.appExtensions.first {
                $0.bundleIdentifier == bundle.bundleIdentifier || $0.resignedBundleIdentifier == signed
            }
        }
        return self.context.installedApp
    }
}
