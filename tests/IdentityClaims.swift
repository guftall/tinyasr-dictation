import Foundation
@main struct IdentityClaimsTests {
    static func main() throws {
        let now = Date(timeIntervalSince1970: 1000)
        let valid: [String:Any] = ["iss":"https://auth.openai.com", "aud":"client", "sub":"subject", "exp":1100.0, "iat":900.0, "nonce":"nonce"]
        func check(_ claims: [String:Any]) throws {
            try validateIdentityClaims(claims, client:"client", nonce:"nonce", now:now)
        }
        try check(valid)
        var multiple = valid
        multiple["aud"] = ["other", "client"]; multiple["azp"] = "client"
        try check(multiple)
        let invalid: [(String,Any)] = [("iss","other"),("aud","other"),("exp",900.0),("iat",1100.0),("nbf",1100.0),("sub",""),("nonce","wrong"),("azp","other")]
        for (key,value) in invalid {
            var claims = valid; claims[key] = value
            do { try check(claims); fatalError("Accepted invalid \\(key)") }
            catch is ChatError {}
        }
        multiple.removeValue(forKey:"azp")
        do { try check(multiple); fatalError("Accepted missing authorized party") } catch is ChatError {}
        print("PASS: identity claims and rejection branches")
    }
}
