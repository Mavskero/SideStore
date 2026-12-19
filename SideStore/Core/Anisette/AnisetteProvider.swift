//
//  AnisetteProvider.swift
//  SideStore
//
//  Created by Magesh K on 8/9/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import SideSign

enum AnisetteProvider {
    static func fetch(handler: AnisetteServerHandler? = nil) async throws -> ALTAnisetteData {
        if UserDefaults.standard.useOnDeviceAnisette {
            debugLog("[AnisetteProvider] Fetching anisette via On-Device Anisette (ODA)...")
            return try await OnDeviceAnisetteManager.shared.fetchAnisetteData()
        } else {
            debugLog("[AnisetteProvider] Fetching anisette via remote server...")
            return try await fetchRemote(handler: handler)
        }
    }

    private static func fetchRemote(handler: AnisetteServerHandler? = nil) async throws -> ALTAnisetteData {
        let serverUrlStrings = await AnisetteServersManager.shared.getActiveServerURLs()
        let servers = serverUrlStrings.compactMap { URL(string: $0) }
        guard !servers.isEmpty else {
            throw AnisetteError.noServersConfigured
        }

        let lastServer = UserDefaults.standard.menuAnisetteURL
        let preferredIndex = servers.firstIndex(where: { $0.absoluteString == lastServer }) ?? 0
        let ordered = UserDefaults.standard.disableAnisetteRotation
            ? [servers[preferredIndex]]
            : Array(servers[preferredIndex...] + servers[..<preferredIndex])

        // Legacy servers hand out a complete identity and need no provisioning.
        // Try them in order first; everything else goes through the v3 failover.
        var provisionedServers: [URL] = []
        var legacyError: Error?
        for server in ordered {
            switch await LegacyAnisetteServers.shared.fetch(server) {
            case .data(let anisetteData):
                UserDefaults.standard.menuAnisetteURL = server.absoluteString
                debugLog("[AnisetteProvider] Using full-identity v1 server \(server.absoluteString)")
                return anisetteData
            case .notLegacy:
                provisionedServers.append(server)
            case .failed(let error):
                legacyError = error
                debugLog("[AnisetteProvider] v1 server \(server.absoluteString) failed: \(error.localizedDescription)")
            }
        }
        guard !provisionedServers.isEmpty else {
            throw legacyError ?? AnisetteError.allServersFailed
        }
        let startIndex = 0

        let provider = SideSign.AnisetteDataManager.shared
        let existingBlob = AnisetteConfigManager.shared.anisetteAdiBlob.flatMap { Data(base64Encoded: $0) }
        let identifier = await AnisetteConfigManager.shared.resolveDeviceIdentifier()
        let headers = await AnisetteConfigManager.shared.makeRequestHeaders()

        let (anisetteData, newAdiBlob) = try await provider.fetchAnisetteDataWithFailover(
            servers: provisionedServers,
            startIndex: startIndex,
            identifier: identifier,
            existingAdiBlob: existingBlob,
            headers: headers,
            onError: { error in
                if let anisetteError = error as? SideSign.AnisetteError,
                   case .outdatedV1Server(let serverURL, _) = anisetteError {
                    if UserDefaults.standard.defaultServerURL == serverURL.absoluteString {
                        return true
                    }
                    if let handler = handler {
                        let shouldContinue = try await handler.warnOutdatedAnisetteServer()
                        if shouldContinue {
                            UserDefaults.standard.defaultServerURL = serverURL.absoluteString
                        }
                        return shouldContinue
                    }
                }
                return false
            },
            onSuccess: { successfulServer in
                UserDefaults.standard.menuAnisetteURL = successfulServer.absoluteString
                debugLog("[AnisetteProvider] Successfully fetched Anisette data from \(successfulServer.absoluteString)")
            }
        )

        if let freshBlob = newAdiBlob {
            AnisetteConfigManager.shared.anisetteAdiBlob = freshBlob.base64EncodedString()
        }

        return anisetteData
    }
}

/// Servers that only speak the legacy v1 protocol return a complete identity
/// (OTP, machine ID, device ID, serial, client info) from a GET on their root.
/// A Mac serving AOSKit headers is one. Since December 2026 Apple refuses ADI
/// provisioning from the Android libraries that v3 servers and on-device
/// anisette use (midFinishProvisioning: HTTP 401, ec -29003 "environment
/// mismatch"), so such servers are used as they are, without provisioning.
/// Needs proper testing against public v1 servers.
actor LegacyAnisetteServers {
    static let shared = LegacyAnisetteServers()

    enum Outcome {
        case data(ALTAnisetteData)
        case notLegacy
        case failed(Error)
    }

    private var isLegacy: [URL: Bool] = [:]
    private var cache: [URL: (data: ALTAnisetteData, time: Date)] = [:]

    func fetch(_ server: URL) async -> Outcome {
        if let entry = cache[server], Date().timeIntervalSince(entry.time) < SideSign.Constants.Anisette.remoteCacheDuration {
            return .data(entry.data)
        }
        if isLegacy[server] == false { return .notLegacy }

        do {
            if isLegacy[server] == nil {
                let legacy = try await Self.probe(server)
                isLegacy[server] = legacy
                guard legacy else { return .notLegacy }
            }
            let data = try await Self.download(server)
            cache[server] = (data, Date())
            return .data(data)
        } catch {
            return .failed(error)
        }
    }

    /// A server that answers /v3/client_info speaks v3. A server that answers
    /// with an HTTP error there but serves full headers at its root is legacy.
    private static func probe(_ server: URL) async throws -> Bool {
        var request = URLRequest(url: server.appendingPathComponent("v3").appendingPathComponent("client_info"))
        request.timeoutInterval = SideSign.Constants.Anisette.remoteRequestTimeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, !http.isSuccess else { return false }
        return (try? await download(server)) != nil
    }

    private static func download(_ server: URL) async throws -> ALTAnisetteData {
        var request = URLRequest(url: server)
        request.timeoutInterval = SideSign.Constants.Anisette.remoteRequestTimeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.isSuccess else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw SideSign.AnisetteError.badServerResponse(statusCode: status, payload: String(data: data, encoding: .utf8) ?? "")
        }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SideSign.AnisetteError.invalidAnisetteData
        }
        // v1 servers disagree on header capitalisation (X-MMe-Client-Info).
        var byLowercased: [String: String] = [:]
        for (key, value) in object {
            if let string = value as? String { byLowercased[key.lowercased()] = string }
            else if let number = value as? NSNumber { byLowercased[key.lowercased()] = number.stringValue }
        }
        let keys = [
            SideSign.Constants.Anisette.Headers.machineID, SideSign.Constants.Anisette.Headers.oneTimePassword,
            SideSign.Constants.Anisette.Headers.localUserID, SideSign.Constants.Anisette.Headers.routingInfo,
            SideSign.Constants.Anisette.Headers.deviceID, SideSign.Constants.Anisette.Headers.serialNumber,
            SideSign.Constants.Anisette.Headers.clientInfo, SideSign.Constants.Anisette.Headers.userAgent,
            SideSign.Constants.Anisette.Headers.clientTime, SideSign.Constants.Anisette.Headers.locale,
            SideSign.Constants.Anisette.Headers.timeZone,
        ]
        var normalized: [String: String] = [:]
        for key in keys { normalized[key] = byLowercased[key.lowercased()] }
        return try SideSign.AnisetteDataManager.parseAnisetteData(from: normalized)
    }
}
