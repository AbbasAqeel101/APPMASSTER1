//
//  OneTapInstaller.swift
//  AppMaster
//
//  "One tap" install for the company apps:
//
//      Get  ->  download the IPA  ->  sign it with the default certificate
//           ->  hand it to the normal installer (itms-services prompt)
//
//  Everything runs on the device with the certificate that is already stored in
//  the app (Zsign is built in), so there is no server involved. The status is
//  shown as a small capsule at the bottom of the screen ("Signing ...", "Ready ...")
//  like in other stores.
//

import SwiftUI
import CoreData
import UIKit
import UserNotifications
import NimbleViews
import IDeviceSwift

final class OneTapInstaller: ObservableObject {
	static let shared = OneTapInstaller()

	enum Phase: Equatable {
		case idle
		case downloading(String)
		case preparing(String)
		case signing(String)
		case ready(String)
		/// The signing server finished (AppMaster v68).
		case signed(String)
		case failed(String)
	}

	@Published private(set) var phase: Phase = .idle
	/// Presented as the install sheet by the root view once signing is done.
	@Published var installApp: AnyApp?
	/// Presented full screen (the signing screen) when the person taps "Customize".
	@Published var customizeApp: AnyApp? {
		didSet {
			if customizeApp == nil { _customizeMode = false }
		}
	}
	private var _customizeMode = false

	/// "Customize": the signing options the person chose BEFORE the download starts.
	struct Customization {
		var options: Options
		var icon: UIImage?
		var certificate: CertificatePair?
	}
	/// Presented full screen (before anything is downloaded) when the person taps "Customize".
	@Published var pendingCustomize: PendingCustomize?
	private var _customization: Customization?
	/// 0...1 while the IPA downloads, plus a "12 MB / 32 MB · 3 MB/s" line for the toast.
	@Published private(set) var downloadFraction: Double = 0
	@Published private(set) var downloadDetail: String = ""

	/// AppMaster v63: the current one-tap app is large (progress bar, prompt only when ready).
	@Published private(set) var isLarge = false

	func markLarge() { isLarge = true }

	private var _lastSample: (date: Date, bytes: Int64)?
	private var _bytesPerSecond: Double = 0
	private var _lastPublish = Date.distantPast
	private static let _byteFormatter: ByteCountFormatter = {
		let formatter = ByteCountFormatter()
		formatter.countStyle = .file
		return formatter
	}()

	private var _hideItem: DispatchWorkItem?

	// MARK: Public

	/// Call right before starting the download. Returns `false` (and explains why in the
	/// toast) when the app can't be signed automatically; the download then behaves like
	/// before and the app is just saved in the Library.
	@discardableResult
	func begin(name: String, customize: Bool = false) -> Bool {
		if TrafficGuard.isCapturing {
			Task { @MainActor in _ = TrafficGuard.blocksDownload() }
			return false
		}
		_cancelRequested = false
		_customizeMode = customize
		if customize {
			_resetDownloadStats()
			_set(.downloading(name))
			return true
		}
		guard _canSign else {
			_set(.failed(.localized("Add a certificate first. The app will be saved in the Library.")), hideAfter: 5)
			return false
		}
		_resetDownloadStats()
		_set(.downloading(name))
		return true
	}

	/// Same as `begin`, but the app is signed with what the person chose on the customize screen.
	@discardableResult
	func begin(name: String, customization: Customization) -> Bool {
		_customization = customization
		let ok = begin(name: name)
		if !ok { _customization = nil }
		return ok
	}

	/// Shown right away when an in-app "Update now" opens the store, until the download starts.
	func showChecking() {
		_set(.preparing(.localized("the update")))
	}

	func reset() {
		_customizeMode = false
		_customization = nil
		_endEarlyPrompt(failed: true)
		_finishBackgroundTask(success: false)
		_set(.idle)
	}

	func fail(_ message: String) {
		_customization = nil
		_endEarlyPrompt(failed: true)
		_finishBackgroundTask(success: false)
		_stopBackgroundKeepAlive()
		_set(.failed(message), hideAfter: 6)
	}

