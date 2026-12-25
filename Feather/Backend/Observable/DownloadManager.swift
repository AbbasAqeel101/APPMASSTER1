//
//  enum.swift
//  Feather
//
//  Created by samara on 3.05.2025.
//

import Foundation
import Combine
import UIKit.UIImpactFeedbackGenerator
import BackgroundTasks
import NimbleExtensions

class Download: Identifiable, @unchecked Sendable {
	@Published var progress: Double = 0.0
	@Published var bytesDownloaded: Int64 = 0
	@Published var totalBytes: Int64 = 0
	@Published var unpackageProgress: Double = 0.0
	
	var overallProgress: Double {
		onlyArchiving
		? unpackageProgress
		: (0.3 * unpackageProgress) + (0.7 * progress)
	}
	
	var task: URLSessionDownloadTask?
	/// One-tap installs download with several connections at once (see ParallelDownloader).
	var parallel: ParallelDownloader?
	var resumeData: Data?
	
	let id: String
	let url: URL
	let fileName: String
	var displayName: String
	let onlyArchiving: Bool
	var sourceProvenance: SourceAppProvenance?
	/// AppMaster: sign with the default certificate and install right after the
	/// download/import finishes (see `OneTapInstaller`).
	var autoInstall: Bool = false
	/// AppMaster v63: big one-tap apps use the iOS background session and get no early prompt.
	var isLarge: Bool = false
	/// Set by `AppFileHandler` once the IPA has been imported into the Library.
	var importedUUID: String?
	/// Consecutive automatic retries of a one-tap download (reset whenever bytes arrive).
	var retryCount: Int = 0
	
	init(
		id: String,
		url: URL,
		onlyArchiving: Bool = false,
		sourceProvenance: SourceAppProvenance? = nil
	) {
		self.id = id
		self.url = url
		self.onlyArchiving = onlyArchiving
		self.sourceProvenance = sourceProvenance
		// AppMaster: show the app's own name, never the file name from the link
		let appName = sourceProvenance?.sourceAppName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
		self.displayName = appName.isEmpty ? url.deletingPathExtension().lastPathComponent : appName
		self.fileName = url.lastPathComponent
	}
}

class DownloadManager: NSObject, ObservableObject {
	static let shared = DownloadManager()
	
	@Published var downloads: [Download] = []
	
	var manualDownloads: [Download] {
		downloads.filter { isManualDownload($0.id) }
	}
	
	private var _session: URLSession!
	/// Plain (foreground) session used by the one-tap install: real progress callbacks and a
	/// transfer that stalls times out and is retried instead of hanging on a dead spinner.
	private var _foregroundSession: URLSession!
	
	/// Set by AppDelegate.application(_:handleEventsForBackgroundURLSession:completionHandler:)
	/// when iOS relaunches/wakes the app to report finished background downloads.
	/// Must be called (on the main thread) once every queued delegate callback has
	/// been processed, or the system keeps the app suspended in the background.
	var backgroundCompletionHandler: (() -> Void)?
	
	private static let backgroundSessionIdentifier = "com.appmaster.backgrounddownloads"
	
