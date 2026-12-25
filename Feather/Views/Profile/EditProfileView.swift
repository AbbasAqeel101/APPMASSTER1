//
//  EditProfileView.swift
//  AppMaster
//
//  Profile > Profile: subscription cards (plan, device, referral code), the
//  certificate download and, behind the pencil, the photo and name.
//

import SwiftUI
import PhotosUI
import NimbleViews

struct EditProfileView: View {
	@ObservedObject private var gate = StoreGate.shared
	@AppStorage("AppMaster.profileName") private var _profileName: String = ""
	@AppStorage("AppMaster.profilePhotoVersion") private var _photoVersion: Int = 0

	@State private var _pickerItem: PhotosPickerItem?
	@State private var _didCopy = false
	@State private var _isEditing = false
	@State private var _isDownloading = false
	@State private var _files: _CertificateFiles?
	@State private var _message: String?

	private struct _CertificateFiles: Identifiable {
		let id = UUID()
		let urls: [URL]
	}

	private var _hasPhoto: Bool {
		AppMasterProfile.loadPhoto() != nil
	}

	private var _name: String {
		if !_profileName.isEmpty { return _profileName }
		return gate.subscriberName.isEmpty ? .localized("Guest") : gate.subscriberName
	}

	private var _code: String { gate.referralCode.isEmpty ? "—" : gate.referralCode }

	/// The name saved on the dashboard; "iPhone" when there is none.
	private var _device: String {
		gate.deviceName.isEmpty ? UIDevice.current.model : gate.deviceName
	}

	// MARK: Body
	var body: some View {
		ScrollView {
			VStack(alignment: .leading, spacing: 12) {
				_card {
					ProfileAvatarView(size: 44)
					VStack(alignment: .leading, spacing: 2) {
						Text(_name).font(AppFont.headline)
						Text(verbatim: .localized("Points: %@", arguments: "\(gate.points)"))
							.font(AppFont.subheadline)
							.foregroundStyle(.secondary)
					}
				}

				_title(.localized("Current Plan"))
				_card {
					Image(systemName: "crown.fill")
						.font(.system(size: 18))
						.foregroundStyle(.white)
						.frame(width: 44, height: 44)
						.background(Circle().fill(LinearGradient(colors: [Color(red: 0.95, green: 0.80, blue: 0.42), Color(red: 0.66, green: 0.48, blue: 0.14)], startPoint: .top, endPoint: .bottom)))
					VStack(alignment: .leading, spacing: 2) {
						Text(.localized("VIP Member")).font(AppFont.headline)
						Text(gate.planName.isEmpty ? "VIP" : gate.planName).font(AppFont.subheadline).foregroundStyle(.secondary)
					}
				}

				_title(.localized("My Device"))
				_card {
					Image(systemName: "iphone")
						.font(.system(size: 40, weight: .ultraLight))
						.frame(width: 44)
					VStack(alignment: .leading, spacing: 3) {
						Text(verbatim: _device).font(AppFont.headline)
						Text(verbatim: "UDID: \(gate.udid.isEmpty ? "—" : gate.udid)")
							.font(.system(size: 12))
							.foregroundStyle(.secondary)
							.lineLimit(1)
							.minimumScaleFactor(0.7)
							.textSelection(.enabled)
						Text(verbatim: .localized("Referral Code: %@", arguments: _code))
							.font(.system(size: 12))
							.foregroundStyle(.secondary)
					}
				}

				_button(.localized("Download Certificate"), symbol: "square.and.arrow.down.fill", busy: _isDownloading) {
					_download()
				}
				.padding(.top, 6)

				_button(.localized(_didCopy ? "Copied" : "Copy Code"), symbol: _didCopy ? "checkmark" : "doc.on.doc.fill") {
					UIPasteboard.general.string = gate.referralCode
					UINotificationFeedbackGenerator().notificationOccurred(.success)
					_didCopy = true
					DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { _didCopy = false }
				}
				.disabled(gate.referralCode.isEmpty)
			}
			.padding(16)
			.padding(.top, 36)
		}
		.background(AppTheme.background.ignoresSafeArea())
		.navigationTitle(.localized("Profile"))
		.toolbar {
			ToolbarItem(placement: .topBarTrailing) {
				Button { _isEditing = true } label: { Image(systemName: "pencil") }
			}
		}
		.sheet(isPresented: $_isEditing) { _editSheet() }
		.sheet(item: $_files) { files in
			_ShareSheet(urls: files.urls)
		}
		.alert(_message ?? "", isPresented: Binding(get: { _message != nil }, set: { if !$0 { _message = nil } })) {
			Button(.localized("OK"), role: .cancel) {}
		}
		.task {
			// the device name / UDID come with the subscription check
			// also refreshes the points
			await gate.check(silent: true)
		}
	}

