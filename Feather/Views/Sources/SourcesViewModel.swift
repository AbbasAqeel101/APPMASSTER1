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

	static func prefetch(_ repositories: [ASRepository]) {
		var fresh: [URL] = []
		_lock.lock()
		for repo in repositories {
			for app in repo.apps {
				if let url = app.heroURL, _queued.insert(url).inserted { fresh.append(url) }
			}
		}
		_lock.unlock()
		guard !fresh.isEmpty else { return }

		let queue = _URLQueue(fresh)
		Task.detached(priority: .utility) {
			// let the home screen load first
			try? await Task.sleep(nanoseconds: 1_500_000_000)
			await withTaskGroup(of: Void.self) { group in
				for _ in 0..<3 {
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
	@Published var sources: [AltSource: ASRepository] = [:] {
		didSet { HeroImages.prefetch(Array(sources.values)) }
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

	/// Downloads one source; the raw answer is kept on disk when it is a valid repository.
	private static func _download(_ url: URL, cacheKey: URL) async -> ASRepository? {
		var request = URLRequest(url: url)
		request.timeoutInterval = 40
		guard let (data, response) = try? await URLSession.shared.data(for: request),
			  (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
			  let repo = try? JSONDecoder().decode(ASRepository.self, from: data) else { return nil }
		_writeCache(data, for: cacheKey)
		return repo
	}

	func fetchSources(_ sources: FetchedResults<AltSource>, refresh: Bool = false, batchSize: Int = 4) async {
		guard isFinished else { return }

		// everything is already on screen: nothing to do (unless the person pulled to refresh)
		if !refresh, sources.allSatisfy({ self.sources[$0] != nil }) { return }

		// isfinished is used to prevent multiple fetches at the same time
		isFinished = false
		defer { isFinished = true }

		let sourcesArray = Array(sources)

		// 1) the copy saved on the device appears immediately
		await MainActor.run {
			for source in sourcesArray where self.sources[source] == nil {
				if let url = source.sourceURL, let cached = Self._readCache(url) {
					self.sources[source] = cached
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
			let fetched = await Self._download(url, cacheKey: cacheKey)
			if let fetched {
				sources[source] = fetched
			}
		}
	}
}
