import CmuxAgentCursor
import CmuxNextAgentCursor
import CoreGraphics
import Testing

/// A Chief's screen sends only points. Before, each point placed the cursor (it jumped); now the
/// first point places it and each later one glides there, as Computer Use's cursor moves.
@MainActor
struct AgentCursorPointerTrackTests {
    final class Recorder: AgentCursorLayerHosting {
        var commands: [String] = []
        func apply(_ command: AgentCursorCommand) {
            switch command {
            case let .place(_, point): commands.append("place \(Int(point.x)),\(Int(point.y))")
            case let .glide(_, plan):
                let end = plan.samples.last.map { "\(Int($0.x.rounded())),\(Int($0.y.rounded()))" } ?? "none"
                commands.append("glide \(end)")
            case .confine: commands.append("confine")
            case .remove: commands.append("remove")
            default: commands.append("other")
            }
        }
    }

    @Test func theFirstPointPlacesAndLaterPointsGlide() {
        let host = Recorder()
        let track = AgentCursorPointerTrack(host: host, session: "chief-computer")
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        track.show(CGPoint(x: 10, y: 20), in: bounds)
        track.show(CGPoint(x: 300, y: 200), in: bounds)
        track.show(CGPoint(x: 300, y: 200), in: bounds)
        track.show(nil, in: bounds)
        track.show(CGPoint(x: 50, y: 60), in: bounds)
        #expect(host.commands == ["confine", "place 10,20", "confine", "glide 300,200", "confine", "place 300,200",
                                  "remove", "confine", "place 50,60"])
    }
}