	#if !targetEnvironment(macCatalyst)
	private func _updateBackgroundAudioState() {
		if #unavailable(iOS 26.0){
			if !downloads.isEmpty {
				BackgroundAudioManager.shared.start()
			} else  {
				BackgroundAudioManager.shared.stop()
			}
		}
	}
	#endif
	
	override init() {
		super.init()
		// AppMaster: downloads must keep going (and be resumable) even if the
		// person leaves the app or the app gets suspended — previously this used
		// a plain .default session, which iOS pauses shortly after backgrounding,
		// forcing people to sit inside the app and wait for big IPAs to finish.
		// A background URLSession configuration hands the transfer to a system
		// daemon that keeps running independently of the app's own lifecycle.
		#if targetEnvironment(macCatalyst)
		let configuration = URLSessionConfiguration.default
		#else
		let configuration = URLSessionConfiguration.background(withIdentifier: Self.backgroundSessionIdentifier)
		configuration.isDiscretionary = false
		configuration.sessionSendsLaunchEvents = true
		configuration.shouldUseExtendedBackgroundIdleMode = true
		#endif
		_session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
		
		let foreground = URLSessionConfiguration.default
		foreground.waitsForConnectivity = false
		foreground.timeoutIntervalForRequest = 30
		foreground.timeoutIntervalForResource = 60 * 60
		foreground.requestCachePolicy = .reloadIgnoringLocalCacheData
		foreground.urlCache = nil
		_foregroundSession = URLSession(configuration: foreground, delegate: self, delegateQueue: nil)
	}
	
	/// Hosts throttle clients that don't look like a browser; present the same
	/// request Safari makes so downloads run at full speed.
	static func browserRequest(_ url: URL) -> URLRequest {
		var request = URLRequest(url: url)
		request.setValue(
			"Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
			forHTTPHeaderField: "User-Agent"
		)
		request.setValue("*/*", forHTTPHeaderField: "Accept")
		if let scheme = url.scheme, let host = url.host {
			request.setValue("\(scheme)://\(host)/", forHTTPHeaderField: "Referer")
		}
		return request
	}

	private func _urlSession(for download: Download) -> URLSession {
		download.autoInstall && !download.isLarge ? _foregroundSession : _session
	}
	
	func startDownload(
		from url: URL,
		id: String = UUID().uuidString,
		sourceProvenance: SourceAppProvenance? = nil,
		autoInstall: Bool = false,
		displayName: String? = nil
	) -> Download {
		if TrafficGuard.isCapturing {
			Task { @MainActor in _ = TrafficGuard.blocksDownload() }
			return Download(id: id, url: url, sourceProvenance: sourceProvenance)
		}
		let requestHasSourceProvenance = sourceProvenance != nil
		if let existingDownload = downloads.first(where: {
			$0.url == url && ($0.sourceProvenance != nil) == requestHasSourceProvenance
		}) {
			if autoInstall { existingDownload.autoInstall = true }
			resumeDownload(existingDownload)
			return existingDownload
		}
		
		let download = Download(id: id, url: url, sourceProvenance: sourceProvenance)
		download.autoInstall = autoInstall
		// the app's own name (e.g. for an in-app update), never the IPA file name
		if let displayName, !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
			download.displayName = displayName
		}
		
		if autoInstall {
			_startOneTap(download)
		} else {
			let task = _urlSession(for: download).downloadTask(with: Self.browserRequest(url))
			download.task = task
			task.resume()
		}
		
		downloads.append(download)
		
		#if !targetEnvironment(macCatalyst)
		if #available(iOS 26.0, *) {
			// one-tap: started by _startOneTap, only for small apps (its expiration cancels the download)
			if !autoInstall { BackgroundTaskManager.shared.startTask(for: id, filename: download.displayName) }
		} else {
			_updateBackgroundAudioState()
		}
		#endif
		
		return download
	}
	
	/// Apps of this size or bigger count as "large".
	static let largeAppBytes: Int64 = 500 * 1024 * 1024

	/// Asks the host for the file size (one byte range request). 0 = unknown.
	static func probeSize(_ url: URL, completion: @escaping (Int64) -> Void) {
		var request = browserRequest(url)
		request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
		request.timeoutInterval = 10
		final class Probe: NSObject, URLSessionDataDelegate {
			let done: (Int64) -> Void
			init(_ done: @escaping (Int64) -> Void) { self.done = done }
			func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
				var size = max(0, response.expectedContentLength)
				if let http = response as? HTTPURLResponse, http.statusCode == 206 {
					size = http.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { Int64($0) } ?? 0
				}
				completionHandler(.cancel) // the headers are enough
				DispatchQueue.main.async { self.done(size) }
				session.invalidateAndCancel()
			}
			func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
				guard let error = error as NSError?, error.code != NSURLErrorCancelled else { return }
				DispatchQueue.main.async { self.done(0) }
				session.invalidateAndCancel()
			}
		}
		let session = URLSession(configuration: .ephemeral, delegate: Probe(completion), delegateQueue: nil)
		session.dataTask(with: request).resume()
	}

	private func _startOneTap(_ download: Download) {
		// AppMaster v66: every one-tap install is signed on the server, right away
		if OneTapInstaller.shared.canUseServerSigning {
			ServerSigner.run(download: download, custom: OneTapInstaller.shared.takeServerCustomization())
			return
		}
		// only Customize changes the server cannot apply (tweaks, removed files...) stay on the device
		Self.probeSize(download.url) { [weak self] size in
			guard let self, self.getDownloadIndex(by: download.id) != nil else { return }
			guard size >= Self.largeAppBytes else {
				#if !targetEnvironment(macCatalyst)
				if #available(iOS 26.0, *) {
					BackgroundTaskManager.shared.startTask(for: download.id, filename: download.displayName)
				}
				#endif
				self._startParallel(download)
				return
			}

			self._startLargeOnDevice(download, size: size)
		}
	}

	private func _startLargeOnDevice(_ download: Download, size: Int64) {
		// IPA + unpacked app + signed IPA: about four times the download
		let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
		if let free = values?.volumeAvailableCapacityForImportantUsage, free > 0, free < size * 4 {
			self.downloads.removeAll { $0.id == download.id }
			let need = ByteCountFormatter.string(fromByteCount: size * 4, countStyle: .file)
			OneTapInstaller.shared.fail(String.localized("Not enough free space. This app needs about %@.", arguments: need))
			return
		}

		download.isLarge = true
		OneTapInstaller.shared.markLarge()
		// handed to the iOS download service: it goes on when the store is in the background
		let task = self._session.downloadTask(with: Self.browserRequest(download.url))
		download.task = task
		task.resume()
	}

	/// Several connections at once; falls back to the single-connection download when the
	/// host can't do ranges or a part keeps failing.
	private func _startParallel(_ download: Download) {
		let parallel = ParallelDownloader(url: download.url)
		download.parallel = parallel

		parallel.onProgress = { [weak download] written, total in
			DispatchQueue.main.async {
				guard let download else { return }
				download.progress = total > 0 ? Double(written) / Double(total) : 0
				download.bytesDownloaded = written
				download.totalBytes = total
				download.retryCount = 0
				OneTapInstaller.shared.updateDownload(written: written, total: total)

				#if !targetEnvironment(macCatalyst)
				if #available(iOS 26.0, *) {
					BackgroundTaskManager.shared.updateProgress(for: download.id, progress: download.overallProgress)
				}
				#endif
			}
		}

		parallel.onFinish = { [weak self, weak download] file in
			DispatchQueue.main.async {
				guard let self, let download, self.getDownloadIndex(by: download.id) != nil else {
					try? FileManager.default.removeItem(at: file)
					return
				}
				download.parallel = nil
				OneTapInstaller.shared.markPreparing()
				do {
					try self.handlePachageFile(url: file, dl: download)
				} catch {
					OneTapInstaller.shared.fail(error.localizedDescription)
				}
			}
		}

		parallel.onFallback = { [weak self, weak download] in
			DispatchQueue.main.async {
				guard let self, let download, self.getDownloadIndex(by: download.id) != nil else { return }
				download.parallel = nil
				let task = self._foregroundSession.downloadTask(with: Self.browserRequest(download.url))
				download.task = task
				task.resume()
			}
		}

		parallel.start()
	}

	func startArchive(
		from url: URL,
		id: String = UUID().uuidString
	) -> Download {
		let download = Download(id: id, url: url, onlyArchiving: true)
		downloads.append(download)
		
		#if !targetEnvironment(macCatalyst)
		_updateBackgroundAudioState()
		#endif
		
		return download
	}
	
	func resumeDownload(_ download: Download) {
		if let resumeData = download.resumeData {
			let task = _urlSession(for: download).downloadTask(withResumeData: resumeData)
			download.task = task
			task.resume()
			
			#if !targetEnvironment(macCatalyst)
			_updateBackgroundAudioState()
			#endif
		} else if let url = download.task?.originalRequest?.url {
			let task = _urlSession(for: download).downloadTask(with: Self.browserRequest(url))
			download.task = task
			task.resume()
			
			#if !targetEnvironment(macCatalyst)
			_updateBackgroundAudioState()
			#endif
		}
	}
	
	func cancelDownload(_ download: Download) {
		download.parallel?.cancel()
		download.parallel = nil
		download.task?.cancel()
		if download.autoInstall { OneTapInstaller.shared.reset() }
		
		if let index = downloads.firstIndex(where: { $0.id == download.id }) {
			downloads.remove(at: index)
			
			#if !targetEnvironment(macCatalyst)
			_updateBackgroundAudioState()

			if #available(iOS 26.0, *) {
				BackgroundTaskManager.shared.stopTask(for: download.id, success: false)
			}
			#endif
		}
	}
	
	/// Drops an earlier download of the same IPA (finished, failed or stuck) so a new one starts clean.
	func discardStaleDownloads(for url: URL) {
		for stale in downloads.filter({ $0.url == url }) {
			stale.parallel?.cancel()
			stale.parallel = nil
			stale.task?.cancel()
			downloads.removeAll { $0.id == stale.id }
		}
	}

	func isManualDownload(_ string: String) -> Bool {
		return string.contains("FeatherManualDownload")
	}
	
	func getDownload(by id: String) -> Download? {
		return downloads.first(where: { $0.id == id })
	}
	
	func getDownloadIndex(by id: String) -> Int? {
		return downloads.firstIndex(where: { $0.id == id })
	}
	
	func getDownloadTask(by task: URLSessionDownloadTask) -> Download? {
		return downloads.first(where: { $0.task == task })
	}
}

