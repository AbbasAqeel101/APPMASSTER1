//
//  Server.swift
//  feather
//
//  Created by samara on 22.08.2024.
//  Copyright © 2024 Lakr Aream. All Rights Reserved.
//  ORIGINALLY LICENSED UNDER GPL-3.0, MODIFIED FOR USE FOR FEATHER
//

import Foundation
import Vapor
import NIOSSL
import NIOTLS
import SwiftUI
import IDeviceSwift

// MARK: - Class
class ServerInstaller: Identifiable, ObservableObject {
	let id = UUID()
	let port = Int.random(in: 4000...8000)
	private var _needsShutdown = false
	
	var packageUrl: URL?
	var app: AppInfoPresentable
	@ObservedObject var viewModel: InstallerStatusViewModel
	private var _server: Application?

	init(app: AppInfoPresentable, viewModel: InstallerStatusViewModel) throws {
		self.app = app
		self.viewModel = viewModel
		try _setup()
		try _configureRoutes()
		try _server?.server.start()
		_needsShutdown = true
	}
	
	deinit {
		_shutdownServer()
	}
	
	private func _setup() throws {
		self._server = try? setupApp(port: port)
	}
		
	private func _configureRoutes() throws {
		_server?.get("*") { [weak self] req async -> Response in
			guard let self else { return Response(status: .badGateway) }
			switch req.url.path {
			case plistEndpoint.path:
				self._updateStatus(.sendingManifest)
				return Response(status: .ok, version: req.version, headers: [
					"Content-Type": "text/xml",
				], body: .init(data: installManifestData))
			case displayImageSmallEndpoint.path:
				// AppMaster: the icon of the app being installed (the placeholder on the Home Screen
				// used to show the store's logo until the install finished)
				let small = await self._appIconPNG(180) ?? self.displayImageSmallData
				return Response(status: .ok, version: req.version, headers: [
					"Content-Type": "image/png",
				], body: .init(data: small))
			case displayImageLargeEndpoint.path:
				let large = await self._appIconPNG(512) ?? self.displayImageLargeData
				return Response(status: .ok, version: req.version, headers: [
					"Content-Type": "image/png",
				], body: .init(data: large))
			case payloadEndpoint.path:
				// AppMaster-wait: the iOS install prompt can open before the app is signed.
				self._updateStatus(.sendingPayload) // AppMaster-status: iOS asked for the IPA (prompt accepted)
				// Hold the IPA request until the package is ready (up to 10 minutes).
				var waited = 0
				while self.packageUrl == nil && waited < 1200 {
					try? await Task.sleep(nanoseconds: 500_000_000)
					waited += 1
				}
				guard let packageUrl = self.packageUrl else {
					return Response(status: .notFound)
				}
				
				self._updateStatus(.sendingPayload)
				
				return req.fileio.streamFile(
					at: packageUrl.path
				) { result in
					switch result {
					case .success:
						self._updateStatus(.installing)
					case .failure(let error):
						self._updateStatus(.broken(error))
					}

				}
			case "/install":
				var headers = HTTPHeaders()
				headers.add(name: .contentType, value: "text/html")
				return Response(status: .ok, headers: headers, body: .init(string: self.html))
			default:
				return Response(status: .notFound)
			}
		}
	}
	
	// MARK: App icon for the install placeholder (AppMaster)

	private let _iconStore = AppIconStore()

	/// The icon of the app being installed as a square PNG, or nil (then the store logo is used).
	private func _appIconPNG(_ size: CGFloat) async -> Data? {
		var loaded: UIImage?
		if let data = await _iconStore.load(app.icon) { loaded = UIImage(data: data) }
		// AppMaster v59: an app installed from the Library has no icon address: its icon is inside the
		// app folder on disk (the same place the Library list reads it from). Without this the Home Screen
		// placeholder showed the store's own logo until the install finished.
		if loaded == nil, app.uuid != nil, !(app is PendingApp), let dir = Storage.shared.getAppDirectory(for: app) {
			loaded = await Task.detached(priority: .userInitiated) { iconTest(dir) }.value
		}
		guard let image = loaded, image.size.width > 0, image.size.height > 0 else { return nil }

		let format = UIGraphicsImageRendererFormat()
		format.scale = 1
		let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format)
		let result = renderer.image { ctx in
			UIColor.black.setFill()
			ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
			let scale = max(size / image.size.width, size / image.size.height)
			let width = image.size.width * scale
			let height = image.size.height * scale
			image.draw(in: CGRect(x: (size - width) / 2, y: (size - height) / 2, width: width, height: height))
		}
		return result.pngData()
	}

	private func _shutdownServer() {
		guard _needsShutdown else { return }
		
		_needsShutdown = false
		_server?.server.shutdown()
		_server?.shutdown()
	}
	
	private func _updateStatus(_ newStatus: InstallerStatusViewModel.InstallerStatus) {
		DispatchQueue.main.async {
			self.viewModel.status = newStatus
		}
	}
		
	func getServerMethod() -> Int {
		UserDefaults.standard.integer(forKey: "Feather.serverMethod")
	}
	
	func getIPFix() -> Bool {
		UserDefaults.standard.bool(forKey: "Feather.ipFix")
	}
}

// MARK: - Icon download (AppMaster)
/// Downloads the app's icon once (the manifest asks for the small and the large image).
private actor AppIconStore {
	private var data: Data?
	private var finished = false

	func load(_ value: String?) async -> Data? {
		if finished { return data }
		var result: Data?
		if let value, value.lowercased().hasPrefix("http"), let url = URL(string: value) {
			let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 6)
			if let response = try? await URLSession.shared.data(for: request),
			   (response.1 as? HTTPURLResponse)?.statusCode == 200 {
				result = response.0
			}
		}
		data = result
		finished = true
		return result
	}
}
