"""Keep this Mac's development signing identity in its login Keychain.

The private key is never stored in the synced project. No system trust setting
is changed. A pinned certificate in the code requirement identifies future builds.
"""
from pathlib import Path
import os
import re
import secrets
import subprocess
import tempfile

LABEL = "Vision Hub Lecture Assistant Local"
HOMEBREW_OPENSSL = "/opt/homebrew/opt/openssl@3/bin/openssl"


def signing_identity():
    found = subprocess.run(["security", "find-certificate", "-c", LABEL, "-Z"], capture_output=True, text=True)
    if found.returncode == 0:
        match = re.search(r"SHA-1 hash: ([A-Fa-f0-9]{40})", found.stdout)
        if not match:
            raise RuntimeError("로컬 서명 인증서의 지문을 읽지 못했습니다.")
        return match.group(1)
    keychain = subprocess.check_output(["security", "default-keychain", "-d", "user"], text=True).strip().strip('"')
    # The keychain reads only the older PKCS#12 encryption. OpenSSL 3 needs
    # -legacy for it; macOS's own LibreSSL writes it by default and rejects the flag.
    if Path(HOMEBREW_OPENSSL).exists():
        openssl, legacy = HOMEBREW_OPENSSL, ["-legacy"]
    else:
        openssl, legacy = "/usr/bin/openssl", []
    with tempfile.TemporaryDirectory(prefix="lecture-signing-") as scratch:
        folder = Path(scratch)
        config = folder / "certificate.cnf"
        config.write_text("\n".join([
            "[req]", "distinguished_name=dn", "x509_extensions=extensions", "prompt=no",
            "[dn]", f"CN={LABEL}", "[extensions]", "basicConstraints=critical,CA:TRUE",
            "keyUsage=critical,digitalSignature,keyCertSign", "extendedKeyUsage=critical,codeSigning", "",
        ]))
        subprocess.run([openssl, "req", "-new", "-newkey", "rsa:3072", "-nodes", "-x509", "-sha256", "-days", "3650",
                        "-config", str(config), "-keyout", str(folder / "key.pem"), "-out", str(folder / "cert.pem")],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        environment = dict(os.environ, LECTURE_P12_PASSWORD=secrets.token_urlsafe(32))
        subprocess.run([openssl, "pkcs12", "-export", *legacy, "-inkey", str(folder / "key.pem"), "-in", str(folder / "cert.pem"),
                        "-name", LABEL, "-out", str(folder / "identity.p12"), "-passout", "env:LECTURE_P12_PASSWORD"],
                       check=True, env=environment, capture_output=True)
        imported = subprocess.run(["security", "import", str(folder / "identity.p12"), "-k", keychain,
                                   "-P", environment["LECTURE_P12_PASSWORD"], "-T", "/usr/bin/codesign"], capture_output=True, text=True)
        if imported.returncode:
            raise RuntimeError("로컬 서명 인증서를 키체인에 저장하지 못했습니다: " + imported.stderr)
    return signing_identity()