extension DownloadManager: URLSessionDownloadDelegate {
	
	func handlePachageFile(url: URL, dl: Download) throws {
		FR.handlePackageFile(url, download: dl) { err in
			if err != nil {
				let generator = UINotificationFeedbackGenerator()
				generator.notificationOccurred(.error)
			}
			
			DispatchQueue.main.async {
				if let index = DownloadManager.shared.getDownloadIndex(by: dl.id) {
					DownloadManager.shared.downloads.remove(at: index)
					
					#if !targetEnvironment(macCatalyst)
					if #available(iOS 26.0, *) {
						// one-tap installs: the task must stay alive while the app is signed in the
						// background, OneTapInstaller finishes it when signing is done
						BackgroundTaskManager.shared.updateProgress(for: dl.id, progress: dl.autoInstall ? 0.97 : 1.0)
					}
					
					self._updateBackgroundAudioState()
					#endif
				}
				
				// AppMaster: one-tap install (sign with the default certificate, then install)
				if dl.autoInstall {
					OneTapInstaller.shared.attachBackgroundTask(id: dl.id)
					OneTapInstaller.shared.importFinished(download: dl, error: err)
				}
			}
		}
	}
	
	/// AppMaster: a dead / blocked link answers with a web page (404, 403, an expired link...).
	/// That page used to be saved as the "IPA" and the import then failed with the unreadable
	/// "Zip error 1". Returns a clear message when the downloaded file can't be an IPA.
	private static func _invalidPackage(at file: URL, response: URLResponse?) -> String? {
		let status = (response as? HTTPURLResponse)?.statusCode ?? 200
		if !(200...299).contains(status) {
			return String.localized("The app link is not working (HTTP %d). Ask the store owner to update it.", arguments: status)
		}
		guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
		defer { try? handle.close() }
		let head = handle.readData(ofLength: 2)
		// "PK" = the start of every zip / IPA
		if head.count == 2, head[head.startIndex] == 0x50, head[head.startIndex + 1] == 0x4B { return nil }
		return String.localized("The downloaded file is not a valid IPA. The app link may be broken, ask the store owner to update it.")
	}
	
	func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
		guard let download = getDownloadTask(by: downloadTask) else { return }
		
		if let problem = Self._invalidPackage(at: location, response: downloadTask.response) {
			DispatchQueue.main.async {
				if let index = self.getDownloadIndex(by: download.id) {
					self.downloads.remove(at: index)
				}
				#if !targetEnvironment(macCatalyst)
				if #available(iOS 26.0, *) {
					BackgroundTaskManager.shared.stopTask(for: download.id, success: false)
				}
				self._updateBackgroundAudioState()
				#endif
				if download.autoInstall {
					OneTapInstaller.shared.fail(problem)
				} else {
					UIAlertController.showAlertWithOk(title: .localized("Download failed"), message: problem)
				}
			}
			return
		}
		
		if download.autoInstall {
			DispatchQueue.main.async { OneTapInstaller.shared.markPreparing() }
		}
		
		let tempDirectory = FileManager.default.temporaryDirectory
		let customTempDir = tempDirectory.appendingPathComponent("FeatherDownloads", isDirectory: true)
		
		do {
			try FileManager.default.createDirectoryIfNeeded(at: customTempDir)
			
			// Use the server-suggested filename if available, otherwise fallback
			let suggestedFileName = downloadTask.response?.suggestedFilename ?? download.fileName
			let destinationURL = customTempDir.appendingPathComponent(suggestedFileName)
			
			try FileManager.default.removeFileIfNeeded(at: destinationURL)
			try FileManager.default.moveItem(at: location, to: destinationURL)
			
			try handlePachageFile(url: destinationURL, dl: download)
		} catch {
			print("Error handling downloaded file: \(error.localizedDescription)")
			if download.autoInstall { OneTapInstaller.shared.fail(error.localizedDescription) }
		}
	}
	
	func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
		guard let download = getDownloadTask(by: downloadTask) else { return }
		
		DispatchQueue.main.async {
			download.progress = totalBytesExpectedToWrite > 0
			? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
			: 0
			if totalBytesWritten > download.bytesDownloaded { download.retryCount = 0 }
			download.bytesDownloaded = totalBytesWritten
			download.totalBytes = totalBytesExpectedToWrite
			
			if download.autoInstall {
				OneTapInstaller.shared.updateDownload(written: totalBytesWritten, total: totalBytesExpectedToWrite)
			}
			
			#if !targetEnvironment(macCatalyst)
			if #available(iOS 26.0, *) {
				BackgroundTaskManager.shared.updateProgress(for: download.id, progress: download.overallProgress)
			}
			#endif
		}
	}
	
	func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
		guard
			let error,
			let downloadTask = task as? URLSessionDownloadTask,
			let download = getDownloadTask(by: downloadTask)
		else {
			return
		}
		
		DispatchQueue.main.async {
			// One-tap downloads survive a flaky connection: a dropped or timed-out transfer is
			// retried automatically (resuming from what was already saved) instead of leaving
			// the person looking at a frozen spinner.
			let nsError = error as NSError
			let isCancelled = nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
			
			if
				download.autoInstall,
				!isCancelled,
				download.retryCount < 4,
				self.getDownloadIndex(by: download.id) != nil
			{
				download.retryCount += 1
				download.resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
				
				DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
					// the person may have cancelled while we were waiting
					guard self.getDownloadIndex(by: download.id) != nil else { return }
					self.resumeDownload(download)
				}
				return
			}
			
			if let index = self.getDownloadIndex(by: download.id) {
				self.downloads.remove(at: index)
			}
			
			if download.autoInstall {
				let message: String = (nsError.domain == NSURLErrorDomain && !isCancelled)
					? String.localized("Download interrupted. Check your connection and try again.")
					: error.localizedDescription
				OneTapInstaller.shared.fail(message)
			}
		}
	}
	
	// Called once every queued delegate callback for the background session has
	// been delivered, after iOS relaunches/wakes the app to hand off a finished
	// background download. Must call the stored system completion handler (set
	// by AppDelegate) or the app stays frozen in the background needlessly.
	func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
		DispatchQueue.main.async {
			self.backgroundCompletionHandler?()
			self.backgroundCompletionHandler = nil
		}
	}
}
