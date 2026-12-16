import Foundation

struct PhoneScreenPhoneIdentity: Sendable, Equatable {
    let id: String
    let name: String
    let bluetoothAddress: String?
    let trusted: Bool
}

enum PhoneScreenAssociation {
    /// Keep a known attachment visible if a locked phone temporarily omits its Bluetooth address.
    static func attachedPhoneID(for identifier: String, phones: [PhoneScreenPhoneIdentity],
                                previousID: String?) -> String? {
        if let match = selectedPhone(bluetoothAddress: identifier, phones: phones) { return match.id }
        guard let previousID else { return nil }
        let matches = phones.filter { $0.id == previousID }
        guard matches.count == 1, matches[0].bluetoothAddress == nil else { return nil }
        return previousID
    }

    /// An interrupted preview can only reopen automatically if both original
    /// identities are still unambiguous. Never infer a new binding from a name.
    static func canRestore(_ sourceID: String, physicalID: String, for identifier: String,
                           phones: [PhoneScreenPhoneIdentity], sources: [PhoneScreenSource]) -> Bool {
        selectedPhone(bluetoothAddress: identifier, phones: phones)?.id == physicalID &&
            matchingSource(bluetoothAddress: identifier, phones: phones, sources: sources) == sourceID
    }

    // A card's saved name can predate a rename or a swap of two phone names.
    // Resolve only by hardware identity. Never move a pairing to follow a name.
    static func trustedName(for identifier: String, phones: [PhoneScreenPhoneIdentity]) -> String? {
        guard let phone = selectedPhone(bluetoothAddress: identifier, phones: phones) else { return nil }
        let name = phone.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    static func matchesControlTarget(identifier: String, name: String, screenPhoneID: String?,
                                     phones: [PhoneScreenPhoneIdentity]) -> Bool {
        let label = canonicalName(name)
        guard !label.isEmpty else { return false }
        guard let phone = selectedPhone(bluetoothAddress: identifier, phones: phones) else {
            // A standalone Bluetooth pointer test is allowed without a USB preview,
            // unless the attached phones contradict the target shown in the UI.
            guard screenPhoneID == nil, let address = canonicalBluetoothAddress(identifier) else { return false }
            return !phones.contains {
                canonicalName($0.name) == label || $0.bluetoothAddress.flatMap(canonicalBluetoothAddress) == address
            }
        }
        if let screenPhoneID, canonicalPhysicalDeviceID(phone.id) != canonicalPhysicalDeviceID(screenPhoneID) {
            return false
        }
        return label == canonicalName(phone.name)
    }

    static func selectedPhone(bluetoothAddress: String, phones: [PhoneScreenPhoneIdentity]) -> PhoneScreenPhoneIdentity? {
        guard hasUniqueIdentities(phones.map(\.id)) else { return nil }
        // A USB-only registration is keyed by physical ID instead of Bluetooth address.
        if let udid = canonicalPhysicalDeviceID(bluetoothAddress) {
            return phones.first { $0.trusted && canonicalPhysicalDeviceID($0.id) == udid }
        }
        guard let address = canonicalBluetoothAddress(bluetoothAddress) else { return nil }
        let matching = phones.filter { phone in
            phone.bluetoothAddress.flatMap(canonicalBluetoothAddress) == address
        }
        guard matching.count == 1, let phone = matching.first, phone.trusted,
              canonicalPhysicalDeviceID(phone.id) != nil else { return nil }
        return phone
    }

    static func matchingSource(bluetoothAddress: String, phones: [PhoneScreenPhoneIdentity], sources: [PhoneScreenSource]) -> String? {
        guard let phone = selectedPhone(bluetoothAddress: bluetoothAddress, phones: phones),
              let physicalID = canonicalPhysicalDeviceID(phone.id),
              hasUniqueIdentities(sources.map(\.id)),
              hasUniqueIdentities(sources.map(\.deviceUniqueID)) else { return nil }

        let physicalMatches = sources.filter {
            canonicalPhysicalDeviceID($0.deviceUniqueID) == physicalID
        }
        if physicalMatches.count == 1 { return physicalMatches[0].id }
        guard physicalMatches.isEmpty else { return nil }

        let phoneName = canonicalName(phone.name)
        guard !phoneName.isEmpty else { return nil }
        let namedPhones = phones.filter { canonicalName($0.name) == phoneName }
        let namedSources = sources.filter { canonicalName($0.name) == phoneName }
        guard namedPhones.count == 1, namedSources.count == 1, let source = namedSources.first,
              UUID(uuidString: source.deviceUniqueID.trimmingCharacters(in: .whitespacesAndNewlines)) != nil else { return nil }
        return source.id
    }

    /// Manual selection can resolve opaque screen IDs, but cannot override a known owner.
    static func allowsSelection(_ sourceID: String, for identifier: String, phones: [PhoneScreenPhoneIdentity],
                                sources: [PhoneScreenSource], automatic: Bool) -> Bool {
        guard let phone = selectedPhone(bluetoothAddress: identifier, phones: phones),
              let source = sources.first(where: { $0.id == sourceID }),
              hasUniqueIdentities(sources.map(\.id)), hasUniqueIdentities(sources.map(\.deviceUniqueID)) else { return false }
        if let matched = matchingSource(bluetoothAddress: identifier, phones: phones, sources: sources) {
            return sourceID == matched
        }
        guard !automatic, canonicalPhysicalDeviceID(source.deviceUniqueID) == nil else { return false }
        let name = canonicalName(source.name)
        return name.isEmpty || name == canonicalName(phone.name) || !phones.contains { canonicalName($0.name) == name }
    }

    private static func canonicalBluetoothAddress(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let validPatterns = [
            #"^[0-9A-Fa-f]{12}$"#,
            #"^(?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$"#,
            #"^(?:[0-9A-Fa-f]{2}-){5}[0-9A-Fa-f]{2}$"#,
            #"^(?:[0-9A-Fa-f]{4}\.){2}[0-9A-Fa-f]{4}$"#,
            #"^(?:[0-9A-Fa-f]{2}[ \t]+){5}[0-9A-Fa-f]{2}$"#,
        ]
        guard validPatterns.contains(where: { value.range(of: $0, options: .regularExpression) != nil }) else { return nil }
        return value.filter { $0.isASCII && $0.isHexDigit }.uppercased()
    }

    private static func canonicalPhysicalDeviceID(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.range(of: #"^(?:[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}|[0-9A-Fa-f]{24}|[0-9A-Fa-f]{40})$"#,
                          options: .regularExpression) != nil else { return nil }
        return value.replacingOccurrences(of: "-", with: "").lowercased()
    }

    private static func hasUniqueIdentities(_ identifiers: [String]) -> Bool {
        var seen = Set<String>()
        for identifier in identifiers {
            let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return false }
            let key: String
            if let physical = canonicalPhysicalDeviceID(trimmed) {
                key = physical
            } else if let uuid = UUID(uuidString: trimmed) {
                key = uuid.uuidString.lowercased()
            } else {
                key = trimmed.lowercased()
            }
            guard seen.insert(key).inserted else { return false }
        }
        return true
    }

    private static func canonicalName(_ input: String) -> String {
        input.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}
