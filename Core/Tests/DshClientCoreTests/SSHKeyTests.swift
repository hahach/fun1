import XCTest
@testable import DshClientCore

final class SSHKeyTests: XCTestCase {
    func testRejectsEmptyInput() {
        XCTAssertThrowsError(try SSHKey.loadEd25519("  \n ")) { error in
            XCTAssertEqual(error as? SSHKey.LoadError, .empty)
        }
    }

    func testRejectsEncryptedKey() {
        let pem = """
        -----BEGIN OPENSSH PRIVATE KEY-----
        ENCRYPTED
        -----END OPENSSH PRIVATE KEY-----
        """
        XCTAssertThrowsError(try SSHKey.loadEd25519(pem)) { error in
            XCTAssertEqual(error as? SSHKey.LoadError, .encrypted)
        }
    }

    func testRejectsNonOpenSSHKey() {
        let pem = """
        -----BEGIN RSA PRIVATE KEY-----
        MIIBOgIBAAJBAK
        -----END RSA PRIVATE KEY-----
        """
        XCTAssertThrowsError(try SSHKey.loadEd25519(pem)) { error in
            XCTAssertEqual(error as? SSHKey.LoadError, .notEd25519)
        }
    }

    func testRejectsCorruptOpenSSHBody() {
        let pem = """
        -----BEGIN OPENSSH PRIVATE KEY-----
        not-base64-at-all
        -----END OPENSSH PRIVATE KEY-----
        """
        XCTAssertThrowsError(try SSHKey.loadEd25519(pem)) { error in
            XCTAssertEqual(error as? SSHKey.LoadError, .notEd25519)
        }
    }

    /// 指纹按 OpenSSH 公钥 wire blob 哈希，与 ssh-keygen -lf 输出一致（不是裸 32 字节公钥）。
    func testFingerprintMatchesSshKeygen() {
        let pem = """
        -----BEGIN OPENSSH PRIVATE KEY-----
        b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
        QyNTUxOQAAACBmAS+koSxYRzMdpU7j362BoWNBezJ/Beq6WN1LaUbwGQAAAJjD8lydw/Jc
        nQAAAAtzc2gtZWQyNTUxOQAAACBmAS+koSxYRzMdpU7j362BoWNBezJ/Beq6WN1LaUbwGQ
        AAAECXBcmzLsyZzvwIOXHFudIPvQ9bqbf/lr11UGfOMpofBWYBL6ShLFhHMx2lTuPfrYGh
        Y0F7Mn8F6rpY3UtpRvAZAAAAEWZpeC1jb3JlLXNzaC10ZXN0AQIDBA==
        -----END OPENSSH PRIVATE KEY-----
        """
        XCTAssertEqual(SSHKey.fingerprint(of: pem), "SHA256:2DGG/rRSgdcdhIY6WRc1ujNSBFrXh3EUfG1/bvM8FiY")
        XCTAssertNil(SSHKey.fingerprint(of: "not a key"))
    }
}
