//
//  FeatherApp.swift
//  Feather
//
//  Created by samara on 10.04.2025.
//

import SwiftUI
import CoreData
import Nuke
import IDeviceSwift
import OSLog
import NimbleViews

@main
struct FeatherApp: App {
	@UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
	
	let heartbeat = HeartbeatManager.shared
	
	@StateObject var downloadManager = DownloadManager.shared
	@StateObject var oneTapInstaller = OneTapInstaller.shared
	@StateObject var appUpdateAlert = AppUpdateAlert.shared
	let storage = Storage.shared
	
	// Same key as Bundle.appLanguageOverride (Profile > Language). Read here so the
	// whole SwiftUI hierarchy switches language right away instead of only the
	// strings that go through NSLocalizedString.
	@AppStorage("AppMaster.appLanguage") private var _appLanguage: String = ""
	
	private var _selectedLanguage: Bundle.AppLanguage? {
		Bundle.AppLanguage(rawValue: _appLanguage)
	}
	
	private var _locale: Locale {
		switch _selectedLanguage {
		case .arabic: return Locale(identifier: "ar@numbers=latn")
		case .english: return Locale(identifier: "en")
		case nil: return Locale.autoupdatingCurrent
		}
	}
	
	private var _layoutDirection: LayoutDirection {
		switch _selectedLanguage {
		case .arabic: return .rightToLeft
		case .english: return .leftToRight
		case nil: return UIApplication.shared.userInterfaceLayoutDirection == .rightToLeft ? .rightToLeft : .leftToRight
		}
	}
	
	@StateObject private var gate = StoreGate.shared

