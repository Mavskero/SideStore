//
//  PrepareAppExtensionBundleIDsOperation.swift
//  SideStore
//
//  Created by Magesh K on 01/08/26.
//  Copyright © 2026 AltStore. All rights reserved.
//

import Foundation

final class PrepareAppExtensionBundleIDsOperation: BasePipelineOperation<InstallAppOperationContext, Void>, @unchecked Sendable {
    override func execute(parentProgress: Progress?) async throws {
        let startTime = CFAbsoluteTimeGetCurrent()
        debugLog("[PrepareAppExtensionBundleIDsOperation] execute() started")
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            debugLog("[PrepareAppExtensionBundleIDsOperation] execute() took: \(String(format: "%.3fs", elapsed))")
        }
        try await super.executePreconditionCheck(parentProgress: parentProgress)
        
        if self.context.useMainProfile {
            let targetParentID = self.context.targetBundleIdentifier
            if let appBundle = self.context.targetAppBundle,
               let profile = self.context.provisioningProfiles?[targetParentID]
                ?? self.context.provisioningProfiles?[self.context.bundleIdentifier]
                ?? self.context.provisioningProfiles?.values.first {
                let resolvedParentID = profile.resolvedBundleIdentifier(for: targetParentID)
                var appexBundleIds: [String: String] = [:]
                for appex in appBundle.appExtensions {
                    let lookupKey = appex.bundleIdentifier
                        .replacingOccurrences(of: appBundle.bundleIdentifier, with: targetParentID)
                    let resolvedExtID = appex.bundleIdentifier
                        .replacingOccurrences(of: appBundle.bundleIdentifier, with: resolvedParentID)
                    appexBundleIds[lookupKey] = resolvedExtID
                    appexBundleIds[appex.bundleIdentifier] = resolvedExtID
                }
                self.context.appexBundleIds = appexBundleIds
            }
        }
        self.setProgress(100)
    }
}
