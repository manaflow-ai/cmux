import CmuxNextCompat
public import Foundation

extension CEFEngine {
    /// The Chromium version About cmux names, read without loading or starting Chromium:
    /// - the framework this process already loaded (`cef_version_info`, `159.0.8154.59`), once a Chromium tab started it;
    /// - else the runtime pack pin the bundle ships (`cef-runtime.json`'s `chromium`, ChromiumRuntimePin);
    /// - else the embedded framework's `CFBundleShortVersionString`, which names only the major
    ///   (`159.0.0.0`, shown as `159`);
    /// - nil when the build has no Chromium.
    public static func aboutChromiumVersion(bundle: Bundle = .main) async -> String? {
        let runtime = CEFRuntime.shared
        let binary = runtime.layout?.frameworkBinary.path
        let resources = bundle.resourceURL, frameworks = bundle.privateFrameworksURL
        // task-owner: one About open; `dlopen` holds dyld's lock and the files are read, so it runs off the main thread.
        return await Task.detached(priority: .utility) {
            if let loaded = CEFFailureReports.readVersions(frameworkBinary: binary, forkAPI: nil).chromium { return loaded }
            if let pin = resources.flatMap({ try? Data(contentsOf: $0.appending(path: "cef-runtime.json")) }),
               let chromium = (try? JSONSerialization.jsonObject(with: pin) as? [String: Any])?["chromium"] as? String {
                return chromium
            }
            guard let framework = frameworks.flatMap({ Bundle(url: $0.appending(path: CEFRuntimeLayout.frameworkName)) }),
                  let short = framework.infoDictionary?["CFBundleShortVersionString"] as? String else { return nil }
            return majorOnly(short)
        }.value
    }

    /// `159.0.0.0` names only the major (`159`); a full version (`159.0.8154.59`) stays whole.
    nonisolated static func majorOnly(_ version: String) -> String? {
        let parts = version.split(separator: ".")
        guard let major = parts.first, major.allSatisfy(\.isNumber) else { return nil }
        return parts.dropFirst().allSatisfy { $0 == "0" } ? String(major) : version
    }
}
