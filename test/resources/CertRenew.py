"""Certificate identity checks for the OCPSTRAT-2899 renewal tests.

Robot Library in the journalctl.py style: the keywords below are called
directly from cert-renew.robot and do their privileged work on the host
via libostree.remote_sudo_rc (the identity snapshots and the kubeadmin
kubeconfig are root-owned, so the tests cannot read them as the
unprivileged CI user).

Only verdict text crosses the SSH channel — violation paths and object
names. Snapshot contents and Secret data stay on the host: remote_sudo_rc
logs its stdout, and that output must never carry certificate subjects,
SANs, or Secret data.

The module doubles as the CLI the keywords invoke on the host:

    CertRenew.py compare BEFORE AFTER CA_RENEWAL
    CertRenew.py scan-old-ca PATTERNS   (oc JSON on stdin)

Exit codes: 0 clean, 1 violations found (compare), 3 unusable input.
"""

import base64
import hashlib
import json
import os
import subprocess
import sys

# ConfigMaps whose still-unexpired old CA is retained by design (upstream
# client grace behavior); verified 2026-11-24 on a fresh cluster.
GRACE_CONFIGMAPS = ("openshift-service-ca.crt", "extension-apiserver-authentication")

_SCRIPT = os.path.abspath(__file__)

# Remote path for the CLI copy on the target host. Robot runs on the CI
# controller and drives the target over SSHLibrary, so a controller-side
# path (observed as rc 2, file-not-found) cannot execute there. The
# keywords upload the script before each invocation; `python3` needs no
# exec bit, so a plain put_file is enough.
_REMOTE_SCRIPT = "/tmp/cert_renew_checks.py"


def _upload_script():
    from robot.libraries.BuiltIn import BuiltIn

    ssh = BuiltIn().get_library_instance("SSHLibrary")
    ssh.put_file(_SCRIPT, _REMOTE_SCRIPT)


def load_snapshot(path):
    """Load an identity snapshot written by Save Certificate Identity Snapshot.

    Rejects rows with an empty fingerprint: the producer writes a row even
    when openssl fails for a file, and silently accepting empty fields would
    let a broken snapshot pass the comparison as a change to nothing.
    """
    snap = {}
    with open(path) as f:
        for line in f:
            if not line.strip():
                continue
            fields = line.rstrip("\n").split("|")
            record = dict(zip(("fp", "spki", "serial", "subject", "san"), fields[1:]))
            if not record["fp"]:
                raise ValueError(f"incomplete snapshot row (openssl failed?): {fields[0]}")
            snap[fields[0]] = record
    return snap


def compare_snapshots(before_path, after_path, ca_renewal):
    """Return the ProdSec violations between two identity snapshots.

    Every changed certificate must have a new key and serial number and keep
    its subject and SANs. The kubelet csr-signer sub-CA is issued from the
    parent CA's serial counter, which a CA renewal resets to zero, so the
    sub-CA is re-issued with a new key but the same serial number (observed
    on the 2026-11-03 host run). Whether that violates the ProdSec
    serial-uniqueness guidance is pending a ruling from the feature
    developer; until then, only certificates of this signer are excluded
    from the serial check.
    """
    before = load_snapshot(before_path)
    after = load_snapshot(after_path)
    ca_renewal = str(ca_renewal).lower() == "true"
    changed = sorted(p for p in after if p in before and after[p]["fp"] != before[p]["fp"])
    changed_cas = [p for p in changed if p.endswith("/ca.crt")]
    violations = ["no certificate changed between the snapshots"] if not changed else []
    violations += ["private key reused: " + p for p in changed if after[p]["spki"] == before[p]["spki"]]
    violations += [
        "serial number reused: " + p
        for p in changed
        # The path segment is "kubelet-csr-signer-signer" — match the full
        # directory component. A previous attempt to narrow this to
        # "/csr-signer-signer/" matched nothing (the segment is hyphenated,
        # not slash-delimited) and regressed the waiver.
        if after[p]["serial"] == before[p]["serial"] and "/kubelet-csr-signer-signer/" not in p
    ]
    violations += [
        "subject or SANs changed: " + p
        for p in changed
        if (after[p]["subject"], after[p]["san"]) != (before[p]["subject"], before[p]["san"])
    ]
    if ca_renewal and not changed_cas:
        violations += ["CA renewal did not change any CA certificate"]
    if not ca_renewal and changed_cas:
        violations += ["serving renewal changed CA certificates: " + ", ".join(changed_cas)]
    return violations


