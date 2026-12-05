import Foundation

struct RemoteControl: Sendable {
    let port: UInt16
    let token: String
    let user: String
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.httpMaximumConnectionsPerHost = 8
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()

    func call<T: Decodable>(_ method: String, parameters: [String: Any] = [:],
                            as type: T.Type = T.self, timeout: TimeInterval = 5) async throws -> T {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/\(method)")!)
        request.httpMethod = "POST"; request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Basic " + Data((user + ":" + token).utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: parameters)
        let (data, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let detail = (try? JSONDecoder().decode(RCError.self, from: data))?.error ?? L("无有效 RC 响应")
            throw HarborleafError.engine("RC \(method)：\(detail)")
        }
        return try JSONDecoder().decode(type, from: data)
    }

    func verify(pid: Int32) async throws {
        let result: RCPID = try await call("core/pid")
        guard result.pid == pid else { throw HarborleafError.engine(L("RC PID 与会话不一致，拒绝操作。")) }
    }
}

struct RCError: Decodable { let error: String }
struct RCPID: Decodable { let pid: Int32 }
struct RCEmpty: Decodable {}
struct RCQueue: Decodable { let queue: [UploadItem] }
struct RCCoreStats: Decodable {
    let speed: Double
    let bytes: Int64
    let errors: Int
    let lastError: String?
}
struct RCVFSStats: Decodable {
    let fs: String
    let diskCache: DiskCache
    struct DiskCache: Decodable {
        let bytesUsed: Int64
        let uploadsQueued: Int
        let uploadsInProgress: Int
        let erroredFiles: Int
        let outOfSpace: Bool
    }
}
struct RCJob: Decodable { let jobid: Int64 }
struct RCJobStatus: Decodable {
    let finished: Bool
    let success: Bool
    let error: String
    let output: Output?
    struct Output: Decodable { let result: [String: String]? }
}
