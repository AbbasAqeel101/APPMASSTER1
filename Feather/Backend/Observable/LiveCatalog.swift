//
//  LiveCatalog.swift
//  AppMaster
//
//  Keeps the store's app list live while the store is open: every 30 seconds a tiny request
//  (app-latest?stamp=1) tells whether the dashboard changed anything (a new version approved,
//  an app added...). Only then the catalog is downloaded again - silently, with no flicker -
//  so the green "New update" badge shows up at once instead of after reopening the store.
//

import Foundation
import UIKit

final class LiveCatalog: @unchecked Sendable {
	static let shared = LiveCatalog()

	private static let stampURL = "https://feed.appmaster.app/functions/v1/app-latest?stamp=1"
	private static let backupURL = "https://seemtaruyoixqdfdqwfv.supabase.co/functions/v1/app-latest?stamp=1"

	private var _stamp: String?
	private var _task: Task<Void, Never>?
	private var _busy = false

	private init() {}

	/// Call once when the store starts (and again whenever it comes back to the foreground).
	func start() {
		_task?.cancel()
		_task = Task { [weak self] in
			while !Task.isCancelled {
				await self?.poll()
				try? await Task.sleep(nanoseconds: 30_000_000_000)
			}
		}
	}

	func stop() {
		_task?.cancel()
		_task = nil
	}

	/// Right now (e.g. when the store comes back to the foreground): check without waiting for the next tick.
	func pollNow() {
		Task { await poll() }
	}

	private func _fetchStamp(_ base: String) async -> String? {
		guard let url = URL(string: base + "&t=\(Int(Date().timeIntervalSince1970))") else { return nil }
		var request = URLRequest(url: url)
		request.cachePolicy = .reloadIgnoringLocalCacheData
		request.timeoutInterval = 10
		guard let (data, response) = try? await URLSession.shared.data(for: request),
			  (response as? HTTPURLResponse)?.statusCode == 200,
			  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
		return json["stamp"] as? String
	}

	private func poll(force: Bool = false) async {
		let isActive = await MainActor.run { UIApplication.shared.applicationState == .active }
		guard !_busy, isActive else { return }
		_busy = true
		defer { _busy = false }

		var value = await _fetchStamp(Self.stampURL)
		if value == nil { value = await _fetchStamp(Self.backupURL) }
		guard let stamp = value else { return }

		let previous = _stamp
		_stamp = stamp
		// the first answer only records what the catalog already shows
		guard force || (previous != nil && previous != stamp) else { return }

		await MainActor.run {
			Task { await SourcesViewModel.shared.silentRefresh(Storage.shared.getSources()) }
		}
	}
}
