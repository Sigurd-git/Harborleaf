import Foundation
import Darwin
import HarborleafCore

@main
struct HarborleafCLI {
    static func main() async {
        if CommandLine.arguments == [CommandLine.arguments[0], "--watch"] {
            signal(SIGPIPE, SIG_IGN)
            await watch()
            return
        }
        let output: Data
        if CommandLine.arguments.count != 1 {
            output = FileIntegration.failure(FileIntegrationError.invalidRequest)
        } else {
            do {
                // Bounded stdin, one request per process. No command/path interpolation.
                var input = Data()
                while let chunk = try FileHandle.standardInput.read(upToCount: min(4096, 65_537 - input.count)), !chunk.isEmpty {
                    input.append(chunk)
                    if input.count > 65_536 { throw FileIntegrationError.invalidRequest }
                }
                output = await FileIntegration().handle(input)
            } catch { output = FileIntegration.failure(FileIntegrationError.invalidRequest) }
        }
        FileHandle.standardOutput.write(output + Data([10]))
        let ok = ((try? JSONSerialization.jsonObject(with: output)) as? [String: Any])?["ok"] as? Bool ?? false
        exit(ok ? 0 : 1)
    }

    private static func watch() async {
        let coordinator = IntegrationWatch { data in
            do { try FileHandle.standardOutput.write(contentsOf: data) }
            catch { exit(0) } // The owned consumer closed; never linger detached.
        }
        let recovery = Task {
            while !Task.isCancelled {
                await coordinator.refresh()
                try? await Task.sleep(nanoseconds: 15_000_000_000)
            }
        }
        defer { recovery.cancel() }
        var lines = IntegrationWatchLines()
        do {
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                // Foundation's read(upToCount:) may wait to fill the buffer on
                // pipes. POSIX read returns each available newline immediately.
                let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                if count == 0 { break }
                guard count > 0 else { throw FileIntegrationError.invalidRequest }
                for line in try lines.append(Data(buffer.prefix(count))) {
                    if !(await coordinator.handle(line)) { await coordinator.shutdown(); return }
                }
            }
            if lines.hasPartialLine { throw FileIntegrationError.invalidRequest }
        } catch {
            try? FileHandle.standardOutput.write(contentsOf: Data("{\"version\":1,\"event\":\"error\",\"code\":\"invalidRequest\"}\n".utf8))
        }
        await coordinator.shutdown()
    }
}
