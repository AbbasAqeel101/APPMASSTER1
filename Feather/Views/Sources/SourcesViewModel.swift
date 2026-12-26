//
//  SourcesViewModel.swift
//  Feather
//
//  Created by samara on 30.04.2025.
//

import Foundation
import AltSourceKit
import SwiftUI
import NimbleJSON
import Nuke
import NukeUI

// MARK: - App Store backgrounds (hero images)
/// The background of an app page is downloaded BEFORE the page is opened: as soon as the catalog
/// is on screen, every background is fetched quietly (3 at a time) into the image cache, so the
/// page shows it at once. The page uses the very same request, so it hits that cache.
enum HeroImages {
	/// width in points: about the screen width, so the picture is small to decode and sharp enough
	static let width: CGFloat = 430

	static func request(_ url: URL) -> ImageRequest {
		var request = ImageRequest(url: url, processors: [.resize(width: width)])
		request.priority = .normal
		return request
	}

	private static let _lock = NSLock()
	private static var _queued = Set<URL>()

	private static func _date(_ app: ASRepository.App) -> Date {
		if let updated = app.realUpdateDate { return updated }
		return app.addedAt?.date ?? Date.distantPast
	}

	static func prefetch(_ repositories: [ASRepository]) {
		var fresh: [URL] = []
		_lock.lock()
		// only the newest apps: fetching every background at once made the store heavy
		for repo in repositories {
			let newest = repo.apps.filter { $0.heroURL != nil }
				.sorted { _date($0) > _date($1) }
				.prefix(60)
			for app in newest {
				if let url = app.heroURL, _queued.insert(url).inserted { fresh.append(url) }
			}
		}
		_lock.unlock()
		guard !fresh.isEmpty else { return }

		let queue = _URLQueue(fresh)
		Task.detached(priority: .utility) {
			// let the home screen load first
			try? await Task.sleep(nanoseconds: 8_000_000_000)
			await withTaskGroup(of: Void.self) { group in
				for _ in 0..<2 {
					group.addTask {
						while let url = queue.next() {
							await HeroImages._load(url)
						}
					}
				}
			}
		}
	}

	private final class _URLQueue: @unchecked Sendable {
		private let _lock = NSLock()
		private var _items: [URL]
		init(_ items: [URL]) { _items = items.reversed() }
		func next() -> URL? {
			_lock.lock(); defer { _lock.unlock() }
			return _items.popLast()
		}
	}

	private static func _load(_ url: URL) async {
		var lowPriority = HeroImages.request(url)
		lowPriority.priority = .low
		let job = lowPriority
		await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
			ImagePipeline.shared.loadImage(with: job) { _ in continuation.resume() }
		}
	}
}

// MARK: - Class
final class SourcesViewModel: ObservableObject {
	static let shared = SourcesViewModel()
	
	typealias RepositoryDataHandler = Result<ASRepository, Error>
	
	private let _dataService = NBFetchService()
	
	var isFinished = true
	/// bumped on every catalog change, so screens can cache what they derive from it
	private(set) var revision = 0
	@Published var sources: [AltSource: ASRepository] = [:] {
		didSet {
			revision &+= 1
			HeroImages.prefetch(Array(sources.values))
		}
	}
	
	// MARK: Disk cache
	//
	// AppMaster: the last downloaded copy of every source is kept on the device. The store shows
	// it at once when it opens (no empty screen while the network answers) and the fresh copy is
	// downloaded in the background and replaces it silently.

