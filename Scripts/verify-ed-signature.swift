// Checks a Sparkle EdDSA signature with the public key in Info.plist (SUPublicEDKey), so checking a release needs
// no private key or Keychain prompt. Used by Scripts/check-release.sh.
//   swift Scripts/verify-ed-signature.swift FILE SIGNATURE PUBLIC_KEY   (both base64) → exit 0 if it matches
import CryptoKit
import Foundation

let args = CommandLine.arguments
guard args.count == 4, let data = FileManager.default.contents(atPath: args[1]),
      let signature = Data(base64Encoded: args[2]), let keyData = Data(base64Encoded: args[3]),
      let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData) else {
    FileHandle.standardError.write("usage: verify-ed-signature.swift FILE SIGNATURE PUBLIC_KEY\n".data(using: .utf8)!)
    exit(2)
}
exit(key.isValidSignature(signature, for: data) ? 0 : 1)