	var body: some Scene {
		WindowGroup {
			// AppMaster v58: the store is locked until this device's UDID is registered on the
			// platform with an active subscription (see StoreGate). Nothing of the store loads before.
			Group {
				if gate.isAllowed {
					_mainContent
				} else {
					StoreGateView(gate: gate)
				}
			}
			.environment(\.locale, _locale)
			.environment(\.layoutDirection, _layoutDirection)
			.onOpenURL { url in
				if ["appmaster", "appmasterstore"].contains(url.scheme?.lowercased() ?? ""), url.host?.lowercased() == "verified" {
					gate.handleVerifiedURL()
				}
			}
			.onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
				gate.appBecameActive()
			}
			.task {
				gate.appBecameActive()
				// v59: while the intro / activation screens show, the catalog is already downloaded and saved,
				// so the store opens with its content instead of a black screen
				if !gate.isAllowed { await SourcesViewModel.warmUpCache() }
			}
		}
	}

	@ViewBuilder
	private var _mainContent: some View {
			VariedTabbarView()
				// AppMaster v58: the Apps / Games banners (and their pictures / videos) start loading as soon as
				// the store opens, so they are already there when the tab is entered for the first time
				.task { await TabBannersStore.shared.refresh() }
				.environment(\.managedObjectContext, storage.context)
				.onOpenURL(perform: _handleURL)
				// imports started from the Library: a card in front of everything (not a bar behind the page)
				.overlay(alignment: .top) {
					DownloadHeaderView(downloadManager: downloadManager)
				}
			.environment(\.locale, _locale)
			.environment(\.layoutDirection, _layoutDirection)
			.background(AppTheme.background.ignoresSafeArea())
			// AppMaster: "update available" alert for the apps signed in this store
			.background {
				Color.clear.fullScreenCover(item: $appUpdateAlert.pending) { item in
					AppUpdateSheet(item: item, center: appUpdateAlert)
				}
			}
			.animation(.smooth, value: downloadManager.manualDownloads.description)
			// one-tap install: status capsule + the install sheet that opens the iOS prompt
			.overlay(alignment: .bottom) {
				OneTapToastView()
					.padding(.horizontal, 20)
					.padding(.bottom, 92)
			}
			// AppMaster: with the default way of installing (iOS prompt through the local server) the
			// install runs invisibly: no bottom window, only the iOS "wants to install" prompt.
			// The other install methods keep their progress sheet.
			.background {
				if Self._installRunsHidden, let app = oneTapInstaller.installApp {
					InstallPreviewView(app: app.base, isSharing: app.archive, hidden: true)
						.environment(\.managedObjectContext, storage.context)
						.id(app.id)
						.frame(width: 1, height: 1)
						.clipped()
						.opacity(0)
						.allowsHitTesting(false)
						.accessibilityHidden(true)
				}
			}
			.sheet(item: Binding<AnyApp?>(
				get: { Self._installRunsHidden ? nil : oneTapInstaller.installApp },
				set: { oneTapInstaller.installApp = $0 }
			)) { app in
				InstallPreviewView(app: app.base, isSharing: app.archive)
					.environment(\.managedObjectContext, storage.context)
					.presentationDetents([.height(200)])
					.presentationDragIndicator(.visible)
			}
			.fullScreenCover(item: $oneTapInstaller.pendingCustomize) { pending in
				// the Core Data context is only injected into the tab view, not into covers/sheets:
				// without it the customize screen could not see any certificate
				CustomizeBeforeInstallView(pending: pending)
					.environment(\.managedObjectContext, storage.context)
			}
			.onReceive(NotificationCenter.default.publisher(for: .heartbeatInvalidHost)) { _ in
				DispatchQueue.main.async {
					UIAlertController.showAlertWithOk(
						title: "InvalidHostID",
						message: .localized("Your pairing file is invalid and is incompatible with your device, please import a valid pairing file.")
					)
				}
			}
			// pull the latest platform notifications on launch and every time the app returns to the foreground
			.task {
				// first launch: ask for permission right away (Allow / Don't Allow);
				// otherwise it can still be enabled later from Profile > Notifications
				Task { await AppNotificationCenter.shared.requestAuthorizationIfNeeded() }
				Task { await AutoCertificateImporter.run() }
				Task {
					try? await Task.sleep(nanoseconds: 2_500_000_000)
					AppUpdateAlert.shared.check()
				}
				ServerCertUpdater.refreshIfNeeded()
				LiveCatalog.shared.start()
				await AppNotificationCenter.shared.refresh()
			}
			.onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
				Task { await AppNotificationCenter.shared.refresh() }
				ServerCertUpdater.refreshIfNeeded()
				AppUpdateAlert.shared.check()
				LiveCatalog.shared.start()
				LiveCatalog.shared.pollNow()
			}
			// dear god help me
			.onAppear {
				if let style = UIUserInterfaceStyle(rawValue: UserDefaults.standard.integer(forKey: "Feather.userInterfaceStyle")) {
					UIApplication.topViewController()?.view.window?.overrideUserInterfaceStyle = style
				}
				
				UIApplication.topViewController()?.view.window?.tintColor = UIColor(Color(hex: UserDefaults.standard.string(forKey: "Feather.userTintColor") ?? "#848ef9"))
			}
	}
	
	/// true = the install window stays hidden (installation method "Server" + fully local)
	private static var _installRunsHidden: Bool {
		let defaults = UserDefaults.standard
		return defaults.integer(forKey: "Feather.installationMethod") == 0
			&& defaults.integer(forKey: "Feather.serverMethod") == 0
	}
	
	private func _handleURL(_ url: URL) {
		/// appmaster://update/<bundle id>
		/// Sent by the AMUpdate tweak inside an app when the person taps "Update now": the store
		/// downloads the newest IPA from its own feed, signs it with THIS person's certificate and
		/// opens the iOS install prompt, so the app is updated in place.
		if url.scheme?.lowercased() == "appmaster" {
			guard url.host?.lowercased() == "update" else { return }
			let bundle = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
			guard !bundle.isEmpty, bundle != "/", bundle != "update" else { return }

			// a double tap or a repeated callback must not start the same download twice
			let requestKey = "amu.lastRequest.\(bundle.lowercased())"
			let now = Date().timeIntervalSince1970
			if now - UserDefaults.standard.double(forKey: requestKey) < 10 { return }
			UserDefaults.standard.set(now, forKey: requestKey)
			// what the in-app sheet already showed (name / version / icon): lets the iOS prompt open at once
			let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
			func hintValue(_ key: String) -> String? {
				let value = items.first(where: { $0.name == key })?.value?.trimmingCharacters(in: .whitespacesAndNewlines)
				return (value?.isEmpty ?? true) ? nil : value
			}
			var hint: AppUpdateRequest.Hint?
			if let name = hintValue("n") {
				let icon = hintValue("i").flatMap { $0.lowercased().hasPrefix("https://") ? $0 : nil }
				hint = AppUpdateRequest.Hint(name: String(name.prefix(80)), version: hintValue("v").map { String($0.prefix(40)) }, icon: icon)
			}
			// which STORE app this is (written into the app when the store signed it)
			let identity = AppUpdateRequest.Identity(
				store: hintValue("s").map { String($0.prefix(200)) },
				ipa: hintValue("p").flatMap { $0.lowercased().hasPrefix("https://") ? String($0.prefix(1000)) : nil },
				display: hintValue("d").map { String($0.prefix(200)) }
			)
			AppUpdateRequest.run(bundle: bundle, requestKey: requestKey, hint: hint, identity: identity)
			return
		}

		if url.scheme == "feather" {
			/// feather://import-certificate?p12=<base64>&mobileprovision=<base64>&password=<base64>
			if url.host == "import-certificate" {
				guard
					let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
					let queryItems = components.queryItems
				else {
					return
				}
				
				func queryValue(_ name: String) -> String? {
					queryItems.first(where: { $0.name == name })?.value?.removingPercentEncoding
				}
				
				guard
					let p12Base64 = queryValue("p12"),
					let provisionBase64 = queryValue("mobileprovision"),
					let passwordBase64 = queryValue("password"),
					let passwordData = Data(base64Encoded: passwordBase64),
					let password = String(data: passwordData, encoding: .utf8)
				else {
					return
				}
				
				let generator = UINotificationFeedbackGenerator()
				generator.prepare()
				
				guard
					let p12URL = FileManager.default.decodeAndWrite(base64: p12Base64, pathComponent: ".p12"),
					let provisionURL = FileManager.default.decodeAndWrite(base64: provisionBase64, pathComponent: ".mobileprovision"),
					FR.checkPasswordForCertificate(for: p12URL, with: password, using: provisionURL)
				else {
					generator.notificationOccurred(.error)
					return
				}
				
				FR.handleCertificateFiles(
					p12URL: p12URL,
					provisionURL: provisionURL,
					p12Password: password
				) { error in
					if let error = error {
						UIAlertController.showAlertWithOk(title: .localized("Error"), message: error.localizedDescription)
					} else {
						generator.notificationOccurred(.success)
					}
				}
				
				return
			}
			/// feather://export-certificate?callback_template=<template>
			/// ?callback_template=: This is how we callback to the application requesting the certificate, this will be a url scheme
			/// 	example: livecontainer%3A%2F%2Fcertificate%3Fcert%3D%24%28BASE64_CERT%29%26password%3D%24%28PASSWORD%29
			/// 	decoded: livecontainer://certificate?cert=$(BASE64_CERT)&password=$(PASSWORD)
			/// $(BASE64_CERT) and $(PASSWORD) must be presenting in the callback template so we can replace them with the proper content
			if url.host == "export-certificate" {
				guard
					let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
				else {
					return
				}
				
				let queryItems = components.queryItems?.reduce(into: [String: String]()) { $0[$1.name.lowercased()] = $1.value } ?? [:]
				guard let callbackTemplate = queryItems["callback_template"]?.removingPercentEncoding else { return }
				
				FR.exportCertificateAndOpenUrl(using: callbackTemplate)
			}
			/// feather://source/<url>
			if let fullPath = url.validatedScheme(after: "/source/") {
				FR.handleSource(fullPath) { }
			}
			/// feather://install/<url.ipa>
			if
				let fullPath = url.validatedScheme(after: "/install/"),
				let downloadURL = URL(string: fullPath)
			{
				_ = DownloadManager.shared.startDownload(from: downloadURL)
			}
		} else {
			if url.pathExtension == "ipa" || url.pathExtension == "tipa" {
				if FileManager.default.isFileFromFileProvider(at: url) {
					guard url.startAccessingSecurityScopedResource() else { return }
					FR.handlePackageFile(url) { _ in }
				} else {
					FR.handlePackageFile(url) { _ in }
				}
				
				return
			}
		}
	}
}

