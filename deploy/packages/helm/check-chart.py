#!/usr/bin/env python3
"""Render checks for the package host chart (deploy/packages/helm), run by packages-image.yml.

  python3 deploy/packages/helm/check-chart.py        # needs helm + PyYAML

Asserts, against `helm template` output:
  * the chart renders NOTHING by default;
  * enabled: Deployment + Service + NetworkPolicy, no Ingress; with the Ingress: exactly the paths
    /v1 (Prefix) and /healthz (Exact), its host, class, own TLS Secret and the cert-manager issuer;
  * the published root is mounted READ-ONLY (volume and mount), the root file system is read-only,
    the container runs as a non-root uid, probes are on /healthz;
  * egress is the registry's pods and DNS, nothing else;
  * the image is pinned by tag AND digest, and every refusal fires: a moving tag, no digest, an
    Ingress path other than the two, a cache above 60 s, an undeclared claim or registry.
Every refusal is checked to FAIL with its own message — a render that fails for another reason is
not the refusal holding.
"""
import os
import subprocess
import sys
import tempfile

import yaml

CHART = os.path.dirname(os.path.abspath(__file__))
DIGEST = "sha256:" + "0" * 64

BASE = {
    "enabled": True,
    "image": {"repository": "registry.example.com/packages", "tag": "v1-0a81895", "digest": DIGEST},
    "publishedRoot": {"claimName": "registry-data", "subPath": "prebuilt-bundles"},
    "registry": {
        "url": "http://portal.example.svc.cluster.local:8080",
        "namespace": "registry",
        "podSelector": {"app.kubernetes.io/component": "memex-portal"},
    },
    "networkPolicy": {"ingressNamespaces": ["ingress-controller"]},
}
INGRESS = {
    "enabled": True,
    "host": "packages.example.com",
    "className": "nginx",
    "clusterIssuer": "letsencrypt-example",
    "tlsSecretName": "packages-example-tls",
}

failures = []


def merge(a, b):
    out = dict(a)
    for k, v in b.items():
        out[k] = merge(out[k], v) if isinstance(v, dict) and isinstance(out.get(k), dict) else v
    return out


def render(values):
    with tempfile.NamedTemporaryFile("w", suffix=".yaml", delete=False) as f:
        yaml.safe_dump(values, f)
        path = f.name
    try:
        p = subprocess.run(["helm", "template", "p", CHART, "-f", path], capture_output=True, text=True)
    finally:
        os.unlink(path)
    return p.returncode, p.stdout, p.stderr


def docs(values):
    rc, out, err = render(values)
    if rc != 0:
        raise SystemExit(f"render failed unexpectedly: {err}")
    return [d for d in yaml.safe_load_all(out) if d]


def check(cond, what):
    print(("ok   " if cond else "FAIL ") + what)
    if not cond:
        failures.append(what)


def refused(values, message, what):
    rc, _, err = render(values)
    check(rc != 0 and message in err, f"refused: {what}" + ("" if rc != 0 else " (it RENDERED)"))
    if rc != 0 and message not in err:
        print(f"     expected '{message}' in: {err.strip()}")


# ── default ──
rc, out, err = render({})
check(rc == 0 and not [d for d in yaml.safe_load_all(out) if d], "renders nothing by default")

# ── enabled, no ingress ──
objs = docs(BASE)
kinds = sorted(d["kind"] for d in objs)
check(kinds == ["Deployment", "NetworkPolicy", "Service"], f"enabled renders Deployment+NetworkPolicy+Service (got {kinds})")
dep = next(d for d in objs if d["kind"] == "Deployment")
pod = dep["spec"]["template"]["spec"]
c = pod["containers"][0]
check(c["image"] == f"registry.example.com/packages:v1-0a81895@{DIGEST}", "image pinned by tag AND digest")
check(c["securityContext"]["readOnlyRootFilesystem"] is True, "read-only root file system")
check(pod["securityContext"]["runAsNonRoot"] is True and pod["securityContext"]["runAsUser"] == 10001, "non-root uid 10001")
check(pod["automountServiceAccountToken"] is False, "no service-account token")
vol = next(v for v in pod["volumes"] if v["name"] == "published")
check(vol["persistentVolumeClaim"] == {"claimName": "registry-data", "readOnly": True}, "the claim is mounted readOnly (volume)")
mount = next(m for m in c["volumeMounts"] if m["name"] == "published")
check(mount.get("readOnly") is True and mount.get("subPath") == "prebuilt-bundles", "the mount is readOnly at its subPath")
check(all(c[p]["httpGet"]["path"] == "/healthz" for p in ("startupProbe", "readinessProbe", "livenessProbe")), "every probe asks /healthz")
env = {e["name"]: e["value"] for e in c["env"]}
check(env.get("PackageHost__PublishedRoot") == mount["mountPath"], "the service reads the mounted root")
check(env.get("PackageHost__RegistryUrl") == BASE["registry"]["url"], "the service asks the declared registry")
np = next(d for d in objs if d["kind"] == "NetworkPolicy")
egress = np["spec"]["egress"]
check(np["spec"]["policyTypes"] == ["Ingress", "Egress"] and len(egress) == 2, "egress has exactly two rules")
check(egress[0]["to"][0]["podSelector"]["matchLabels"] == BASE["registry"]["podSelector"]
      and egress[0]["to"][0]["namespaceSelector"]["matchLabels"] == {"kubernetes.io/metadata.name": "registry"}
      and egress[0]["ports"] == [{"port": 8080, "protocol": "TCP"}], "egress rule 1 is the registry's pods on its port")
check({p["port"] for p in egress[1]["ports"]} == {53}, "egress rule 2 is DNS")

