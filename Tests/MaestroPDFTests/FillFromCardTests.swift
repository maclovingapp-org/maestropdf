import Testing
@testable import MaestroPDF

@MainActor
struct FillFromCardTests {
    @Test func namesSayWhatTheyWant() {
        let cases: [(String, FillFromCard.Detail?)] = [
            ("FirstName", .givenName), ("txtFirstName_1", .givenName), ("first_name", .givenName), ("Given Name", .givenName),
            ("LastName", .familyName), ("Surname", .familyName), ("form1.page1.lastName", .familyName),
            ("Middle Initial", .middleName), ("Name", .fullName), ("Full Name", .fullName), ("Applicant Name", .fullName),
            ("Email", .email), ("E-mail Address", .email), ("eMail", .email),
            ("Phone", .phone), ("Mobile Number", .phone), ("Tel", .phone),
            ("Address", .street), ("Street Address", .street), ("Address Line 2", .street2), ("Address2", .street2),
            ("City", .city), ("State", .state), ("Province", .state), ("ZIP", .postalCode), ("Postcode", .postalCode),
            ("Postal Code", .postalCode), ("Country", .country),
            ("Company Name", .organization), ("Organisation", .organization), ("Job Title", .jobTitle), ("Occupation", .jobTitle),
            ("Date of Birth", .birthday), ("DOB", .birthday),
            // Not the user's own details.
            ("File Name", nil), ("User Name", nil), ("Spouse Name", nil), ("Emergency Contact Phone", nil),
            ("Signature", nil), ("Amount", nil), ("Check Box 1", nil),
        ]
        for (name, expected) in cases {
            #expect(FillFromCard.detail(name: name, tooltip: nil) == expected, "\(name)")
        }
    }

    @Test func tooltipHelpsAnUnhelpfulName() {
        #expect(FillFromCard.detail(name: "Text1", tooltip: "Your email address") == .email)
    }

    @Test func acrobatDateFormats() {
        #expect(FillFromCard.dateFormat("mm/dd/yyyy") == "MM/dd/yyyy")
        #expect(FillFromCard.dateFormat("d-mmm-yy") == "d-MMM-yy")
        #expect(FillFromCard.dateFormat("mm/dd/yyyy HH:MM") == nil)
    }
}
