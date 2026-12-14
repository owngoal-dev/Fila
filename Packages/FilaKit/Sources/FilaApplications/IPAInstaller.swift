import Darwin
import FilaBackendKit
import FilaClient
import FilaFormats
import FilaLog
import FilaProtocol
import Foundation
import ObjectiveC

@objc private protocol LSInstallWorkspace {
    func installApplication(_ url: URL, withOptions options: [String: Any]?, error: NSErrorPointer) -> Bool
}

@objc private protocol IXInstallCoordinator {
    func installApplication(
        _ url: URL, consumeSource: Bool, options: AnyObject?,
        completion: @escaping (AnyObject?, AnyObject?) -> Void,
    )
}

enum IPAInstaller {
    struct Manifest: Equatable {
        var bundleID: String
        var displayName: String
    }

    static func install(ipaAt ipa: URL, packageType: String?) async -> InstallOutcome {
        FilaLog.info("installing \(ipa.lastPathComponent)\(packageType.map { " as \($0)" } ?? "")")
        let outcome = await coordinateInstall(ipa, packageType: packageType)
        let (level, description): (FilaLog.Level, String) = switch outcome {
        case .installed: (.info, "installed")
        case let .failed(domain, code, message): (.error, "FAILED \(domain) \(code): \(message)")
        case let .unsupported(reason): (.warning, "unsupported: \(reason)")
        case .timedOut: (.error, "install outcome unknown: no completion in 60s")
        }
        FilaLog.log(level, "install \(ipa.lastPathComponent): \(description)")
        return outcome
    }

    private static func coordinateInstall(_ ipa: URL, packageType: String?) async -> InstallOutcome {
        let viaCoordinator = await installViaCoordination(ipa, packageType: packageType)
        guard case .unsupported = viaCoordinator else { return viaCoordinator }
        let viaWorkspace = await installViaWorkspace(ipa, packageType: packageType)
        if case .unsupported = viaWorkspace { return viaCoordinator }
        return viaWorkspace
    }

    static func manifest(ofIPAAt url: URL) async throws -> Manifest {
        try await Task.detached {
            let descriptor = open(url.path, O_RDONLY)
            guard descriptor >= 0 else { throw FilaFailure(code: .operationFailed, systemError: errno, path: url.path) }
            defer { close(descriptor) }
            let notAnApp = PackageFailure(message: String(
                localized: "“\(url.lastPathComponent)” is not an app package. Choose an .ipa that contains one app.",
                bundle: ApplicationBackend.bundle,
            ))
            // Read both central directory and streaming local headers so crafted zips cannot spoof installd.
            let listed = try manifest(in: ArchiveReader(descriptor: descriptor), refusal: notAnApp)
            let streamed = try manifest(in: ArchiveReader(descriptor: descriptor, streaming: true), refusal: notAnApp)
            guard listed == streamed else { throw notAnApp }
            return listed
        }.value
    }

    private static func manifest(in reader: ArchiveReader, refusal notAnApp: PackageFailure) throws -> Manifest {
        var found: Manifest?
        while let entry = try reader.next() {
            guard let parts = placedComponents(of: entry.declaredPath) else { throw notAnApp }
            guard parts.count == 3, parts[0].lowercased() == "payload", parts[1].lowercased().hasSuffix(".app"),
                  parts[2].lowercased() == "info.plist" else { continue }
            let data = try reader.data(maximumByteCount: 4 * 1024 * 1024)
            guard found == nil,
                  let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                  let bundleID = plist["CFBundleIdentifier"] as? String, !bundleID.isEmpty
            else { throw notAnApp }
            let name = (plist["CFBundleDisplayName"] as? String) ?? (plist["CFBundleName"] as? String)
            found = Manifest(
                bundleID: bundleID,
                displayName: name.flatMap { $0.isEmpty ? nil : $0 } ?? (parts[1] as NSString).deletingPathExtension,
            )
        }
        guard let found else { throw notAnApp }
        return found
    }

    static func placedComponents(of declared: String) -> [String]? {
        guard declared.utf8.first != UInt8(ascii: "/") else { return nil }
        var parts: [String] = []
        for component in ArchivePath.components(of: declared) {
            if component.utf8.elementsEqual(".".utf8) { continue }
            guard !component.utf8.elementsEqual("..".utf8) else { return nil }
            parts.append(component)
        }
        return parts
    }

