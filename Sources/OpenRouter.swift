import Foundation

struct ToolCall {
    var id: String
    var name: String
    var arguments: String
    var args: [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any] ?? [:]
    }
}

struct StreamResult {
    var text = ""
    var toolCalls: [ToolCall] = []
    var finishReason: String?
    var cost: Double = 0
    var promptTokens = 0
    var completionTokens = 0
}

/// Incremental parser for OpenAI-style SSE chunks. Hands each tool call over the moment its
/// arguments are complete (when the next call starts), so actions run while the model is still writing.
final class SSEToolParser {
    private(set) var result = StreamResult()
    private var pending: [Int: ToolCall] = [:]
    private var emitted = Set<Int>()
    var onText: ((String) -> Void)?
    var onToolCall: ((ToolCall) -> Void)?
    /// Any data has arrived (text, tool calls or thinking): the call isn't stalled.
    var sawData: Bool { lock.lock(); defer { lock.unlock() }; return _sawData }
    private var _sawData = false
    private let lock = NSLock()

    /// Returns false when the stream is finished ([DONE]).
    @discardableResult
    func feed(line: String) throws -> Bool {
        guard line.hasPrefix("data:") else { return true } // comments like ": OPENROUTER PROCESSING"
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        lock.lock(); _sawData = true; lock.unlock()
        if payload == "[DONE]" { flushAll(); return false }
        guard let obj = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else { return true }
        if let err = obj["error"] as? [String: Any] {
            throw NSError(domain: "OpenRouter", code: err["code"] as? Int ?? 0,
                          userInfo: [NSLocalizedDescriptionKey: err["message"] as? String ?? "OpenRouter error"])
        }
        if let usage = obj["usage"] as? [String: Any] {
            result.cost = (usage["cost"] as? Double) ?? result.cost
            result.promptTokens = usage["prompt_tokens"] as? Int ?? result.promptTokens
            result.completionTokens = usage["completion_tokens"] as? Int ?? result.completionTokens
        }
        guard let choice = (obj["choices"] as? [[String: Any]])?.first else { return true }
        if let delta = choice["delta"] as? [String: Any] {
            if let t = delta["content"] as? String, !t.isEmpty { result.text += t; onText?(t) }
            for tc in delta["tool_calls"] as? [[String: Any]] ?? [] {
                let idx = tc["index"] as? Int ?? 0
                // A new index means every earlier call is complete: run them now.
                for k in pending.keys.sorted() where k < idx { flush(k) }
                var call = pending[idx] ?? ToolCall(id: "", name: "", arguments: "")
                if let id = tc["id"] as? String, !id.isEmpty { call.id = id }
                if let fn = tc["function"] as? [String: Any] {
                    if let n = fn["name"] as? String, !n.isEmpty { call.name += n }
                    if let a = fn["arguments"] as? String { call.arguments += a }
                }
                if !emitted.contains(idx) { pending[idx] = call }
            }
        }
        if let fr = choice["finish_reason"] as? String {
            result.finishReason = fr
            flushAll()
        }
        return true
    }

    func flushAll() { for k in pending.keys.sorted() { flush(k) } }

    private func flush(_ idx: Int) {
        guard var call = pending.removeValue(forKey: idx), !emitted.contains(idx) else { return }
        emitted.insert(idx)
        if call.id.isEmpty { call.id = "call_\(idx)_\(UUID().uuidString.prefix(6))" }
        if call.arguments.isEmpty { call.arguments = "{}" }
        result.toolCalls.append(call)
        onToolCall?(call)
    }
}

final class OpenRouterClient {
    private let session: URLSession
    private let endpoint = URL(string: "https://openrouter.ai/api/v1/chat/completions")!

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 60
        cfg.httpMaximumConnectionsPerHost = 4
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: cfg)
    }

    private func request(_ url: URL, key: String) -> URLRequest {
        var r = URLRequest(url: url)
        r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("https://github.com/glide-local", forHTTPHeaderField: "HTTP-Referer")
        r.setValue("Glide", forHTTPHeaderField: "X-Title")
        return r
    }

    /// Opens the TLS connection ahead of time so the first real request doesn't pay for the handshake.
    func warmUp(key: String) {
        var r = request(URL(string: "https://openrouter.ai/api/v1/key")!, key: key)
        r.timeoutInterval = 10
        session.dataTask(with: r).resume()
    }

    /// Checks the key; returns a short human-readable status.
    func check(key: String) async -> String {
        do {
            let (data, resp) = try await session.data(for: request(URL(string: "https://openrouter.ai/api/v1/key")!, key: key))
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return "Key rejected" }
            let d = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["data"] as? [String: Any]
            if let used = d?["usage"] as? Double {
                let limit = (d?["limit_remaining"] as? Double).map { String(format: ", $%.2f left", $0) } ?? ""
                return String(format: "Key works ($%.2f used%@)", used, limit)
            }
            return "Key works"
        } catch { return "Could not reach OpenRouter: \(error.localizedDescription)" }
    }

    /// Streams one completion into `parser`. If the task is cancelled midway, `parser.result`
    /// still holds every tool call that was already handed out.
    func stream(body: [String: Any], key: String, parser: SSEToolParser) async throws {
        var r = request(endpoint, key: key)
        r.httpMethod = "POST"
        r.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (bytes, resp) = try await session.bytes(for: r)
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
            var data = Data()
            for try await b in bytes { data.append(b); if data.count > 8000 { break } }
            let msg = ((try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? [String: Any])?["message"] as? String
            throw NSError(domain: "OpenRouter", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "OpenRouter \(http.statusCode): \(msg ?? String(String(decoding: data, as: UTF8.self).prefix(300)))"])
        }
        for try await line in bytes.lines {
            try Task.checkCancellation()
            if try !parser.feed(line: line) { break }
        }
        parser.flushAll()
    }
}