// MARK: - AppMaster: "update available" alert
//
// When the store opens (or comes back to the foreground) every app that was signed here is
// compared with the store feed. If the store now carries a newer VERSION of the same bundle id,
// an "Update available" sheet is shown. "Update now" runs the normal one-tap flow
// (download -> sign with the stored certificate -> install prompt).
// The dashboard controls it through the app_settings row "update_alert"
// (enabled / force / allow_ignore / snooze_hours); no row = enabled with defaults.

struct PendingAppUpdate: Identifiable, Equatable {
	let id: String            // bundle id as written in the store feed
	let installedId: String   // identifier of the signed copy in the Library
	let name: String
	let installed: String
	let latest: String
	let notes: String
	let iconURL: URL?
	let force: Bool
	let allowIgnore: Bool
	let snoozeHours: Double
}

final class AppUpdateAlert: ObservableObject {
	static let shared = AppUpdateAlert()

	@Published var pending: PendingAppUpdate?

	private struct LocalApp {
		let identifier: String
		let name: String
		let version: String
		let latestDate: Date
	}

	private static let feedURL = URL(string: "https://seemtaruyoixqdfdqwfv.supabase.co/functions/v1/app-catalog-feed")!
	private static let settingsURL = URL(string: "https://seemtaruyoixqdfdqwfv.supabase.co/rest/v1/app_settings?key=eq.update_alert&select=value")!
	private static let anonKey = "sb_publishable_9_H2pUoJ1HTBhYnBR2bsRA_fR0L66s3"

