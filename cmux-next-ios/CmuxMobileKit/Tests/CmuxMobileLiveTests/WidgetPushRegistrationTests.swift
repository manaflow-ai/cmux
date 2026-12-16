import Foundation
import Testing
@testable import CmuxMobileLive

/// Widget push registration (PROTOCOL.md "Widget push", `PUT /v1/devices/:id/widget-push`).
@Suite(.timeLimit(.minutes(1)))
@MainActor
struct WidgetPushRegistrationTests {
    @MainActor
    final class Server {
        var puts: [WidgetPushRegistration.Registration] = []
        var deletes: [String] = []
        var failure: (any Error)?
        var endpoints: [String] = []
        var cleared = false
    }

    private func make(_ server: Server, credentials: WidgetPushRegistration.Credentials? = .init(token: Data([0xab, 0x01]), readKeyHash: "hash"))
        -> WidgetPushRegistration {
        let registration = WidgetPushRegistration(topic: "dev.cmux.mobile.tag", environment: "development",
                                                  register: { _, r in
                                                      server.puts.append(r)
                                                      if let failure = server.failure { throw failure }
                                                  },
                                                  delete: { _, id in server.deletes.append(id) })
        registration.credentials = { credentials }
        registration.registered = { base, device, _ in server.endpoints.append("\(base.absoluteString) \(device)") }
        registration.signedOut = { server.cleared = true }
        return registration
    }

    private let api = LiveAPI(baseURL: URL(string: "https://api.example.test")!, accessToken: { _ in "token" })

    @Test func registersOnceAndAgainOnlyWhenSomethingChanged() async {
        let server = Server()
        let registration = make(server)
        registration.attach(api: api, deviceID: "phone-1")
        await registration.task?.value
        #expect(server.puts.map(\.token) == ["ab01"])
        #expect(server.puts.first?.topic == "dev.cmux.mobile.tag")
        #expect(server.puts.first?.environment == "development")
        #expect(server.puts.first?.readKeyHash == "hash")
        #expect(server.endpoints == ["https://api.example.test phone-1"])
        registration.refresh()
        await registration.task?.value
        #expect(server.puts.count == 1)
    }

    @Test func noTokenRegistersNothing() async {
        let server = Server()
        let registration = make(server, credentials: nil)
        registration.attach(api: api, deviceID: "phone-1")
        await registration.task?.value
        #expect(server.puts.isEmpty)
        await registration.unregister()
        #expect(server.deletes.isEmpty)
    }

    @Test func aServiceWithWidgetPushOffIsAQuietNoOp() async {
        let server = Server()
        server.failure = LiveAPI.Failure(status: 404, code: "widget_push.off", message: "off")
        let registration = make(server)
        registration.attach(api: api, deviceID: "phone-1")
        await registration.task?.value
        registration.refresh()
        await registration.task?.value
        #expect(server.puts.count == 1)
        #expect(server.endpoints.isEmpty)
    }

    @Test func anotherFailureRegistersAgainAtTheNextRefresh() async {
        let server = Server()
        server.failure = LiveAPI.Failure(status: 500, code: "http_500", message: "")
        let registration = make(server)
        registration.attach(api: api, deviceID: "phone-1")
        await registration.task?.value
        server.failure = nil
        registration.refresh()
        await registration.task?.value
        #expect(server.puts.count == 2)
    }

    @Test func signOutDeletesAndClearsTheExtensionsEndpoint() async {
        let server = Server()
        let registration = make(server)
        registration.attach(api: api, deviceID: "phone-1")
        await registration.task?.value
        await registration.unregister()
        #expect(server.deletes == ["phone-1"])
        #expect(server.cleared)
        registration.refresh()
        #expect(registration.task == nil)
    }

    @Test func theEnvironmentComesFromTheExtensionsProfile() {
        #expect(WidgetPushRegistration.environment(profile: "<key>aps-environment</key>\n<string>production</string>") == "production")
        #expect(WidgetPushRegistration.environment(profile: "<key>aps-environment</key>\n<string>development</string>") == "development")
        #expect(WidgetPushRegistration.environment(profile: "<plist></plist>") == "development")
    }
}