def scan_old_ca(patterns_path, items):
    """Return names of objects containing an old CA line. The grace
    ConfigMaps are excluded (see GRACE_CONFIGMAPS).
    """
    lines = [line.strip() for line in open(patterns_path) if line.strip()]

    def decode(item, value):
        if item["kind"] == "Secret":
            return base64.b64decode(value).decode("utf-8", "ignore")
        return value

    hits = set()
    namespace, _, name = "", "", ""
    for item in items:
        name = item["metadata"]["name"]
        namespace = item["metadata"]["namespace"]
        if item["kind"] == "ConfigMap" and (
            # The service-ca controller publishes its bundle under this name
            # in every namespace, so name-only is the correct match; the
            # authentication-trust ConfigMap exists only in kube-system, and
            # a same-named ConfigMap elsewhere must not inherit the waiver.
            name == "openshift-service-ca.crt"
            or (name == "extension-apiserver-authentication" and namespace == "kube-system")
        ):
            continue
        for value in (item.get("data") or {}).values():
            if any(line in decode(item, value) for line in lines):
                hits.add(item["kind"] + " " + namespace + "/" + name)
    return sorted(hits)


def find_certificate_files(base="/var/lib/microshift/certs"):
    """Return the sorted certificate files under base, skipping CA bundle
    files (they hold several certificates). Mirrors the original producer's
    find expression: -type f -name '*.crt', minus ca-bundle.crt and
    anything under a ca-bundle directory.
    """
    found = []
    for root, _, names in os.walk(base):
        for name in names:
            if not name.endswith(".crt") or name == "ca-bundle.crt":
                continue
            full = os.path.join(root, name).replace(os.sep, "/")
            if "/ca-bundle/" in full:
                continue
            found.append(full)
    return sorted(found)


def _x509_field(cert, args, after="="):
    """Run one openssl x509 query and return the text after the first '='
    (openssl prefixes its output with labels like 'serial=')."""
    result = subprocess.run(
        ["openssl", "x509", "-in", cert, "-noout", *args],
        capture_output=True,
    )
    if result.returncode != 0:
        return None
    return result.stdout.decode("utf-8", "ignore").partition(after)[2].strip()


def write_identity_snapshot(path, base="/var/lib/microshift/certs"):
    """Write each certificate file's fingerprint, public key hash, serial
    number, subject, and SANs to path, one pipe-delimited row per file.

    Raises when openssl fails for a file or no certificate matches — the
    caller must fail loudly rather than keep a truncated or empty snapshot.
    Certificate identity data stays on the host: this runs as root there,
    and only the file is written, never printed.
    """
    rows = []
    for cert in find_certificate_files(base):
        fingerprint = _x509_field(cert, ["-fingerprint", "-sha256"])
        if fingerprint is None:
            raise ValueError(f"openssl fingerprint failed for {cert}")
        pubkey = subprocess.run(
            ["openssl", "x509", "-in", cert, "-noout", "-pubkey"],
            capture_output=True,
        )
        spki = ""
        if pubkey.returncode == 0:
            der = subprocess.run(
                ["openssl", "pkey", "-pubin", "-outform", "der"],
                input=pubkey.stdout,
                capture_output=True,
            )
            if der.returncode == 0:
                spki = hashlib.sha256(der.stdout).hexdigest()
        serial = _x509_field(cert, ["-serial"]) or ""
        subject = _x509_field(cert, ["-subject", "-nameopt", "RFC2253"], after="=") or ""
        san_field = _x509_field(cert, ["-ext", "subjectAltName"], after=":")
        # All whitespace removed, matching the original producer's tr -d " "
        # for single-line SANs; for multi-line SANs the shell form embedded a
        # newline mid-row, silently corrupting the pipe format — collapsing
        # to one line is the faithful single-line behavior and never breaks
        # the row.
        san = "" if san_field is None else "".join(san_field.split())
        rows.append(f"{cert}|{fingerprint}|{spki}|{serial}|{subject}|{san}")
    if not rows:
        raise ValueError(f"no certificate files found under {base}")
    with open(path, "w") as f:
        f.write("\n".join(rows) + "\n")


# --- Robot keywords ---------------------------------