	private var _checking = false
	private var _lastCheck = Date.distantPast
	private let _defaults = UserDefaults.standard

	// MARK: Check (call on the main thread)

	/// The "update available" window now lives INSIDE each app (AMUpdate.dylib, injected when the
	/// app is signed), so the store itself no longer shows it.
	static let isEnabledInStore = false

	func check(force: Bool = false) {
		guard Self.isEnabledInStore else { return }
		guard !_checking, pending == nil else { return }
		if !force, Date().timeIntervalSince(_lastCheck) < 300 { return }

		let local = _localApps()
		guard !local.isEmpty else { return }
		_checking = true
		_lastCheck = Date()

		Task {
			let result = await _compute(local)
			await MainActor.run {
				self._checking = false
				if self.pending == nil, let result { self.pending = result }
			}
		}
	}

	/// Every signed app in the Library, one entry per bundle id (the newest version wins).
	private func _localApps() -> [String: LocalApp] {
		let request: NSFetchRequest<Signed> = Signed.fetchRequest()
		var result: [String: LocalApp] = [:]
		for app in (try? Storage.shared.context.fetch(request)) ?? [] {
			guard let id = app.identifier, !id.isEmpty, let version = app.version, !version.isEmpty else { continue }
			let key = id.lowercased()
			let date = app.date ?? Date.distantPast
			if let old = result[key] {
				let newestDate = max(old.latestDate, date)
				if Self.isNewer(version, than: old.version) {
					result[key] = LocalApp(identifier: id, name: app.name ?? id, version: version, latestDate: newestDate)
				} else {
					result[key] = LocalApp(identifier: old.identifier, name: old.name, version: old.version, latestDate: newestDate)
				}
			} else {
				result[key] = LocalApp(identifier: id, name: app.name ?? id, version: version, latestDate: date)
			}
		}
		return result
	}

	private func _compute(_ local: [String: LocalApp]) async -> PendingAppUpdate? {
		let cfg = await Self._settings()
		if let enabled = cfg["enabled"] as? Bool, !enabled { return nil }
		let force = (cfg["force"] as? Bool) ?? false
		let allowIgnore = (cfg["allow_ignore"] as? Bool) ?? true
		let snooze = Self._number(cfg["snooze_hours"]) ?? 12

		var request = URLRequest(url: Self.feedURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
		request.setValue("application/json", forHTTPHeaderField: "Accept")
		guard
			let response = try? await URLSession.shared.data(for: request),
			let root = try? JSONSerialization.jsonObject(with: response.0) as? [String: Any],
			let apps = root["apps"] as? [[String: Any]]
		else { return nil }

		let now = Date().timeIntervalSince1970
		var found: [PendingAppUpdate] = []

		for app in apps {
			guard
				let feedId = app["bundleIdentifier"] as? String,
				let mine = local[feedId.lowercased()]
			else { continue }

			let versions = app["versions"] as? [[String: Any]]
			let current = versions?.first
			guard let latest = Self._string(current?["version"]) ?? Self._string(app["version"]), !latest.isEmpty else { continue }
			guard Self.isNewer(latest, than: mine.version) else { continue }

			let key = mine.identifier.lowercased()
			if _defaults.string(forKey: "amu.ignored.\(key)") == latest { continue }
			// already updated through the alert: a newer signed copy exists since the tap,
			// even if the store's version text differs from the one inside the IPA
			if
				_defaults.string(forKey: "amu.updated.\(key)") == latest,
				mine.latestDate.timeIntervalSince1970 > _defaults.double(forKey: "amu.updatedAt.\(key)")
			{ continue }
			if !force, _defaults.double(forKey: "amu.snooze.\(key)") > now { continue }

			let notes = Self._string(current?["localizedDescription"])
				?? Self._string(current?["versionDescription"])
				?? Self._string(app["versionDescription"])
				?? ""
			found.append(PendingAppUpdate(
				id: feedId,
				installedId: mine.identifier,
				name: Self._string(app["name"]) ?? mine.name,
				installed: mine.version,
				latest: latest,
				notes: notes,
				iconURL: (app["iconURL"] as? String).flatMap { URL(string: $0) },
				force: force,
				allowIgnore: allowIgnore,
				snoozeHours: max(snooze, 0.1)
			))
		}
		return found.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }.first
	}

