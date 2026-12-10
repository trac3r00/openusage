import Darwin
import Foundation
import OpenUsageLimits

struct AppBundleLocator: Sendable {
    let bundleIdentifier: String
    let version: String?

    static func locate(
        executableURL: URL? = nil,
        explicitBundleID: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        needsVersion: Bool = true
    ) -> AppBundleLocator {
        let explicit = explicitBundleID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let envBundle = environment["OPENUSAGE_BUNDLE_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let overrideBundleID = (explicit?.isEmpty == false ? explicit : nil)
            ?? (envBundle?.isEmpty == false ? envBundle : nil)

        if let overrideBundleID, !needsVersion {
            return AppBundleLocator(bundleIdentifier: overrideBundleID, version: nil)
        }

        var detectedBundleID = "com.robinebers.openusage"
        var detectedVersion: String?

        if let resolvedPath = resolveExecutablePath(explicitURL: executableURL),
           let appPath = containingAppPath(forResolvedPath: resolvedPath),
           let info = readBundleInfo(atAppPath: appPath) {
            if let bundleID = info.bundleIdentifier {
                detectedBundleID = bundleID
            }
            detectedVersion = info.version
        }

        return AppBundleLocator(
            bundleIdentifier: overrideBundleID ?? detectedBundleID,
            version: detectedVersion
        )
    }

    private static func resolveExecutablePath(explicitURL: URL?) -> String? {
        if let explicitURL {
            return explicitURL.resolvingSymlinksInPath().standardizedFileURL.path
        }
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        guard size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(size))
        guard _NSGetExecutablePath(&buffer, &size) == 0 else { return nil }
        let rawPath = buffer.withUnsafeBufferPointer { ptr -> String in
            guard let base = ptr.baseAddress else { return "" }
            return String(cString: base)
        }
        if let resolved = realpath(rawPath, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        return rawPath
    }

    private static func containingAppPath(forResolvedPath path: String) -> String? {
        var current = path
        while current.count > 1 {
            if current.hasSuffix(".app") {
                return current
            }
            guard let slash = current.lastIndex(of: "/") else { break }
            if slash == current.startIndex { break }
            current = String(current[..<slash])
        }
        return nil
    }

    private static func readBundleInfo(atAppPath appPath: String) -> (bundleIdentifier: String?, version: String?)? {
        let plistPath = appPath + "/Contents/Info.plist"
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: plistPath)),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            return nil
        }
        return (
            bundleIdentifier: plist["CFBundleIdentifier"] as? String,
            version: plist["CFBundleShortVersionString"] as? String
        )
    }
}