	private static func _cacheFile(for url: URL) -> URL? {
		var key = url
		if var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
			components.queryItems = components.queryItems?.filter { $0.name != "fresh" && $0.name != "t" }
			key = components.url ?? url
		}
		// FNV-1a: the same name on every launch (String.hashValue changes between launches)
		var hash: UInt64 = 14695981039346656037
		for byte in key.absoluteString.utf8 {
			hash ^= UInt64(byte)
			hash = hash &* 1099511628211
		}
		guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
		let folder = base.appendingPathComponent("AppMasterFeeds", isDirectory: true)
		try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		return folder.appendingPathComponent(String(hash, radix: 16) + ".json")
	}

	private static func _readCache(_ url: URL) -> ASRepository? {
		guard let file = _cacheFile(for: url), let data = try? Data(contentsOf: file) else { return nil }
		return try? JSONDecoder().decode(ASRepository.self, from: data)
	}

	private static func _writeCache(_ data: Data, for url: URL) {
		guard let file = _cacheFile(for: url) else { return }
		try? data.write(to: file, options: .atomic)
	}

	private static let _session: URLSession = {
		let config = URLSessionConfiguration.default
		// v59: the store's catalog is built on the server when its cache is cold (up to ~20 s). A 12 s limit made
		// the store give up and ask again (starting the same heavy build again and again): that was the long
		// black screen. It now waits for the first answer instead.
		config.timeoutIntervalForRequest = 35
		config.timeoutIntervalForResource = 120
		config.requestCachePolicy = .reloadIgnoringLocalCacheData
		return URLSession(configuration: config)
	}()

	/// Downloads one source (up to 4 tries, so one slow/hung connection never leaves the store
	/// on a black screen); the raw answer is kept on disk when it is a valid repository.
	private static func _download(_ url: URL, cacheKey: URL, attempts: Int = 3, skipUnchanged: Bool = false) async -> ASRepository? {
		for attempt in 0..<attempts {
			if Task.isCancelled || TrafficGuard.isCapturing { return nil }
			// AppMaster v62: the store feed comes from Cloudflare first; any failure falls back to Supabase
			let mirror = attempt == 0 ? Self._mirror(url) : nil
			var request = URLRequest(url: mirror ?? url)
			request.timeoutInterval = mirror == nil ? 35 : 12
			if let (data, response) = try? await _session.data(for: request),
			   (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true {
				// same bytes as the copy already on screen: no decoding, no redraw
				if skipUnchanged, let file = _cacheFile(for: cacheKey), (try? Data(contentsOf: file)) == data { return nil }
				if let repo = try? JSONDecoder().decode(ASRepository.self, from: data) {
					_writeCache(data, for: cacheKey)
					return repo
				}
			}
			if attempt < attempts - 1 {
				try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * 1_000_000_000)
			}
		}
		return nil
	}

	private static func _mirror(_ url: URL) -> URL? {
		guard url.host == "seemtaruyoixqdfdqwfv.supabase.co",
			  url.lastPathComponent == "app-catalog-feed" else { return nil }
		return URL(string: "https://feed.appmaster.app/functions/v1/app-catalog-feed")
	}

	/// AppMaster v59: while the intro / activation screens are on screen the catalog is already being
	/// downloaded and saved on the device, so the store opens with its content instead of a spinner.
	nonisolated static func warmUpCache() async {
		var urls: [URL] = []
		for _ in 0..<20 {
			urls = await MainActor.run { Storage.shared.getSources().compactMap { $0.sourceURL } }
			if !urls.isEmpty { break }
			try? await Task.sleep(nanoseconds: 500_000_000)
		}
		await withTaskGroup(of: Void.self) { group in
			for url in urls {
				group.addTask { _ = await Self._download(url, cacheKey: url) }
			}
		}
	}

	func fetchSources(_ sources: FetchedResults<AltSource>, refresh: Bool = false, batchSize: Int = 4) async {
		guard isFinished else { return }

		// everything is already on screen: nothing to do (unless the person pulled to refresh)
		if !refresh, sources.allSatisfy({ self.sources[$0] != nil }) { return }

		// isfinished is used to prevent multiple fetches at the same time
		isFinished = false
		defer { isFinished = true }

		let sourcesArray = Array(sources)

		// 1) the copy saved on the device appears immediately (decoded OFF the main thread, so the
		//    screen never freezes while a big catalog is read)
		let pending: [(AltSource, URL)] = await MainActor.run {
			sourcesArray.compactMap { source in
				guard self.sources[source] == nil, let url = source.sourceURL else { return nil }
				return (source, url)
			}
		}
		for (source, url) in pending {
			let cached = await Task.detached(priority: .userInitiated) { Self._readCache(url) }.value
			if let cached {
				await MainActor.run {
					if self.sources[source] == nil { self.sources[source] = cached }
				}
			}
		}

		// 2) the fresh copy replaces it as soon as it arrives (all sources at the same time; a
		//    source that fails keeps what it had - nothing is cleared)
		await withTaskGroup(of: (AltSource, ASRepository?).self) { group in
			for source in sourcesArray {
				guard let url = source.sourceURL else { continue }
				group.addTask { (source, await Self._download(url, cacheKey: url)) }
			}
			for await (source, repo) in group {
				if let repo {
					await MainActor.run { self.sources[source] = repo }
				}
			}
		}
	}

	/// AppMaster: downloads the sources again WITHOUT clearing what is on screen (no spinner, no
	/// flicker). The store's own feed is asked to skip its server cache. A source that fails to
	/// load keeps its previous content.
	@MainActor
	func silentRefresh(_ list: [AltSource]) async {
		for source in list {
			guard var url = source.sourceURL else { continue }
			if url.absoluteString.contains("app-catalog-feed"),
			   var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
				var items = components.queryItems ?? []
				items.removeAll { $0.name == "fresh" || $0.name == "t" }
				items.append(URLQueryItem(name: "fresh", value: "1"))
				items.append(URLQueryItem(name: "t", value: String(Int(Date().timeIntervalSince1970))))
				components.queryItems = items
				url = components.url ?? url
			}
			let cacheKey = source.sourceURL ?? url
			let fetched = await Self._download(url, cacheKey: cacheKey, skipUnchanged: sources[source] != nil)
			if let fetched {
				sources[source] = fetched
			}
		}
	}
}
