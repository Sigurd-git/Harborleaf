import Foundation
import XCTest
@testable import CloudMountCore

final class OpenSSHTests: XCTestCase {
    func testAliasNeedsNeitherEndpointNorApplicationCredentials() throws {
        let profile = ConnectionProfile(name: "Configured SSH", kind: .sftp, openSSH: OpenSSHOptions(host: "cluster-alias"))
        XCTAssertNoThrow(try profile.validate())
        XCTAssertEqual(profile.displayEndpoint, "cluster-alias")
        let values = try RemoteConfiguration.environment(profile: profile, obscuredPassword: "ignored", obscuredKeyPassphrase: "ignored")
        let prefix = "RCLONE_CONFIG_" + profile.remoteName.uppercased() + "_"
        XCTAssertEqual(values[prefix + "SSH"], profile.openSSH!.rcloneCommand)
        XCTAssertEqual(values[prefix + "SHELL_TYPE"], "none")
        for option in ["PASS", "USER", "HOST", "PORT", "KEY_FILE", "KEY_FILE_PASS", "HOST_KEYS", "KNOWN_HOSTS_FILE"] {
            XCTAssertNil(values[prefix + option], option)
        }
    }

    func testOldProfileRoundTripOmitsNewFieldAndPreservesEncodedIdentity() throws {
        let original = ConnectionProfile(name: "Existing SFTP", kind: .sftp, endpoint: "sftp://host.example", username: "user", hostKeys: "ssh-ed25519 AAAA")
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let oldData = try encoder.encode(original)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: oldData) as? [String: Any])
        XCTAssertNil(object["openSSH"])
        let decoded = try JSONDecoder().decode(ConnectionProfile.self, from: oldData)
        XCTAssertFalse(decoded.usesOpenSSH)
        XCTAssertEqual(try encoder.encode(decoded), oldData)
    }

    func testHostRejectsInjectedOptionsAndCommandSyntax() {
        for host in ["", "-oProxyCommand=malicious", "host -p 22", "user@host", "host\nother", "$(command)", "host;command"] {
            XCTAssertThrowsError(try OpenSSHOptions(host: host).validate(), host)
        }
        for host in ["bluehive_compute3", "cluster-alias", "server.example", "127.0.0.1", "::1"] {
            XCTAssertNoThrow(try OpenSSHOptions(host: host).validate())
        }
    }

    func testCommandQuotesCSVAndDoesNotOverrideMasterOrIdentities() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appendingPathComponent("config with \"quotes\"")
        try Data().write(to: config)
        let options = OpenSSHOptions(host: "alias", configFile: config.path, controlPath: "~/socket path")
        try options.validate()
        XCTAssertTrue(options.rcloneCommand.contains("config with \"\"quotes\"\""))
        XCTAssertTrue(options.arguments.contains("ClearAllForwardings=yes"))
        XCTAssertTrue(options.arguments.contains("RemoteCommand=none"))
        XCTAssertTrue(options.arguments.contains("StrictHostKeyChecking=yes"))
        XCTAssertTrue(options.arguments.contains("BatchMode=yes"))
        XCTAssertFalse(options.arguments.contains { $0.hasPrefix("ControlMaster=") || $0.hasPrefix("IdentityFile=") || $0.hasPrefix("ControlPersist=") })
        XCTAssertEqual(options.arguments.last, "alias")
    }

    func testMissingConfigAndControlCharactersAreRejected() {
        XCTAssertThrowsError(try OpenSSHOptions(host: "alias", configFile: "/nonexistent/cloudmount/ssh-config").validate())
        XCTAssertThrowsError(try OpenSSHOptions(host: "alias", controlPath: "/tmp/a\ncontrol").validate())
    }

    func testSSHChildEnvironmentKeepsAgentAndExplicitHelperPath() {
        let environment = ProcessRunner.cleanEnvironment(["PATH": "/usr/bin:/opt/homebrew/bin", "SSH_AUTH_SOCK": "/tmp/test-agent", "SSH_ASKPASS_REQUIRE": "never"])
        XCTAssertEqual(environment["PATH"], "/usr/bin:/opt/homebrew/bin")
        XCTAssertEqual(environment["SSH_AUTH_SOCK"], "/tmp/test-agent")
        XCTAssertEqual(environment["SSH_ASKPASS_REQUIRE"], "never")
    }
}
