import Foundation
import Darwin
import CloudMountCore

@main
struct CloudMountCLI {
    static func main() async {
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
}
