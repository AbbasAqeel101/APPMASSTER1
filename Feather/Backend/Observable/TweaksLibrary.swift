//
//  TweaksLibrary.swift
//  AppMaster
//
//  The "Modifications" (التعديلات) library: dylibs/debs that the owner uploads from the
//  dashboard (Apps management > رفع دايلب) together with a short description.
//
//  The dashboard saves them as ONE app_settings row "tweaks_library" (JSON text):
//    [{ "id", "name", "description", "url", "active", "created" }, ...]
//  The store reads that row with the public key (same way the update-alert settings are
//  read), keeps a copy for offline use, and offers every tweak:
//    - in Profile > Features > Modifications        (read + download to the device)
//    - in Customize > Tweaks                         (pick it to be injected on install)
//

import SwiftUI
import UIKit
import NimbleViews
import NimbleExtensions

// MARK: - Model
struct StoreTweak: Identifiable, Equatable {
	let id: String
	let name: String
	let details: String
	let url: URL

	/// Name of the file once it is on the device (always ends with .dylib or .deb).
	var fileName: String {
		var ext = url.pathExtension.lowercased()
		if ext != "dylib" && ext != "deb" { ext = "dylib" }

		let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
		var base = ""
		for scalar in name.unicodeScalars {
			base.unicodeScalars.append(allowed.contains(scalar) ? scalar : "_")
		}
		base = base.trimmingCharacters(in: CharacterSet(charactersIn: "_."))
		if base.isEmpty { base = "tweak-" + String(id.suffix(4)) }
		return base + "." + ext
	}
}

// MARK: - Library
final class TweaksLibrary: ObservableObject {
	static let shared = TweaksLibrary()

	@Published private(set) var items: [StoreTweak] = []
	@Published private(set) var isLoading = false
	@Published private(set) var loadFailed = false
	/// ids of the tweaks that are being downloaded right now
	@Published private(set) var busy: Set<String> = []

	private static let settingsURL = URL(string: "https://seemtaruyoixqdfdqwfv.supabase.co/rest/v1/app_settings?key=eq.tweaks_library&select=value")!
	private static let anonKey = "sb_publishable_9_H2pUoJ1HTBhYnBR2bsRA_fR0L66s3"
	private static let cacheKey = "AppMaster.tweaksLibraryCache"

	init() {
		if
			let data = UserDefaults.standard.data(forKey: Self.cacheKey),
			let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
		{
			items = Self.make(array)
		}
	}