	private func _download() {
		guard !_isDownloading else { return }
		_isDownloading = true
		Task { @MainActor in
			defer { _isDownloading = false }
			do {
				_files = _CertificateFiles(urls: try await gate.certificateFiles())
			} catch StoreGate.CertificateError.missing {
				_message = .localized("No certificate is linked to your subscription.")
			} catch {
				_message = .localized("Could not download the certificate.")
			}
		}
	}
}

// MARK: - Pieces
private struct _ShareSheet: UIViewControllerRepresentable {
	let urls: [URL]

	func makeUIViewController(context: Context) -> UIActivityViewController {
		let controller = UIActivityViewController(activityItems: urls, applicationActivities: nil)
		// the files hold a private key: nothing stays in the temporary folder
		controller.completionWithItemsHandler = { _, _, _, _ in
			for url in urls { try? FileManager.default.removeItem(at: url) }
		}
		return controller
	}

	func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

extension EditProfileView {
	private func _title(_ title: String) -> some View {
		Text(title)
			.font(AppFont.subheadline)
			.foregroundStyle(.secondary)
			.padding(.horizontal, 12)
			.padding(.top, 20)
	}

	private func _card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
		HStack(spacing: 12) {
			content()
			Spacer(minLength: 0)
		}
		.padding(.horizontal, 14)
		.padding(.vertical, 16)
		.overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))
	}

	private func _button(_ title: String, symbol: String, busy: Bool = false, action: @escaping () -> Void) -> some View {
		Button(action: action) {
			HStack(spacing: 10) {
				if busy {
					ProgressView().tint(Color(uiColor: .systemBackground))
				} else {
					Image(systemName: symbol)
				}
				Text(title).font(AppFont.subheadline.weight(.semibold))
			}
			.foregroundStyle(Color(uiColor: .systemBackground))
			.frame(maxWidth: .infinity, minHeight: 46)
			.background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary))
		}
		.buttonStyle(.plain)
	}

	private func _editSheet() -> some View {
		NavigationStack {
			Form {
				_photoSection()
				Section(.localized("Name")) {
					TextField(.localized("Name"), text: $_profileName)
						.padding(.horizontal, 14)
						.frame(minHeight: 48)
						.background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.black))
						.overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.25), lineWidth: 1))
				}
				.listRowBackground(Color.clear)
				.listRowInsets(EdgeInsets())
			}
			.navigationTitle(.localized("Edit Profile"))
			.toolbar {
				ToolbarItem(placement: .confirmationAction) {
					Button(.localized("Done")) { _isEditing = false }
				}
			}
			.onChange(of: _pickerItem) { newItem in
				guard let newItem else { return }
				Task {
					if
						let data = try? await newItem.loadTransferable(type: Data.self),
						let image = UIImage(data: data)
					{
						AppMasterProfile.savePhoto(image)
						_photoVersion += 1
					}
					_pickerItem = nil
				}
			}
		}
	}

	@ViewBuilder
	private func _photoSection() -> some View {
		Section {
			VStack(spacing: 12) {
				ProfileAvatarView(size: 104)

				PhotosPicker(selection: $_pickerItem, matching: .images) {
					Text(.localized("Change Photo"))
				}

				if _hasPhoto {
					Button(.localized("Remove Photo"), role: .destructive) {
						AppMasterProfile.deletePhoto()
						_photoVersion += 1
					}
					.font(AppFont.footnote)
				}
			}
			.frame(maxWidth: .infinity)
			.padding(.vertical, 8)
		}
		.listRowBackground(EmptyView())
	}
}