# ── enabled, with the ingress ──
objs = docs(merge(BASE, {"ingress": INGRESS}))
ing = next((d for d in objs if d["kind"] == "Ingress"), None)
check(ing is not None, "ingress.enabled renders the Ingress")
if ing:
    paths = [(p["path"], p["pathType"]) for p in ing["spec"]["rules"][0]["http"]["paths"]]
    check(paths == [("/v1", "Prefix"), ("/healthz", "Exact")], f"the Ingress routes ONLY /v1 (Prefix) and /healthz (Exact) (got {paths})")
    check(ing["metadata"]["annotations"]["cert-manager.io/cluster-issuer"] == "letsencrypt-example", "cert-manager cluster-issuer annotation")
    check(ing["spec"]["tls"] == [{"hosts": ["packages.example.com"], "secretName": "packages-example-tls"}], "its own TLS Secret for its host")
    check(ing["spec"]["ingressClassName"] == "nginx", "the declared ingress class")

    check(sum(d["kind"] == "Ingress" for d in objs) == 1, "no secondClassName: exactly one Ingress")

# ── the same host on a second controller ──
two = [d for d in docs(merge(BASE, {"ingress": merge(INGRESS, {"secondClassName": "traefik"})})) if d["kind"] == "Ingress"]
check(len(two) == 2 and len({d["metadata"]["name"] for d in two}) == 2, "secondClassName renders a second Ingress with its own name")
if len(two) == 2:
    first, second = sorted(two, key=lambda d: d["spec"]["ingressClassName"])
    check([first["spec"]["ingressClassName"], second["spec"]["ingressClassName"]] == ["nginx", "traefik"], "one Ingress per class")
    check(first["spec"]["rules"] == second["spec"]["rules"] and first["spec"]["tls"] == second["spec"]["tls"], "both carry the same host, routes and TLS Secret")
    check("cert-manager.io/cluster-issuer" in first["metadata"]["annotations"]
          and "cert-manager.io/cluster-issuer" not in (second["metadata"].get("annotations") or {}), "only the first Ingress owns the certificate")

second_tls = {d["spec"]["ingressClassName"]: d["spec"]["tls"][0]["secretName"]
              for d in docs(merge(BASE, {"ingress": merge(INGRESS, {"secondClassName": "traefik", "secondTlsSecretName": "in-use"})})) if d["kind"] == "Ingress"}
check(second_tls == {"nginx": INGRESS["tlsSecretName"], "traefik": "in-use"}, "secondTlsSecretName changes the second Ingress's Secret only")

both = {"cert-manager.io/acme-challenge-type": "http01", "acme.cert-manager.io/http01-edit-in-place": "true",
        "nginx.ingress.kubernetes.io/proxy-read-timeout": "60"}
two = {d["spec"]["ingressClassName"]: d["metadata"].get("annotations") or {}
       for d in docs(merge(BASE, {"ingress": merge(INGRESS, {"secondClassName": "traefik", "annotations": both})})) if d["kind"] == "Ingress"}
check(set(both) <= set(two["nginx"]), "the first Ingress keeps every declared annotation")
check(two["traefik"] == {"nginx.ingress.kubernetes.io/proxy-read-timeout": "60"}, "a declared cert-manager annotation never reaches the second Ingress; the others do")

# ── refusals ──
refused(merge(BASE, {"ingress": merge(INGRESS, {"secondClassName": "nginx"})}), "equals ingress.className", "a second class that is the first")
refused(merge(BASE, {"ingress": merge(INGRESS, {"secondTlsSecretName": "in-use"})}), "without ingress.secondClassName", "a second Secret with no second Ingress")
for moving in ["v1", "latest", "v1-main", "v1-0a8189", "1.0.0"]:
    refused(merge(BASE, {"image": {"tag": moving}}), "is not an immutable", f"the moving tag '{moving}'")
refused(merge(BASE, {"image": {"tag": ""}}), "is not an immutable", "no tag")
refused(merge(BASE, {"image": {"digest": ""}}), "is pinned by tag AND digest", "no digest")
refused(merge(BASE, {"image": {"digest": "sha256:abc"}}), "is pinned by tag AND digest", "a malformed digest")
refused(merge(BASE, {"publishedRoot": {"claimName": ""}}), "publishedRoot.claimName is required", "no claim")
refused(merge(BASE, {"registry": {"url": ""}}), "registry.url", "no registry")
refused(merge(BASE, {"registry": {"url": "http://portal:8080/api/instances/entitlement"}}), "registry.url", "a registry URL with a path")
refused(merge(BASE, {"registry": {"namespace": ""}}), "registry.namespace is required", "no registry namespace for the egress")
refused(merge(BASE, {"cacheSeconds": 61}), "exceeds 60", "a cache above 60 s")
for path, kind in [("/", "Prefix"), ("/v1", "Exact"), ("/healthz", "Prefix"), ("/api", "Prefix"), ("/v1/x", "Prefix")]:
    refused(merge(BASE, {"ingress": merge(INGRESS, {"paths": [{"path": "/v1", "pathType": "Prefix"}, {"path": path, "pathType": kind}]})}),
            "ONLY /v1 (Prefix) and /healthz (Exact)", f"the Ingress path {path} ({kind})")
for key in ["host", "className", "clusterIssuer", "tlsSecretName"]:
    refused(merge(BASE, {"ingress": merge(INGRESS, {key: ""})}), f"ingress.{key} is required", f"an Ingress without {key}")

print()
if failures:
    print(f"{len(failures)} check(s) failed")
    sys.exit(1)
print("chart: nothing by default; enabled → Deployment+NetworkPolicy+Service (+Ingress on /v1 and /healthz only); read-only mount; every refusal holds")
