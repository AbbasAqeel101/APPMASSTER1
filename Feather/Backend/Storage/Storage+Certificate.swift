//
//  Storage+Certificate.swift
//  Feather
//
//  Created by samara on 16.04.2025.
//

import CoreData
import UIKit.UIImpactFeedbackGenerator
import ZsignSwift

// MARK: - Class extension: certificate
extension Storage {
	func addCertificate(
		uuid: String,
		password: String? = nil,
		nickname: String? = nil,
		ppq: Bool = false,
		expiration: Date,
		isDefault: Bool = false,
		completion: @escaping (Error?) -> Void
	) {
		let generator = UIImpactFeedbackGenerator(style: .light)
		
		let new = CertificatePair(context: context)
		new.uuid = uuid
		new.date = Date()
		new.password = password
		new.ppQCheck = ppq
		new.expiration = expiration
		new.nickname = nickname
		new.isDefault = isDefault
		Storage.shared.revokagedCertificate(for: new)
		saveContext()
		generator.impactOccurred()
		completion(nil)
	}
	
	func deleteCertificate(for cert: CertificatePair) {
		if let url = getUuidDirectory(for: cert) {
			try? FileManager.default.removeItem(at: url)
		}
		context.delete(cert)
		saveContext()
	}
	
	func getCertificate(for index: Int) -> CertificatePair? {
		let fetchRequest: NSFetchRequest<CertificatePair> = CertificatePair.fetchRequest()
		fetchRequest.sortDescriptors = [NSSortDescriptor(keyPath: \CertificatePair.date, ascending: false)]

		guard
			let results = try? context.fetch(fetchRequest),
			index >= 0 && index < results.count
		else {
			return nil
		}
		
		return results[index]
	}
	
	func revokagedCertificate(for cert: CertificatePair) {
		guard !cert.revoked else { return }
		
		Zsign.checkRevokage(
			provisionPath: Storage.shared.getFile(.provision, from: cert)?.path ?? "",
			p12Path: Storage.shared.getFile(.certificate, from: cert)?.path ?? "",
			p12Password: cert.password ?? ""
		) { (status, _, _) in
			if status == 1 {
				DispatchQueue.main.async {
					cert.revoked = true
					self.saveContext()
				}
			}
		}
	}
	
	enum FileRequest: String {
		case certificate = "p12"
		case provision = "mobileprovision"
	}
	
	func getFile(_ type: FileRequest, from cert: CertificatePair) -> URL? {
		guard let url = getUuidDirectory(for: cert) else {
			return nil
		}
		
		return FileManager.default.getPath(in: url, for: type.rawValue)
	}
	
	func getProvisionFileDecoded(for cert: CertificatePair) -> Certificate? {
		guard let url = getFile(.provision, from: cert) else {
			return nil
		}
		
		let read = CertificateReader(url)
		return read.decoded
	}
	
	/// The explicit App ID stored in the certificate's provisioning profile, without
	/// the team-ID prefix: `3Z654PH6LH.app.tangerine1895.ziziphus8498` -> `app.tangerine1895.ziziphus8498`.
	/// Returns `nil` for wildcard profiles (`TEAMID.*` / `TEAMID.com.foo.*`) because they
	/// accept any matching bundle identifier and there is nothing specific to match.
	func getCertificateAppIdentifier(for cert: CertificatePair) -> String? {
		Self.appIdentifier(from: getProvisionFileDecoded(for: cert))
	}
	
	/// App ID of the provisioning profile embedded in THIS store (the profile of the certificate the
	/// store itself was installed with, i.e. the subscriber's certificate). Used by "Match Certificate
	/// Identifier" when no certificate is selected on the Customize screen.
	static func embeddedAppIdentifier() -> String? {
		guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") else {
			return nil
		}
		return appIdentifier(from: CertificateReader(url).decoded)
	}
	
	/// `application-identifier` is always "<PREFIX>.<bundle id>" and the prefix (team ID, e.g.
	/// 3Z654PH6LH) never contains a dot, so everything up to and including the first dot is dropped.
	/// Wildcard profiles (`TEAMID.*`) return `nil`: there is nothing specific to match.
	static func appIdentifier(from decoded: Certificate?) -> String? {
		guard
			let decoded,
			let full = (decoded.Entitlements?["application-identifier"]?.value as? String)?
				.trimmingCharacters(in: .whitespacesAndNewlines),
			!full.isEmpty,
			let dot = full.firstIndex(of: ".")
		else {
			return nil
		}
		
		let identifier = String(full[full.index(after: dot)...])
		guard !identifier.isEmpty, !identifier.contains("*") else {
			return nil
		}
		return identifier
	}
	
	func getUuidDirectory(for cert: CertificatePair) -> URL? {
		guard let uuid = cert.uuid else {
			return nil
		}
		
		return FileManager.default.certificates(uuid)
	}
	
	func getAllCertificates() -> [CertificatePair] {
		let fetchRequest: NSFetchRequest<CertificatePair> = CertificatePair.fetchRequest()
		fetchRequest.sortDescriptors = [NSSortDescriptor(keyPath: \CertificatePair.date, ascending: false)]
		return (try? context.fetch(fetchRequest)) ?? []
	}
}
