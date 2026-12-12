extension DaemonRequest {
    /// Throws `missingCapabilities` when `identity` does not advertise
    /// ``requiredCapability``; the request must then not be sent.
    static func requireServed(by identity: DaemonIdentity?) throws {
        guard let capability = requiredCapability, identity?.supports(capability) != true else { return }
        throw DaemonError.missingCapabilities([capability])
    }
}