    private static func installViaWorkspace(_ ipa: URL, packageType: String?) async -> InstallOutcome {
        guard let cls = NSClassFromString("LSApplicationWorkspace") as? NSObject.Type,
              let workspace = cls.perform(NSSelectorFromString("defaultWorkspace"))?.takeUnretainedValue()
        else { return .unsupported("LSApplicationWorkspace unavailable") }
        var options: [String: Any] = [:]
        if let packageType, !packageType.isEmpty { options["PackageType"] = packageType }
        let result: (ok: Bool, error: NSError?) = await Task.detached {
            var error: NSError?
            let ok = unsafeBitCast(workspace, to: LSInstallWorkspace.self)
                .installApplication(ipa, withOptions: options, error: &error)
            return (ok, error)
        }.value
        if result.ok { return .installed }
        guard let error = result.error else { return .failed(domain: "?", code: 0, message: "no error") }
        if error.domain == "NSOSStatusErrorDomain", error.code == -4 {
            return .unsupported("LSApplicationWorkspace install is stubbed on this OS (\(error.code))")
        }
        return .failed(domain: error.domain, code: error.code, message: describe(error))
    }

    private static func installViaCoordination(_ ipa: URL, packageType: String?) async -> InstallOutcome {
        _ = dlopen("/System/Library/PrivateFrameworks/InstallCoordination.framework/InstallCoordination", RTLD_NOW)
        _ = dlopen("/System/Library/PrivateFrameworks/MobileInstallation.framework/MobileInstallation", RTLD_NOW)
        guard let coordinatorClass = NSClassFromString("IXAppInstallCoordinator") else {
            return .unsupported("IXAppInstallCoordinator unavailable")
        }
        guard class_getClassMethod(coordinatorClass, NSSelectorFromString("installApplication:consumeSource:options:completion:")) != nil else {
            return .unsupported("IXAppInstallCoordinator has no installApplication:consumeSource:options:completion:")
        }
        var options: AnyObject?
        if let packageType, !packageType.isEmpty,
           let optionsClass = NSClassFromString("MIInstallOptions") as? NSObject.Type,
           let instance = optionsClass.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() as? NSObject
        {
            options = instance.perform(
                NSSelectorFromString("initWithLegacyOptionsDictionary:"),
                with: ["PackageType": packageType],
            )?.takeUnretainedValue()
        }
        let capturedOptions = options
        return await withCheckedContinuation { continuation in
            let lock = NSLock()
            var resumed = false
            let finish: (InstallOutcome) -> Void = { outcome in
                lock.lock()
                let first = !resumed
                resumed = true
                lock.unlock()
                if first { continuation.resume(returning: outcome) }
            }
            unsafeBitCast(coordinatorClass as AnyObject, to: IXInstallCoordinator.self)
                .installApplication(ipa, consumeSource: true, options: capturedOptions) { first, second in
                    let error = (first as? NSError) ?? (second as? NSError)
                    guard let error else { finish(.installed); return }
                    if isConnectionRefusal(error) {
                        finish(.unsupported("installcoordinationd refused the connection — needs com.apple.private.InstallCoordination.allowed"))
                    } else {
                        finish(.failed(domain: error.domain, code: error.code, message: describe(error)))
                    }
                }
            DispatchQueue.global().asyncAfter(deadline: .now() + 60) { finish(.timedOut) }
        }
    }

    private static func isConnectionRefusal(_ error: NSError) -> Bool {
        let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
        return (error.domain == NSCocoaErrorDomain && error.code == 4097)
            || (underlying?.domain == NSCocoaErrorDomain && underlying?.code == 4097)
            || describe(error).contains("installcoordinationd")
    }

    private static func describe(_ error: NSError) -> String {
        (error.userInfo[NSLocalizedRecoverySuggestionErrorKey] as? String)
            ?? (error.userInfo[NSUnderlyingErrorKey] as? NSError)?.localizedDescription
            ?? error.localizedDescription
    }
}

struct PackageFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
