import Foundation

/// The Live module's own string catalog. Its sentences (pairing failures, Mac folders, notification
/// replies, terminal approvals, Chief's status) read English on every phone while the module had none.
enum LiveText {
    static var catalogBundle: Bundle { .module }
}
