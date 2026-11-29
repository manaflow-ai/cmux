import Foundation

/// A test file's `#filePath` in the checkout the run reads. On a Mac the build's own path; on a Linux pool phone,
/// which has no checkout, the same file under `CMUX_REPO_ROOT` (the repo fixtures scripts/ci/ios-sim-linux-test.sh
/// unpacks from ios-sim-repo-fixtures.tar.gz; scripts/ci/ios-sim-repo-fixtures.txt lists what they hold).
/// One copy per test target; tests/test_ios_sim_repo_fixtures.py keeps them the same.
enum CheckoutPath {
    static func of(_ filePath: String) -> String {
        guard let root = ProcessInfo.processInfo.environment["CMUX_REPO_ROOT"], !root.isEmpty,
              let range = filePath.range(of: "/cmux-next-ios/CmuxMobileKit/Tests/") else { return filePath }
        return root + filePath[range.lowerBound...]
    }
}
