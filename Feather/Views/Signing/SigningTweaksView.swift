//
//  SigningTweaksView.swift
//  Feather
//
//  Created by samara on 20.04.2025.
//

import SwiftUI
import NimbleViews
import NimbleExtensions

// MARK: - View
struct SigningTweaksView: View {
	@State private var _isAddingPresenting = false
	@StateObject private var _library = TweaksLibrary.shared
	
	@Binding var options: Options
	
	// MARK: Body
	var body: some View {
		NBList(.localized("Tweaks")) {
			_libraryTweaks()
			
			NBSection(.localized("Injection")) {
				SigningOptionsView.picker(
					.localized("Injection Path"),
					systemImage: "doc.badge.gearshape",
					selection: $options.injectPath,
					values: Options.InjectPath.allCases
				)
				SigningOptionsView.picker(
					.localized("Injection Folder"),
					systemImage: "folder.badge.gearshape",
					selection: $options.injectFolder,
					values: Options.InjectFolder.allCases
				)
				
				Toggle(isOn: $options.injectIntoExtensions) {
					Label(.localized("Inject into Extensions"), systemImage: "syringe")
				}
			}
			
			NBSection(.localized("Tweaks")) {
				if !options.injectionFiles.isEmpty {
					ForEach(options.injectionFiles, id: \.absoluteString) { tweak in
						_file(tweak: tweak)
					}
				} else {
					Text(verbatim: .localized("No files chosen."))
						.font(AppFont.footnote)
						.foregroundColor(.disabled())
				}
			}
		}
		.toolbar {
			NBToolbarButton(
				systemImage: "plus",
				style: .icon,
				placement: .topBarTrailing
			) {
				_isAddingPresenting = true
			}
		}
		.sheet(isPresented: $_isAddingPresenting) {
			FileImporterRepresentableView(
				allowedContentTypes: [.dylib, .deb],
				allowsMultipleSelection: true,
				onDocumentsPicked: { urls in
					guard !urls.isEmpty else { return }
					
					for url in urls {
						FileManager.default.moveAndStore(url, with: "FeatherTweak") { url in
							options.injectionFiles.append(url)
						}
					}
				}
			)
			.ignoresSafeArea()
		}
		.animation(.smooth, value: options.injectionFiles)
		.task { await _library.refresh() }
	}
}

// MARK: - Extension: View
extension SigningTweaksView {
	@ViewBuilder
	private func _file(tweak: URL) -> some View {
		Label(tweak.lastPathComponent, systemImage: "folder.fill")
			.lineLimit(2)
			.frame(maxWidth: .infinity, alignment: .leading)
			.swipeActions(edge: .trailing, allowsFullSwipe: true) {
				_fileActions(tweak: tweak)
			}
			.contextMenu {
				_fileActions(tweak: tweak)
			}
	}
	
	@ViewBuilder
	private func _fileActions(tweak: URL) -> some View {
		Button(role: .destructive) {
			FileManager.default.deleteStored(tweak) { url in
				if let index = options.injectionFiles.firstIndex(where: { $0 == url }) {
					options.injectionFiles.remove(at: index)
				}
			}
		} label: {
			Label(.localized("Delete"), systemImage: "trash")
		}
	}
}

// MARK: - Extension: store modifications (uploaded from the dashboard)
extension SigningTweaksView {
	/// The owner's modifications with their descriptions: pick one to inject it into this
	/// install, or download it to the device.
	@ViewBuilder
	private func _libraryTweaks() -> some View {
		if !_library.items.isEmpty {
			NBSection(.localized("Modifications Library")) {
				ForEach(_library.items) { tweak in
					_libraryRow(tweak)
				}
			} footer: {
				Text(.localized("Choose the modifications you want in this app. Tap a description to read it in full."))
			}
		}
	}
	
	private func _isSelected(_ tweak: StoreTweak) -> Bool {
		options.injectionFiles.contains { $0.lastPathComponent == tweak.fileName }
	}
	
	@ViewBuilder
	private func _libraryRow(_ tweak: StoreTweak) -> some View {
		HStack(alignment: .center, spacing: 12) {
			Button {
				_toggle(tweak)
			} label: {
				Group {
					if _library.busy.contains(tweak.id) {
						ProgressView()
					} else {
						Image(systemName: _isSelected(tweak) ? "checkmark.circle.fill" : "circle")
							.font(.system(size: 24))
							.foregroundStyle(_isSelected(tweak) ? Color.accentColor : Color.secondary)
					}
				}
				.frame(width: 30, height: 30)
			}
			.buttonStyle(.plain)
			.disabled(_library.busy.contains(tweak.id))
			
			VStack(alignment: .leading, spacing: 8) {
				HStack(spacing: 10) {
					ExecFileIcon(size: 34)
					Text(tweak.name)
						.font(AppFont.headline)
						.lineLimit(2)
						.frame(maxWidth: .infinity, alignment: .leading)
				}
				if !tweak.details.isEmpty {
					TweakDescriptionText(text: tweak.details)
				}
			}
			.frame(maxWidth: .infinity, alignment: .leading)
			
			Button {
				_library.saveToDevice(tweak)
			} label: {
				Image(systemName: "arrow.down.circle")
					.font(.system(size: 22))
					.foregroundStyle(Color.accentColor)
					.frame(width: 30, height: 30)
			}
			.buttonStyle(.plain)
		}
		.padding(.vertical, 4)
	}
	
	private func _toggle(_ tweak: StoreTweak) {
		if let stored = options.injectionFiles.first(where: { $0.lastPathComponent == tweak.fileName }) {
			FileManager.default.deleteStored(stored) { url in
				if let index = options.injectionFiles.firstIndex(where: { $0 == url }) {
					options.injectionFiles.remove(at: index)
				}
			}
			return
		}
		
		Task {
			do {
				let file = try await _library.download(tweak)
				FileManager.default.moveAndStore(file, with: "FeatherTweak") { url in
					if !options.injectionFiles.contains(where: { $0.lastPathComponent == url.lastPathComponent }) {
						options.injectionFiles.append(url)
					}
				}
			} catch {
				UIAlertController.showAlertWithOk(
					title: .localized("Download failed"),
					message: error.localizedDescription
				)
			}
		}
	}
}
