import Foundation
import NIOCore
import NIOHPACK
import NIOHTTP2
import NIOPosix
import SwiftProtobuf

/// A failed emulator gRPC call.
public struct EmulatorGRPCError: Error, CustomStringConvertible, Sendable, Equatable {
    /// gRPC status code (https://grpc.github.io/grpc/core/md_doc_statuscodes.html), or -1 for transport errors.
    public var code: Int
    public var message: String

    public init(code: Int, message: String) {
        self.code = code
        self.message = message
    }

    public var description: String { "gRPC error \(code): \(message)" }

    static let unauthenticated = 16
    static let unavailable = 14
    static let deadlineExceeded = 4
}

/// A minimal plaintext (h2c) gRPC client for the Android Emulator's local control endpoint.
///
/// The emulator only listens on loopback, so this client deliberately supports just what
/// `EmulatorController` needs: unary and server-streaming calls with protobuf payloads and an
/// optional bearer token. It avoids a dependency on grpc-swift, whose current major version
/// requires a newer macOS than cmux supports.
public final class EmulatorGRPCChannel: Sendable {
    public static let defaultMaxMessageBytes = 64 * 1024 * 1024
    /// Unary calls are short, local requests; an emulator that has not answered by then is hung.
    public static let defaultUnaryTimeout: Duration = .seconds(10)

    private let channel: any Channel
    private let multiplexer: NIOHTTP2Handler.AsyncStreamMultiplexer<Void>
    private let authority: String
    private let token: String?
    private let maxMessageBytes: Int

    private init(
        channel: any Channel,
        multiplexer: NIOHTTP2Handler.AsyncStreamMultiplexer<Void>,
        authority: String,
        token: String?,
        maxMessageBytes: Int
    ) {
        self.channel = channel
        self.multiplexer = multiplexer
        self.authority = authority
        self.token = token
        self.maxMessageBytes = maxMessageBytes
    }

    /// Opens an HTTP/2 connection to the emulator's gRPC port.
    public static func connect(
        host: String = "127.0.0.1",
        port: Int,
        token: String? = nil,
        maxMessageBytes: Int = defaultMaxMessageBytes,
        connectTimeout: TimeAmount = .seconds(3)
    ) async throws -> EmulatorGRPCChannel {
        var configuration = NIOHTTP2Handler.Configuration()
        // Frames are megabytes each; a large window keeps the stream from stalling on
        // WINDOW_UPDATE round trips.
        let window = 16 * 1024 * 1024
        configuration.connection.initialSettings = [
            HTTP2Setting(parameter: .maxConcurrentStreams, value: 100),
            HTTP2Setting(parameter: .maxHeaderListSize, value: HPACKDecoder.defaultMaxHeaderListSize),
            HTTP2Setting(parameter: .initialWindowSize, value: window),
            HTTP2Setting(parameter: .maxFrameSize, value: 1 << 20),
        ]
        configuration.stream.targetWindowSize = window
        configuration.connection.targetWindowSize = window
        let http2Configuration = configuration

        let (channel, multiplexer) = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connectTimeout(connectTimeout)
            .channelOption(.socketOption(.tcp_nodelay), value: 1)
            .connect(host: host, port: port) { channel in
                channel.eventLoop.makeCompletedFuture {
                    let multiplexer = try channel.pipeline.syncOperations.configureAsyncHTTP2Pipeline(
                        mode: .client,
                        configuration: http2Configuration
                    ) { stream in
                        // The emulator never opens streams towards us.
                        stream.eventLoop.makeSucceededVoidFuture()
                    }
                    return (channel, multiplexer)
                }
            }
        return EmulatorGRPCChannel(
            channel: channel,
            multiplexer: multiplexer,
            authority: "\(host):\(port)",
            token: token,
            maxMessageBytes: maxMessageBytes
        )
    }

    public func close() {
        channel.close(promise: nil)
    }

    public var isActive: Bool { channel.isActive }

    /// Performs a unary call such as `getStatus`. Fails with `deadlineExceeded` if the
    /// emulator has not answered within `timeout`.
    public func unary<Request: SwiftProtobuf.Message, Response: SwiftProtobuf.Message>(
        _ method: String,
        _ request: Request,
        as _: Response.Type = Response.self,
        timeout: Duration = EmulatorGRPCChannel.defaultUnaryTimeout
    ) async throws -> Response {
        try await withThrowingTaskGroup(of: Response.self) { group in
            group.addTask {
                var response: Response?
                try await self.call(method, request) { payload in
                    guard response == nil else {
                        throw EmulatorGRPCError(code: 13, message: "\(method) returned more than one message")
                    }
                    response = try Response(serializedBytes: payload)
                }
                guard let response else {
                    throw EmulatorGRPCError(code: 13, message: "\(method) returned no message")
                }
                return response
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw EmulatorGRPCError(
                    code: EmulatorGRPCError.deadlineExceeded,
                    message: "\(method) did not answer within \(timeout)"
                )
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw EmulatorGRPCError(code: 13, message: "\(method) produced no result")
            }
            return first
        }
    }

    /// Performs a server-streaming call such as `streamScreenshot`, delivering each message in order.
    /// Returns when the server ends the stream or the calling task is cancelled.
    public func serverStreaming<Request: SwiftProtobuf.Message, Response: SwiftProtobuf.Message>(
        _ method: String,
        _ request: Request,
        as _: Response.Type = Response.self,
        onMessage: (Response) async throws -> Void
    ) async throws {
        try await call(method, request) { payload in
            try await onMessage(try Response(serializedBytes: payload))
        }
    }

