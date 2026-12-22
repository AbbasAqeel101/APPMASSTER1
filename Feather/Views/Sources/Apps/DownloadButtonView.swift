//
//  DownloadButtonView.swift
//  Feather
//
//  Created by samsam on 7/25/25.
//

import SwiftUI
import Combine
import AltSourceKit
import NimbleViews

struct DownloadButtonView: View {
	let sourceURL: URL?
	let source: ASRepository?
	let app: ASRepository.App
	/// Smaller pills for list rows.
	var compact: Bool = false
	/// Same size as the Install button on the Home cards.
	var large: Bool = false
	/// App page: a blue "Get" button like the App Store (long press = Customize).
	var appStoreStyle: Bool = false
	@ObservedObject private var downloadManager = DownloadManager.shared

	@State private var downloadProgress: Double = 0
	@State private var cancellable: AnyCancellable?
	/// AppMaster: the one-tap install runs quietly in the background. No progress ring while it
	/// downloads; a check mark shows for a few seconds once the download is finished.
	@State private var trackedAutoDownload: Download?
	@State private var showDone = false

	var body: some View {
		ZStack {
			if let quiet = downloadManager.getDownload(by: app.currentUniqueId), quiet.autoInstall {
				// no ring: only a dimmed button (it cannot be tapped twice); the download goes on in the background
				// AppMaster v66: a spinner where "Get" was, until the server is done
				_pill(.localized("Get"), prominent: true)
					.hidden()
					.overlay(ProgressView())
					.compatTransition()
			} else if let currentDownload = downloadManager.getDownload(by: app.currentUniqueId) {
				ZStack {
					// faint full ring so the button is readable even before the first byte arrives
					Circle()
						.stroke(Color.accentColor.opacity(0.22), lineWidth: 2.3)
						.frame(width: 31, height: 31)

					Circle()
						.trim(from: 0, to: downloadProgress)
						.stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2.3, lineCap: .round))
						.rotationEffect(.degrees(-90))
						.frame(width: 31, height: 31)
						.animation(.smooth, value: downloadProgress)

					Image(systemName: downloadProgress >= 0.75 ? "archivebox" : "square.fill")
						.foregroundStyle(.tint)
						.font(AppFont.footnote).bold()
				}
				.onTapGesture {
					if downloadProgress <= 0.75 {
						downloadManager.cancelDownload(currentDownload)
					}
				}
				.compatTransition()
			} else if showDone {
				Image(systemName: "checkmark.circle.fill")
					.font(.system(size: compact ? 22 : 28))
					.foregroundStyle(.green)
					.compatTransition()
			} else if compact {
				_getButton
					.compatTransition()
			} else {
				// one button; press and hold it to Customize (name, identifier, tweaks...)
				_getButton
					.contextMenu {
						Button {
							_startCustomize()
						} label: {
							Label(.localized("Customize"), systemImage: "slider.horizontal.3")
						}
					}
					.compatTransition()
			}
		}
		.onAppear(perform: setupObserver)
		.onDisappear { cancellable?.cancel() }
		.onChange(of: downloadManager.downloads.description) { _ in
			setupObserver()
		}
		.animation(.easeInOut(duration: 0.3), value: downloadManager.getDownload(by: app.currentUniqueId) != nil)
	}

	@ViewBuilder
	private var _getButton: some View {
		Button {
			_startInstall()
		} label: {
			_pill(.localized("Get"), prominent: true)
		}
		.buttonStyle(.borderless)
	}

	/// One tap = download -> sign -> install. Without a certificate `begin` tells the person
	/// and the app is simply saved in the Library like before.
	private func _startInstall() {
		guard let url = app.currentDownloadUrl else { return }
		let autoInstall = OneTapInstaller.shared.begin(name: app.currentName)
		OneTapInstaller.shared.setStoreTag(name: app.currentName, ipa: url.absoluteString)
		DownloadCounter.report(url: url)
		_ = downloadManager.startDownload(
			from: url,
			id: app.currentUniqueId,
			sourceProvenance: _sourceProvenance(),
			autoInstall: autoInstall
		)
		if autoInstall, OneTapInstaller.shared.earlyAllowed(identifier: app.id, name: app.currentName, verified: app.idVerified) {
			// the iOS install prompt opens right now, the app follows in the background
			OneTapInstaller.shared.presentEarlyPrompt(
				name: app.currentName,
				identifier: app.id,
				version: app.ipaVersion ?? app.currentVersion,
				iconURL: app.iconURL?.absoluteString,
				url: url
			)
		}
	}

	/// The signing screen opens right away (nothing is downloaded yet); "Install" there starts
	/// download -> sign -> install in the background.
	private func _startCustomize() {
		let installer = OneTapInstaller.shared
		let manager = DownloadManager.shared
		let provenance = _sourceProvenance()
		let target = app
		installer.pendingCustomize = PendingCustomize(
			name: app.currentName,
			identifier: app.id,
			version: app.currentVersion,
			iconURL: app.iconURL
		) { customization in
			guard let url = target.currentDownloadUrl else { return }
			let autoInstall = installer.begin(name: target.currentName, customization: customization)
			installer.setStoreTag(name: target.currentName, ipa: url.absoluteString)
			DownloadCounter.report(url: url)
			installer.setCustomIdentifierBase(target.id)
			_ = manager.startDownload(
				from: url,
				id: target.currentUniqueId,
				sourceProvenance: provenance,
				autoInstall: autoInstall
			)
			if autoInstall, installer.earlyAllowed(identifier: target.id, name: target.currentName, verified: target.idVerified) {
				// same as "Get": the iOS prompt opens right away, with the identifier, name and
				// version chosen on the Customize screen in the manifest
				installer.presentEarlyPrompt(
					name: target.currentName,
					identifier: target.id,
					version: target.ipaVersion ?? target.currentVersion,
					iconURL: target.iconURL?.absoluteString,
					url: url
				)
			}
		}
	}

	@ViewBuilder
	private func _pill(_ title: String, prominent: Bool) -> some View {
		if appStoreStyle {
			Text(title)
				.lineLimit(1)
				.font(AppFont.subheadline.weight(.bold))
				.foregroundStyle(.white)
				.padding(.horizontal, 30)
				.padding(.vertical, 8)
				.background(Color(red: 0.04, green: 0.52, blue: 1.0))
				.clipShape(Capsule())
		} else {
			Text(title)
				.lineLimit(1)
				.minimumScaleFactor(0.8)
				.font(large ? AppFont.subheadline.weight(.bold) : AppFont.footnote.bold())
				.foregroundStyle(Color.accentColor)
				.padding(.horizontal, large ? 20 : (compact ? 10 : 14))
				.padding(.vertical, large ? 9 : (compact ? 3 : 5))
				.background(AppTheme.pill.opacity(prominent ? 1 : 0.7))
				.clipShape(Capsule())
		}
	}

	private func setupObserver() {
		cancellable?.cancel()
		guard let download = downloadManager.getDownload(by: app.currentUniqueId) else {
			downloadProgress = 0
			_finishTracking()
			return
		}
		if download.autoInstall { trackedAutoDownload = download }
		downloadProgress = download.overallProgress

		let publisher = Publishers.CombineLatest(
			download.$progress,
			download.$unpackageProgress
		)

		cancellable = publisher.sink { _, _ in
			downloadProgress = download.overallProgress
		}
	}
	
	/// The quiet download is gone from the list: when it ended with an imported app (and was not
	/// cancelled or failed) show the check mark for a few seconds.
	private func _finishTracking() {
		guard let tracked = trackedAutoDownload else { return }
		trackedAutoDownload = nil
		guard tracked.importedUUID != nil else { return }
		showDone = true
		DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
			showDone = false
		}
	}

	private func _sourceProvenance() -> SourceAppProvenance? {
		guard let source else { return nil }
		return SourceAppProvenance(sourceURL: sourceURL, repository: source, app: app)
	}
}
