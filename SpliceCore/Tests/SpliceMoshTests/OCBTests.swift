import XCTest
@testable import SpliceMosh

/// RFC 7253 Appendix A, for the parameter set mosh uses: AES-128, 96-bit nonce, 128-bit tag.
/// (The Appendix's 96-bit-tag vector and the 192/256-bit-key results do not apply.)
final class OCBTests: XCTestCase {
    private let key = hex("000102030405060708090A0B0C0D0E0F")

    private struct Vector {
        let nonce: String, ad: String, plaintext: String, ciphertext: String
    }

    private let vectors: [Vector] = [
        .init(nonce: "BBAA99887766554433221100", ad: "", plaintext: "",
              ciphertext: "785407BFFFC8AD9EDCC5520AC9111EE6"),
        .init(nonce: "BBAA99887766554433221101", ad: "0001020304050607", plaintext: "0001020304050607",
              ciphertext: "6820B3657B6F615A5725BDA0D3B4EB3A257C9AF1F8F03009"),
        .init(nonce: "BBAA99887766554433221102", ad: "0001020304050607", plaintext: "",
              ciphertext: "81017F8203F081277152FADE694A0A00"),
        .init(nonce: "BBAA99887766554433221103", ad: "", plaintext: "0001020304050607",
              ciphertext: "45DD69F8F5AAE72414054CD1F35D82760B2CD00D2F99BFA9"),
        .init(nonce: "BBAA99887766554433221104", ad: "000102030405060708090A0B0C0D0E0F", plaintext: "000102030405060708090A0B0C0D0E0F",
              ciphertext: "571D535B60B277188BE5147170A9A22C3AD7A4FF3835B8C5701C1CCEC8FC3358"),
        .init(nonce: "BBAA99887766554433221105", ad: "000102030405060708090A0B0C0D0E0F", plaintext: "",
              ciphertext: "8CF761B6902EF764462AD86498CA6B97"),
        .init(nonce: "BBAA99887766554433221106", ad: "", plaintext: "000102030405060708090A0B0C0D0E0F",
              ciphertext: "5CE88EC2E0692706A915C00AEB8B2396F40E1C743F52436BDF06D8FA1ECA343D"),
        .init(nonce: "BBAA99887766554433221107", ad: "000102030405060708090A0B0C0D0E0F1011121314151617",
              plaintext: "000102030405060708090A0B0C0D0E0F1011121314151617",
              ciphertext: "1CA2207308C87C010756104D8840CE1952F09673A448A122C92C62241051F57356D7F3C90BB0E07F"),
        .init(nonce: "BBAA99887766554433221108", ad: "000102030405060708090A0B0C0D0E0F1011121314151617", plaintext: "",
              ciphertext: "6DC225A071FC1B9F7C69F93B0F1E10DE"),
        .init(nonce: "BBAA99887766554433221109", ad: "", plaintext: "000102030405060708090A0B0C0D0E0F1011121314151617",
              ciphertext: "221BD0DE7FA6FE993ECCD769460A0AF2D6CDED0C395B1C3CE725F32494B9F914D85C0B1EB38357FF"),
        .init(nonce: "BBAA9988776655443322110A", ad: "000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F",
              plaintext: "000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F",
              ciphertext: "BD6F6C496201C69296C11EFD138A467ABD3C707924B964DEAFFC40319AF5A48540FBBA186C5553C68AD9F592A79A4240"),
        .init(nonce: "BBAA9988776655443322110B", ad: "000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F", plaintext: "",
              ciphertext: "FE80690BEE8A485D11F32965BC9D2A32"),
        .init(nonce: "BBAA9988776655443322110C", ad: "", plaintext: "000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F",
              ciphertext: "2942BFC773BDA23CABC6ACFD9BFD5835BD300F0973792EF46040C53F1432BCDFB5E1DDE3BC18A5F840B52E653444D5DF"),
        .init(nonce: "BBAA9988776655443322110D",
              ad: "000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F2021222324252627",
              plaintext: "000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F2021222324252627",
              ciphertext: "D5CA91748410C1751FF8A2F618255B68A0A12E093FF454606E59F9C1D0DDC54B65E8628E568BAD7AED07BA06A4A69483A7035490C5769E60"),
        .init(nonce: "BBAA9988776655443322110E",
              ad: "000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F2021222324252627", plaintext: "",
              ciphertext: "C5CD9D1850C141E358649994EE701B68"),
        .init(nonce: "BBAA9988776655443322110F", ad: "",
              plaintext: "000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F2021222324252627",
              ciphertext: "4412923493C57D5DE0D700F753CCE0D1D2D95060122E9F15A5DDBFC5787E50B5CC55EE507BCB084E479AD363AC366B95A98CA5F3000B1479"),
    ]

