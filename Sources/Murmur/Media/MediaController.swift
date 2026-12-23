import Foundation

/// Pauses whatever is playing (Spotify, Music, a browser tab… anything in Now Playing) while
/// dictating, and resumes it afterwards, but only if Murmur was the one that paused it.
///
/// Since macOS 15.4 MediaRemote only reports playback state to Apple-signed processes, so the
/// calls run inside a long-lived `osascript` (JXA) helper. Each request is one line on stdin
/// and one line back, a few milliseconds instead of a process launch.
final class MediaController {
    static let shared = MediaController()

    private let queue = DispatchQueue(label: "murmur.media")
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var readBuffer = Data()
    /// Touched only on `queue`.
    private var pausedByUs = false

    private init() {
        // Writing to a helper that died must fail with an error, not kill Murmur.
        signal(SIGPIPE, SIG_IGN)
    }

    private static let script = #"""
    ObjC.import('Foundation');
    $.NSBundle.bundleWithPath('/System/Library/PrivateFrameworks/MediaRemote.framework/').load;
    ObjC.bindFunction('MRMediaRemoteSendCommand', ['bool', ['int', 'id']]);
    const R = $.NSClassFromString('MRNowPlayingRequest');
    const stdin = $.NSFileHandle.fileHandleWithStandardInput;
    const stdout = $.NSFileHandle.fileHandleWithStandardOutput;
    const reply = s => stdout.writeData($(s + '\n').dataUsingEncoding($.NSUTF8StringEncoding));
    let pending = '';
    while (true) {
      const data = stdin.availableData;
      if (data.length == 0) break;  // Murmur quit
      pending += $.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding).js;
      let i;
      while ((i = pending.indexOf('\n')) >= 0) {
        const cmd = pending.slice(0, i); pending = pending.slice(i + 1);
        if (cmd == 'pause') {
          if (R.localIsPlaying) { $.MRMediaRemoteSendCommand(1, $()); reply('paused'); } else reply('idle');
        } else if (cmd == 'play') {
          $.MRMediaRemoteSendCommand(0, $()); reply('ok');
        } else reply('ok');
      }
    }
    """#

    /// Start the helper ahead of time so the first pause is instant.
    func warmUp() { queue.async { [self] in _ = ensureHelper() } }

    func pauseIfPlaying() {
        queue.async { [self] in
            guard !pausedByUs else { return }
            pausedByUs = request("pause") == "paused"
            if pausedByUs { Log.info("media paused") }
        }
    }

    func resumeIfWePaused() {
        queue.async { [self] in
            guard pausedByUs else { return }
            pausedByUs = false
            _ = request("play")
            Log.info("media resumed")
        }
    }

    // MARK: Helper process (on `queue`)

    private func ensureHelper() -> Bool {
        if process?.isRunning == true { return true }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-l", "JavaScript", "-e", Self.script]
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch {
            Log.info("media helper failed to start: \(error.localizedDescription)")
            return false
        }
        process = p
        input = inPipe.fileHandleForWriting
        output = outPipe.fileHandleForReading
        readBuffer.removeAll()
        return true
    }

    private func request(_ command: String) -> String? {
        guard ensureHelper(), let input, let output else { return nil }
        do { try input.write(contentsOf: Data((command + "\n").utf8)) } catch {
            process?.terminate(); process = nil
            return nil
        }
        while true {
            if let nl = readBuffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = String(decoding: readBuffer[readBuffer.startIndex..<nl], as: UTF8.self)
                readBuffer.removeSubrange(readBuffer.startIndex...nl)
                return line
            }
            let chunk = output.availableData
            if chunk.isEmpty { process = nil; return nil }  // helper died; restarted next time
            readBuffer.append(chunk)
        }
    }
}
