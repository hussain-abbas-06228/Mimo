import Foundation

/// Fetches the default Whisper model on first launch, so the downloadable app
/// works without the project's scripts/download-model.sh.
enum ModelDownloader {
    /// Best translation model; it also transcribes well, so one download covers both modes.
    static let defaultModel = "ggml-medium-q5_0.bin"

    /// ~/Library/Application Support/Mimo/models
    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Mimo/models")
    }

    /// Downloads the default model into `directory`. Callbacks run on the main queue;
    /// `progress` gets (bytes received, total bytes).
    static func download(progress: @escaping (Int64, Int64) -> Void,
                         completion: @escaping (Result<String, Error>) -> Void) {
        let url = URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/\(defaultModel)")!
        var observation: NSKeyValueObservation?
        let task = URLSession.shared.downloadTask(with: url) { tmp, response, error in
            observation?.invalidate()
            let result = Result<String, Error> {
                if let error { throw error }
                guard let tmp, (response as? HTTPURLResponse)?.statusCode == 200 else {
                    throw NSError(domain: "Mimo", code: 2, userInfo: [
                        NSLocalizedDescriptionKey: "The download server returned an error."])
                }
                let fm = FileManager.default
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
                let dest = directory.appendingPathComponent(defaultModel)
                try? fm.removeItem(at: dest)
                try fm.moveItem(at: tmp, to: dest)  // only complete files ever land here
                return dest.path
            }
            DispatchQueue.main.async { completion(result) }
        }
        // Not task.progress: its units aren't bytes (total reads as 100).
        observation = task.observe(\.countOfBytesReceived) { t, _ in
            let done = t.countOfBytesReceived, total = t.countOfBytesExpectedToReceive
            DispatchQueue.main.async { progress(done, total) }
        }
        task.resume()
    }
}