    func testAppendixAVectorsEncrypt() throws {
        let ocb = try AESOCB(key: key)
        for (i, v) in vectors.enumerated() {
            let sealed = try ocb.seal(nonce: hex(v.nonce), associatedData: hex(v.ad), plaintext: hex(v.plaintext))
            XCTAssertEqual(toHex(sealed), v.ciphertext, "vector \(i)")
        }
    }

    func testAppendixAVectorsDecrypt() throws {
        let ocb = try AESOCB(key: key)
        for (i, v) in vectors.enumerated() {
            let opened = try ocb.open(nonce: hex(v.nonce), associatedData: hex(v.ad), ciphertext: hex(v.ciphertext))
            XCTAssertEqual(toHex(opened), v.plaintext, "vector \(i)")
        }
    }

    /// The Appendix A "wider variety of inputs" iteration, AEAD_AES_128_OCB_TAGLEN128.
    func testAppendixAIteratedVector() throws {
        var key = [UInt8](repeating: 0, count: 16)
        key[15] = 128 // num2str(TAGLEN, 8)
        let ocb = try AESOCB(key: key)
        func nonce(_ n: Int) -> [UInt8] { (0..<12).map { UInt8(truncatingIfNeeded: n >> (8 * (11 - $0))) } }
        var c: [UInt8] = []
        for i in 0..<128 {
            let s = [UInt8](repeating: 0, count: i)
            c += try ocb.seal(nonce: nonce(3 * i + 1), associatedData: s, plaintext: s)
            c += try ocb.seal(nonce: nonce(3 * i + 2), associatedData: [], plaintext: s)
            c += try ocb.seal(nonce: nonce(3 * i + 3), associatedData: s, plaintext: [])
        }
        XCTAssertEqual(c.count, 22_400)
        let output = try ocb.seal(nonce: nonce(385), associatedData: c, plaintext: [])
        XCTAssertEqual(toHex(output), "67E944D23256C5E0B6C61FA22FDF1EA2")
    }

    func testTamperedTagFailsToDecrypt() throws {
        let ocb = try AESOCB(key: key)
        let v = vectors[15]
        var sealed = hex(v.ciphertext)
        sealed[sealed.count - 1] ^= 0x01
        XCTAssertThrowsError(try ocb.open(nonce: hex(v.nonce), ciphertext: sealed)) { error in
            XCTAssertEqual(error as? OCBError, .authenticationFailed)
        }
    }

    func testTamperedCiphertextAndWrongNonceFail() throws {
        let ocb = try AESOCB(key: key)
        let v = vectors[15]
        var sealed = hex(v.ciphertext)
        sealed[3] ^= 0x80
        XCTAssertThrowsError(try ocb.open(nonce: hex(v.nonce), ciphertext: sealed))
        XCTAssertThrowsError(try ocb.open(nonce: hex("BBAA99887766554433221100"), ciphertext: hex(v.ciphertext)))
        XCTAssertThrowsError(try ocb.open(nonce: hex(v.nonce), ciphertext: Array(hex(v.ciphertext).dropLast())))
    }

    func testRoundTripManyLengths() throws {
        let ocb = try AESOCB(key: (0..<16).map { _ in UInt8.random(in: 0...255) })
        for length in 0..<100 {
            let plaintext = (0..<length).map { _ in UInt8.random(in: 0...255) }
            let nonce = (0..<12).map { _ in UInt8.random(in: 0...255) }
            let sealed = try ocb.seal(nonce: nonce, plaintext: plaintext)
            XCTAssertEqual(sealed.count, length + 16)
            XCTAssertEqual(try ocb.open(nonce: nonce, ciphertext: sealed), plaintext)
        }
    }
}

func hex(_ text: String) -> [UInt8] {
    var out: [UInt8] = []
    var chars = Array(text)
    if chars.count % 2 == 1 { chars.insert("0", at: 0) }
    var i = 0
    while i < chars.count {
        out.append(UInt8(String(chars[i...i + 1]), radix: 16)!)
        i += 2
    }
    return out
}

func toHex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02X", $0) }.joined() }