	private static func _settings() async -> [String: Any] {
		var request = URLRequest(url: settingsURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
		request.setValue(anonKey, forHTTPHeaderField: "apikey")
		request.setValue("Bearer \(anonKey)", forHTTPHeaderField: "Authorization")
		guard
			let response = try? await URLSession.shared.data(for: request),
			let rows = try? JSONSerialization.jsonObject(with: response.0) as? [[String: Any]],
			let value = rows.first?["value"]
		else { return [:] }
		// saved by the dashboard as JSON text (works for text and jsonb columns)
		if let text = value as? String, let data = text.data(using: .utf8),
		   let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
			return object
		}
		return (value as? [String: Any]) ?? [:]
	}

	// MARK: Actions

	func update(_ item: PendingAppUpdate) {
		let key = item.installedId.lowercased()
		_defaults.set(item.latest, forKey: "amu.updated.\(key)")
		_defaults.set(Date().timeIntervalSince1970, forKey: "amu.updatedAt.\(key)")
		_defaults.set(Date().timeIntervalSince1970 + 600, forKey: "amu.snooze.\(key)")
		pending = nil
		AppUpdateRequest.run(bundle: item.id)
	}

	func later(_ item: PendingAppUpdate) {
		let key = item.installedId.lowercased()
		_defaults.set(Date().timeIntervalSince1970 + item.snoozeHours * 3600, forKey: "amu.snooze.\(key)")
		_dismissed()
	}

	func ignore(_ item: PendingAppUpdate) {
		_defaults.set(item.latest, forKey: "amu.ignored.\(item.installedId.lowercased())")
		_dismissed()
	}

	private func _dismissed() {
		pending = nil
		// another app may be waiting
		DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.check(force: true) }
	}

	// MARK: Helpers

	private static func _string(_ value: Any?) -> String? {
		if let text = value as? String { return text }
		if let number = value as? NSNumber { return number.stringValue }
		return nil
	}

	private static func _number(_ value: Any?) -> Double? {
		if let number = value as? NSNumber { return number.doubleValue }
		if let text = value as? String { return Double(text) }
		return nil
	}

	private static func _parts(_ version: String) -> [Int] {
		version.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
	}

	/// true when `a` is a newer version than `b` (numeric, so 1.10 > 1.9)
	static func isNewer(_ a: String, than b: String) -> Bool {
		let x = a.trimmingCharacters(in: .whitespacesAndNewlines)
		let y = b.trimmingCharacters(in: .whitespacesAndNewlines)
		if x.isEmpty { return false }
		let pa = _parts(x), pb = _parts(y)
		if pa.isEmpty || pb.isEmpty { return x != y }
		for i in 0..<max(pa.count, pb.count) {
			let m = i < pa.count ? pa[i] : 0
			let n = i < pb.count ? pb[i] : 0
			if m != n { return m > n }
		}
		return false
	}
}

/// Rounded top corners only (works on every iOS version the store supports).
struct TopRoundedShape: Shape {
	var radius: CGFloat
	func path(in rect: CGRect) -> Path {
		Path(UIBezierPath(
			roundedRect: rect,
			byRoundingCorners: [.topLeft, .topRight],
			cornerRadii: CGSize(width: radius, height: radius)
		).cgPath)
	}
}

struct AppUpdateSheet: View {
	let item: PendingAppUpdate
	@ObservedObject var center: AppUpdateAlert

	private let lavender = Color(red: 0.70, green: 0.62, blue: 0.86)
	private let ink = Color(white: 0.10)

	var body: some View {
		VStack(spacing: 0) {
			ScrollView {
				VStack(alignment: .leading, spacing: 22) {
					if !item.force {
						Button { center.later(item) } label: {
							Text(String.localized("Close"))
								.font(.system(size: 17, weight: .medium))
								.foregroundColor(.white)
								.padding(.horizontal, 20)
								.frame(height: 44)
								.background(Color(white: 0.2), in: Capsule())
						}
					}

					Text(String.localized("Update Available"))
						.font(.system(size: 36, weight: .bold))
						.foregroundColor(.white)

					HStack(spacing: 16) {
						AsyncImage(url: item.iconURL) { image in
							image.resizable().scaledToFill()
						} placeholder: {
							Color(white: 0.2)
						}
						.frame(width: 66, height: 66)
						.clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))

						VStack(alignment: .leading, spacing: 4) {
							Text("\(item.name) \(item.latest)")
								.font(.system(size: 22, weight: .semibold))
								.foregroundColor(.white)
							HStack(spacing: 8) {
								Text(item.latest).foregroundColor(lavender)
								Text("→").foregroundColor(Color(white: 0.6))
								Text(item.installed).foregroundColor(Color(white: 0.6))
							}
							.font(.system(size: 20))
							.environment(\.layoutDirection, .leftToRight)
						}
					}

					Text(String.localized("What's new"))
						.font(.system(size: 21, weight: .bold))
						.foregroundColor(.white)

					Text(item.notes.isEmpty ? String.localized("Performance and stability improvements.") : item.notes)
						.font(.system(size: 18))
						.foregroundColor(Color(white: 0.62))
				}
				.frame(maxWidth: .infinity, alignment: .leading)
				.padding(.horizontal, 24)
				.padding(.top, 16)
				.padding(.bottom, 20)
			}