	/// Called on the main thread while the IPA is downloading.
	func updateDownload(written: Int64, total: Int64) {
		let now = Date()

		if let last = _lastSample {
			let elapsed = now.timeIntervalSince(last.date)
			if elapsed >= 0.7 {
				let current = max(0, Double(written - last.bytes) / elapsed)
				_bytesPerSecond = _bytesPerSecond > 0 ? (_bytesPerSecond * 0.6 + current * 0.4) : current
				_lastSample = (now, written)
			}
		} else {
			_lastSample = (now, written)
		}

		// don't re-render the toast for every single chunk
		guard now.timeIntervalSince(_lastPublish) >= 0.2 || (total > 0 && written >= total) else { return }
		_lastPublish = now

		let formatter = Self._byteFormatter
		var detail = formatter.string(fromByteCount: written)
		if total > 0 {
			detail = "\(detail) / \(formatter.string(fromByteCount: total))"
		}
		if _bytesPerSecond > 1 {
			detail += " · \(formatter.string(fromByteCount: Int64(_bytesPerSecond)))/s"
		}

		downloadFraction = total > 0 ? min(1, max(0, Double(written) / Double(total))) : 0
		downloadDetail = detail
	}

	/// The IPA is fully downloaded; it is now being unpacked into the Library.
	func markPreparing() {
		if case .downloading(let name) = phase {
			_set(.preparing(name))
			if isLarge {
				_startBackgroundKeepAlive()
				if UIApplication.shared.applicationState != .active {
					// replaced by "Ready to install" if signing also finishes in the background
					_notifyReadyToInstall(name, body: .localized("Downloaded. Open the store to finish preparing."))
				}
			}
		}
	}

	private func _resetDownloadStats() {
		isLarge = false
		downloadFraction = 0
		downloadDetail = ""
		_lastSample = nil
		_bytesPerSecond = 0
		_lastPublish = .distantPast
	}

	/// Called by `DownloadManager` when the IPA has been unpacked into the Library.
	func importFinished(download: Download, error: Error?) {
		if let error {
			fail(error.localizedDescription)
			return
		}

		guard
			let uuid = download.importedUUID,
			let app = _importedApp(uuid: uuid)
		else {
			fail(.localized("Could not find the downloaded app."))
			return
		}

		if _customizeMode {
			// open the normal signing screen (bundle id, icon, dylibs...) for this app
			_set(.idle)
			customizeApp = AnyApp(base: app)
			return
		}

		_sign(app)
	}