	// MARK: Fetch
	@MainActor
	func refresh() async {
		guard !isLoading else { return }
		isLoading = true
		defer { isLoading = false }

		var request = URLRequest(url: Self.settingsURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
		request.setValue(Self.anonKey, forHTTPHeaderField: "apikey")
		request.setValue("Bearer \(Self.anonKey)", forHTTPHeaderField: "Authorization")

		guard
			let response = try? await URLSession.shared.data(for: request),
			let http = response.1 as? HTTPURLResponse, http.statusCode == 200,
			let rows = try? JSONSerialization.jsonObject(with: response.0) as? [[String: Any]]
		else {
			loadFailed = true
			return
		}

		loadFailed = false
		let array = Self.parseValue(rows.first?["value"])
		items = Self.make(array)
		if let data = try? JSONSerialization.data(withJSONObject: array) {
			UserDefaults.standard.set(data, forKey: Self.cacheKey)
		}
		prefetch()
	}

	/// The dashboard stores JSON text; a jsonb column would hand back the array itself.
	private static func parseValue(_ value: Any?) -> [[String: Any]] {
		if
			let text = value as? String,
			let data = text.data(using: .utf8),
			let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
		{
			return array
		}
		return (value as? [[String: Any]]) ?? []
	}

	private static func make(_ array: [[String: Any]]) -> [StoreTweak] {
		array.compactMap { entry in
			guard
				(entry["active"] as? Bool) != false,
				let id = entry["id"] as? String,
				let name = entry["name"] as? String,
				let link = entry["url"] as? String,
				let url = URL(string: link),
				url.scheme?.lowercased() == "https"
			else { return nil }
			let details = (entry["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
			return StoreTweak(id: id, name: name, details: details, url: url)
		}
	}

	// MARK: Download
	/// Every modification is downloaded ONCE in the background (right after the list loads) and kept
	/// in the caches folder, so picking one in Customize copies a local file: instant.
	private static var _cacheRoot: URL {
		FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
			.appendingPathComponent("TweakCache", isDirectory: true)
	}

	/// Stable (does not change between launches) short hash of the file address, so an updated
	/// upload (new address) is downloaded again.
	private static func _stableHash(_ text: String) -> String {
		var hash: UInt64 = 0xcbf29ce484222325
		for byte in text.utf8 {
			hash ^= UInt64(byte)
			hash = hash &* 0x100000001b3
		}
		return String(hash, radix: 16)
	}

	private static func _cachedFile(for tweak: StoreTweak) -> URL {
		_cacheRoot
			.appendingPathComponent("\(tweak.id)-\(_stableHash(tweak.url.absoluteString))", isDirectory: true)
			.appendingPathComponent(tweak.fileName)
	}

	/// Downloads the tweak into the cache (does nothing when it is already there).
	private static func _fillCache(_ tweak: StoreTweak) async {
		let file = _cachedFile(for: tweak)
		if FileManager.default.fileExists(atPath: file.path) { return }
		guard let result = try? await URLSession.shared.download(from: tweak.url) else { return }
		let temp = result.0
		if let http = result.1 as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
			try? FileManager.default.removeItem(at: temp)
			return
		}
		try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
		if (try? FileManager.default.moveItem(at: temp, to: file)) == nil {
			try? FileManager.default.removeItem(at: temp)
		}
	}

	/// Downloads what is missing and deletes the cached files of removed / replaced modifications.
	func prefetch() {
		let current = items
		Task.detached(priority: .utility) {
			for tweak in current { await Self._fillCache(tweak) }

			let keep = Set(current.map { Self._cachedFile(for: $0).deletingLastPathComponent().lastPathComponent })
			let folders = (try? FileManager.default.contentsOfDirectory(at: Self._cacheRoot, includingPropertiesForKeys: nil)) ?? []
			for folder in folders where !keep.contains(folder.lastPathComponent) {
				try? FileManager.default.removeItem(at: folder)
			}
		}
	}

	/// Returns the file in a fresh temporary folder (named like the tweak). Comes from the cache
	/// when it is there; otherwise it is downloaded now (and kept for next time).
	@MainActor
	func download(_ tweak: StoreTweak) async throws -> URL {
		let directory = FileManager.default.temporaryDirectory
			.appendingPathComponent("TweakDL_\(UUID().uuidString)", isDirectory: true)
		let destination = directory.appendingPathComponent(tweak.fileName)

		let cached = Self._cachedFile(for: tweak)
		if FileManager.default.fileExists(atPath: cached.path) {
			try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
			try FileManager.default.copyItem(at: cached, to: destination)
			return destination
		}

		busy.insert(tweak.id)
		defer { busy.remove(tweak.id) }

		let (temp, response) = try await URLSession.shared.download(from: tweak.url)
		if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
			throw URLError(.badServerResponse)
		}

		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
		// keep a copy for next time, then hand the file over
		try? FileManager.default.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
		try? FileManager.default.copyItem(at: temp, to: cached)
		try FileManager.default.moveItem(at: temp, to: destination)
		return destination
	}

	/// Download button: fetches the file, then opens the iOS "save to Files" sheet.
	@MainActor
	func saveToDevice(_ tweak: StoreTweak) {
		guard !busy.contains(tweak.id) else { return }
		Task {
			do {
				let file = try await download(tweak)
				let picker = UIDocumentPickerViewController(forExporting: [file], asCopy: true)
				UIApplication.topViewController()?.present(picker, animated: true)
			} catch {
				UIAlertController.showAlertWithOk(
					title: .localized("Download failed"),
					message: error.localizedDescription
				)
			}
		}
	}
}

// MARK: - Description that is cut after a few lines and opens fully when tapped
private struct TweakTextHeightKey: PreferenceKey {
	static var defaultValue: CGFloat = 0
	static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct TweakFullHeightKey: PreferenceKey {
	static var defaultValue: CGFloat = 0
	static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct TweakDescriptionText: View {
	let text: String
	var lineLimit: Int = 2

	@State private var _expanded = false
	@State private var _shownHeight: CGFloat = 0
	@State private var _fullHeight: CGFloat = 0

	private var _isCut: Bool { _fullHeight > _shownHeight + 1 }

	var body: some View {
		VStack(alignment: .leading, spacing: 4) {
			Text(text)
				.font(AppFont.footnote)
				.foregroundStyle(.secondary)
				.lineLimit(_expanded ? nil : lineLimit)
				.fixedSize(horizontal: false, vertical: true)
				.frame(maxWidth: .infinity, alignment: .leading)
				.background(
					GeometryReader { proxy in
						Color.clear.preference(key: TweakTextHeightKey.self, value: proxy.size.height)
					}
				)
				// the same text with no line limit, only to learn whether the limit cuts it
				.background(
					Text(text)
						.font(AppFont.footnote)
						.fixedSize(horizontal: false, vertical: true)
						.frame(maxWidth: .infinity, alignment: .leading)
						.hidden()
						.background(
							GeometryReader { proxy in
								Color.clear.preference(key: TweakFullHeightKey.self, value: proxy.size.height)
							}
						)
				)
				.onPreferenceChange(TweakTextHeightKey.self) { _shownHeight = $0 }
				.onPreferenceChange(TweakFullHeightKey.self) { _fullHeight = $0 }

			if _isCut || _expanded {
				Text(_expanded ? .localized("Less") : .localized("More"))
					.font(AppFont.caption)
					.foregroundColor(.accentColor)
			}
		}
		.contentShape(Rectangle())
		.onTapGesture {
			guard _isCut || _expanded else { return }
			withAnimation { _expanded.toggle() }
		}
	}
}

// MARK: - File icon (the same look as an "exec" file in the Files app)
struct ExecFileIcon: View {
	var size: CGFloat = 38

	var body: some View {
		ZStack(alignment: .topLeading) {
			RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
				.fill(LinearGradient(
					colors: [Color(white: 0.17), Color(white: 0.06)],
					startPoint: .top,
					endPoint: .bottom
				))
			RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
				.strokeBorder(
					LinearGradient(
						colors: [Color.white.opacity(0.32), Color.white.opacity(0.04)],
						startPoint: .top,
						endPoint: .bottom
					),
					lineWidth: 0.8
				)
			Text(verbatim: "exec")
				.font(.system(size: size * 0.27, weight: .semibold, design: .monospaced))
				.tracking(0.6)
				.foregroundStyle(Color(red: 0.19, green: 0.82, blue: 0.35))
				.padding(.top, size * 0.2)
				.padding(.leading, size * 0.13)
		}
		.frame(width: size, height: size)
		// the Latin word keeps the same place in the Arabic layout
		.environment(\.layoutDirection, .leftToRight)
	}
}
