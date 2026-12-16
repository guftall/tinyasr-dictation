import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket

public typealias Request = (String, String, String, Data, Response) -> Void
public typealias Receive = (Data, @escaping (Data) -> Void) -> Void
public typealias OpenSession = (String, @escaping (Data) -> Void) -> Receive

public struct ServerActivity {
  public enum Kind {
    case request
    case realtimeConnected
    case realtimeDisconnected
    case error
  }

  public let kind: Kind
  public let method: String?
  public let route: String
  public let status: Int?

  public init(kind: Kind, method: String? = nil, route: String, status: Int? = nil) {
    self.kind = kind
    self.method = method
    self.route = route
    self.status = status
  }
}

public typealias Activity = (ServerActivity) -> Void

private func normalizedRoute(_ uri: String) -> String {
  let path = String(uri.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0])
  switch path {
  case "/health", "/v1/models", "/v1/audio/transcriptions", "/v1/realtime", "/v1/chat/completions", "/v1/chat/models":
    return path
  case let path where path.hasPrefix("/v1/models/"):
    return "/v1/models/:id"
  default:
    return "/unknown"
  }
}

private func normalizedMethod(_ method: String) -> String {
  switch method {
  case "GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS": return method
  default: return "OTHER"
  }
}

public final class Response {
  private let channel: Channel
  private let reportStatus: (Int) -> Void
  private let statusLock = NSLock()
  private var reportedStatus: Int?
  fileprivate init(_ channel: Channel, _ reportStatus: @escaping (Int) -> Void) {
    self.channel = channel
    self.reportStatus = reportStatus
  }
  public var connected: Bool { channel.isActive }
  public func start(_ code: Int, _ type: String) {
    statusLock.lock()
    let shouldReport = reportedStatus == nil
    if shouldReport { reportedStatus = code }
    statusLock.unlock()
    if shouldReport { reportStatus(code) }
    let head = HTTPResponseHead(
      version: .http1_1, status: .init(statusCode: code),
      headers: [
        "Content-Type": type, "Connection": "close", "Cache-Control": "no-store",
        "Transfer-Encoding": "chunked",
      ])
    channel.writeAndFlush(HTTPServerResponsePart.head(head), promise: nil)
  }
  public func write(_ data: Data) {
    channel.writeAndFlush(
      HTTPServerResponsePart.body(.byteBuffer(ByteBuffer(bytes: data))), promise: nil)
  }
  public func end() {
    channel.writeAndFlush(HTTPServerResponsePart.end(nil)).whenComplete { [channel] _ in
      channel.close(promise: nil)
    }
  }
  public func send(_ code: Int, _ data: Data, type: String = "application/json") {
    start(code, type)
    write(data)
    end()
  }
}

private final class HTTPHandler: ChannelInboundHandler, RemovableChannelHandler {
  typealias InboundIn = HTTPServerRequestPart
  let allowed: (HTTPRequestHead) -> Bool
  let handle: Request
  let activity: Activity
  var head: HTTPRequestHead?
  var body = Data()
  var done = false
  init(
    _ allowed: @escaping (HTTPRequestHead) -> Bool, _ handle: @escaping Request,
    _ activity: @escaping Activity
  ) {
    self.allowed = allowed
    self.handle = handle
    self.activity = activity
  }
  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    guard !done else { return }
    let response = Response(context.channel) { [weak self] status in
      guard let self, let head = self.head else { return }
      self.activity(
        ServerActivity(
          kind: .request, method: normalizedMethod(head.method.rawValue),
          route: normalizedRoute(head.uri), status: status))
    }
    func reject(_ code: Int, _ message: String) {
      done = true
      response.send(
        code,
        Data("{\"error\":{\"message\":\"\(message)\",\"type\":\"invalid_request_error\"}}".utf8))
    }
    switch unwrapInboundIn(data) {
    case .head(let request):
      head = request
      guard allowed(request) else {
        reject(401, "Unauthorized")
        return
      }
    case .body(let buffer):
      guard body.count + buffer.readableBytes <= 26 * 1024 * 1024 else {
        reject(413, "Request too large")
        return
      }
      body.append(contentsOf: buffer.readableBytesView)
    case .end:
      guard let head else {
        context.close(promise: nil)
        return
      }
      done = true
      let bytes = body
      body = Data()
      DispatchQueue.global(qos: .utility).async { [handle] in
        handle(
          head.method.rawValue, head.uri, head.headers.first(name: "content-type") ?? "", bytes,
          response)
      }
    }
  }
  func errorCaught(context: ChannelHandlerContext, error: Error) {
    if let upgrade = error as? NIOWebSocketUpgradeError, upgrade == .unsupportedWebSocketTarget {
      return
    }
    activity(
      ServerActivity(
        kind: .error, method: head.map { normalizedMethod($0.method.rawValue) },
        route: normalizedRoute(head?.uri ?? ""),
        status: 400))
    context.close(promise: nil)
  }
}