	/// After the signing screen of "Customize" finished: offer the install prompt.
	func finishCustomize() {
		guard _customizeMode else { return }
		_customizeMode = false
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
			guard let self, let signed = self._latestSigned() else { return }
			self._presentInstall(signed)
		}
	}

	// MARK: Signing

	private var _canSign: Bool {
		if let custom = _customization {
			return custom.certificate != nil || custom.options.signingOption != .default
		}
		return _defaultCertificate() != nil || OptionsManager.shared.options.signingOption != .default
	}

	private func _defaultCertificate() -> CertificatePair? {
		let index = UserDefaults.standard.integer(forKey: "feather.selectedCert")
		return Storage.shared.getCertificate(for: index) ?? Storage.shared.getAllCertificates().first
	}

	/// The signing options exactly as they will be used for this app (typed identifier / name,
	/// PPQ string, per-app identifier + display name mappings). Shared by the signing step and by
	/// the early iOS prompt, so the manifest always carries the identifier the IPA really gets.
	private func _resolveOptions(
		base: Options,
		custom: Customization?,
		certificate: CertificatePair?,
		identifier: String?,
		name: String?
	) -> Options {
		var options = base
		// an identifier typed on the customize screen is kept as it is
		let customIdentifier = custom != nil && (options.appIdentifier ?? "").isEmpty == false

		if
			!customIdentifier,
			options.ppqProtection,
			let identifier,
			let certificate,
			certificate.ppQCheck
		{
			options.appIdentifier = "\(identifier).\(options.ppqString)"
		}

		if
			!customIdentifier,
			let identifier,
			let mapped = options.identifiers[identifier]
		{
			options.appIdentifier = mapped
		}

		if
			(options.appName ?? "").isEmpty,
			let name,
			let mapped = options.displayNames[name]
		{
			options.appName = mapped
		}

		return options
	}


	private func _sign(_ app: Imported) {
		if _cancelRequested {
			_cancelRequested = false
			return
		}
		let name = app.name ?? ""
		let custom = _customization
		_customization = nil
		let certificate = custom?.certificate ?? _defaultCertificate()
		let baseOptions = custom?.options ?? OptionsManager.shared.options

		guard certificate != nil || baseOptions.signingOption != .default else {
			fail(.localized("Please go to settings and import a valid certificate"))
			return
		}

		_set(.signing(name))
		_startBackgroundKeepAlive()
		_signingUUID = app.uuid

		// Same rules the manual signing screen applies before "Start Signing"
		let options = _resolveOptions(
			base: baseOptions,
			custom: custom,
			certificate: certificate,
			identifier: app.identifier,
			name: app.name
		)

		// AppMaster v36: every app is installed with its OWN bundle identifier (or the one the person
		// typed / mapped in the signing options). The certificate's App ID is no longer forced on
		// the app, otherwise every app got the same identifier and replaced the previous one.

		let finalOptions = options

		FR.signPackageFile(
			app,
			using: finalOptions,
			icon: custom?.icon,
			certificate: certificate
		) { [weak self] error in
			guard let self else { return }

			if let error {
				self.fail(error.localizedDescription)
				return
			}

			if finalOptions.post_deleteAppAfterSigned {
				Storage.shared.deleteApp(for: app)
			}

			if self._cancelRequested {
				self._cancelRequested = false
				self._stopBackgroundKeepAlive()
				return
			}

			guard let signed = self._latestSigned() else {
				self.fail(.localized("Could not find the downloaded app."))
				return
			}

			if self.earlyActive {
				// the prompt announced an identifier / version: the IPA that reaches iOS must carry exactly those
				let promisedID = self.installApp?.base.identifier
				let promisedVersion = self.installApp?.base.version
				if
					let promisedID, let actualID = signed.identifier, promisedID != actualID
					|| (promisedVersion != nil && signed.version != nil && promisedVersion != signed.version)
				{
					self._earlyMismatch(signed, name: name)
					return
				}
				// the install prompt is already open: give the sheet the signed app; the background
				// task / keep-alive stay on until the IPA reached iOS (installTransferFinished)
				DispatchQueue.main.async {
					self._earlySigned = signed
					self._set(.ready(signed.name ?? name), hideAfter: 5)
				}
				return
			}
			self._finishBackgroundTask(success: true)
			self._stopBackgroundKeepAlive()
			self._set(.ready(signed.name ?? name), hideAfter: 5)
			// the install sheet starts the local server and opens the iOS install prompt
			self._presentInstall(signed)
		}
	}



	// MARK: Store tag + early-prompt safety (AppMaster v60)

	/// The store app (name + IPA link) that is being installed right now. SigningHandler writes it into the
	/// app's Info.plist so the in-app updater can tell apps apart even when they share a bundle identifier.
	struct StoreTag { let name: String; let ipa: String? }
	private(set) var storeTag: StoreTag?
	func setStoreTag(name: String, ipa: String?) { storeTag = StoreTag(name: name, ipa: ipa) }
	/// uuid of the imported app that is being signed by the one-tap flow (the tag belongs to that app only)
	private var _signingUUID: String?
	func storeTag(forUUID uuid: String) -> StoreTag? { _signingUUID == uuid ? storeTag : nil }

	private static let _blockedKey = "AppMaster.earlyBlocked"
	private func _earlyKey(_ identifier: String?, _ name: String) -> String { "\(identifier ?? "")|\(name)" }

	/// The iOS prompt may open before signing only when its manifest can match the IPA:
	/// not when the feed says the identifier was NOT read from the IPA, and not for an app whose
	/// early install already failed once (it then installs the classic way: download -> sign -> prompt).
	func earlyAllowed(identifier: String?, name: String, verified: Bool?) -> Bool {
		if verified == false { return false }
		if identifier == "com.karbinstoree" { return false }
		let blocked = UserDefaults.standard.stringArray(forKey: Self._blockedKey) ?? []
		return !blocked.contains(_earlyKey(identifier, name))
	}

	private func _blockEarly(_ key: String) {
		var blocked = UserDefaults.standard.stringArray(forKey: Self._blockedKey) ?? []
		if !blocked.contains(key) { blocked.append(key) }
		UserDefaults.standard.set(Array(blocked.suffix(400)), forKey: Self._blockedKey)
	}

	/// The signed app is not what the already opened prompt announced (identifier or version differ):
	/// iOS would refuse it at the end ("unable to install"). Drop the early prompt and install the
	/// classic way with the real data; the app is remembered so next time it goes the classic way at once.
	private func _earlyMismatch(_ signed: Signed, name: String) {
		DispatchQueue.main.async {
			if let key = self._earlyKeyCurrent { self._blockEarly(key) }
			self.stopWatchingPromptAnswer()
			self.earlyActive = false
			self._earlyFailed = true
			self._earlySigned = nil
			self.installApp = nil
			self._finishBackgroundTask(success: true)
			self._stopBackgroundKeepAlive()
			self._set(.ready(signed.name ?? name), hideAfter: 5)
			DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self._presentInstall(signed) }
		}
	}
	private var _earlyKeyCurrent: String?

	// MARK: Early install prompt (AppMaster)

	/// true while the install sheet was opened BEFORE the app is signed (see presentEarlyPrompt)
	private(set) var earlyActive = false
	private var _earlySigned: Signed?
	private var _earlyFailed = false

	/// Which early prompt is current. An older prompt that is still closing must not touch a newer one.
	private var _earlyUUID: String?
	private var _earlyIdentifier: String?
	private var _earlyStartedAt = Date.distantPast

	/// Opens the iOS "wants to install" prompt right away. The local install server holds the
	/// IPA request until download + signing are done, so the person can accept the prompt and
	/// leave the store; iOS then installs the app by itself.
	func presentEarlyPrompt(name: String, identifier: String?, version: String?, iconURL: String? = nil, url: URL) {
		// large apps: no early prompt, iOS would sit waiting for minutes and give up
		DownloadManager.probeSize(url) { [weak self] size in
			guard let self, size < DownloadManager.largeAppBytes else { return }
			// cancelled, failed or already past downloading while we were asking
			guard case .downloading = self.phase else { return }
			self._openEarlyPrompt(name: name, identifier: identifier, version: version, iconURL: iconURL)
		}
	}

	private func _openEarlyPrompt(name: String, identifier: String?, version: String?, iconURL: String?) {
		let defaults = UserDefaults.standard
		guard defaults.object(forKey: "AppMaster.earlyPrompt") as? Bool ?? true else { return }
		// only the default way of installing (iOS prompt through the local server)
		guard defaults.integer(forKey: "Feather.installationMethod") == 0,
			  defaults.integer(forKey: "Feather.serverMethod") == 0 else { return }
		guard let identifier, !identifier.isEmpty else { return }
		// some feed entries carry no version: the manifest only needs something there
		let manifestVersion = (version ?? "").isEmpty ? "1.0" : (version ?? "1.0")
		guard _canSign else { return }

		// a second tap on the same button a moment after the first one: keep the first prompt
		if earlyActive, installApp != nil, _earlyIdentifier == identifier,
		   Date().timeIntervalSince(_earlyStartedAt) < 3 {
			return
		}

		// A finished / abandoned earlier prompt (e.g. the one of the previous install, which was
		// never cleaned up) used to block this one silently: the app then only downloaded in the
		// background and the iOS prompt did not show until the download was cancelled. A new tap on
		// "Install" always starts a fresh prompt.
		if earlyActive || installApp != nil {
			stopWatchingPromptAnswer()
			earlyActive = false
			_earlySigned = nil
			installApp = nil
		}

		// the prompt must show (and the manifest must carry) what the signed app will really be:
		// the identifier / name / version typed on the Customize screen, the PPQ string, mappings...
		let custom = _customization
		let certificate = custom?.certificate ?? _defaultCertificate()
		let resolved = _resolveOptions(
			base: custom?.options ?? OptionsManager.shared.options,
			custom: custom,
			certificate: certificate,
			identifier: identifier,
			name: name
		)
		let finalIdentifier = (resolved.appIdentifier ?? "").isEmpty ? identifier : resolved.appIdentifier!
		let finalName = (resolved.appName ?? "").isEmpty ? name : resolved.appName!
		let finalVersion = (resolved.appVersion ?? "").isEmpty ? manifestVersion : resolved.appVersion!

		let uuid = UUID().uuidString
		_earlyUUID = uuid
		_earlyIdentifier = identifier
		_earlyKeyCurrent = _earlyKey(identifier, name)
		_earlyStartedAt = Date()
		_earlySigned = nil
		_earlyFailed = false
		earlyActive = true
		installApp = AnyApp(base: PendingApp(
			name: finalName,
			version: finalVersion,
			identifier: finalIdentifier,
			icon: iconURL,
			uuid: uuid
		))
	}

	/// Waits (up to 10 minutes) until the app is signed. nil = failed / cancelled.
	@MainActor
	func waitForEarlySigned(uuid: String?) async -> Signed? {
		for _ in 0..<1200 {
			// a newer prompt replaced this one: this waiter must not pick up the newer app
			if let uuid, uuid != _earlyUUID { return nil }
			if let signed = _earlySigned { return signed }
			if _earlyFailed || !earlyActive { return nil }
			try? await Task.sleep(nanoseconds: 500_000_000)
		}
		return nil
	}

	/// The (hidden) install view of a prompt went away. Only the CURRENT prompt may reset the state:
	/// when a new prompt replaced an old one, the old view disappears a moment later.
	func earlySheetClosed(uuid: String?) {
		guard let uuid, uuid == _earlyUUID else { return }
		stopWatchingPromptAnswer()
		guard earlyActive else { return }
		earlyActive = false
	}

	/// The IPA reached iOS (or the install ended): the app may be suspended from now on.
	func installTransferFinished() {
		_finishBackgroundTask(success: true)
		_stopBackgroundKeepAlive()
		// updating the store itself: iOS installs only when the store is not in front
		DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
			guard MainActor.assumeIsolated({ StoreControl.installingSelf }) else { return }
			UIControl().sendAction(NSSelectorFromString("suspend"), to: UIApplication.shared, for: nil)
		}
	}

	private func _endEarlyPrompt(failed: Bool) {
		stopWatchingPromptAnswer()
		guard earlyActive else { return }
		earlyActive = false
		_earlyFailed = failed
		DispatchQueue.main.async { [weak self] in self?.installApp = nil }
	}

	// MARK: Cancel + return to the requesting app (AppMaster)

	private var _cancelRequested = false
	private var _returnBundle: String?
	private var _answerObserver: NSObjectProtocol?

	/// The app whose in-app "Update now" opened the store: after the person accepts the iOS
	/// prompt the store brings them back to it.
	func setReturnBundle(_ bundle: String?) {
		_returnBundle = bundle
	}

	func takeReturnBundle() -> String? {
		defer { _returnBundle = nil }
		return _returnBundle
	}

	/// "Cancel" on the iOS prompt: iOS never asks the server for the IPA, the store just becomes
	/// active again. A few seconds later, if the IPA was not requested, the whole one-tap install
	/// (download, signing) is cancelled.
	func watchPromptAnswer(viewModel: InstallerStatusViewModel) {
		stopWatchingPromptAnswer()
		_answerObserver = NotificationCenter.default.addObserver(
			forName: UIApplication.didBecomeActiveNotification,
			object: nil,
			queue: .main
		) { [weak self, weak viewModel] _ in
			guard let self, let viewModel, self.earlyActive else { return }
			// iOS has no "Cancel" callback. After "Install" iOS asks the local server for the IPA
			// within a moment (status becomes .sendingPayload); if that does not happen the prompt
			// was cancelled. Check every 0.1 s instead of waiting a fixed 5 seconds.
			let token = UUID()
			self._answerPollToken = token
			self._pollPromptAnswer(viewModel, token: token, since: Date())
		}
	}

	private var _answerPollToken: UUID?

	private func _pollPromptAnswer(_ viewModel: InstallerStatusViewModel, token: UUID, since start: Date) {
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak viewModel] in
			guard let self, let viewModel, self.earlyActive, self._answerPollToken == token else { return }
			switch viewModel.status {
			case .none, .ready, .sendingManifest:
				if Date().timeIntervalSince(start) >= 2.0 {
					self.cancelEarlyInstall()
				} else {
					self._pollPromptAnswer(viewModel, token: token, since: start)
				}
			default:
				break // iOS asked for the IPA: the prompt was accepted
			}
		}
	}

	func stopWatchingPromptAnswer() {
		_answerPollToken = nil
		if let observer = _answerObserver {
			NotificationCenter.default.removeObserver(observer)
			_answerObserver = nil
		}
	}

	func cancelEarlyInstall() {
		guard earlyActive else { return }
		_cancelRequested = true
		_returnBundle = nil
		// still downloading: cancelDownload also calls reset()
		for download in DownloadManager.shared.downloads where download.autoInstall {
			DownloadManager.shared.cancelDownload(download)
		}
		// already signing: the result is thrown away when it arrives
		reset()
		_stopBackgroundKeepAlive()
	}

	// MARK: Background task (iOS 26 "continued processing")

	private var _backgroundTaskId: String?

	/// Called when the IPA is imported: from here until signing is done the system task that keeps
	/// the store running in the background must NOT be finished (it used to end at "100%" and the
	/// store was suspended before it could sign the app).
	func attachBackgroundTask(id: String) {
		_backgroundTaskId = id
	}

	private func _finishBackgroundTask(success: Bool) {
		#if !targetEnvironment(macCatalyst)
		guard let id = _backgroundTaskId else { return }
		_backgroundTaskId = nil
		DispatchQueue.main.async {
			if #available(iOS 26.0, *) {
				BackgroundTaskManager.shared.stopTask(for: id, success: success)
			}
		}
		#endif
	}

	/// The install prompt can only open while the store is on screen, so when signing finished
	/// in the background a notification tells the person the app is ready; tapping it opens the
	/// store and the prompt appears right away.
	private func _notifyReadyToInstall(_ name: String, body: String? = nil) {
		let content = UNMutableNotificationContent()
		content.title = name.isEmpty ? "AppMaster" : name
		content.body = body ?? String.localized("Ready to install. Tap to install.")
		content.sound = .default
		let request = UNNotificationRequest(
			identifier: "appmaster.readyToInstall",
			content: content,
			trigger: UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
		)
		UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
	}

	/// The iOS install prompt (itms-services) only opens while the store is in the foreground.
	/// If signing finished while the person was away, wait until the store is active again.
	private var _activeObserver: NSObjectProtocol?

	private func _presentInstall(_ signed: Signed) {
		let show = { [weak self] in
			guard let self else { return }
			if let observer = self._activeObserver {
				NotificationCenter.default.removeObserver(observer)
				self._activeObserver = nil
			}
			self.installApp = AnyApp(base: signed)
		}

		let run = { [weak self] in
			guard let self else { return }
			if UIApplication.shared.applicationState == .active {
				// small delay so the root view is ready to present the sheet
				DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: show)
			} else {
				self._set(.ready(signed.name ?? ""), hideAfter: nil)
				self._notifyReadyToInstall(signed.name ?? "")
				if let observer = self._activeObserver { NotificationCenter.default.removeObserver(observer) }
				self._activeObserver = NotificationCenter.default.addObserver(
					forName: UIApplication.didBecomeActiveNotification,
					object: nil,
					queue: .main
				) { _ in
					DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: show)
				}
			}
		}

		if Thread.isMainThread { run() } else { DispatchQueue.main.async(execute: run) }
	}

	// MARK: Server signing (large apps, AppMaster v65)

	/// Server signing uses the subscriber's certificate on the platform, so it is only for the
	/// plain one-tap install (no Customize options that would have to be applied on the device).
	var canUseServerSigning: Bool {
		guard !_customizeMode, !_cancelRequested else { return false }
		guard let custom = _customization else { return true }
		return _serverCanApply(custom)
	}

	/// What the server can change for a customized install. nil = keep the app's own value.
	struct ServerCustomization {
		var identifier: String?
		var name: String?
		var version: String?
		var icon: UIImage?
	}

	/// Only identifier / name / version / icon, with the subscriber's default certificate.
	private func _serverCanApply(_ custom: Customization) -> Bool {
		if let chosen = custom.certificate, chosen.objectID != _defaultCertificate()?.objectID { return false }
		var changed = custom.options
		let base = OptionsManager.shared.options
		changed.appName = base.appName
		changed.appVersion = base.appVersion
		changed.appIdentifier = base.appIdentifier
		return changed == base && custom.options.injectionFiles.isEmpty && custom.options.signingOption == .default
	}

	/// Called once when the server takes the job; `identifier` / `name` are resolved with the
	/// same rules as device signing (typed value, PPQ string, per-app mappings).
	func takeServerCustomization() -> ServerCustomization? {
		let tag = storeTag
		let custom = _customization
		_customization = nil
		guard let custom else { return nil }
		let options = _resolveOptions(
			base: custom.options,
			custom: custom,
			certificate: custom.certificate ?? _defaultCertificate(),
			identifier: _customIdentifierBase,
			name: tag?.name
		)
		func value(_ text: String?) -> String? { (text ?? "").isEmpty ? nil : text }
		return ServerCustomization(
			identifier: value(options.appIdentifier),
			name: value(options.appName),
			version: value(options.appVersion),
			icon: custom.icon
		)
	}
	private var _customIdentifierBase: String?
	func setCustomIdentifierBase(_ identifier: String?) { _customIdentifierBase = identifier }

	/// The prompt was already shown when the job started: just finish quietly.
	func serverDeliveryReady() {
		// the toast was already shown together with the prompt
		_stopBackgroundKeepAlive()
	}

	func showSigned(name: String) {
		_set(.signed(name), hideAfter: 4)
	}

	/// The signing server took over: no download on the device, only a status in the toast.
	func beginServerSigning(name: String) {
		markLarge()
		_set(.signing(name))
		_startBackgroundKeepAlive()
	}

	/// The server finished: open the iOS install prompt (waits for the store to be on screen).
	func serverSigningFinished(name: String, installURL: URL) {
		let open: () -> Void = { [weak self] in
			guard let self else { return }
			if let observer = self._activeObserver {
				NotificationCenter.default.removeObserver(observer)
				self._activeObserver = nil
			}
			UIApplication.shared.open(installURL)
			self._stopBackgroundKeepAlive()
			self._set(.signed(name), hideAfter: 4)
		}
		let run = { [weak self] in
			guard let self else { return }
			if UIApplication.shared.applicationState == .active {
				open()
			} else {
				self._set(.ready(name), hideAfter: nil)
				self._notifyReadyToInstall(name)
				if let observer = self._activeObserver { NotificationCenter.default.removeObserver(observer) }
				self._activeObserver = NotificationCenter.default.addObserver(
					forName: UIApplication.didBecomeActiveNotification,
					object: nil,
					queue: .main
				) { _ in DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: open) }
			}
		}
		if Thread.isMainThread { run() } else { DispatchQueue.main.async(execute: run) }
	}

	// MARK: Storage helpers

	private func _importedApp(uuid: String) -> Imported? {
		let request: NSFetchRequest<Imported> = Imported.fetchRequest()
		request.predicate = NSPredicate(format: "uuid == %@", uuid)
		request.fetchLimit = 1
		return try? Storage.shared.context.fetch(request).first
	}

	private func _latestSigned() -> Signed? {
		let request: NSFetchRequest<Signed> = Signed.fetchRequest()
		request.sortDescriptors = [NSSortDescriptor(keyPath: \Signed.date, ascending: false)]
		request.fetchLimit = 1
		return try? Storage.shared.context.fetch(request).first
	}

	// MARK: State

	private func _set(_ new: Phase, hideAfter: TimeInterval? = nil) {
		let apply = { [weak self] in
			guard let self else { return }
			self._hideItem?.cancel()
			self._hideItem = nil
			self.phase = new

			if let hideAfter {
				let item = DispatchWorkItem { [weak self] in
					self?.phase = .idle
				}
				self._hideItem = item
				DispatchQueue.main.asyncAfter(deadline: .now() + hideAfter, execute: item)
			}
		}

		if Thread.isMainThread {
			apply()
		} else {
			DispatchQueue.main.async(execute: apply)
		}
	}

	// Keeps the app alive for the few seconds signing needs if the person leaves the app.
	private func _startBackgroundKeepAlive() {
		#if !targetEnvironment(macCatalyst)
		DispatchQueue.main.async { BackgroundAudioManager.shared.start() }
		#endif
	}

	private func _stopBackgroundKeepAlive() {
		#if !targetEnvironment(macCatalyst)
		DispatchQueue.main.async {
			// other downloads may still need the keep-alive
			if DownloadManager.shared.downloads.isEmpty {
				BackgroundAudioManager.shared.stop()
			}
		}
		#endif
	}
}

