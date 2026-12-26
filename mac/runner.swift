// Starts the Mac agent (agent.py) as a child process. launchd runs this instead
// of Python, so macOS attributes the agent's access to this one small program:
// grant it Full Disk Access (Messages, WhatsApp) and Accessibility (WhatsApp send).
import Foundation
import ApplicationServices

let home = FileManager.default.homeDirectoryForCurrentUser.path
let python = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/usr/bin/python3"
let agent = Process()
agent.executableURL = URL(fileURLWithPath: python)
agent.arguments = [home + "/.wrist-agent/agent.py"] + CommandLine.arguments.dropFirst(2)

var signals: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT, SIGHUP] {
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig)
    source.setEventHandler { agent.terminate(); exit(0) }
    source.resume()
    signals.append(source)
}

// Ask once for Accessibility (WhatsApp sending presses Send). macOS adds this
// program to the Accessibility list and shows a prompt to switch it on.
let asked = home + "/.wrist-agent/.accessibility-asked"
if !AXIsProcessTrusted() && !FileManager.default.fileExists(atPath: asked) {
    FileManager.default.createFile(atPath: asked, contents: nil)
    _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
}

do { try agent.run() } catch {
    FileHandle.standardError.write("Couldn't start \(python): \(error)\n".data(using: .utf8)!)
    exit(1)
}
agent.waitUntilExit()
exit(agent.terminationStatus)
