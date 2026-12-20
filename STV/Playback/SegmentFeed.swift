import Foundation

/// One upstream segment download that any number of readers can follow while it is still running.
/// The player gets its first bytes as soon as the CDN sends them, not after the whole segment has arrived, and a
/// prefetch that is already under way is joined instead of started twice.
final class SegmentFeed: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// An upstream answer outside 2xx.
    struct Status: LocalizedError {
        let code: Int
        var errorDescription: String? { "upstream \(code)" }
    }

    /// Largest segment that is held in memory as a whole.
    static let limit = 96 << 20
    /// Bytes a pass-through download may be ahead of its reader.
    private static let window = 8 << 20

    private let limit: Int
    /// False: a pass-through for one reader, bytes it has taken are dropped.
    private let keep: Bool
    private let lan: Bool?
    private let lock = NSLock()
    private var buffer = Data()
    /// Bytes dropped in front of `buffer`.
    private var base = 0
    private var held = false
    private var response: HTTPURLResponse?
    private var finished = false
    private var failure: Error?
    private var waiters: [(id: UUID, cont: CheckedContinuation<Void, Never>)] = []
    private var readers = 0
    private var task: URLSessionDataTask?
    /// Diagnostics / watchdog bookkeeping (1.0.40): when the request started, when the head and the
    /// last body byte arrived, and how much of the announced length is in.
    private let createdAt = Date()
    private var headAt: Date?
    private var lastByteAt: Date?
    private var firstByteAt: Date?
    private var received = 0
    private var expected: Int64 = -1
    private var mimeType: String?
    private var contentEncoding: String?
    /// Cancelled because nobody was reading (seek moved away): late joiners must open a fresh feed.
    private var abandoned = false
    /// Force-cancelled by a seek: relays must drop the client connection instead of resuming/retrying.
    private var seekCancelled = false

    init(session: URLSession, request: URLRequest, limit: Int = SegmentFeed.limit, keep: Bool = true, lan: Bool? = nil,
         priority: Float = URLSessionTask.defaultPriority) {
        self.limit = limit
        self.keep = keep
        self.lan = lan
        super.init()
        let t = session.dataTask(with: request)
        t.delegate = self
        // Player/urgent feeds run at 1.0, bulk prefetch at 0.1, so a seek target wins the CDN queue.
        t.priority = priority
        task = t
        t.resume()
    }

    /// A pump-started download the player is now waiting on: promote it in place.
    func boostPriority() { task?.priority = 1.0 }

    /// Graded scheduling priority (1.0.52b): urgent 1.0 > chain/scrub 0.75
    /// > near pump 0.6/0.5 > far lead 0.4. Bulk at 0.1 lost to every relay.
    func setPriority(_ value: Float) { task?.priority = value }

    var hasReaders: Bool { snapshot { readers > 0 } }
    var isAbandoned: Bool { snapshot { abandoned } }
    var wasSeekCancelled: Bool { snapshot { seekCancelled } }
    var mime: String? { snapshot { mimeType } }
    /// Seconds from request start to response head (nil until the head is in).
    var headWait: TimeInterval? { snapshot { headAt.map { $0.timeIntervalSince(createdAt) } } }
    /// Seconds since the last body byte (nil until the first byte).
    var lastByteAge: TimeInterval? { snapshot { lastByteAt.map { Date().timeIntervalSince($0) } } }
    var progress: (received: Int, expected: Int64) { snapshot { (received, expected) } }
    var isFinished: Bool { snapshot { finished } }
    /// Upstream HTTP status when the head failed with one (401/403/404 = dead token).
    var failureCode: Int? { snapshot { (failure as? Status)?.code } }
    /// Seconds since the first body byte (nil until it lands): trickle-rate denominator.
    var firstByteAge: TimeInterval? { snapshot { firstByteAt.map { Date().timeIntervalSince($0) } } }
    /// Seconds since this feed was created: the relay head deadline is
    /// counted from feed creation, not from when the relay started waiting
    /// (a commit-immediately feed may already be seconds old, 1.0.45).
    var age: TimeInterval { Date().timeIntervalSince(createdAt) }

    /// One bounded GET of something a source points at (playlist, key, subtitle, 弹幕).
    static func fetch(_ request: URLRequest, session: URLSession = .shared, limit: Int, lan: Bool? = nil) async throws -> (data: Data, response: HTTPURLResponse) {
        if let u = request.url?.absoluteString { try await LanPolicy.check(u, lan: lan) }
        let feed = SegmentFeed(session: session, request: request, limit: limit, lan: lan)
        return try await withTaskCancellationHandler {
            let head = try await feed.head()
            return (try await feed.data(), head)
        } onCancel: { feed.cancel() }
    }

    func beginRead() { lock.lock(); readers += 1; lock.unlock() }
    func endRead() { lock.lock(); readers -= 1; lock.unlock() }
    var hasFailed: Bool { snapshot { failure != nil } }

    /// Seek moved away: stop unless the player is reading this very segment. The decision and the
    /// `abandoned` mark are one locked step, so a joiner racing the cancel sees the mark and reopens
    /// instead of attaching to a dying download.
    @discardableResult
    func cancelIfUnread() -> Bool {
        lock.lock()
        let idle = readers == 0 && !finished
        if idle { abandoned = true }
        let t = task
        lock.unlock()
        if idle { t?.cancel() }
        return idle
    }

    func cancel() {
        lock.lock(); abandoned = true; let t = task; lock.unlock()
        t?.cancel()
    }

    /// Seek target moved elsewhere: stop even though a relay is reading; the relay checks
    /// `wasSeekCancelled` and closes the client socket rather than resuming the old segment.
    func forceCancelForSeek() {
        lock.lock(); seekCancelled = true; abandoned = true; let t = task; lock.unlock()
        t?.cancel()
    }

    /// Response head, as soon as it is in. Throws for transport errors and non-2xx answers.
    func head() async throws -> HTTPURLResponse {
        while true {
            try Task.checkCancellation()
            let (r, f, done) = snapshot { (response, failure, finished) }
            if let f { throw f }
            if let r { return r }
            if done { throw URLError(.badServerResponse) }
            try await changed(since: 0, needsHead: true)
        }
    }

    /// Bytes from `offset` that have arrived so far; waits for more. Empty = the download is complete.
    func bytes(from offset: Int) async throws -> Data {
        while true {
            try Task.checkCancellation()
            let (chunk, f, done) = snapshot { () -> (Data, Error?, Bool) in
                if !keep { drop(to: offset) }
                let at = offset - base
                return (at >= 0 && buffer.count > at ? buffer.subdata(in: at..<buffer.count) : Data(), failure, finished)
            }
            if !chunk.isEmpty { return chunk }
            if let f { throw f }
            if done { return Data() }
            try await changed(since: offset, needsHead: false)
        }
    }

    /// The complete segment.
    func data() async throws -> Data {
        while true {
            try Task.checkCancellation()
            let (all, f, done) = snapshot { (buffer, failure, finished) }
            if let f { throw f }
            if done { return all }
            try await changed(since: all.count, needsHead: false)
        }
    }

    /// `lock` is held.
    private func drop(to offset: Int) {
        let n = min(buffer.count, offset - base)
        if n > 0 {
            buffer = n == buffer.count ? Data() : Data(buffer.dropFirst(n))
            base += n
        }
        if held, buffer.count < Self.window / 2 {
            held = false
            task?.resume()
        }
    }

    private func snapshot<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    private func changed(since offset: Int, needsHead: Bool) async throws {
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                lock.lock()
                let ready = Task.isCancelled || finished || failure != nil || (needsHead ? response != nil : base + buffer.count > offset)
                if !ready { waiters.append((id, c)) }
                lock.unlock()
                if ready { c.resume() }
            }
            try Task.checkCancellation()
        } onCancel: {
            lock.lock()
            var removed: CheckedContinuation<Void, Never>?
            if let idx = waiters.firstIndex(where: { $0.id == id }) {
                removed = waiters.remove(at: idx).cont
            }
            lock.unlock()
            removed?.resume()
        }
    }

    private func notify(_ change: () -> Void) {
        lock.lock()
        change()
        let w = waiters
        waiters = []
        lock.unlock()
        w.forEach { $0.cont.resume() }
    }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive resp: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let http = resp as? HTTPURLResponse
        let ok = http.map { (200..<300).contains($0.statusCode) } ?? false
        notify {
            if ok {
                response = http
                headAt = Date()
                expected = http?.expectedContentLength ?? -1
                mimeType = http?.mimeType
                contentEncoding = http?.value(forHTTPHeaderField: "Content-Encoding")
            } else { failure = http.map { Status(code: $0.statusCode) } ?? URLError(.badServerResponse) }
        }
        completionHandler(ok ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var full = false
        notify {
            received += data.count
            if firstByteAt == nil { firstByteAt = Date() }
            lastByteAt = Date()
            buffer.append(data)
            if keep, buffer.count > limit, failure == nil {
                failure = URLError(.dataLengthExceedsMaximum)
                buffer = Data()
                full = true
            } else if !keep, !held, buffer.count > Self.window {
                held = true
                dataTask.suspend()
            }
        }
        if full { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        LanPolicy.redirect(request, lan: lan, completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        notify {
            if let error, failure == nil { failure = error }
            // A clean finish with fewer/more bytes than announced is a truncated (or wrong) body:
            // never hand it out as a complete segment, or it gets cached and stalls at the same
            // spot on every replay. Encoded bodies are exempt (lengths are of the compressed form).
            if failure == nil, expected > 0, contentEncoding == nil, Int64(received) != expected {
                failure = URLError(.networkConnectionLost)
            }
            finished = true
        }
    }
}