    private func call<Request: SwiftProtobuf.Message>(
        _ method: String,
        _ request: Request,
        onPayload: ([UInt8]) async throws -> Void
    ) async throws {
        let stream = try await multiplexer.openStream { streamChannel in
            streamChannel.eventLoop.makeCompletedFuture {
                try NIOAsyncChannel<HTTP2Frame.FramePayload, HTTP2Frame.FramePayload>(
                    wrappingChannelSynchronously: streamChannel
                )
            }
        }

        let requestHeaders = makeRequestHeaders(method: method)
        let body: [UInt8] = try request.serializedBytes()
        let maxMessageBytes = self.maxMessageBytes

        try await stream.executeThenClose { inbound, outbound in
            try await outbound.write(.headers(.init(headers: requestHeaders)))
            var framed = ByteBuffer()
            GRPCMessageFraming.writeMessage(body, into: &framed)
            try await outbound.write(.data(.init(data: .byteBuffer(framed), endStream: true)))

            var deframer = GRPCMessageFraming.Deframer(maxMessageBytes: maxMessageBytes)
            var trailers = GRPCTrailers()
            frames: for try await frame in inbound {
                try Task.checkCancellation()
                switch frame {
                case .headers(let headers):
                    try trailers.absorb(headers.headers, endStream: headers.endStream)
                    if headers.endStream { break frames }
                case .data(let data):
                    if case .byteBuffer(let buffer) = data.data {
                        deframer.append(buffer)
                        while let message = try deframer.nextMessage() {
                            try await onPayload(message)
                        }
                    }
                    if data.endStream { break frames }
                case .rstStream(let code):
                    throw EmulatorGRPCError(code: EmulatorGRPCError.unavailable, message: "stream reset (\(code))")
                default:
                    continue
                }
            }
            // A stream that ends mid-message is a failure even with OK trailers.
            guard !deframer.hasPendingBytes else {
                throw EmulatorGRPCError(code: 13, message: "\(method) ended inside a message")
            }
            try trailers.check(method: method)
        }
    }

    private func makeRequestHeaders(method: String) -> HPACKHeaders {
        var headers = HPACKHeaders()
        headers.add(name: ":method", value: "POST")
        headers.add(name: ":scheme", value: "http")
        headers.add(name: ":path", value: "/android.emulation.control.EmulatorController/\(method)")
        headers.add(name: ":authority", value: authority)
        headers.add(name: "content-type", value: "application/grpc")
        headers.add(name: "te", value: "trailers")
        if let token, !token.isEmpty {
            headers.add(name: "authorization", value: "Bearer \(token)")
        }
        return headers
    }
}

/// Accumulates gRPC response status from response headers and trailers.
struct GRPCTrailers {
    private(set) var httpStatus: String?
    private(set) var grpcStatus: Int?
    private(set) var grpcMessage: String?

    /// Status counts only in the headers that end the stream (trailers, or a trailers-only
    /// response): a `grpc-status` in the initial headers must not vouch for a body that ends
    /// without trailers.
    mutating func absorb(_ headers: HPACKHeaders, endStream: Bool) throws {
        if let status = headers.first(name: ":status") {
            httpStatus = status
            if status != "200" {
                throw EmulatorGRPCError(code: EmulatorGRPCError.unavailable, message: "HTTP status \(status)")
            }
        }
        guard endStream else { return }
        if let status = headers.first(name: "grpc-status") {
            grpcStatus = Int(status)
        }
        if let message = headers.first(name: "grpc-message") {
            grpcMessage = message.removingPercentEncoding ?? message
        }
    }

    func check(method: String) throws {
        guard let grpcStatus else {
            throw EmulatorGRPCError(code: EmulatorGRPCError.unavailable, message: "\(method) ended without grpc-status")
        }
        guard grpcStatus == 0 else {
            throw EmulatorGRPCError(code: grpcStatus, message: grpcMessage ?? "\(method) failed")
        }
    }
}

/// gRPC length-prefixed message framing: 1-byte compression flag, 4-byte big-endian length, payload.
enum GRPCMessageFraming {
    static func writeMessage(_ payload: [UInt8], into buffer: inout ByteBuffer) {
        buffer.writeInteger(UInt8(0))
        buffer.writeInteger(UInt32(payload.count))
        buffer.writeBytes(payload)
    }

    struct Deframer {
        let maxMessageBytes: Int
        private var pending = ByteBuffer()

        init(maxMessageBytes: Int) {
            self.maxMessageBytes = maxMessageBytes
        }

        var hasPendingBytes: Bool { pending.readableBytes > 0 }

        mutating func append(_ buffer: ByteBuffer) {
            var buffer = buffer
            pending.writeBuffer(&buffer)
        }

        /// Returns the next complete message, or nil when more bytes are needed.
        mutating func nextMessage() throws -> [UInt8]? {
            guard pending.readableBytes >= 5,
                  let compressed = pending.getInteger(at: pending.readerIndex, as: UInt8.self),
                  let length = pending.getInteger(at: pending.readerIndex + 1, as: UInt32.self)
            else { return nil }
            if compressed != 0 {
                throw EmulatorGRPCError(code: 12, message: "compressed gRPC messages are not supported")
            }
            guard Int(length) <= maxMessageBytes else {
                throw EmulatorGRPCError(code: 8, message: "message of \(length) bytes exceeds \(maxMessageBytes)")
            }
            guard pending.readableBytes >= 5 + Int(length) else { return nil }
            pending.moveReaderIndex(forwardBy: 5)
            let message = pending.readBytes(length: Int(length)) ?? []
            pending.discardReadBytes()
            return message
        }
    }
}