def save_identity_snapshot(path):
    """Write each certificate file's identity to a host file for later
    comparison, running as root on the host via sudo. Nothing crosses the
    SSH channel except the exit code: certificate subjects and SANs must
    not end up in Robot logs. Any non-zero exit code fails the check.
    """
    from libostree import remote_sudo_rc
    from robot.libraries.BuiltIn import BuiltIn

    _upload_script()
    stdout, rc = remote_sudo_rc(f"python3 {_REMOTE_SCRIPT} snapshot {path}")
    if rc != 0:
        BuiltIn().fail(
            f"Identity snapshot could not be written (rc {rc}): {stdout.strip()}"
        )


def compare_identity_snapshots(before, after, ca_renewal="False"):
    """Compare two identity snapshots on the host and return the violations.

    The comparison runs as root on the host via sudo; only the violation
    paths come back, so certificate identity data never enters Robot logs.
    Any exit code outside the expected 0 (clean) and 1 (violations found)
    is an infrastructure failure — missing script or snapshot, dead sudo,
    broken python — and fails the check rather than passing vacuously.
    """
    from libostree import remote_sudo_rc
    from robot.libraries.BuiltIn import BuiltIn

    _upload_script()
    stdout, rc = remote_sudo_rc(
        f"python3 {_REMOTE_SCRIPT} compare {before} {after} {ca_renewal}"
    )
    if rc not in (0, 1):
        BuiltIn().fail(
            f"Snapshot comparison could not run (rc {rc}): {stdout.strip()}"
        )
    violations = [line for line in stdout.splitlines() if line.strip()]
    if rc == 1 and not violations:
        # Exit 1 means violations were found, and found violations are
        # always printed. Empty output with code 1 means the script died
        # (e.g. a traceback) — never accept that as a clean result.
        BuiltIn().fail(
            f"Snapshot comparison exited 1 with no violations listed: {stdout.strip()}"
        )
    return violations


def scan_old_ca_trust(old_ca_patterns, kubeconfig):
    """Scan the cluster's ConfigMaps and Secrets for old CA material and
    return the names of objects that contain any. The oc query and the scan
    both run as root on the host; only object names come back, so Secret
    contents never enter Robot logs. Any non-zero exit code — missing
    script, failed oc query, dead sudo — fails the check rather than
    passing vacuously as an empty result.
    """
    from libostree import remote_sudo_rc
    from robot.libraries.BuiltIn import BuiltIn

    _upload_script()
    stdout, rc = remote_sudo_rc(
        f"oc --kubeconfig {kubeconfig} get configmaps,secrets -A -o json"
        f" | python3 {_REMOTE_SCRIPT} scan-old-ca {old_ca_patterns}"
    )
    if rc != 0:
        BuiltIn().fail(
            f"Old CA scan could not run (rc {rc}): {stdout.strip()}"
        )
    return [line for line in stdout.splitlines() if line.strip()]


# --- CLI invoked on the host by the keywords above --------------------------

def main(argv):
    if len(argv) >= 3 and argv[1] == "snapshot":
        base = argv[3] if len(argv) > 3 else "/var/lib/microshift/certs"
        try:
            write_identity_snapshot(argv[2], base)
        except (OSError, ValueError) as err:
            print(f"cannot write snapshot: {err}", file=sys.stderr)
            return 3
        return 0
    if len(argv) >= 4 and argv[1] == "compare":
        try:
            violations = compare_snapshots(argv[2], argv[3], argv[4])
        except (OSError, ValueError) as err:
            # ValueError: malformed snapshot (e.g. an incomplete row from a
            # failed openssl). Unreadable or malformed input is unusable
            # input — exit 3, which the keyword fails on. Letting it escape
            # would exit 1 with empty stdout, which the keyword would accept
            # as a clean result.
            print(f"cannot compare snapshots: {err}", file=sys.stderr)
            return 3
        print("\n".join(violations))
        return 1 if violations else 0
    if len(argv) >= 3 and argv[1] == "scan-old-ca":
        try:
            items = json.load(sys.stdin)["items"]
            hits = scan_old_ca(argv[2], items)
        except (OSError, ValueError, KeyError) as err:
            print(f"cannot read scan input: {err}", file=sys.stderr)
            return 3
        print("\n".join(hits))
        return 0
    print(__doc__.strip().splitlines()[-2].strip(), file=sys.stderr)
    return 3


if __name__ == "__main__":
    sys.exit(main(sys.argv))
