import Foundation

protocol ArchiveRemote: Sendable {
    func prepare() async throws
    func put(_ source: URL, at path: String, sha: String, size: Int64) async throws
    func fetch(_ path: String, into directory: URL) async throws -> URL
    func manifestIDs() async throws -> [UUID]
}

public struct ArchiveRemoteLocation: Sendable {
    let base: URL
    let endpoint: URL
    let identity: String
    public init(profile: ConnectionProfile, directory: String) throws {
        try profile.validate()
        guard profile.kind == .webdav, !profile.readOnly, var url = profile.serverURL,
              let directory = ArchiveFiles.parts(directory),
              let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(),
              scheme == "https" || (scheme == "http" && Self.isPrivate(host))
        else { throw ArchiveError.invalid }
        endpoint = url
        let profilePath = profile.remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let prefix = profilePath.isEmpty ? [] : ArchiveFiles.parts(profilePath)
        guard let prefix else { throw ArchiveError.invalid }
        for part in prefix + directory + ["harborleaf-v1"] { url.appendPathComponent(part, isDirectory: true) }
        base = url
        identity = ArchiveFiles.key(Data((url.absoluteString + "\u{0}" + profile.username).utf8))
    }
    private static func isPrivate(_ host: String) -> Bool {
        if ["localhost", "::1", "[::1]"].contains(host) { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        let octets = parts.compactMap { UInt8($0) }
        guard parts.count == 4, octets.count == 4, zip(parts, octets).allSatisfy({ String($0.1) == $0.0 }) else { return false }
        let (a, b) = (octets[0], octets[1])
        return a == 127 || a == 10 || (a == 192 && b == 168) || (a == 172 && (16...31).contains(b)) ||
            (a == 100 && (64...127).contains(b))
    }

}

private final class ArchiveRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Never send a credential or an upload body to a second endpoint.
        // Download redirects may point at a signed object URL.
        guard task.originalRequest?.httpMethod == "GET", request.httpMethod == "GET",
              request.url?.scheme?.lowercased() == "https", request.url?.user == nil, request.url?.password == nil
        else { completionHandler(nil); return }
        var clean = request
        for field in ["Authorization", "Cookie", "Proxy-Authorization"] { clean.setValue(nil, forHTTPHeaderField: field) }
        completionHandler(clean)
    }
}

struct ArchiveWebDAV: ArchiveRemote {
    let location: ArchiveRemoteLocation
    let authorization: String?
    private let session: URLSession
    init(_ location: ArchiveRemoteLocation, profile: ConnectionProfile, secret: ConnectionSecret) {
        self.location = location
        authorization = profile.username.isEmpty && secret.password.isEmpty ? nil :
            "Basic " + Data((profile.username + ":" + secret.password).utf8).base64EncodedString()
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 75
        config.timeoutIntervalForResource = 6 * 3600
        session = URLSession(configuration: config, delegate: ArchiveRedirects(), delegateQueue: nil)
    }

    private func request(_ method: String, _ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return request
    }
    private func address(_ path: String, directory: Bool = false) -> URL {
        let parts = path.split(separator: "/")
        return parts.enumerated().reduce(location.base) { url, part in
            url.appendingPathComponent(String(part.element), isDirectory: part.offset < parts.count - 1 || directory)
        }
    }
    private func code(_ response: URLResponse) -> Int { (response as? HTTPURLResponse)?.statusCode ?? 0 }
    private func propfind(_ url: URL, depth: String) async throws -> Data {
        var r = request("PROPFIND", url)
        r.setValue(depth, forHTTPHeaderField: "Depth")
        r.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        r.httpBody = Data(#"<?xml version="1.0"?><propfind xmlns="DAV:"><prop><resourcetype/></prop></propfind>"#.utf8)
        let (data, response) = try await session.data(for: r)
        guard code(response) == 207 else { throw ArchiveError.response("PROPFIND", code(response)) }
        return data
    }
    private func mkdir(_ url: URL) async throws {
        do { _ = try await propfind(url, depth: "0"); return }
        catch ArchiveError.response(_, 404) {}
        let (_, response) = try await session.data(for: request("MKCOL", url))
        if code(response) == 201 { return }
        if code(response) == 405 { _ = try await propfind(url, depth: "0"); return }
        throw ArchiveError.response("MKCOL", code(response))
    }
    func prepare() async throws {
        // Create only controlled paths under the configured WebDAV endpoint, not its parents.
        var url = location.base
        var pending = [url]
        while true {
            do { _ = try await propfind(url, depth: "0"); break }
            catch ArchiveError.response(_, 404) {
                let parent = url.deletingLastPathComponent()
                let boundary = location.endpoint.path == "/" ? "" : location.endpoint.path
                guard parent != url, url.path != location.endpoint.path,
                      parent.path == boundary || parent.path.hasPrefix(boundary + "/"), pending.count <= 32 else { throw ArchiveError.invalid }
                url = parent; pending.append(url)
            }
        }
        for folder in pending.dropLast().reversed() { try await mkdir(folder) }
        for folder in ["objects", "records"] { try await mkdir(address(folder, directory: true)) }
    }
    func put(_ source: URL, at path: String, sha: String, size: Int64) async throws {
        var r = request("PUT", address(path))
        r.setValue("*", forHTTPHeaderField: "If-None-Match")
        r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let dir = source.deletingLastPathComponent()
        do {
            let previous = try await fetch(path, into: dir)
            defer { try? FileManager.default.removeItem(at: previous) }
            guard try ArchiveFiles.digest(previous) == (sha, size) else { throw ArchiveError.checksum }
            return
        } catch ArchiveError.response(_, 404) {}
        let (_, response) = try await session.upload(for: r, fromFile: source)
        guard [200, 201, 204, 412].contains(code(response)) else { throw ArchiveError.response("PUT", code(response)) }
        let verified = try await fetch(path, into: dir)
        defer { try? FileManager.default.removeItem(at: verified) }
        let value = try ArchiveFiles.digest(verified)
        guard value == (sha, size) else { throw ArchiveError.checksum }
    }
    func fetch(_ path: String, into dir: URL) async throws -> URL {
        let (download, response) = try await session.download(for: request("GET", address(path)))
        defer { try? FileManager.default.removeItem(at: download) }
        guard code(response) == 200 else { throw ArchiveError.response("GET", code(response)) }
        let destination = dir.appendingPathComponent("download-" + UUID().uuidString)
        try FileManager.default.moveItem(at: download, to: destination)
        do { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path) }
        catch { try? FileManager.default.removeItem(at: destination); throw error }
        return destination
    }
    func manifestIDs() async throws -> [UUID] {
        let data = try await propfind(address("records", directory: true), depth: "1")
        let parser = XMLParser(data: data)
        let collector = ArchiveDAVIndex()
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = collector
        guard parser.parse() else { throw ArchiveError.invalid }
        return collector.ids.sorted { $0.uuidString < $1.uuidString }
    }
}

private final class ArchiveDAVIndex: NSObject, XMLParserDelegate {
    var ids = Set<UUID>(), current: String?
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        if namespaceURI == "DAV:", elementName == "href" { current = "" }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { current?.append(string) }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard namespaceURI == "DAV:", elementName == "href", let text = current else { return }
        current = nil
        let path = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines))?.path ?? ""
        let file = URL(fileURLWithPath: path)
        guard file.pathExtension == "json", file.deletingLastPathComponent().lastPathComponent == "records",
              let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { return }
        ids.insert(id)
    }
}
