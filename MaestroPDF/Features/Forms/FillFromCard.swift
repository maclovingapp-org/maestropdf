import Contacts
import Foundation

/// Fill from My Card: the empty text fields whose names say what they want (first name, email,
/// postcode…) take those details from the user's own card in Contacts. Filled fields are left
/// alone, and the whole fill is one step that Undo takes back.
@MainActor
enum FillFromCard {
    /// What a field asks for, as far as its name and tooltip tell.
    enum Detail: CaseIterable {
        case fullName, givenName, middleName, familyName, email, phone, organization, jobTitle
        case street, street2, city, state, postalCode, country, birthday
    }

    static func run(_ model: AppModel, _ tab: DocumentTab) {
        let store = CNContactStore()
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized, .limited:
            fill(model, tab, store)
        case .notDetermined:
            store.requestAccess(for: .contacts) { granted, _ in
                Task { @MainActor in
                    if granted { fill(model, tab, CNContactStore()) } else { denied(model) }
                }
            }
        default:
            denied(model)
        }
    }

    private static func denied(_ model: AppModel) {
        model.toast(String(localized: "Maestro PDF can’t read your card. Allow it in System Settings › Privacy & Security › Contacts."))
    }

    private static func fill(_ model: AppModel, _ tab: DocumentTab, _ store: CNContactStore) {
        let keys: [CNKeyDescriptor] = [
            CNContactGivenNameKey, CNContactMiddleNameKey, CNContactFamilyNameKey, CNContactEmailAddressesKey,
            CNContactPhoneNumbersKey, CNContactOrganizationNameKey, CNContactJobTitleKey, CNContactPostalAddressesKey,
            CNContactBirthdayKey,
        ].map { $0 as CNKeyDescriptor } + [CNContactFormatter.descriptorForRequiredKeys(for: .fullName)]
        guard let me = try? store.unifiedMeContactWithKeys(toFetch: keys) else {
            return model.toast(String(localized: "There’s no My Card in Contacts. Choose Card › Make This My Card in Contacts first."))
        }
        guard let fields = try? model.engine.formFields(document: tab.id) else { return }
        var fills: [FormFill] = []
        for field in fields where field.fillable && isEmpty(field) {
            guard let detail = detail(for: field), let value = value(detail, of: me, for: field), !value.isEmpty else { continue }
            switch field.kind {
            case .text:
                let limited = field.maxLen.map { String(value.prefix(Int($0))) } ?? value
                fills.append(FormFill(name: field.name, value: .text(text: limited)))
            case .combo, .list:
                // Only an option the list already has (a country or state list).
                if let option = field.options.first(where: { $0.display.caseInsensitiveCompare(value) == .orderedSame || $0.export.caseInsensitiveCompare(value) == .orderedSame }) {
                    fills.append(FormFill(name: field.name, value: .choice(values: [option.export])))
                } else if field.editableCombo {
                    fills.append(FormFill(name: field.name, value: .choice(values: [value])))
                }
            default:
                continue
            }
        }
        guard !fills.isEmpty else {
            return model.toast(String(localized: "No empty fields here match the details on your card."))
        }
        FormActions.edit(model, tab) {
            try model.engine.formSetValues(document: tab.id, label: String(localized: "Fill from My Card"), values: fills)
        }
        model.toast(fills.count == 1 ? String(localized: "Filled 1 field from your card.")
            : String(localized: "Filled \(fills.count) fields from your card."))
    }

    private static func isEmpty(_ f: FormFieldInfo) -> Bool {
        f.value.allSatisfy { $0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    // MARK: Matching

    /// The field's name and tooltip as lowercase words: "txtFirstName_1" → ["txt", "first", "name", "1"].
    static func words(_ text: String) -> [String] {
        var spaced = ""
        var previous: Character?
        for c in text {
            if let p = previous, c.isUppercase, p.isLowercase { spaced.append(" ") }
            if let p = previous, c.isNumber != p.isNumber, c.isLetter || c.isNumber, p.isLetter || p.isNumber { spaced.append(" ") }
            spaced.append(c)
            previous = c
        }
        return spaced.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    static func detail(name: String, tooltip: String?) -> Detail? {
        // The last part of a dotted name ("form1.page1.lastName") says the most.
        let leaf = name.split(separator: ".").last.map(String.init) ?? name
        let w = words(leaf) + words(tooltip ?? "")
        let has = { (s: String) in w.contains(s) }
        let joined = w.joined()
        // Things that look like a person's details but are not.
        if has("file") || has("user") || has("username") || has("login") || has("password") || has("signature") { return nil }
        if has("spouse") || has("emergency") || has("child") || has("mother") || has("father") || has("partner") || has("employer") && !has("name") { return nil }
        if joined.contains("email") || has("mail") { return .email }
        if has("phone") || has("tel") || has("telephone") || has("mobile") || has("cell") { return .phone }
        if has("zip") || joined.contains("postcode") || joined.contains("postalcode") || (has("postal") && has("code")) { return .postalCode }
        if has("country") || has("nation") && !has("nationality") { return .country }
        if has("city") || has("town") { return .city }
        if has("state") || has("province") || has("county") || has("region") { return .state }
        if has("birth") || has("birthday") || has("dob") { return .birthday }
        if (has("address") || has("street") || has("addr")) && (has("2") || has("line2") || joined.contains("address2")) { return .street2 }
        if has("address") || has("street") || has("addr") || joined.contains("address1") { return .street }
        if has("company") || has("organization") || has("organisation") || has("business") || has("employer") || has("firm") { return .organization }
        if has("occupation") || has("position") || (has("job") && has("title")) { return .jobTitle }
        if has("first") || has("given") || has("forename") || has("fname") || joined.contains("firstname") { return .givenName }
        if has("middle") || has("mname") { return .middleName }
        if has("last") || has("family") || has("surname") || has("lname") || joined.contains("lastname") { return .familyName }
        if has("name") || has("fullname") || joined == "name" { return .fullName }
        return nil
    }

    private static func detail(for f: FormFieldInfo) -> Detail? {
        detail(name: f.name, tooltip: f.tooltip)
    }

    private static func value(_ d: Detail, of c: CNContact, for f: FormFieldInfo) -> String? {
        let address = c.postalAddresses.first?.value
        let lines = address?.street.split(whereSeparator: \.isNewline).map(String.init) ?? []
        switch d {
        case .fullName: return CNContactFormatter.string(from: c, style: .fullName)
        case .givenName: return c.givenName
        case .middleName: return c.middleName
        case .familyName: return c.familyName
        case .email: return c.emailAddresses.first.map { $0.value as String }
        case .phone:
            let w = words(f.name)
            let mobile = c.phoneNumbers.first { $0.label == CNLabelPhoneNumberMobile || $0.label == CNLabelPhoneNumberiPhone }
            let chosen = (w.contains("mobile") || w.contains("cell")) ? (mobile ?? c.phoneNumbers.first) : c.phoneNumbers.first
            return chosen?.value.stringValue
        case .organization: return c.organizationName
        case .jobTitle: return c.jobTitle
        case .street: return lines.first
        case .street2: return lines.dropFirst().joined(separator: ", ")
        case .city: return address?.city
        case .state: return address?.state
        case .postalCode: return address?.postalCode
        case .country: return address?.country
        case .birthday:
            guard let date = c.birthday.flatMap({ Calendar(identifier: .gregorian).date(from: $0) }) else { return nil }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = f.dateFormat.flatMap(Self.dateFormat) ?? "MM/dd/yyyy"
            return formatter.string(from: date)
        }
    }

    /// An Acrobat date format ("mm/dd/yyyy", "d-mmm-yy") as a DateFormatter pattern; nil when it
    /// has a time in it.
    static func dateFormat(_ acrobat: String) -> String? {
        guard !acrobat.contains(where: { "HhMsStT".contains($0) }) else { return nil }
        return acrobat.replacingOccurrences(of: "m", with: "M")
    }
}