			VStack(spacing: 14) {
				Text(String.localized("The store will update the app automatically. Your data stays."))
					.font(.system(size: 14))
					.foregroundColor(Color(white: 0.62))
					.frame(maxWidth: .infinity, alignment: .leading)

				Button { center.update(item) } label: {
					Text(String.localized("Update now"))
						.font(.system(size: 19, weight: .medium))
						.foregroundColor(ink)
						.frame(maxWidth: .infinity)
						.frame(height: 58)
						.background(lavender, in: Capsule())
				}

				if !item.force {
					HStack(spacing: 14) {
						if item.allowIgnore {
							Button { center.ignore(item) } label: {
								Text(String.localized("Skip this version"))
									.font(.system(size: 19, weight: .medium))
									.foregroundColor(Color(red: 1, green: 0.32, blue: 0.30))
									.multilineTextAlignment(.center)
									.frame(maxWidth: .infinity)
									.frame(height: 66)
									.background(ink, in: Capsule())
							}
						}
						Button { center.later(item) } label: {
							Text(String.localized("Remind me later"))
								.font(.system(size: 19, weight: .medium))
								.foregroundColor(lavender)
								.multilineTextAlignment(.center)
								.frame(maxWidth: .infinity)
								.frame(height: 66)
								.background(ink, in: Capsule())
						}
					}
				}
			}
			.padding(.horizontal, 24)
			.padding(.top, 20)
			.padding(.bottom, 16)
			.background(
				TopRoundedShape(radius: 26)
					.fill(Color(white: 0.16))
					.ignoresSafeArea(edges: .bottom)
			)
		}
		.background(Color(white: 0.11).ignoresSafeArea())
		.preferredColorScheme(.dark)
		.interactiveDismissDisabled(item.force)
	}
}

/// Starts the normal one-tap flow for an app of the store feed (download -> sign -> install prompt).
/// The IPA address is always read from the store's own feed.
enum AppUpdateRequest {
	/// newest version of ONE app straight from the table (no cache) - what the dashboard just published
	private static let latestURL = "https://seemtaruyoixqdfdqwfv.supabase.co/functions/v1/app-latest"
	/// the store feed (cached for a few minutes on the server): only a fallback
	private static let feedURL = URL(string: "https://seemtaruyoixqdfdqwfv.supabase.co/functions/v1/app-catalog-feed")!

	private struct Latest {
		let name: String
		let link: String
		let version: String?
		let icon: String?
		var ipaVersion: String? = nil
	}

	/// AppMaster v60: what the app itself says about which store app it is (many store apps share one bundle id).
	struct Identity {
		var store: String? = nil
		var ipa: String? = nil
		var display: String? = nil
	}

	/// Display data sent by the in-app sheet (never used to pick the IPA: that always comes from the store's feed).
	struct Hint {
		let name: String
		let version: String?
		let icon: String?
	}

	static func run(bundle: String, requestKey: String? = nil, hint: Hint? = nil, identity: Identity = Identity()) {
		// show something right away: the person came from another app and is waiting
		OneTapInstaller.shared.showChecking()

		// The iOS "wants to install" prompt only needs the app's name / version / icon: with the hint it
		// opens NOW, while the IPA address is being resolved and the download is starting underneath
		// (the local install server holds the IPA request until the signed app is ready).
		var promptOpened = false
		if
			let hint,
			OneTapInstaller.shared.earlyAllowed(identifier: bundle, name: hint.name, verified: nil),
			OneTapInstaller.shared.begin(name: hint.name)
		{
			OneTapInstaller.shared.setReturnBundle(bundle)
			OneTapInstaller.shared.presentEarlyPrompt(
				name: hint.name,
				identifier: bundle,
				version: hint.version,
				iconURL: hint.icon
			)
			promptOpened = true
		}

		_fetchLatest(bundle: bundle, identity: identity) { latest in
			guard
				let latest,
				latest.link.lowercased().hasPrefix("https://"),
				let ipaURL = URL(string: latest.link)
			else {
				if let requestKey { UserDefaults.standard.removeObject(forKey: requestKey) }
				DispatchQueue.main.async { OneTapInstaller.shared.fail(.localized("Couldn't find this app in the store.")) }
				return
			}

			let name = latest.name
			DispatchQueue.main.async {
				// an old finished / failed download of the same IPA must not be reused
				DownloadManager.shared.discardStaleDownloads(for: ipaURL)
				let autoInstall = promptOpened ? true : OneTapInstaller.shared.begin(name: name)
				OneTapInstaller.shared.setStoreTag(name: name, ipa: ipaURL.absoluteString)
				_ = DownloadManager.shared.startDownload(
					from: ipaURL,
					id: "update.\(bundle).\(ipaURL.absoluteString)",
					sourceProvenance: nil,
					autoInstall: autoInstall,
					displayName: name
				)
				if autoInstall && !promptOpened && OneTapInstaller.shared.earlyAllowed(identifier: bundle, name: name, verified: nil) {
					// after the iOS prompt is accepted the store brings the person back to this app
					OneTapInstaller.shared.setReturnBundle(bundle)
					OneTapInstaller.shared.presentEarlyPrompt(
						name: name,
						identifier: bundle,
						version: latest.ipaVersion ?? latest.version,
						iconURL: latest.icon
					)
				}
			}
		}
	}

