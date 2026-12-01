"""GitHub Actions OIDC token verification for the gate's proxy targets (design: README.md → *Caller identity*).

A proxy target with `requireGitHubOidc: log|enforce` verifies the caller's `Authorization: Bearer <JWT>` before
anything is forwarded: the RS256 signature against GitHub's published keys (JWKS, cached, refetched on an unknown
`kid`), `iss`, `aud` among the target's audiences, `exp`/`nbf` with a small leeway, and the repository OWNER among
the declared owners (by name or by numeric id).

Python standard library only. RS256 is RSASSA-PKCS1-v1_5 with SHA-256 (RFC 8017 §8.2.2): the signature is raised to
the public exponent and the result compared, as a whole, with the one encoding the digest may have. A VERIFIER needs
no private-key arithmetic and no padding oracle to defend, so modular exponentiation is all it takes.

🚨 Never log a token. A verdict names the reason and, when verified, the claims that say WHO called (repository,
workflow ref, event) — never the token, its signature or any other claim.
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import logging
import ssl
import threading
import time
import urllib.request
from dataclasses import dataclass

LOG = logging.getLogger("incoming-gate")

ISSUER = "https://token.actions.githubusercontent.com"
JWKS_URL = ISSUER + "/.well-known/jwks"
MODES = ("off", "log", "enforce")
MAX_TOKEN = 16 * 1024                 # a GitHub token is ~1-2 KiB; anything far larger is not one
MAX_JWKS = 1024 * 1024
MIN_KEY_BITS = 2048
LEEWAY = 60.0                         # seconds of clock skew admitted on exp / nbf / iat
JWKS_MAX_AGE = 3600.0                 # a cached key set older than this is refetched on the next use
JWKS_MIN_REFETCH = 30.0               # an unknown kid refetches at most this often (a forged kid cannot flood GitHub)
# DigestInfo for SHA-256 (RFC 8017 §9.2 note 1): the bytes the padded digest is prefixed with.
SHA256_DIGEST_INFO = bytes.fromhex("3031300d060960864801650304020105000420")

VERIFIED, MISSING, INVALID = "verified", "missing", "invalid"
# The gate's OWN header for the token, for a caller whose Authorization carries another credential (an mw_ API
# token, Basic): read first, and never forwarded (gate.STRIP_REQUEST). Same syntax: `Bearer <JWT>`.
GATE_HEADER = "X-Gate-Authorization"


@dataclass(frozen=True)
class Verdict:
    outcome: str          # verified | missing | invalid
    reason: str = ""      # why it is not verified (never any part of the token)
    repository: str = ""  # verified only: who called
    workflow: str = ""    # verified only: job_workflow_ref (or workflow_ref)
    event: str = ""       # verified only: event_name

    @property
    def ok(self) -> bool:
        return self.outcome == VERIFIED

    def label(self) -> str:
        """The short form a record and a log line carry."""
        if self.ok:
            return f"verified repo={self.repository} wf={self.workflow} event={self.event}"
        return f"{self.outcome}: {self.reason}"


@dataclass(frozen=True)
class Policy:
    """What one target requires of a token."""
    mode: str = "off"
    audiences: tuple[str, ...] = ()
    owners: tuple[str, ...] = ()       # lower-case repository_owner names
    owner_ids: tuple[str, ...] = ()    # repository_owner_id values (decimal strings)


def b64url(s: str) -> bytes:
    if not s or any(c not in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_" for c in s):
        raise ValueError("not base64url")
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def _uint(s: str) -> int:
    return int.from_bytes(b64url(s), "big")


def rs256_verify(n: int, e: int, signed: bytes, signature: bytes) -> bool:
    """RSASSA-PKCS1-v1_5 verification with SHA-256 (RFC 8017 §8.2.2): rebuild the ONE encoding the digest may
    have and compare it, whole and in constant time, with the signature raised to the public exponent. Nothing is
    parsed out of the decrypted block, so there is no lenient-parser forgery (Bleichenbacher 2006) to defend."""
    k = (n.bit_length() + 7) // 8
    if len(signature) != k:
        return False
    s = int.from_bytes(signature, "big")
    if s >= n:
        return False
    em = pow(s, e, n).to_bytes(k, "big")
    t = SHA256_DIGEST_INFO + hashlib.sha256(signed).digest()
    if k < len(t) + 11:
        return False
    expected = b"\x00\x01" + b"\xff" * (k - len(t) - 3) + b"\x00" + t
    return hmac.compare_digest(em, expected)


def _fetch_jwks(url: str, timeout: float = 10.0) -> bytes:
    """GitHub's key set, DIRECT over the internet (never through the network's CONNECT proxy), certificate verified."""
    ctx = ssl.create_default_context()
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), urllib.request.HTTPSHandler(context=ctx))
    with opener.open(urllib.request.Request(url, headers={"Accept": "application/json", "User-Agent": "incoming-gate"}),
                     timeout=timeout) as r:
        body = r.read(MAX_JWKS + 1)
    if len(body) > MAX_JWKS:
        raise ValueError(f"key set over {MAX_JWKS} bytes")
    return body


def parse_jwks(body: bytes) -> dict[str, tuple[int, int]]:
    """kid → (n, e) for every usable RSA signing key; a key that is not one is skipped, never an error."""
    doc = json.loads(body)
    keys = doc.get("keys") if isinstance(doc, dict) else None
    if not isinstance(keys, list):
        raise ValueError("no keys[] in the key set")
    out: dict[str, tuple[int, int]] = {}
    for k in keys:
        if not isinstance(k, dict) or k.get("kty") != "RSA" or not isinstance(k.get("kid"), str):
            continue
        if k.get("use") not in (None, "sig") or k.get("alg") not in (None, "RS256"):
            continue
        try:
            n, e = _uint(k["n"]), _uint(k["e"])
        except (KeyError, ValueError, TypeError):
            continue
        if n.bit_length() < MIN_KEY_BITS or e < 3 or e % 2 == 0:
            continue
        out[k["kid"]] = (n, e)
    if not out:
        raise ValueError("no usable RSA signing key in the key set")
    return out


class KeySet:
    """GitHub's signing keys, cached. Refetched when older than JWKS_MAX_AGE, or when a token names a kid the cache
    does not hold (GitHub rotates keys) — at most every JWKS_MIN_REFETCH seconds, by ONE thread at a time, and
    OUTSIDE the lock: while a fetch is in flight every other request is answered from the keys already held (a
    token with an unknown kid is refused at once), so a sender of random kids cannot stall verified traffic. A
    failed fetch keeps the keys it had; with none at all every token is `invalid: key set unavailable`."""

    def __init__(self, url: str = JWKS_URL, fetch=_fetch_jwks, clock=time.time):
        self.url, self._fetch, self.clock = url, fetch, clock
        self._lock = threading.Lock()
        self._keys: dict[str, tuple[int, int]] = {}   # replaced whole, never mutated: a reader holds a consistent set
        self._fetched_at = None      # last successful fetch
        self._tried_at = None        # last attempt (started)
        self._fetching = False
        self.last_error = ""

    def status(self) -> dict:
        now = self.clock()
        return {"url": self.url, "keys": sorted(self._keys),
                "ageSeconds": round(now - self._fetched_at, 1) if self._fetched_at is not None else None,
                "lastError": self.last_error}

    def key(self, kid: str) -> tuple[int, int] | None:
        with self._lock:
            now = self.clock()
            stale = self._fetched_at is None or now - self._fetched_at > JWKS_MAX_AGE
            unknown = kid not in self._keys
            may_try = self._tried_at is None or now - self._tried_at >= JWKS_MIN_REFETCH
            fetch = (stale or unknown) and may_try and not self._fetching
            if fetch:
                self._fetching, self._tried_at = True, now
            else:
                return self._keys.get(kid)
        keys, error = None, ""
        try:
            keys = parse_jwks(self._fetch(self.url))
        except Exception as e:   # noqa: BLE001 — any failure keeps the old keys; the verdict says why
            error = f"{type(e).__name__}: {e}"[:300]
        with self._lock:
            self._fetching = False
            if keys is not None:
                self._keys, self._fetched_at = keys, self.clock()
                if self.last_error:
                    LOG.info("github-oidc: key set fetched again (%d keys)", len(keys))
                self.last_error = ""
            else:
                self.last_error = error
                LOG.warning("github-oidc: key set fetch from %s failed: %s", self.url, error)
            return self._keys.get(kid)


def bearer(headers, name: str = "Authorization") -> str | None:
    """The token of the request's ONE `<name>: Bearer <token>`, or None."""
    values = headers.get_all(name) or []
    if len(values) != 1:
        return None
    scheme, _, token = str(values[0]).strip().partition(" ")
    token = token.strip()
    return token if scheme.lower() == "bearer" and token else None


