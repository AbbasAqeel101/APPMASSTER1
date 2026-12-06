//
//  InstallPreview.swift
//  Feather
//
//  Created by samara on 22.04.2025.
//

import SwiftUI
import NimbleViews
import IDeviceSwift
import OSLog

// MARK: - View
struct InstallPreviewView: View {
	@Environment(\.dismiss) var dismiss

	@AppStorage("Feather.useShareSheetForArchiving") private var _useShareSheet: Bool = false
	@AppStorage("Feather.installationMethod") private var _installationMethod: Int = 0
	@AppStorage("Feather.serverMethod") private var _serverMethod: Int = 0
	@State private var _isWebviewPresenting = false
	@State private var progressTask: Task<Void, Never>?
	
	var app: AppInfoPresentable
	@StateObject var viewModel: InstallerStatusViewModel
	@StateObject var installer: ServerInstaller
	
	@State var isSharing: Bool
	/// AppMaster: the one-tap install runs this view with no window at all (only the iOS prompt
	/// is shown). It is then hosted invisibly by FeatherApp, so "closing" it means clearing
	/// OneTapInstaller.installApp instead of dismissing a sheet.
	let hidden: Bool
	
	init(app: AppInfoPresentable, isSharing: Bool = false, hidden: Bool = false) {
		self.app = app
		self.isSharing = isSharing
		self.hidden = hidden
		let viewModel = InstallerStatusViewModel(isIdevice: UserDefaults.standard.integer(forKey: "Feather.installationMethod") == 1)
		self._viewModel = StateObject(wrappedValue: viewModel)
		self._installer = StateObject(wrappedValue: try! ServerInstaller(app: app, viewModel: viewModel))
	}
	
	private func _close() {
		if hidden {
			// a newer prompt may have replaced this one already: only clear our own
			if OneTapInstaller.shared.installApp?.base.uuid == app.uuid {
				OneTapInstaller.shared.installApp = nil
			}
		} else {
			dismiss()
		}
	}
	
	// MARK: Body
	var body: some View {
		let cornerRadius = {
			if #available(iOS 26.0, *) {
				28.0
			} else {
				10.5
			}
		}()
		
		ZStack {
			InstallProgressView(app: app, viewModel: viewModel)
			_status()
			_button()
		}
		.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
		.background(AppTheme.background)
		.cornerRadius(cornerRadius)
		.padding()
		.sheet(isPresented: $_isWebviewPresenting) {
			SafariRepresentableView(url: installer.pageEndpoint).ignoresSafeArea()
		}
		.onReceive(viewModel.$status) { newStatus in
			if _installationMethod == 0 {
				if case .ready = newStatus {
					if _serverMethod == 0 {
						UIApplication.shared.open(URL(string: installer.iTunesLink)!)
					} else if _serverMethod == 1 {
						_isWebviewPresenting = true
					}
				}
				
				if case .sendingPayload = newStatus, _serverMethod == 1 {
					_isWebviewPresenting = false
				}
				
				// the prompt was accepted (iOS asked for the IPA): go back to the app that asked for the update
				if case .sendingPayload = newStatus, let bundle = OneTapInstaller.shared.takeReturnBundle() {
					UIApplication.openApp(with: bundle)
				}

				if case .installing = newStatus {
					OneTapInstaller.shared.installTransferFinished()
					if progressTask == nil {
						progressTask = startInstallProgressPolling(
							bundleID: app.identifier!,
							viewModel: viewModel
						)
					}
				}
				
				if hidden, case .broken(let error) = newStatus {
					// no window to show the "Error" status in: use the failure capsule
					OneTapInstaller.shared.fail(String(describing: error))
				}
				
				// the install is over: drop the hidden early session, so the next tap on "Install" starts
				// a clean one (a leftover session used to stop the next prompt from showing)
				if hidden, case .completed = newStatus {
					DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { _close() }
				}

				switch newStatus {
				case .completed, .broken(_):
					OneTapInstaller.shared.installTransferFinished()
					progressTask?.cancel()
					progressTask = nil
					#if !targetEnvironment(macCatalyst)
					BackgroundAudioManager.shared.stop()
					#endif
				default:
					break
				}
			}
		}
		.onAppear(perform: _install)
		
		#if !targetEnvironment(macCatalyst)
		.onAppear {
			BackgroundAudioManager.shared.start()
		}
		#endif
		
