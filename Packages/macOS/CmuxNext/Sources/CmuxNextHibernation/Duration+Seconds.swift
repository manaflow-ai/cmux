extension Duration {
    /// The duration in seconds, fractions included (the planners' clocks).
    package var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