class Verifier:
    def __init__(self, keys: KeySet | None = None, clock=time.time, leeway: float = LEEWAY):
        self.keys = keys or KeySet(clock=clock)
        self.clock, self.leeway = clock, leeway

    def verify_request(self, headers, policy: Policy) -> Verdict:
        """The token from X-Gate-Authorization when the request carries one, else from Authorization."""
        name = GATE_HEADER if headers.get_all(GATE_HEADER) else "Authorization"
        if not headers.get_all(name):
            return Verdict(MISSING, "no Authorization header")
        token = bearer(headers, name)
        if token is None:
            return Verdict(INVALID, f"{name} is not one Bearer token")
        return self.verify(token, policy)

    def verify(self, token: str, policy: Policy) -> Verdict:
        def bad(reason: str) -> Verdict:
            return Verdict(INVALID, reason)

        if len(token) > MAX_TOKEN:
            return bad("token too large")
        parts = token.split(".")
        if len(parts) != 3:
            return bad("not a JWT")
        try:
            header = json.loads(b64url(parts[0]))
            claims = json.loads(b64url(parts[1]))
            signature = b64url(parts[2])
        except (ValueError, UnicodeDecodeError):
            return bad("not a JWT")
        if not isinstance(header, dict) or not isinstance(claims, dict):
            return bad("not a JWT")
        # The algorithm is FIXED, never taken from the token: `none`, HS256 with the public key, ES256 … all refused.
        if header.get("alg") != "RS256":
            return bad(f"alg {str(header.get('alg'))[:20]!r} is not RS256")
        if "crit" in header or "jku" in header or "x5u" in header or "jwk" in header:
            return bad("header names its own key or critical extensions")
        kid = header.get("kid")
        if not isinstance(kid, str) or not kid or len(kid) > 200:
            return bad("no kid")
        key = self.keys.key(kid)
        if key is None:
            return bad("key set unavailable" if not self.keys.status()["keys"] else "unknown kid")
        if not rs256_verify(key[0], key[1], (parts[0] + "." + parts[1]).encode("ascii"), signature):
            return bad("signature does not verify")
        # The signature holds: from here every claim is GitHub's.
        if claims.get("iss") != ISSUER:
            return bad("issuer is not GitHub Actions")
        aud = claims.get("aud")
        auds = [aud] if isinstance(aud, str) else aud if isinstance(aud, list) else []
        if not any(isinstance(a, str) and a in policy.audiences for a in auds):
            return bad(f"audience {str(aud)[:100]!r} is not one of the target's")
        now = self.clock()
        exp, nbf, iat = claims.get("exp"), claims.get("nbf"), claims.get("iat")
        if not _number(exp):
            return bad("no exp")
        if now > exp + self.leeway:
            return bad("expired")
        if nbf is not None and (not _number(nbf) or now < nbf - self.leeway):
            return bad("not yet valid")
        if iat is not None and (not _number(iat) or iat > now + self.leeway):
            return bad("issued in the future")
        owner = claims.get("repository_owner")
        owner_id = claims.get("repository_owner_id")
        by_name = isinstance(owner, str) and owner.lower() in policy.owners
        by_id = isinstance(owner_id, (str, int)) and not isinstance(owner_id, bool) and str(owner_id) in policy.owner_ids
        if not (by_name or by_id):
            return bad(f"repository owner {str(owner)[:100]!r} is not admitted")
        return Verdict(VERIFIED, repository=str(claims.get("repository", ""))[:200],
                       workflow=str(claims.get("job_workflow_ref") or claims.get("workflow_ref") or "")[:300],
                       event=str(claims.get("event_name", ""))[:50])


def _number(v) -> bool:
    return isinstance(v, (int, float)) and not isinstance(v, bool)