		.onDisappear {
			OneTapInstaller.shared.earlySheetClosed(uuid: app.uuid)
			progressTask?.cancel()
			progressTask = nil
			
			#if !targetEnvironment(macCatalyst)
			BackgroundAudioManager.shared.stop()
			#endif
		}
	}
	
	@ViewBuilder
	private func _status() -> some View {
		Label(viewModel.statusLabel, systemImage: viewModel.statusImage)
			.padding()
			.labelStyle(.titleAndIcon)
			.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
			.animation(.smooth, value: viewModel.statusImage)
	}
	
	@ViewBuilder
	private func _button() -> some View {
		ZStack {
			if viewModel.isCompleted {
				Button {
					UIApplication.openApp(with: app.identifier ?? "")
				} label: {
					NBButton("Open", systemImage: "", style: .text)
				}
				.padding()
				.compatTransition()
			}
		}
		.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
		.animation(.easeInOut(duration: 0.3), value: viewModel.isCompleted)
	}
	
	/// AppMaster: the sheet was opened before the app is signed (PendingApp). The iOS prompt opens
	/// now; the local server holds the IPA request until the signed app is packaged below.
	private func _installEarly() {
		viewModel.status = .ready
		// "Cancel" on the iOS prompt cancels the download as well
		OneTapInstaller.shared.watchPromptAnswer(viewModel: viewModel)

		let earlyUUID = app.uuid
		Task.detached {
			guard let signed = await OneTapInstaller.shared.waitForEarlySigned(uuid: earlyUUID) else {
				await MainActor.run { _close() }
				return
			}

			do {
				let handler = await ArchiveHandler(app: signed, viewModel: viewModel)
				try await handler.move()
				let packageUrl = try await handler.archive()
				await MainActor.run {
					// the waiting IPA request is answered now
					installer.packageUrl = packageUrl
				}
			} catch {
				await MainActor.run {
					OneTapInstaller.shared.fail(String(describing: error))
					_close()
				}
			}
		}
	}

	private func _install() {
		if app is PendingApp {
			_installEarly()
			return
		}
		guard isSharing || app.identifier != Bundle.main.bundleIdentifier! || _installationMethod == 1 else {
			UIAlertController.showAlertWithOk(
				title: .localized("Install"),
				message: .localized("You cannot update ‘%@‘ with itself, please use an alternative tool to update it.", arguments: Bundle.main.name)
			)
			return
		}
				
		Task.detached {
			do {
				let handler = await ArchiveHandler(app: app, viewModel: viewModel)
				try await handler.move()
				
				let packageUrl = try await handler.archive()
				
				if await !isSharing {
					if await _installationMethod == 0 {
						await MainActor.run {
							installer.packageUrl = packageUrl
							viewModel.status = .ready
						}
						
						if case .installing = await viewModel.status {
							let task = await startInstallProgressPolling(
								bundleID: app.identifier!,
								viewModel: viewModel
							)

							await MainActor.run {
								progressTask = task
							}
						}
					} else if await _installationMethod == 1 {
						let handler = await InstallationProxy(viewModel: viewModel)
						try await handler.install(at: packageUrl, suspend: app.identifier == Bundle.main.bundleIdentifier!)
					}
				} else {
					let package = try await handler.moveToArchive(packageUrl, shouldOpen: !_useShareSheet)
					
					if await !_useShareSheet {
						await MainActor.run {
							_close()
						}
					} else {
						if let package {
							await MainActor.run {
								_close()
								UIActivityViewController.show(activityItems: [package])
							}
						}
					}
				}
			} catch {
				await progressTask?.cancel()
				
				await MainActor.run {
					UIAlertController.showAlertWithOk(
						title: .localized("Install"),
						message: String(describing: error),
						action: {
							HeartbeatManager.shared.start(true)
							_close()
						}
					)
				}
			}
		}
	}
	
	private func startInstallProgressPolling(
		bundleID: String,
		viewModel: InstallerStatusViewModel
	) -> Task<Void, Never> {

		Task.detached(priority: .background) {
			var hasStarted = false

			while !Task.isCancelled {
				let rawProgress = await UIApplication.installProgress(for: bundleID) ?? 0.0

				if rawProgress > 0 {
					hasStarted = true
				}

				let progress = await hasStarted
					? _normalizeInstallProgress(rawProgress)
					: 0.0

				Logger.misc.info("Install progress for \(bundleID): \(progress)")

				await MainActor.run {
					viewModel.installProgress = progress
				}

				if hasStarted && rawProgress == 0 {
					await MainActor.run {
						viewModel.installProgress = 1.0
						viewModel.status = .completed(.success(()))
					}
					break
				}

				try? await Task.sleep(nanoseconds: 1_000_000) // 1 ms
			}
		}
	}

	private func _normalizeInstallProgress(_ rawProgress: Double) -> Double {
		min(1.0, max(0.0, (rawProgress - 0.6) / 0.3))
	}
}
