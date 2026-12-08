import Foundation

protocol ArchiveRemote: Sendable {
    func prepare() async throws
    func put(_ source: URL, at path: String, sha: String, size: Int64) async throws
    func fetch(_ path: String, into directory: URL) async throws -> URL
    func manifestIDs() async throws -> [UUID]
}

public struct ArchiveRemoteLocation: Sendable {
    fileprivate struct DAVAddress: Sendable {
        let base: URL
        let endpoint: URL
    }
    private let dav: DAVAddress?
    private let directory: String
    private let sshIdentity: [String: String]?
    let identity: String
    public init(profile: ConnectionProfile, directory: String) throws {
        try profile.validate()
        guard !profile.readOnly, let parts = ArchiveFiles.parts(directory) else { throw ArchiveError.invalid }
        if profile.kind == .webdav {
            guard var url = profile.serverURL, let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(),
                  scheme == "https" || (scheme == "http" && Self.isPrivate(host)) else { throw ArchiveError.invalid }
            let endpoint = url
            let profilePath = profile.remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let prefix = profilePath.isEmpty ? [] : ArchiveFiles.parts(profilePath)
            guard let prefix else { throw ArchiveError.invalid }
            for part in prefix + parts + ["harborleaf-v1"] { url.appendPathComponent(part, isDirectory: true) }
            // Keep the identity of all existing v1 WebDAV records.
            self.init(dav: DAVAddress(base: url, endpoint: endpoint), directory: directory,
                      identity: Self.key([url.absoluteString, profile.username]))
        } else {
            if profile.kind == .ftp && !profile.ftpTLS {
                guard let host = profile.serverURL?.host?.lowercased(), Self.isPrivate(host) else { throw ArchiveError.invalid }
            }
            self.init(directory: directory, identity: Self.key([profile.kind.rawValue, profile.displayEndpoint,
                      profile.username, profile.remotePath, String(profile.ftpTLS), directory]))
        }
    }

    private init(dav: DAVAddress? = nil, directory: String, identity: String, sshIdentity: [String: String]? = nil) {
        self.dav = dav
        self.directory = directory
        self.identity = identity
        self.sshIdentity = sshIdentity
    }

    func resolved(profile: ConnectionProfile) async throws -> Self {
        guard profile.usesOpenSSH else { return self }
        let inputs = try await MountEngine.offlineIdentityInputs(profile)
        return Self(directory: directory, identity: Self.key([inputs.fingerprint, directory]), sshIdentity: inputs.sshIdentity)
    }

    func transport(profile: ConnectionProfile, secret: ConnectionSecret, service: URL?) throws -> any ArchiveRemote {
        if let dav { return ArchiveWebDAV(dav, profile: profile, secret: secret) }
        guard let service else { throw ArchiveError.transfer(ConnectionDiagnosis.serviceStart.message) }
        guard !profile.usesOpenSSH || sshIdentity != nil else { throw ArchiveError.invalid }
        let target = [directory, "harborleaf-transfer-v1", identity].joined(separator: "/")
        return try ArchiveTransfer(profile: profile, secret: secret, service: service, directory: target, sshIdentity: sshIdentity)
    }

    private static func key(_ parts: [String]) -> String {
        ArchiveFiles.key(Data(parts.joined(separator: "\u{0}").utf8))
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
    private let location: ArchiveRemoteLocation.DAVAddress
    let authorization: String?
    private let session: URLSession
    fileprivate init(_ location: ArchiveRemoteLocation.DAVAddress, profile: ConnectionProfile, secret: ConnectionSecret) {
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
        try await verifyNonReplacingMove()
    }

    private func uploadRequest(_ path: String) -> URLRequest {
        var r = request("PUT", address(path))
        r.setValue("*", forHTTPHeaderField: "If-None-Match")
        r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        return r
    }

    private func move(_ source: String, to destination: String) async throws -> Int {
        var r = request("MOVE", address(source))
        r.setValue(address(destination).absoluteString, forHTTPHeaderField: "Destination")
        r.setValue("F", forHTTPHeaderField: "Overwrite")
        return code(try await session.data(for: r).1)
    }

    private func removeStaging(_ path: String) async {
        _ = try? await session.data(for: request("DELETE", address(path)))
    }

    private func verifyNonReplacingMove() async throws {
        // Cloudreve accepts an overwriting PUT even with If-None-Match. Test the
        // server's collision semantics on operation-owned files before publishing.
        let from = "objects/pending-" + UUID().uuidString
        let to = "objects/pending-" + UUID().uuidString
        let source = Data([0]), destination = Data([1])
        do {
            for (path, bytes) in [(from, source), (to, destination)] {
                let (_, uploaded) = try await session.upload(for: uploadRequest(path), from: bytes)
                guard [200, 201, 204].contains(code(uploaded)) else { throw ArchiveError.response("PUT", code(uploaded)) }
                let (saved, response) = try await session.data(for: request("GET", address(path)))
                guard code(response) == 200, saved == bytes else { throw ArchiveError.checksum }
            }
            let status = try await move(from, to: to)
            let (saved, response) = try await session.data(for: request("GET", address(to)))
            guard [405, 409, 412].contains(status), code(response) == 200, saved == destination else {
                throw ArchiveError.transfer(ConnectionDiagnosis.unsupported.message)
            }
        } catch {
            await removeStaging(from)
            await removeStaging(to)
            throw error
        }
        await removeStaging(from)
        await removeStaging(to)
    }

    private func verify(_ path: String, in directory: URL, sha: String, size: Int64) async throws {
        let downloaded = try await fetch(path, into: directory)
        defer { try? FileManager.default.removeItem(at: downloaded) }
        guard try ArchiveFiles.digest(downloaded) == (sha, size) else { throw ArchiveError.checksum }
    }

    func put(_ source: URL, at path: String, sha: String, size: Int64) async throws {
        let dir = source.deletingLastPathComponent()
        do {
            try await verify(path, in: dir, sha: sha, size: size)
            return
        } catch ArchiveError.response(_, 404) {}

        let folder = (path as NSString).deletingLastPathComponent
        let stage = folder + "/pending-" + UUID().uuidString
        do {
            let (_, response) = try await session.upload(for: uploadRequest(stage), fromFile: source)
            guard [200, 201, 204].contains(code(response)) else { throw ArchiveError.response("PUT", code(response)) }
            try await verify(stage, in: dir, sha: sha, size: size)
            do {
                let status = try await move(stage, to: path)
                guard [200, 201, 204].contains(status) else { throw ArchiveError.response("MOVE", status) }
            } catch {
                let moveError = error
                try Task.checkCancellation()
                // A lost reply or a concurrent backup may have committed the bytes.
                do { try await verify(path, in: dir, sha: sha, size: size) }
                catch ArchiveError.response(_, 404) { throw moveError }
                await removeStaging(stage)
                return
            }
            try await verify(path, in: dir, sha: sha, size: size)
        } catch {
            await removeStaging(stage)
            throw error
        }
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
