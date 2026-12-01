import CryptoKit
import Foundation

func fail(_ message: String, status: Int32 = 2) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(status)
}

guard CommandLine.arguments.count == 4 else {
    fail("Usage: verify-ed-signature <base64-public-key> <base64-signature> <file>")
}

guard let publicKeyData = Data(base64Encoded: CommandLine.arguments[1]), publicKeyData.count == 32 else {
    fail("Public key must be valid base64 encoding exactly 32 bytes")
}
guard let signatureData = Data(base64Encoded: CommandLine.arguments[2]), signatureData.count == 64 else {
    fail("Signature must be valid base64 encoding exactly 64 bytes")
}

let fileURL = URL(fileURLWithPath: CommandLine.arguments[3])
let fileData: Data
do {
    fileData = try Data(contentsOf: fileURL, options: .mappedIfSafe)
} catch {
    fail("Could not read file: \(fileURL.path)")
}

let publicKey: Curve25519.Signing.PublicKey
do {
    publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: publicKeyData)
} catch {
    fail("Public key is not a valid Ed25519 public key")
}

guard publicKey.isValidSignature(signatureData, for: fileData) else {
    fail("Signature is not valid for the file", status: 1)
}
