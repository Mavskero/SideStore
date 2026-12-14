//
//  UpdateAppCertificateOperation.swift
//  SideStore
//
//  Created by Magesh K on 1/8/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

@preconcurrency import UIKit
import Foundation
import CoreData
import SideSign

final class UpdateAppCertificateOperation: BasePipelineOperation<InstallAppOperationContext, Void>, @unchecked Sendable {
    
    override func execute(parentProgress: Progress?) async throws {
        let startTime = CFAbsoluteTimeGetCurrent()
        debugLog("[UpdateAppCertificateOperation] execute() started")
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            debugLog("[UpdateAppCertificateOperation] execute() took: \(String(format: "%.3fs", elapsed))")
        }
        try await super.executePreconditionCheck(parentProgress: parentProgress)
        
        let targetBundleID = self.context.installedApp?.bundleIdentifier ?? self.context.targetBundleIdentifier
        var profileToUse = self.context.overrideProvisioningProfile ?? ProfileManager.shared.getAssignedProfile(for: targetBundleID)

        // A profile the user picked for this run always wins. Otherwise move apps that keep
        // their original bundle ID onto a newer imported wildcard profile, so the yearly
        // renewal is "import profile, Refresh All". If the old assigned file was deleted,
        // fall back to the cached copy so the app never drops into the Apple-ID flow,
        // which would append the team suffix and install a second app without its data.
        if self.context.overrideProvisioningProfile == nil, let installedApp = self.context.installedApp {
            let signedID = installedApp.resignedBundleIdentifier
            if let current = profileToUse ?? installedApp.customProvisioningProfile.flatMap({ $0.isWildcard ? $0 : nil }) {
                if let newer = ProfileManager.shared.newerWildcardProfile(for: signedID, replacing: current) {
                    debugLog("[UpdateAppCertificateOperation] Renewing '\(signedID)' from wildcard profile '\(current.name)' (exp \(current.expirationDate)) to '\(newer.name)' (exp \(newer.expirationDate))")
                    profileToUse = newer
                } else if profileToUse == nil {
                    guard ProfileManager.shared.isProfileReadyToSign(current) else {
                        throw OTAError.wildcardUnavailable
                    }
                    profileToUse = current
                }
            }
        }

        if let assignedProfile = profileToUse {
            debugLog("[UpdateAppCertificateOperation] Target bundle '\(targetBundleID)' using assigned profile: '\(assignedProfile.name)' (\(assignedProfile.uuid))")
            self.context.overrideProvisioningProfile = assignedProfile

            if let matchingCert = ProfileManager.shared.getMatchingCertificate(for: assignedProfile) {
                debugLog("[UpdateAppCertificateOperation] Loaded matching certificate '\(matchingCert.serialNumber)' for assigned profile. Setting context.overrideSigningCertificate.")
                self.context.overrideSigningCertificate = matchingCert
            } else if let serialNumber = self.context.installedApp?.certificateSerialNumber,
                      let customCert = CertificateManager.shared.getSignableCertificate(for: serialNumber) {
                self.context.overrideSigningCertificate = customCert
            }
        } else if let installedApp = self.context.installedApp, let serialNumber = installedApp.certificateSerialNumber {
            debugLog("[UpdateAppCertificateOperation] InstalledApp '\(installedApp.name)' has custom certificate serial: '\(serialNumber)'")
            if let customCert = CertificateManager.shared.getSignableCertificate(for: serialNumber) {
                debugLog("[UpdateAppCertificateOperation] Loaded custom certificate '\(customCert.serialNumber)' for app '\(installedApp.name)'. Setting context.overrideSigningCertificate.")
                self.context.overrideSigningCertificate = customCert
            } else {
                debugLog("[UpdateAppCertificateOperation] WARNING: Signable certificate with serial '\(serialNumber)' not found for app '\(installedApp.name)'.")
            }
        }
        
        self.setProgress(100)
    }
}