private final class Socket: ChannelInboundHandler {
  typealias InboundIn = WebSocketFrame
  let queue = DispatchQueue(label: "tinyasr.api.socket", qos: .utility)
  let receive: Receive
  let send: (Data) -> Void
  let activity: Activity
  var fragments: Data?
  var pending = 0
  var count = 0
  init(_ channel: Channel, _ uri: String, _ open: OpenSession, _ activity: @escaping Activity) {
    self.activity = activity
    let output: (Data) -> Void = { [weak channel] data in
      guard let channel, channel.isActive else { return }
      channel.writeAndFlush(
        WebSocketFrame(fin: true, opcode: .text, data: ByteBuffer(bytes: data)), promise: nil)
    }
    send = output
    receive = open(uri, output)
    activity(ServerActivity(kind: .realtimeConnected, route: "/v1/realtime"))
    channel.closeFuture.whenComplete { [activity] _ in
      activity(ServerActivity(kind: .realtimeDisconnected, route: "/v1/realtime"))
    }
  }
  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    let frame = unwrapInboundIn(data)
    let channel = context.channel
    guard frame.maskKey != nil else {
      activity(ServerActivity(kind: .error, route: "/v1/realtime", status: 400))
      channel.close(promise: nil)
      return
    }
    let bytes = frame.unmaskedData
    switch frame.opcode {
    case .ping:
      channel.writeAndFlush(WebSocketFrame(fin: true, opcode: .pong, data: bytes), promise: nil)
      return
    case .pong: return
    case .connectionClose:
      channel.writeAndFlush(WebSocketFrame(fin: true, opcode: .connectionClose, data: bytes))
        .whenComplete { _ in channel.close(promise: nil) }
      return
    case .text where fragments == nil: fragments = Data()
    case .continuation where fragments != nil: break
    default:
      activity(ServerActivity(kind: .error, route: "/v1/realtime", status: 400))
      channel.close(promise: nil)
      return
    }
    fragments?.append(contentsOf: bytes.readableBytesView)
    guard let message = fragments, message.count <= 4 * 1024 * 1024,
      pending + message.count <= 12 * 1024 * 1024, count < 2048
    else {
      activity(ServerActivity(kind: .error, route: "/v1/realtime", status: 413))
      channel.close(promise: nil)
      return
    }
    guard frame.fin else { return }
    fragments = nil
    pending += message.count
    count += 1
    queue.async { [weak self] in
      guard let self, channel.isActive else { return }
      self.receive(message, self.send)
      channel.eventLoop.execute {
        self.pending -= message.count
        self.count -= 1
      }
    }
  }
  func errorCaught(context: ChannelHandlerContext, error: Error) {
    activity(ServerActivity(kind: .error, route: "/v1/realtime", status: 400))
    context.close(promise: nil)
  }
}

private final class Limit: ChannelInboundHandler {
  typealias InboundIn = ByteBuffer
  func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
    if event is IdleStateHandler.IdleStateEvent {
      context.close(promise: nil)
    } else {
      context.fireUserInboundEventTriggered(event)
    }
  }
}

public final class LocalServer {
  private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
  private var listener: Channel?
  private var clients = [ObjectIdentifier: Channel]()
  private var stopped = false
  public init() {}
  public func start(
    port: Int, key: String, chatEnabled: Bool = false, handle: @escaping Request, open: @escaping OpenSession,
    activity: @escaping Activity = { _ in }
  ) throws
  {
    let allowed: (HTTPRequestHead) -> Bool = { head in
      let h = head.headers
      let path = head.uri.components(separatedBy: "?")[0]
      let chat = path == "/v1/chat/completions" || path == "/v1/chat/models"
      return h["authorization"] == ["Bearer " + key] && (!chat || chatEnabled) && h["origin"].isEmpty
        && (h["host"] == ["127.0.0.1:\(port)"] || h["host"] == ["localhost:\(port)"])
    }
    listener = try ServerBootstrap(group: group)
      .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
      .childChannelInitializer { [weak self] channel in
        guard let self, !self.stopped, self.clients.count < 8 else { return channel.close() }
        let id = ObjectIdentifier(channel)
        self.clients[id] = channel
        channel.closeFuture.whenComplete { [weak self] _ in self?.clients[id] = nil }
        let http = HTTPHandler(allowed, handle, activity)
        let upgrade = NIOWebSocketServerUpgrader(
          maxFrameSize: 4 * 1024 * 1024,
          shouldUpgrade: { c, h in
            let path = h.uri.components(separatedBy: "?")[0]
            let accepted = allowed(h) && h.method == .GET && path == "/v1/realtime"
            return c.eventLoop.makeSucceededFuture(accepted ? HTTPHeaders() : nil)
          },
          upgradePipelineHandler: { c, h in
            c.pipeline.addHandler(Socket(c, h.uri, open, activity))
          })
        let config: NIOHTTPServerUpgradeConfiguration = (
          [upgrade], { ctx in ctx.pipeline.syncOperations.removeHandler(http, promise: nil) }
        )
        do {
          try channel.pipeline.syncOperations.addHandler(
            IdleStateHandler(allTimeout: .seconds(120)))
          try channel.pipeline.syncOperations.addHandler(Limit())
          try channel.pipeline.syncOperations.configureHTTPServerPipeline(
            withPipeliningAssistance: false, withServerUpgrade: config)
          try channel.pipeline.syncOperations.addHandler(http)
          return channel.eventLoop.makeSucceededFuture(())
        } catch { return channel.eventLoop.makeFailedFuture(error) }
      }.bind(host: "127.0.0.1", port: port).wait()
  }
  public func stop() {
    try? listener?.close().wait()
    try? group.next().submit { [self] in
      stopped = true
      for channel in Array(clients.values) { channel.close(promise: nil) }
    }.wait()
    group.shutdownGracefully { _ in }
  }
}
