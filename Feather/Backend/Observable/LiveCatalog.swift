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
	private var _lastForced = Date.distantPast
	private var _ticks = 0

	private init() {}

	/// Call once when the store starts (and again whenever it comes back to the foreground).
	func start() {
		_task?.cancel()
		if Date().timeIntervalSince(_lastForced) > 60 { _stamp = nil }
		_task = Task { [weak self] in
			// the app is not "active" yet at the very moment it returns
			try? await Task.sleep(nanoseconds: 600_000_000)
			while !Task.isCancelled {
				await self?.poll()
				await self?._refreshPages()
				try? await Task.sleep(nanoseconds: 15_000_000_000)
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

	/// notifications every 30 s, the Home sections and banners every minute
	@MainActor
	private func _refreshPages() async {
		guard UIApplication.shared.applicationState == .active else { return }
		_ticks += 1
		if _ticks % 2 == 1 { await AppNotificationCenter.shared.refresh() }
		if _ticks % 4 == 1 {
			await HomeLayoutStore.shared.refresh()
			await TabBannersStore.shared.refresh()
		}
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
		// opening / returning to the store always takes a fresh copy (the cached one can be hours old)
		let stale = previous == nil || Date().timeIntervalSince(_lastForced) > 600
		guard force || stale || previous != stamp else { return }
		_lastForced = Date()

		await _reload()
	}

	private func _reload() async {
		await MainActor.run {
			guard UIApplication.shared.applicationState == .active else { return }
			Task { await SourcesViewModel.shared.silentRefresh(Storage.shared.getSources()) }
		}
	}
}
