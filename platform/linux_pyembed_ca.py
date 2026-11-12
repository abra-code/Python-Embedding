"""Points OpenSSL at the system's certificate bundle when its compiled-in default is missing.

Installed by platform/linux.sh into a Linux distribution's site-packages as _pyembed_ca.py, run at
start-up by _pyembed_ca.start (Python 3.15 and later, PEP 829) or _pyembed_ca.pth's import line
(before 3.15; a matching .start makes 3.15 and later skip it). Safe to run twice.

The embedded OpenSSL's compiled-in store is /etc/ssl (--openssldir): the file cert.pem, else the folder certs/ looked up by hashed names. Not every
system has cert.pem (Debian and Ubuntu do not), and a certs/ folder is no help without hashed
names (on Fedora and RHEL it links to /etc/pki/tls/certs, which has none), so when cert.pem is
missing SSL_CERT_FILE is set to the first full bundle that exists, unless the user set
SSL_CERT_FILE or SSL_CERT_DIR already. Child processes inherit it.
"""
import os


def _point_at_system_bundle():
    if os.environ.get("SSL_CERT_FILE") or os.environ.get("SSL_CERT_DIR"):
        return
    if os.path.exists("/etc/ssl/cert.pem"):
        return
    for bundle in ("/etc/ssl/certs/ca-certificates.crt",
                   "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem",
                   "/etc/pki/tls/certs/ca-bundle.crt",
                   "/etc/ssl/ca-bundle.pem"):
        if os.path.exists(bundle):
            os.environ["SSL_CERT_FILE"] = bundle
            return


_point_at_system_bundle()