	private static func _fetchLatest(bundle: String, identity: Identity = Identity(), completion: @escaping (Latest?) -> Void) {
		var components = URLComponents(string: latestURL)
		var items = [URLQueryItem(name: "bundle", value: bundle)]
		if let store = identity.store, !store.isEmpty { items.append(URLQueryItem(name: "store", value: store)) }
		if let ipa = identity.ipa, !ipa.isEmpty { items.append(URLQueryItem(name: "ipa", value: ipa)) }
		if let display = identity.display, !display.isEmpty { items.append(URLQueryItem(name: "dn", value: display)) }
		items.append(URLQueryItem(name: "t", value: String(Int(Date().timeIntervalSince1970))))
		components?.queryItems = items
		guard let url = components?.url else {
			_fetchFromFeed(bundle: bundle, identity: identity, completion: completion)
			return
		}

		let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
		URLSession.shared.dataTask(with: request) { data, response, _ in
			if
				let data,
				(response as? HTTPURLResponse)?.statusCode == 200,
				let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
				(json["found"] as? Bool) == true,
				let link = json["downloadURL"] as? String
			{
				completion(Latest(
					name: (json["name"] as? String) ?? bundle,
					link: link,
					version: json["version"] as? String,
					icon: json["iconURL"] as? String,
					ipaVersion: json["ipaVersion"] as? String
				))
				return
			}
			// the fresh endpoint did not answer (or found nothing): use the cached feed
			_fetchFromFeed(bundle: bundle, identity: identity, completion: completion)
		}.resume()
	}

	/// by the store name the app was signed with; apps without it: by bundle id, only when it is unambiguous
	private static func _pickFeedApp(_ apps: [[String: Any]], bundle: String, identity: Identity) -> [String: Any]? {
		func norm(_ text: String?) -> String {
			String(String.UnicodeScalarView((text ?? "").lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }))
		}
		if let store = identity.store, !store.isEmpty {
			let wanted = norm(store)
			let named = apps.filter { norm($0["name"] as? String) == wanted }
			return named.first(where: { ($0["bundleIdentifier"] as? String)?.caseInsensitiveCompare(bundle) == .orderedSame }) ?? named.first
		}
		let same = apps.filter { ($0["bundleIdentifier"] as? String)?.caseInsensitiveCompare(bundle) == .orderedSame }
		return same.count == 1 ? same.first : nil
	}

	private static func _fetchFromFeed(bundle: String, identity: Identity = Identity(), completion: @escaping (Latest?) -> Void) {
		let request = URLRequest(url: feedURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
		URLSession.shared.dataTask(with: request) { data, _, _ in
			guard
				let data,
				let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
				let apps = root["apps"] as? [[String: Any]],
				let app = _pickFeedApp(apps, bundle: bundle, identity: identity)
			else {
				completion(nil)
				return
			}

			let newest = (app["versions"] as? [[String: Any]])?.first
			guard let link = (newest?["downloadURL"] as? String) ?? (app["downloadURL"] as? String) else {
				completion(nil)
				return
			}
			completion(Latest(
				name: (app["name"] as? String) ?? bundle,
				link: link,
				version: (newest?["version"] as? String) ?? (app["version"] as? String),
				icon: app["iconURL"] as? String,
				ipaVersion: app["ipaVersion"] as? String
			))
		}.resume()
	}
}