// MARK: - Toast (bottom capsule)
struct OneTapToastView: View {
	@ObservedObject private var _installer = OneTapInstaller.shared

	private var _content: (text: String, icon: String?, isBusy: Bool)? {
		switch _installer.phase {
		case .idle:
			return nil
		case .downloading(let name):
			guard _installer.isLarge else { return nil }
			return ("\(name)  \(Int(_installer.downloadFraction * 100))%", nil, true)
		case .preparing(let name):
			guard _installer.isLarge else { return nil }
			return (String.localized("Preparing %@...", arguments: name), nil, true)
		case .signing(let name):
			guard _installer.isLarge else { return nil }
			return (String.localized("Signing %@...", arguments: name), nil, true)
		case .ready:
			// small apps: the iOS prompt is already up; large ones get it now
			return nil
		case .signed(let name):
			return (String.localized("Signing finished %@", arguments: name), "checkmark.circle.fill", false)
		case .failed(let message):
			return (message, "exclamationmark.triangle.fill", false)
		}
	}

	private var _isDownloading: Bool {
		if case .downloading = _installer.phase { return true }
		return false
	}

	var body: some View {
		ZStack {
			if let content = _content {
				HStack(spacing: 12) {
					VStack(alignment: .leading, spacing: 2) {
						Text(content.text)
							.font(AppFont.subheadline.weight(.semibold))
							.lineLimit(1)
							.truncationMode(.tail)

						if _isDownloading, !_installer.downloadDetail.isEmpty {
							Text(_installer.downloadDetail)
								.font(AppFont.caption)
								.foregroundStyle(.secondary)
								.lineLimit(1)

							ProgressView(value: _installer.downloadFraction)
								.progressViewStyle(.linear)
						}
					}

					Spacer(minLength: 8)

					if content.isBusy && !_isDownloading {
						ProgressView()
					} else if let icon = content.icon {
						Image(systemName: icon)
							.font(AppFont.body)
					}
				}
				.padding(.horizontal, 20)
				.padding(.vertical, 14)
				.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22))
				.overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
				.shadow(color: .black.opacity(0.18), radius: 10, y: 4)
				.transition(.move(edge: .bottom).combined(with: .opacity))
			}
		}
		.animation(.smooth, value: _installer.phase)
		.animation(.smooth, value: _installer.isLarge)
		.allowsHitTesting(false)
	}
}


// MARK: - Customize (before the download)
struct PendingCustomize: Identifiable {
	let id = UUID()
	let name: String
	let identifier: String?
	let version: String?
	let iconURL: URL?
	/// Called when the person taps "Install" on the customize screen.
	let start: (OneTapInstaller.Customization) -> Void
}
