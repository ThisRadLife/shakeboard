import CryptoKit
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}

let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    fail("Usage: edtool gen DIR | edtool sign SEEDFILE FILE")
}

switch arguments[1] {
case "gen":
    guard arguments.count == 3 else {
        fail("Usage: edtool gen DIR")
    }
    let directory = URL(fileURLWithPath: arguments[2], isDirectory: true)
    let privateKey = Curve25519.Signing.PrivateKey()
    let seedURL = directory.appendingPathComponent("seed.b64")
    let publicURL = directory.appendingPathComponent("public.b64")
    let seed = privateKey.rawRepresentation.base64EncodedString() + "\n"
    let publicKey = privateKey.publicKey.rawRepresentation.base64EncodedString() + "\n"
    do {
        try Data(seed.utf8).write(to: seedURL, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: seedURL.path
        )
        try Data(publicKey.utf8).write(to: publicURL, options: .atomic)
    } catch {
        fail("Could not write key files")
    }
case "sign":
    guard arguments.count == 4 else {
        fail("Usage: edtool sign SEEDFILE FILE")
    }
    do {
        let seedText = try String(contentsOfFile: arguments[2], encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let seed = Data(base64Encoded: seedText), seed.count == 32 else {
            fail("Seed file must contain a base64 32-byte seed")
        }
        let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        let fileData = try Data(contentsOf: URL(fileURLWithPath: arguments[3]))
        let signature = try privateKey.signature(for: fileData)
        print(signature.base64EncodedString())
    } catch {
        fail("Could not sign file")
    }
default:
    fail("Usage: edtool gen DIR | edtool sign SEEDFILE FILE")
}

