import Foundation

@main
enum PhoneScreenAssociationTests {
    private static let phoneID = "00008130-000161141E43001C"
    private static let otherPhoneID = "00008130-000161141E43001D"
    private static let oldPhoneID = "1234567890abcdef1234567890abcdef12345678"
    private static let privacyID = "37AC1A53-65FF-4A8A-B7F3-EE145C7F8631"
    private static let secondPrivacyID = "37AC1A53-65FF-4A8A-B7F3-EE145C7F8632"
    private static let address = "AA:BB:CC:DD:EE:15"
    private static let otherAddress = "AA:BB:CC:DD:EE:16"

    static func main() {
        renamedPhonesKeepTheirHardwareRoutes()
        let phone = identity()
        precondition(PhoneScreenAssociation.attachedPhoneID(for: address, phones: [phone], previousID: nil) == phoneID)
        let locked = PhoneScreenPhoneIdentity(id: phoneID, name: phone.name, bluetoothAddress: nil, trusted: false)
        precondition(PhoneScreenAssociation.attachedPhoneID(for: address, phones: [locked], previousID: phoneID) == phoneID)
        precondition(PhoneScreenAssociation.attachedPhoneID(for: address, phones: [], previousID: phoneID) == nil)
        precondition(PhoneScreenAssociation.attachedPhoneID(for: otherAddress, phones: [phone], previousID: phoneID) == nil)
        let source = screen()

        expect([phone], [source], privacyID)
        expect([identity(name: " SOCIAL15PRO\n")], [screen(name: "social15pro")], privacyID)
        expect([identity(name: "Renée")], [screen(name: "Rene\u{301}e")], privacyID)

        for spelling in ["aabbccddee15", "AA-BB-CC-DD-EE-15", "aabb.ccdd.ee15", "AA BB CC DD EE 15", " \nAA:BB:CC:DD:EE:15\t"] {
            precondition(PhoneScreenAssociation.selectedPhone(bluetoothAddress: spelling, phones: [phone]) == phone)
            precondition(PhoneScreenAssociation.selectedPhone(bluetoothAddress: address, phones: [identity(address: spelling)]) != nil)
            expect([phone], [source], privacyID, address: spelling)
        }
        for invalid in ["", "AA:BB:CC:DD:EE", "AA:BB:CC:DD:EE:15:00", "GG:BB:CC:DD:EE:15", "AA:BB-CC:DD:EE:15",
                        "Address AA:BB:CC:DD:EE:15", "AA::BB::CC::DD::EE::15", "AA:BB:CC:DD:EE:15?", "AABBCCDDEE15garbage"] {
            precondition(PhoneScreenAssociation.selectedPhone(bluetoothAddress: invalid, phones: [phone]) == nil)
            expect([identity(address: invalid)], [source], nil)
        }

        let physical = screen(id: "physical-source", name: "Another visible name", uniqueID: phoneID.lowercased().replacingOccurrences(of: "-", with: ""))
        expect([phone], [physical], "physical-source")
        expect([identity(id: phoneID.replacingOccurrences(of: "-", with: ""))], [screen(id: "physical-source", uniqueID: phoneID)], "physical-source")
        expect([identity(id: oldPhoneID)], [screen(id: "old-source", uniqueID: oldPhoneID.uppercased())], "old-source")
        let other = identity(id: otherPhoneID, name: "Other Phone", address: otherAddress)
        let otherPhysical = screen(id: "other-source", name: "Other Phone", uniqueID: otherPhoneID)
        expect([other, phone], [otherPhysical, physical], "physical-source")
        expect([phone, other], [physical, otherPhysical], "physical-source")
        expect([phone, other], [source, physical], "physical-source")
        expect([other, phone], [otherPhysical, physical], "physical-source", address: phoneID)
        expect([phone, other], [physical, otherPhysical], "other-source", address: otherPhoneID)
        let sameName = identity(id: otherPhoneID, address: otherAddress)
        let ambiguous = [source, screen(id: secondPrivacyID)]
        precondition(PhoneScreenAssociation.canRestore(privacyID, physicalID: phoneID, for: address,
            phones: [other, phone], sources: [otherPhysical, source]))
        for (phones, sources) in [
            ([phone], [screen(id: secondPrivacyID)]),
            ([identity(id: otherPhoneID)], [source]),
            ([identity(trusted: false)], [source]),
            ([phone, sameName], ambiguous),
            ([phone, other], [otherPhysical])
        ] {
            precondition(!PhoneScreenAssociation.canRestore(privacyID, physicalID: phoneID, for: address,
                phones: phones, sources: sources), "Restored an ambiguous or changed USB binding")
        }
        precondition(!PhoneScreenAssociation.allowsSelection(privacyID, for: address, phones: [phone, sameName],
            sources: ambiguous, automatic: true), "Equal names must not auto-assign screens")
        precondition(PhoneScreenAssociation.allowsSelection(privacyID, for: address, phones: [phone, sameName],
            sources: ambiguous, automatic: false), "Manual selection can disambiguate opaque IDs")
        precondition(!PhoneScreenAssociation.allowsSelection("other-source", for: address, phones: [phone, other],
            sources: [otherPhysical], automatic: false), "Manual selection cannot steal a physical screen")
        precondition(!PhoneScreenAssociation.allowsSelection(privacyID, for: otherAddress, phones: [phone, other],
            sources: [source], automatic: false), "Manual selection cannot steal another phone's named screen")
        precondition(!PhoneScreenAssociation.allowsSelection(privacyID, for: address, phones: [identity(trusted: false)],
            sources: [source], automatic: false), "A loss of trust invalidates the binding")

        expect([phone, other], [source], privacyID)
        expect([phone], [source, screen(id: secondPrivacyID, name: "Other Phone")], privacyID)
        expect([phone, other], [source, screen(id: secondPrivacyID, name: "Other Phone")], privacyID)
        expect([identity(name: "iPhone"), identity(id: otherPhoneID, name: "iPhone", address: otherAddress)], [screen(name: "iPhone")], nil)
        expect([phone], [source, screen(id: secondPrivacyID, name: "SOCIAL15PRO")], nil)
        expect([phone, identity(id: otherPhoneID, name: "iPhone", address: otherAddress)], [screen(name: "iPhone"), screen(id: secondPrivacyID, name: "iPhone")], nil)
        expect([phone, identity(id: otherPhoneID, address: otherAddress, trusted: false)], [source], nil)
        expect([phone], [screen(name: "Other Phone")], nil)
        expect([identity(name: "")], [screen(name: "")], nil)
        expect([identity(name: "SOCIAL 15 PRO")], [screen(name: "SOCIAL  15 PRO")], nil)
        expect([identity(trusted: false)], [source], nil)
        expect([identity(address: nil)], [source], nil)
        expect([identity(address: otherAddress)], [source], nil)
        expect([identity(id: "not-a-USB-UDID")], [source], nil)
        expect([phone], [screen(id: "unknown-opaque-id", uniqueID: "unknown-opaque-id")], nil)
        expect([phone], [screen(uniqueID: otherPhoneID)], nil)
        expect([phone], [screen(id: "", uniqueID: privacyID)], nil)
        expect([], [source], nil)
        expect([phone], [], nil)

        expect([phone, phone], [physical], nil)
        expect([phone, identity(id: phoneID.replacingOccurrences(of: "-", with: ""), address: otherAddress)], [physical], nil)
        expect([phone, identity(id: otherPhoneID)], [physical], nil)
        expect([phone, identity(id: otherPhoneID, trusted: false)], [physical], nil)
        expect([phone], [physical, physical], nil)
        expect([phone], [physical, screen(id: "PHYSICAL-SOURCE", uniqueID: otherPhoneID)], nil)
        expect([phone], [physical, screen(id: "another-physical-source", uniqueID: phoneID)], nil)
        expect([phone], [source, screen(id: privacyID.lowercased())], nil)
        expect([phone], [physical, screen(id: "duplicate-one", uniqueID: privacyID), screen(id: "duplicate-two", uniqueID: privacyID.lowercased())], nil)

        print("Phone screen association tests passed (including renamed phones and conflicting control targets)")
    }