class AppDelegate: NSObject, UIApplicationDelegate {
	func application(
		_ application: UIApplication,
		didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
	) -> Bool {
		Bundle.applyStoredLanguageOverrideIfNeeded()
		VPNGuard.shared.start()
		_createPipeline()
		_createDocumentsDirectories()
		ResetView.clearWorkCache()
		_addDefaultCertificates()
		_addCompanySource()
		return true
	}

	// iOS calls this to relaunch/wake the app when a background download
	// (started via DownloadManager's background URLSession) finishes while the
	// app wasn't in the foreground. The completion handler must be kept and
	// called only after DownloadManager has processed every pending delegate
	// callback for that session (see urlSessionDidFinishEvents below).
	func application(
		_ application: UIApplication,
		handleEventsForBackgroundURLSession identifier: String,
		completionHandler: @escaping () -> Void
	) {
		DownloadManager.shared.backgroundCompletionHandler = completionHandler
	}

	/// Auto-adds our company's app catalog as a source on first launch.
	/// The URL below must point to an endpoint your backend generates dynamically
	/// (AltStore/AltSourceKit JSON format — see ASRepository.swift) so that any
	/// app/section you add or edit on the dashboard shows up here automatically,
	/// without needing another app build.
	private func _addCompanySource() {
		guard
			UserDefaults.standard.bool(forKey: "feather.didAddCompanySource") == false,
			let companySourceURL = URL(string: "https://seemtaruyoixqdfdqwfv.supabase.co/functions/v1/app-catalog-feed")
		else {
			return
		}

		Storage.shared.addSource(
			companySourceURL,
			name: "AppMaster",
			identifier: "com.appmaster.companystore"
		) { error in
			if let error {
				Logger.misc.error("Failed to add company source: \(error)")
				return
			}
			UserDefaults.standard.set(true, forKey: "feather.didAddCompanySource")
		}
	}
	
	private func _createPipeline() {
		DataLoader.sharedUrlCache.diskCapacity = 0
		
		let pipeline = ImagePipeline {
			let dataLoader: DataLoader = {
				let config = URLSessionConfiguration.default
				config.urlCache = nil
				return DataLoader(configuration: config)
			}()
			let dataCache = try? DataCache(name: "thewonderofyou.Feather.datacache") // disk cache
			let imageCache = Nuke.ImageCache() // memory cache
			dataCache?.sizeLimit = 500 * 1024 * 1024
			imageCache.costLimit = 100 * 1024 * 1024
			$0.dataCache = dataCache
			$0.imageCache = imageCache
			$0.dataLoader = dataLoader
			$0.dataCachePolicy = .automatic
			$0.isStoringPreviewsInMemoryCache = false
		}
		
		ImagePipeline.shared = pipeline
	}
	
	private func _createDocumentsDirectories() {
		let fileManager = FileManager.default

		let directories: [URL] = [
			fileManager.archives,
			fileManager.certificates,
			fileManager.signed,
			fileManager.unsigned
		]
		
		for url in directories {
			try? fileManager.createDirectoryIfNeeded(at: url)
		}
	}
	
	private func _addDefaultCertificates() {
		guard
			UserDefaults.standard.bool(forKey: "feather.didImportDefaultCertificates") == false,
			let signingAssetsURL = Bundle.main.url(forResource: "signing-assets", withExtension: nil)
		else {
			return
		}
		
		do {
			let folderContents = try FileManager.default.contentsOfDirectory(
				at: signingAssetsURL,
				includingPropertiesForKeys: nil,
				options: .skipsHiddenFiles
			)
			
			for folderURL in folderContents {
				guard folderURL.hasDirectoryPath else { continue }
				
				let certName = folderURL.lastPathComponent
				
				let p12Url = folderURL.appendingPathComponent("cert.p12")
				let provisionUrl = folderURL.appendingPathComponent("cert.mobileprovision")
				let passwordUrl = folderURL.appendingPathComponent("cert.txt")
				
				guard
					FileManager.default.fileExists(atPath: p12Url.path),
					FileManager.default.fileExists(atPath: provisionUrl.path),
					FileManager.default.fileExists(atPath: passwordUrl.path)
				else {
					Logger.misc.warning("Skipping \(certName): missing required files")
					continue
				}
				
				let password = try String(contentsOf: passwordUrl, encoding: .utf8)
				
				FR.handleCertificateFiles(
					p12URL: p12Url,
					provisionURL: provisionUrl,
					p12Password: password,
					certificateName: certName,
					isDefault: true
				) { _ in
					
				}
			}
			UserDefaults.standard.set(true, forKey: "feather.didImportDefaultCertificates")
		} catch {
			Logger.misc.error("Failed to list signing-assets: \(error)")
		}
	}

}
