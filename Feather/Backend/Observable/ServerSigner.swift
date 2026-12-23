//
//  ServerSigner.swift
//  AppMaster
//
//  Every one-tap install is signed on the platform's signing server instead of the
//  device: the store never downloads the IPA, it asks the Supabase function `store-sign`
//  (which checks the subscription and holds the API secret), waits for the job and opens the
//  iOS install prompt with the link the server returns.
//
//  If the server can't take the job the person is told to contact support.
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

	/// The customize options in the shape the server expects (icon as ready PNG sizes).
	private static func _payload(_ custom: OneTapInstaller.ServerCustomization) -> [String: Any] {
		var out: [String: Any] = [:]
		if let value = custom.identifier { out["bundle_id"] = value }
		if let value = custom.name { out["name"] = value }
		if let value = custom.version { out["version"] = value }
		if let icon = custom.icon {
			var icons: [String: String] = [:]
			for side in [120, 152, 180] {
				let format = UIGraphicsImageRendererFormat()
				format.scale = 1
				let size = CGSize(width: side, height: side)
				let data = UIGraphicsImageRenderer(size: size, format: format).pngData { _ in
					icon.draw(in: CGRect(origin: .zero, size: size))
				}
				icons["\(side)"] = data.base64EncodedString()
			}
			out["icons"] = icons
		}
		return out
	}

	static func run(download: Download, custom: OneTapInstaller.ServerCustomization? = nil) {
		let id = download.id
		let name = download.displayName
		let ipa = download.url.absoluteString
		let failed = String.localized("Server request error. Contact support.")
		// shown on the tap itself, before anything goes over the network
		download.isLarge = true
		OneTapInstaller.shared.beginServerSigning(name: name)
		let customBody = custom.map { _payload($0) }

		guard let session = StoreGate.sessionID else {
			DispatchQueue.main.async { _abort(id, failed) }
			return
		}

		Task.detached(priority: .userInitiated) {
			var body: [String: Any] = ["action": "start", "session": session, "ipa_url": ipa, "early": true]
			if let customBody { body["custom"] = customBody }
			let started = await _call(body)

			guard started.ok, let job = started.id else {
				await MainActor.run {
					guard DownloadManager.shared.getDownloadIndex(by: id) != nil else { return }
					_abort(id, started.reason == "busy" ? String.localized("The signing server is busy. Try again in a minute.") : failed)
				}
				return
			}

			// the server already knows what it will deliver: show the iOS prompt right now,
			// iOS waits for the file while the server downloads and signs it
			var prompted = false
			if let link = _installLink(started.installURL) {
				prompted = await MainActor.run { () -> Bool in
					guard
						DownloadManager.shared.getDownloadIndex(by: id) != nil,
						UIApplication.shared.applicationState == .active
					else { return false }
					UIApplication.shared.open(link)
					// AppMaster v68: the prompt is coming up, so the button goes back to "Get";
					// the toast keeps reporting until the server has finished
					DownloadManager.shared.downloads.removeAll { $0.id == id }
					// cosmetic: "Signing finished" shows with the prompt, the server carries on by itself
					OneTapInstaller.shared.showSigned(name: name)
					return true
				}
			}

			let deadline = Date().addingTimeInterval(_maxWait)
			var failures = 0
			while Date() < deadline {
				try? await Task.sleep(nanoseconds: 3_000_000_000)
				// cancelled by the person
				if !prompted {
					let alive = await MainActor.run { DownloadManager.shared.getDownloadIndex(by: id) != nil }
					if !alive { return }
				}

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
					if prompted {
						await MainActor.run { OneTapInstaller.shared.serverDeliveryReady() }
						return
					}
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

	private static func _call(_ body: [String: Any]) async -> _Reply {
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
