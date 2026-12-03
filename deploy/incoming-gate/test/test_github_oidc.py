"""GitHub Actions OIDC verification (github_oidc.py) and the proxy's requireGitHubOidc modes.

Tokens are signed here with fixed TEST keys (generated for this file, never used anywhere else) and verified against
a stub key set: nothing reaches GitHub.
"""

from __future__ import annotations

import base64
import hashlib
import json
import os
import sqlite3
import unittest

import github_oidc
import test_gate as tg

# Two 2048-bit RSA TEST keys (e = 65537).
N1 = 0xc2f473156342cbfab599866b0b955e75c23161a15e8d4d268a58abc5ca32ae4dd8c90214e110e0556752029fccef549ffdc6a37a666e19bbe15163143af6276da96d9050cc310390568b64688d6428b31fc003e9a6ee3e282bbb35e450fe640f8a5650c14a53526724c52463cb2a31484f26e47cbe4f7d3c2c5d4d3e1cca15e6a537bb0f6ffbbbfa7eb77c9749755867138c4ca444f7e15e16936b2be40c8f0b0266024f4665c9f15ffb6e13f52d7e01e2a5793719a919cefeb8318a21f438842dcf247f5643fb4809d97817a1467d519b7ce8c28b1700915715460ff0f0dedbcdf571e686c81adf782e77b086dc4832b7d7b08679a0d35b3cafce18e1eca427
D1 = 0x23d996e61a743895585aac84b7c316753a2a21856ea1364c3d8993c0d1ef62ed2ecdbbe3c2057bf3488624b46517a7acaa1aa28a4a16ba05ba27e0bbe221ccdb561a2f3d246768fbdc6652a705452354d92452b3df3e155106c5ace1d8e106de72b66fb033ae41cb74d009e28e042abedccb4e9dffd31738ff018348463c052dab68e791011907ac37ad5f79d1eb8b08a9c04c5050093dbc89daa3ba08114f111931c04fc0060c14289767d7deb7a86e5056121a1a932d9b0a93e887e10d825824eade008f28e8ec6859c8409fd4e65542390cebcf000e1028fa28816c0dfd38802ebc685200fc28f17a36681d29021b76cb825ea96034cd492fab9d9052b081
N2 = 0xc3ea6e3690f8dc25fa946489d12920049fa8fbe42bf19e03b04829c5d231eb11a593ff0f047eb24cdd0d3fe1e25a68cddbca96b9ea066a84da998e69967892dd81fe86e75fabc40dc0ee7653d70bf3e2ab63da5a8e101cb217df409082637d7329d8450539949c5e94dc35960690afbf9e90a07cd4371dcf5fcb2750a9907a8fc6b5c784413da0cf8e3974f96a615f8325363aff385b0555119d73f4bfb505ee29892e0bbb23b5ec8fc83596a0be70bc5b02e8ed27624180ed04f5eacddb5ec7b4370b7f6a8f00c9a0e7fe3b30e56e6ba31ea9e9287fabcbbef8e0c8faa7df33364ba4b9da0a95afa16d0ae0eb0d02e62feab2c48206d60fc398f6f29851affd
D2 = 0x6547d422315ff5af4c935a4644f2d5b28e3775c0c756e9314ef87f5fdd02215bc615744df72ce8500416cd67a0f4cc295feea36d0926b7fa6667ebcf7a126b1a4811a4fc07e16c410ff43707b0ac6530511a15cfaa9179c437c31a459aa2843ffce9e9048277e93e9c061b4daba730b406ed0d8a7acae386492764f3b63512a649a4972cca6a08485b4b420a0d9603db91859197cc78081d3846e81a4346149a49cadab7d2718aa4e512062672ef6160cdf16bbd9ad64e7728d51ee47b283dfc482372177842dcfd3aad48a53db3911bdec95931f0b06064c7e9843e63719ff2296351c0b8dc26f27bec7a52b9719ff44a57fe6d3436ee5033da55fe89633d1
E = 65537
ISS = github_oidc.ISSUER
AUD = "https://control.example.com"
NOW = 1_800_000_000.0


