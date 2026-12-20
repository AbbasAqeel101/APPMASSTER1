//
//  ServerSigner.swift
//  AppMaster
//
//  Large apps (500 MB and more) are signed on the platform's signing server instead of the
//  device: the store never downloads the IPA, it asks the Supabase function `store-sign`
//  (which checks the subscription and holds the API secret), waits for the job and opens the
//  iOS install prompt with the link the server returns.
//
//  If anything is not available (function not configured, no certificate, app not in the
//  store, no network...) `fallback` runs and the old on-device path continues.
//

import Foundation
import UIKit

enum ServerSigner {
	private static let _endpoint = URL(string: "https://seemtaruyoixqdfdqwfv.supabase.co/functions/v1/store-sign")!
	private static let _maxWait: TimeInterval = 40 * 60

	private struct _Reply {
		var ok = false
		var reason: String?
		var id: String?
		var status: String?
		var installURL: String?
		var error: String?
	}

	static func run(download: Download, fallback: @escaping () -> Void) {
		guard let session = StoreGate.sessionID else { fallback(); return }
		let id = download.id
		let name = download.displayName
		let ipa = download.url.absoluteString

		Task.detached(priority: .userInitiated) {
			let started = await _call(["action": "start", "session": session, "ipa_url": ipa])

			guard started.ok, let job = started.id else {
				await MainActor.run {
					if started.reason == "busy" {
						_abort(id, String.localized("The signing server is busy. Try again in a minute."))
					} else {
						fallback()
					}
				}
				return
			}

			await MainActor.run {
				guard DownloadManager.shared.getDownloadIndex(by: id) != nil else { return }
				download.isLarge = true
				OneTapInstaller.shared.beginServerSigning(name: name)
			}

			let deadline = Date().addingTimeInterval(_maxWait)
			var failures = 0
			while Date() < deadline {
				try? await Task.sleep(nanoseconds: 3_000_000_000)
				// cancelled by the person
				let alive = await MainActor.run { DownloadManager.shared.getDownloadIndex(by: id) != nil }
				if !alive { return }

				let reply = await _call(["action": "status", "session": session, "id": job])
				guard reply.ok else {
					failures += 1
					if failures >= 10 {
						await MainActor.run { _abort(id, String.localized("Lost the connection to the signing server.")) }
						return
					}
					continue
				}
				failures = 0

				switch reply.status {
				case "done":
					guard let link = _installLink(reply.installURL) else {
						await MainActor.run { _abort(id, String.localized("The signing server returned no install link.")) }
						return
					}
					await MainActor.run {
						DownloadManager.shared.downloads.removeAll { $0.id == id }
						OneTapInstaller.shared.serverSigningFinished(name: name, installURL: link)
					}
					return
				case "error":
					let detail = reply.error ?? ""
					await MainActor.run { _abort(id, detail.isEmpty ? String.localized("Signing failed on the server.") : detail) }
					return
				default:
					continue // queued / preparing / downloading / signing
				}
			}
			await MainActor.run { _abort(id, String.localized("Signing took too long. Try again.")) }
		}
	}

	// MARK: Helpers

	@MainActor
	private static func _abort(_ id: String, _ message: String) {
		DownloadManager.shared.downloads.removeAll { $0.id == id }
		OneTapInstaller.shared.fail(message)
	}

	/// The server may return the itms-services link itself or the https manifest URL.
	private static func _installLink(_ raw: String?) -> URL? {
		guard let raw, !raw.isEmpty else { return nil }
		if raw.hasPrefix("itms-services://") { return URL(string: raw) }
		guard raw.hasPrefix("https://"),
			  let encoded = raw.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return nil }
		return URL(string: "itms-services://?action=download-manifest&url=\(encoded)")
	}

	private static func _call(_ body: [String: String]) async -> _Reply {
		var request = URLRequest(url: _endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
		request.httpMethod = "POST"
		request.setValue("application/json", forHTTPHeaderField: "Content-Type")
		request.httpBody = try? JSONSerialization.data(withJSONObject: body)

		guard
			let (data, response) = try? await URLSession.shared.data(for: request),
			let status = (response as? HTTPURLResponse)?.statusCode, status == 200,
			let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
		else { return _Reply(reason: "network") }

		return _Reply(
			ok: (json["ok"] as? Bool) == true,
			reason: json["reason"] as? String,
			id: json["id"] as? String,
			status: json["status"] as? String,
			installURL: json["install_url"] as? String,
			error: json["error"] as? String
		)
	}
}