    private static func renamedPhonesKeepTheirHardwareRoutes() {
        let first = identity(name: "SR2")
        let second = identity(id: otherPhoneID, name: "SR1", address: otherAddress)
        let phones = [second, first]
        let screens = [screen(name: "SR1"), screen(id: secondPrivacyID, name: "SR2")]
        precondition(PhoneScreenAssociation.trustedName(for: address, phones: phones) == "SR2")
        precondition(PhoneScreenAssociation.trustedName(for: otherAddress, phones: phones) == "SR1")
        expect(phones, screens, secondPrivacyID)
        expect(phones.reversed(), screens.reversed(), privacyID, address: otherAddress)
        func canControl(_ name: String, _ physicalID: String?, _ inventory: [PhoneScreenPhoneIdentity]) -> Bool {
            PhoneScreenAssociation.matchesControlTarget(identifier: address, name: name,
                                                        screenPhoneID: physicalID, phones: inventory)
        }
        precondition(!canControl("SR1", phoneID, phones), "Stale pairing label authorized input")
        precondition(!canControl("SR2", otherPhoneID, phones), "Wrong screen owner authorized input")
        precondition(canControl("SR2", phoneID, phones))
        precondition(!canControl("SR2", phoneID, []), "Lost USB identity authorized input")
        precondition(!canControl("SR2", nil, [identity(name: "SR2", trusted: false)]))
        precondition(!canControl("SR1", nil, [second]), "Another phone owns the visible name")
        precondition(canControl("SR2", nil, []), "Standalone Bluetooth pointer test should still work")
        let duplicate = identity(id: otherPhoneID, name: "SR1", address: address)
        precondition(PhoneScreenAssociation.trustedName(for: address, phones: [first, duplicate]) == nil)
        precondition(!canControl("SR2", phoneID, [first, duplicate]))
    }

    private static func identity(id: String = phoneID, name: String = "SOCIAL15PRO", address: String? = address, trusted: Bool = true) -> PhoneScreenPhoneIdentity {
        .init(id: id, name: name, bluetoothAddress: address, trusted: trusted)
    }

    private static func screen(id: String = privacyID, name: String = "SOCIAL15PRO", uniqueID: String? = nil) -> PhoneScreenSource {
        .init(id: id, name: name, deviceUniqueID: uniqueID ?? id)
    }

    private static func expect(_ phones: [PhoneScreenPhoneIdentity], _ sources: [PhoneScreenSource], _ expected: String?, address: String = address) {
        let actual = PhoneScreenAssociation.matchingSource(bluetoothAddress: address, phones: phones, sources: sources)
        precondition(actual == expected, "Expected source \(String(describing: expected)), received \(String(describing: actual))")
    }
}