def b64(b: bytes) -> str:
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def jwk(kid: str, n: int, e: int = E, **kv) -> dict:
    return dict({"kty": "RSA", "kid": kid, "use": "sig", "alg": "RS256", "n": b64(n.to_bytes((n.bit_length() + 7) // 8, "big")),
                 "e": b64(e.to_bytes(3, "big"))}, **kv)


def rs256_sign(n: int, d: int, data: bytes) -> bytes:
    k = (n.bit_length() + 7) // 8
    t = github_oidc.SHA256_DIGEST_INFO + hashlib.sha256(data).digest()
    em = b"\x00\x01" + b"\xff" * (k - len(t) - 3) + b"\x00" + t
    return pow(int.from_bytes(em, "big"), d, n).to_bytes(k, "big")


def claims(**kv) -> dict:
    c = {"iss": ISS, "aud": AUD, "exp": NOW + 300, "nbf": NOW - 60, "iat": NOW - 60, "repository_owner": "Acme",
         "repository_owner_id": "4242", "repository": "Acme/widgets", "job_workflow_ref": "Acme/widgets/.github/workflows/cd.yml@refs/heads/main",
         "event_name": "push"}
    c.update(kv)
    return {k: v for k, v in c.items() if v is not None}


def token(c: dict | None = None, *, kid="k1", n=N1, d=D1, alg="RS256", header=None, sig=None) -> str:
    h = header if header is not None else {"alg": alg, "typ": "JWT", "kid": kid}
    signing = b64(json.dumps(h).encode()) + "." + b64(json.dumps(claims() if c is None else c).encode())
    s = sig if sig is not None else rs256_sign(n, d, signing.encode())
    return signing + "." + b64(s)


class StubKeys:
    """A key-set fetch that counts its calls and can fail."""

    def __init__(self, *keys):
        self.keys, self.calls, self.fail = list(keys), 0, False

    def __call__(self, url):
        self.calls += 1
        if self.fail:
            raise OSError("unreachable")
        return json.dumps({"keys": self.keys}).encode()


POLICY = github_oidc.Policy(mode="enforce", audiences=(AUD,), owners=("acme",))


class Rs256(unittest.TestCase):
    def test_a_signature_verifies_and_any_change_breaks_it(self):
        s = rs256_sign(N1, D1, b"data")
        self.assertTrue(github_oidc.rs256_verify(N1, E, b"data", s))
        self.assertFalse(github_oidc.rs256_verify(N1, E, b"datA", s))
        self.assertFalse(github_oidc.rs256_verify(N2, E, b"data", s))
        flipped = bytes([s[0] ^ 1]) + s[1:]
        self.assertFalse(github_oidc.rs256_verify(N1, E, b"data", flipped))
        self.assertFalse(github_oidc.rs256_verify(N1, E, b"data", s[1:]))            # short
        self.assertFalse(github_oidc.rs256_verify(N1, E, b"data", N1.to_bytes(256, "big")))   # s >= n

    def test_a_lenient_parse_forgery_is_refused(self):
        # Bleichenbacher 2006: against e = 3, a cube root of "00 01 FF 00 <DigestInfo><hash> <garbage>" is computable
        # without the private key, and a verifier that PARSES the block (ignoring what follows the digest) accepts it.
        # This verifier compares the whole block, so the forgery is refused.
        k = 256
        t = github_oidc.SHA256_DIGEST_INFO + hashlib.sha256(b"x").digest()
        target = int.from_bytes(b"\x00\x01\xff\x00" + t + b"\xff" * (k - 4 - len(t)), "big")
        lo, hi = 0, 1 << (8 * k // 3 + 2)
        while lo < hi:                                  # the integer cube root (floor)
            mid = (lo + hi) // 2
            lo, hi = (mid + 1, hi) if mid ** 3 <= target else (lo, mid)
        forged = lo - 1
        block = (forged ** 3).to_bytes(k, "big")
        self.assertEqual(block[:4 + len(t)], b"\x00\x01\xff\x00" + t)    # a lenient parser would accept this
        self.assertFalse(github_oidc.rs256_verify(N1 | 1, 3, b"x", forged.to_bytes(k, "big")))


class KeySetTests(unittest.TestCase):
    def setUp(self):
        self.t = [NOW]
        self.stub = StubKeys(jwk("k1", N1))
        self.keys = github_oidc.KeySet(fetch=self.stub, clock=lambda: self.t[0])

    def test_fetched_once_then_cached(self):
        self.assertIsNotNone(self.keys.key("k1"))
        self.assertIsNotNone(self.keys.key("k1"))
        self.assertEqual(self.stub.calls, 1)

    def test_an_unknown_kid_refetches_at_most_every_min_interval(self):
        self.keys.key("k1")
        self.assertIsNone(self.keys.key("k2"))         # within the interval: no refetch
        self.assertEqual(self.stub.calls, 1)
        self.stub.keys.append(jwk("k2", N2))           # GitHub rotates
        self.t[0] += github_oidc.JWKS_MIN_REFETCH
        self.assertIsNotNone(self.keys.key("k2"))
        self.assertEqual(self.stub.calls, 2)

    def test_a_stale_set_is_refetched_and_a_failure_keeps_the_old_keys(self):
        self.keys.key("k1")
        self.t[0] += github_oidc.JWKS_MAX_AGE + 1
        self.stub.fail = True
        self.assertIsNotNone(self.keys.key("k1"))
        self.assertEqual(self.stub.calls, 2)
        self.assertIn("unreachable", self.keys.status()["lastError"])

    def test_a_fetch_in_flight_never_holds_other_verifications(self):
        import threading
        self.keys.key("k1")
        self.t[0] += github_oidc.JWKS_MIN_REFETCH
        entered, release = threading.Event(), threading.Event()

        def slow(url):
            entered.set()
            release.wait(5)
            return json.dumps({"keys": [jwk("k1", N1)]}).encode()
        self.keys._fetch = slow
        t = threading.Thread(target=self.keys.key, args=("unknown",))
        t.start()
        self.assertTrue(entered.wait(5))
        # while the fetch is in flight: a known kid answers at once, an unknown one is refused at once (no 2nd fetch)
        self.assertIsNotNone(self.keys.key("k1"))
        self.assertIsNone(self.keys.key("other"))
        release.set()
        t.join(5)
        self.assertEqual(self.stub.calls, 1)

    def test_unusable_keys_are_skipped(self):
        small = int("f" * 256, 16) | 1                  # 1024 bits
        body = json.dumps({"keys": [jwk("ec", N1, kty="EC"), jwk("enc", N1, use="enc"), jwk("hs", N1, alg="HS256"),
                                    jwk("small", small), jwk("ok", N1), {"kty": "RSA", "kid": "broken", "n": "!!", "e": "AQAB"}]})
        self.assertEqual(sorted(github_oidc.parse_jwks(body.encode())), ["ok"])
        with self.assertRaises(ValueError):
            github_oidc.parse_jwks(b'{"keys": []}')


class Verify(unittest.TestCase):
    def setUp(self):
        self.t = [NOW]
        self.stub = StubKeys(jwk("k1", N1), jwk("k2", N2))
        self.v = github_oidc.Verifier(github_oidc.KeySet(fetch=self.stub, clock=lambda: self.t[0]), clock=lambda: self.t[0])

    def reason(self, tok, policy=POLICY):
        r = self.v.verify(tok, policy)
        return "ok" if r.ok else r.reason

    def test_a_good_token_verifies_and_names_the_caller(self):
        r = self.v.verify(token(), POLICY)
        self.assertTrue(r.ok, r)
        self.assertEqual((r.repository, r.event), ("Acme/widgets", "push"))
        self.assertIn("cd.yml", r.workflow)
        self.assertEqual(self.reason(token(kid="k2", n=N2, d=D2)), "ok")

    def test_the_signature_must_be_the_keys(self):
        self.assertEqual(self.reason(token(kid="k1", n=N2, d=D2)), "signature does not verify")   # signed by another key
        good = token()
        h, p, s = good.split(".")
        forged = b64(json.dumps(claims(repository_owner="Acme", repository="Acme/evil")).encode())
        self.assertEqual(self.reason(f"{h}.{forged}.{s}"), "signature does not verify")
        self.assertEqual(self.reason(f"{h}.{p}."), "not a JWT")

    def test_the_algorithm_is_fixed(self):
        for alg in ("none", "HS256", "ES256", "RS512", "rs256"):
            self.assertIn("is not RS256", self.reason(token(alg=alg)), alg)
        no_sig = b64(json.dumps({"alg": "none"}).encode()) + "." + b64(json.dumps(claims()).encode()) + "."
        self.assertNotEqual(self.reason(no_sig), "ok")

    def test_a_header_that_names_its_own_key_is_refused(self):
        for extra in ({"jku": "https://evil.example/jwks"}, {"jwk": jwk("k1", N1)}, {"x5u": "https://e"}, {"crit": ["exp"]}):
            h = dict({"alg": "RS256", "kid": "k1"}, **extra)
            self.assertEqual(self.reason(token(header=h)), "header names its own key or critical extensions")

    def test_kid_must_be_known(self):
        self.assertEqual(self.reason(token(header={"alg": "RS256"})), "no kid")
        self.assertEqual(self.reason(token(kid="nope")), "unknown kid")

    def test_issuer_audience_and_owner(self):
        self.assertEqual(self.reason(token(claims(iss="https://token.actions.githubusercontent.com/"))), "issuer is not GitHub Actions")
        self.assertEqual(self.reason(token(claims(iss="https://evil.example"))), "issuer is not GitHub Actions")
        self.assertIn("audience", self.reason(token(claims(aud="https://memex.example.com"))))
        self.assertIn("audience", self.reason(token(claims(aud=None))))
        self.assertEqual(self.reason(token(claims(aud=["x", AUD]))), "ok")
        self.assertIn("owner", self.reason(token(claims(repository_owner="Mallory", repository_owner_id="1"))))
        self.assertEqual(self.reason(token(claims(repository_owner="ACME"))), "ok")           # names are case-insensitive
        by_id = github_oidc.Policy(mode="enforce", audiences=(AUD,), owner_ids=("4242",))
        self.assertEqual(self.reason(token(claims(repository_owner="Renamed")), by_id), "ok")
        self.assertIn("owner", self.reason(token(claims(repository_owner_id="4243")), by_id))
        self.assertIn("owner", self.reason(token(claims(repository_owner_id=True)), by_id))

    def test_times_with_leeway(self):
        self.assertEqual(self.reason(token(claims(exp=NOW - 30))), "ok")                       # within the leeway
        self.assertEqual(self.reason(token(claims(exp=NOW - 61))), "expired")
        self.assertEqual(self.reason(token(claims(exp=None))), "no exp")
        self.assertEqual(self.reason(token(claims(exp="soon"))), "no exp")
        self.assertEqual(self.reason(token(claims(nbf=NOW + 61))), "not yet valid")
        self.assertEqual(self.reason(token(claims(nbf=NOW + 30))), "ok")
        self.assertEqual(self.reason(token(claims(iat=NOW + 120))), "issued in the future")

    def test_garbage(self):
        for t in ("", "a.b", "a.b.c.d", "!!.!!.!!", "x" * (github_oidc.MAX_TOKEN + 1),
                  b64(b"[]") + "." + b64(b"{}") + "." + b64(b"s")):
            self.assertNotEqual(self.reason(t), "ok", t[:20])

    def test_no_key_set_at_all_is_invalid_never_admitted(self):
        self.stub.fail = True
        self.assertEqual(self.reason(token()), "key set unavailable")

    def test_request_header_shapes(self):
        def req(*values):
            m = tg.Message()
            for v in values:
                m["Authorization"] = v
            return self.v.verify_request(m, POLICY)
        self.assertEqual(req().outcome, github_oidc.MISSING)
        self.assertEqual(req("Basic dTpw").outcome, github_oidc.INVALID)
        self.assertEqual(req("Bearer " + token(), "Bearer " + token()).outcome, github_oidc.INVALID)   # two headers
        self.assertTrue(req("bearer  " + token()).ok)


# ── The proxy's modes ──────────────────────────────────────────────────────────────────────────────────────


class Modes(tg.ProxyFixture):
    """requireGitHubOidc on a real proxy target: off forwards as before, log forwards and records, enforce answers
    401 and nothing reaches the upstream."""

    def setUp(self):
        self.stub = StubKeys(jwk("k1", N1))
        self.t = [NOW]
        self.verifier = github_oidc.Verifier(github_oidc.KeySet(fetch=self.stub, clock=lambda: self.t[0]), clock=lambda: self.t[0])
        super().setUp()

    def mode(self, m):
        self.start(requireGitHubOidc=m, oidcAudiences=[AUD], oidcOwners=["Acme"])

    def auth(self, tok=None):
        return {"Authorization": "Bearer " + (tok or token()), "User-Agent": "unit/1"}

    def test_enforce_admits_a_verified_caller_and_forwards_its_authorization(self):
        self.mode("enforce")
        code, _, body = self.call("GET", "/control/api/version", headers=self.auth())
        self.assertEqual((code, body), (200, b'{"version":"1.2.3"}'))
        sent = {k.lower(): v for k, v in tg.Upstream.seen[0][2]}
        self.assertTrue(sent["authorization"].startswith("Bearer "))   # the receiver may authenticate it too
        row = self.proxy_rows(1)[0]
        self.assertTrue(row["auth"].startswith("verified repo=Acme/widgets"), row)

    def test_enforce_refuses_every_unverified_caller_with_401_before_the_allowlist(self):
        self.mode("enforce")
        bad = [None, {"Authorization": "Bearer junk"}, self.auth(token(claims(aud="https://other.example"))),
               self.auth(token(claims(repository_owner="Mallory", repository_owner_id="1"))),
               self.auth(token(claims(exp=NOW - 3600))), self.auth(token(kid="k1", n=N2, d=D2))]
        for h in bad:
            code, hdrs, _ = self.call("GET", "/control/api/version", headers=h)
            self.assertEqual(code, 401, h)
            self.assertIn("Bearer", hdrs.get("www-authenticate", ""))
        # an unlisted path is 401 too (a scanner learns nothing of the allowlist), and a refused body is drained
        self.assertEqual(self.call("GET", "/control/wp-login.php")[0], 401)
        self.assertEqual(self.call("POST", "/control/api/hooks/x", b"z" * (1024 * 1024))[0], 401)
        self.assertEqual(tg.Upstream.seen, [])
        rows = self.proxy_rows(len(bad) + 2)
        self.assertTrue(all(r["lastStatus"] == 401 and r["verdict"] == "refused" for r in rows), rows)
        self.assertTrue(any(r["auth"].startswith("missing:") and "ua=" in r["auth"] for r in rows), rows)

    def test_enforce_still_404s_an_unlisted_path_for_a_verified_caller(self):
        self.mode("enforce")
        self.assertEqual(self.call("GET", "/control/admin", headers=self.auth())[0], 404)
        self.assertEqual(tg.Upstream.seen, [])

    def test_log_forwards_everything_and_records_each_verdict(self):
        self.mode("log")
        self.assertEqual(self.call("GET", "/control/api/version")[0], 200)
        self.assertEqual(self.call("GET", "/control/api/version", headers={"Authorization": "Bearer junk"})[0], 200)
        self.assertEqual(self.call("GET", "/control/api/version", headers=self.auth())[0], 200)
        self.assertEqual(len(tg.Upstream.seen), 3)
        self.proxy_rows(3)
        a = gate_status(self)["proxy"]["control"]["githubOidc"]
        self.assertEqual(a["mode"], "log")
        self.assertEqual(a["byRoute"]["GET /api/version"], {"verified": 1, "allowed": 0, "missing": 1, "invalid": 1})
        self.assertEqual(len(a["callers"]), 3)

    def test_the_gate_header_carries_the_token_beside_another_authorization_and_is_never_forwarded(self):
        self.mode("enforce")
        h = {"Authorization": "Bearer mw_receivers-own-token", "X-Gate-Authorization": "Bearer " + token()}
        self.assertEqual(self.call("GET", "/control/api/version", headers=h)[0], 200)
        sent = {k.lower(): v for k, v in tg.Upstream.seen[0][2]}
        self.assertEqual(sent["authorization"], "Bearer mw_receivers-own-token")
        self.assertNotIn("x-gate-authorization", sent)
        # the gate header wins: a bad one is refused even beside a good Authorization
        h = {"Authorization": "Bearer " + token(), "X-Gate-Authorization": "Bearer junk"}
        self.assertEqual(self.call("GET", "/control/api/version", headers=h)[0], 401)
        self.assertEqual(len(tg.Upstream.seen), 1)

    def test_the_gate_header_is_stripped_even_when_the_target_checks_nothing(self):
        self.mode("off")
        self.call("GET", "/control/api/version", headers={"X-Gate-Authorization": "Bearer x"})
        self.assertNotIn("x-gate-authorization", {k.lower() for k, _ in tg.Upstream.seen[0][2]})

    def test_off_checks_nothing(self):
        self.mode("off")
        self.assertEqual(self.call("GET", "/control/api/version")[0], 200)
        self.assertEqual(self.proxy_rows(1)[0]["auth"], "")
        self.assertEqual(self.stub.calls, 0)

    def test_the_token_is_never_recorded(self):
        self.mode("log")
        tok = token()
        self.call("GET", "/control/api/version", headers=self.auth(tok))
        self.proxy_rows(1)
        db = sqlite3.connect(self.db)
        dump = "\n".join(str(r) for r in db.execute("SELECT * FROM deliveries").fetchall())
        db.close()
        self.assertNotIn(tok.split(".")[2][:40], dump)
        self.assertNotIn(tok.split(".")[1][:40], dump)


def gate_status(fx):
    import gate
    return gate.status(fx.cfg, fx.queue, fx.gate.hold, keys=fx.verifier.keys)


class ModeConfig(tg.Fixture):
    def proxy(self, **kv):
        return self.load(targets=[tg.proxy_target(**kv)], publicHost="hooks.example.com").targets["control"]

    def test_defaults_off(self):
        self.assertEqual(self.proxy().oidc.mode, "off")

    def test_refusals(self):
        import gate
        for kv, msg in (({"requireGitHubOidc": "strict"}, "is not one of"),
                        ({"requireGitHubOidc": "log"}, "needs oidcAudiences"),
                        ({"requireGitHubOidc": "enforce", "oidcAudiences": [AUD]}, "needs oidcOwners"),
                        ({"oidcAudiences": ["http://x.example"]}, "https URL"),
                        ({"oidcOwners": ["a/b"]}, "not a GitHub account name"),
                        ({"oidcOwnerIds": ["12a"]}, "not a number"),
                        ({"oidcAudiences": AUD}, "must be lists")):
            with self.assertRaisesRegex(gate.ConfigError, msg):
                self.proxy(**kv)

    def test_a_policy(self):
        p = self.proxy(requireGitHubOidc="enforce", oidcAudiences=[AUD], oidcOwners=["Acme"], oidcOwnerIds=[4242]).oidc
        self.assertEqual((p.mode, p.audiences, p.owners, p.owner_ids), ("enforce", (AUD,), ("acme",), ("4242",)))


# ── oidcAllow: callers admitted by their own credential ────────────────────────────────────────────────────


HOOK = "/control/api/hooks/Hosting/PlatformBuilds"


class Allow(tg.ProxyFixture):
    """`oidcAllow` on a real proxy target: a caller with no token is admitted by its X-Hub-Signature-256 over the raw
    body (or its client address) on the rule's route only; under `log` the same verdict is recorded, nothing refused."""

    def setUp(self):
        self.stub = StubKeys(jwk("k1", N1))
        self.t = [NOW]
        self.verifier = github_oidc.Verifier(github_oidc.KeySet(fetch=self.stub, clock=lambda: self.t[0]), clock=lambda: self.t[0])
        super().setUp()

    def mode(self, m, allow=None):
        self.start(requireGitHubOidc=m, oidcAudiences=[AUD], oidcOwners=["Acme"],
                   oidcAllow=allow if allow is not None else
                   [{"name": "platform-signed", "method": "POST", "path": "/api/hooks/Hosting/PlatformBuilds",
                     "secretFiles": [self.files["org"], self.files["repo"]]}])

    def post(self, body, secret=tg.ORG_SECRET, headers=None, path=HOOK):
        h = {"Content-Type": "application/json", "User-Agent": "curl/8.5.0", **(headers or {})}
        if secret is not None:
            h["X-Hub-Signature-256"] = tg.sign(body, secret)
        return self.call("POST", path, body, h)

    def test_enforce_admits_a_signed_caller_and_forwards_the_body_and_signature_unchanged(self):
        self.mode("enforce")
        body = b'{"kind":"aks-ops-result","ok":true}'
        code, _, answer = self.post(body)
        self.assertEqual(code, 201)
        self.assertEqual(answer, hashlib.sha256(body).hexdigest().encode())   # the receiver read the same bytes
        m, path, hdrs, got = tg.Upstream.seen[0]
        self.assertEqual((m, path, got), ("POST", "/api/hooks/Hosting/PlatformBuilds", body))
        self.assertEqual({k.lower(): v for k, v in hdrs}["x-hub-signature-256"], tg.sign(body, tg.ORG_SECRET))
        self.assertTrue(self.proxy_rows(1)[0]["auth"].startswith("allowed: platform-signed by signature; missing:"))
        # every secret the rule names admits (the second file carries a trailing newline)
        self.assertEqual(self.post(body, tg.REPO_SECRET)[0], 201)

    def test_enforce_refuses_a_bad_or_missing_signature_and_nothing_reaches_the_upstream(self):
        self.mode("enforce")
        body = b'{"kind":"x"}'
        for secret, hdrs in ((None, None), (b"another-secret", None), (None, {"X-Hub-Signature-256": "sha1=abc"})):
            code, h, _ = self.post(body, secret, hdrs)
            self.assertEqual(code, 401, (secret, hdrs))
            self.assertIn("Bearer", h.get("www-authenticate", ""))
        # a signature over OTHER bytes than those sent
        h = {"Content-Type": "application/json", "X-Hub-Signature-256": tg.sign(b'{"kind":"y"}', tg.ORG_SECRET)}
        self.assertEqual(self.call("POST", HOOK, body, h)[0], 401)
        self.assertEqual(tg.Upstream.seen, [])
        rows = self.proxy_rows(4)
        self.assertTrue(all(r["lastStatus"] == 401 and "[allow platform-signed:" in r["auth"] for r in rows), rows)

    def test_the_rule_admits_only_its_own_route(self):
        self.mode("enforce")
        body = b"{}"
        h = {"X-Hub-Signature-256": tg.sign(body, tg.ORG_SECRET)}
        self.assertEqual(self.call("PUT", "/control/api/builds/seeds/blobs/x", body, h)[0], 401)
        self.assertEqual(self.call("GET", "/control/api/version", headers=h)[0], 401)
        self.assertEqual(self.call("POST", "/control/api/hooks/Hosting/PlatformBuildsX", body, h)[0], 401)
        self.assertEqual(tg.Upstream.seen, [])

    def test_a_body_over_the_rule_limit_is_refused_unread_under_enforce(self):
        self.mode("enforce", [{"name": "small", "method": "POST", "path": "/api/hooks/Hosting/PlatformBuilds",
                               "secretFiles": [self.files["org"]], "maxBodyBytes": 64}])
        body = b"z" * 65
        self.assertEqual(self.post(body)[0], 401)
        self.assertEqual(self.post(b"z" * 64)[0], 201)
        self.assertIn("over 64, not verified", self.proxy_rows(2)[0]["auth"] + self.proxy_rows(2)[1]["auth"])

    def test_enforce_answers_an_unadmitted_caller_401_before_the_hold_and_the_size_limit(self):
        self.mode("enforce")
        open(self.hold_file, "w").close()
        self.assertEqual(self.post(b"{}", None)[0], 401)                    # not 503: the hold is not revealed
        self.assertEqual(self.post(b"{}", b"wrong")[0], 401)
        self.assertEqual(self.post(b"{}")[0], 503)                          # an admitted caller meets the hold
        os.remove(self.hold_file)
        self.assertEqual(self.post(b"z" * (2 * 1024 * 1024), None)[0], 401)  # over the rule's limit: 401, not 413
        self.assertEqual(tg.Upstream.seen, [])

    def test_log_reads_a_signed_body_once_and_the_hold_still_answers(self):
        self.mode("log")
        open(self.hold_file, "w").close()
        self.assertEqual(self.post(b'{"h":1}')[0], 503)
        os.remove(self.hold_file)
        self.assertEqual(self.post(b'{"h":2}')[0], 201)
        self.assertEqual([b for *_, b in tg.Upstream.seen], [b'{"h":2}'])

    def test_a_verified_token_needs_no_signature(self):
        self.mode("enforce")
        code, _, _ = self.call("POST", HOOK, b"{}", {"Authorization": "Bearer " + token()})
        self.assertEqual(code, 201)
        self.assertTrue(self.proxy_rows(1)[0]["auth"].startswith("verified "))

    def test_log_forwards_everything_and_counts_allowed_apart_from_missing(self):
        self.mode("log")
        self.assertEqual(self.post(b'{"a":1}')[0], 201)                    # signed → allowed
        self.assertEqual(self.post(b'{"a":2}', b"wrong")[0], 201)          # badly signed → still forwarded, missing
        self.assertEqual(self.post(b'{"a":3}', None)[0], 201)              # unsigned → still forwarded, missing
        self.assertEqual([b for *_, b in tg.Upstream.seen], [b'{"a":1}', b'{"a":2}', b'{"a":3}'])
        self.proxy_rows(3)
        a = gate_status(self)["proxy"]["control"]["githubOidc"]
        self.assertEqual(a["byRoute"]["POST /api/hooks/Hosting/PlatformBuilds"], {"verified": 0, "allowed": 1, "missing": 2, "invalid": 0})
        self.assertEqual(a["allow"], [{"name": "platform-signed", "route": "POST /api/hooks/Hosting/PlatformBuilds", "by": "signature"}])
        self.assertTrue(any("[allow platform-signed: signature does not match]" in c["auth"] for c in a["callers"]), a["callers"])
        self.assertTrue(any("[allow platform-signed: no signature]" in c["auth"] for c in a["callers"]), a["callers"])

    def test_a_source_rule_admits_the_listed_client_address_only(self):
        self.mode("enforce", [{"name": "loopback", "method": "GET", "path": "/api/version", "sources": ["127.0.0.0/8"]}])
        self.assertEqual(self.call("GET", "/control/api/version")[0], 200)
        self.assertTrue(self.proxy_rows(1)[0]["auth"].startswith("allowed: loopback by source; missing:"))
        self.mode("enforce", [{"name": "elsewhere", "method": "GET", "path": "/api/version", "sources": ["10.9.0.0/16"]}])
        self.assertEqual(self.call("GET", "/control/api/version")[0], 401)
        self.assertEqual(self.call("GET", "/control/health")[0], 401)        # the rule's route only

    def test_a_signature_is_never_recorded(self):
        self.mode("log")
        body = b'{"k":1}'
        self.post(body)
        self.proxy_rows(1)
        db = sqlite3.connect(self.db)
        dump = "\n".join(str(r) for r in db.execute("SELECT * FROM deliveries").fetchall())
        db.close()
        self.assertNotIn(tg.sign(body, tg.ORG_SECRET)[7:30], dump)


class AllowConfig(tg.Fixture):
    def proxy(self, allow, **kv):
        kv = dict({"requireGitHubOidc": "log", "oidcAudiences": [AUD], "oidcOwners": ["Acme"]}, **kv)
        return self.load(targets=[tg.proxy_target(oidcAllow=allow, **kv)], publicHost="hooks.example.com").targets["control"]

    def rule(self, **kv):
        return dict({"name": "signed", "method": "POST", "path": "/api/hooks/Hosting/PlatformBuilds",
                     "secretFiles": [self.files["org"]]}, **kv)

    def test_a_rule_loads(self):
        r = self.proxy([self.rule()]).oidc_allow[0]
        self.assertEqual((r.name, str(r.route), r.secret_files, r.sources), ("signed", "POST /api/hooks/Hosting/PlatformBuilds", (self.files["org"],), ()))
        self.assertEqual(self.proxy(None).oidc_allow, ())

    def test_refusals(self):
        import gate
        org = self.files["org"]
        for allow, kv, msg in (
                ([self.rule()], {"requireGitHubOidc": "off"}, "needs requireGitHubOidc log or enforce"),
                ({"name": "x"}, {}, "must be a list"),
                ([self.rule(name="Bad Name")], {}, "not a lower-case DNS label"),
                ([self.rule(), self.rule()], {}, "declared twice"),
                ([self.rule(method="TRACE")], {}, "is not one of"),
                ([self.rule(path="/api/../admin")], {}, "not a normalised path"),
                ([self.rule(path="/api/hooks/Other")], {}, "not inside the target's routes"),
                ([self.rule(path="/api/builds/")], {}, "not inside the target's routes"),
                ([self.rule(method="GET")], {}, "not inside the target's routes"),
                ([self.rule(sources=["10.0.0.0/8"])], {}, "exactly one of"),
                ([self.rule(secretFiles=[])], {}, "exactly one of"),
                ([self.rule(secretFiles=[org + ".missing"])], {}, "does not exist"),
                ([self.rule(secretFiles=[], sources=["10.0.0.1/8"])], {}, "not a CIDR"),
                ([self.rule(secretFiles=[], sources=["0.0.0.0/0"])], {}, "admits every address"),
                ([self.rule(maxBodyBytes=0)], {}, "maxBodyBytes"),
                ([self.rule(secretFiles=[], sources=["10.0.0.0/8"], maxBodyBytes=1024)], {}, "applies to a signature rule only"),
                ([self.rule(), self.rule(name="other", secretFiles=[], sources=["10.0.0.0/8"])], {}, "overlaps"),
                ([self.rule(maxBodyBytes=64 * 1024 * 1024)], {}, "maxBodyBytes")):
            with self.assertRaisesRegex(gate.ConfigError, msg, msg=msg):
                self.proxy(allow, **kv)


if __name__ == "__main__":
    unittest.main()
