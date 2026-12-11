import Foundation

final class UpdateDownload: NSObject, URLSessionDownloadDelegate {
    private let url: URL
    private let destination: URL
    private let resumeFile: URL
    private let onProgress: (Int64, Int64) -> Void
    private let onFinish: (Result<URL, Error>) -> Void
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var lastReportedFraction = -1.0
    private var finished = false

    init(
        url: URL,
        destination: URL,
        resumeFile: URL,
        allowsExpensiveNetwork: Bool,
        onProgress: @escaping (Int64, Int64) -> Void,
        onFinish: @escaping (Result<URL, Error>) -> Void
    ) {
        self.url = url
        self.destination = destination
        self.resumeFile = resumeFile
        self.onProgress = onProgress
        self.onFinish = onFinish
        super.init()
        let configuration = URLSessionConfiguration.default
        configuration.allowsExpensiveNetworkAccess = allowsExpensiveNetwork
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 30
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    func start() {
        try? FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let resumeData = try? Data(contentsOf: resumeFile)
        try? FileManager.default.removeItem(at: resumeFile)
        if let resumeData {
            task = session?.downloadTask(withResumeData: resumeData)
        } else {
            task = session?.downloadTask(with: url)
        }
        task?.resume()
    }

    func cancel() {
        task?.cancel(byProducingResumeData: { [resumeFile] data in
            if let data { try? data.write(to: resumeFile) }
        })
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        guard fraction - lastReportedFraction >= 0.005 || totalBytesWritten == totalBytesExpectedToWrite else { return }
        lastReportedFraction = fraction
        onProgress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            finish(.failure(UpdateFailure.downloadRejected(status)))
            return
        }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
            finish(.success(destination))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        if let data = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
            try? data.write(to: resumeFile)
        }
        finish(.failure(error))
    }

    private func finish(_ result: Result<URL, Error>) {
        guard !finished else { return }
        finished = true
        session?.finishTasksAndInvalidate()
        onFinish(result)
    }
}
