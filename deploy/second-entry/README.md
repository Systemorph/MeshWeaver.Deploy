# The portal's routes on a second entry point

Renders the portal's three Ingresses (web, MCP, gRPC) for a second ingress controller such as
[`deploy/traefik`](../traefik/README.md). The portal's own release, its Ingresses and its DNS stay as they are, so the
host can be tested on the new address and then moved by DNS alone.

It is a bridge: when a host has moved for good, set the portal's own `ingress.className` to the new class and remove
this release.

## Moving a host

1. Apply with the portal's current `tlsSecret` and no `clusterIssuer`. Nothing asks for a certificate.
2. Test against the new address without touching DNS: `curl --resolve <host>:443:<new address> https://<host>/`.
   Check sign-in, an open page, an upload, MCP and a gRPC participant.
3. Point DNS at the new address. Going back is the old DNS value.
4. When the old address has expired everywhere, move the renewal in two applies. First set `certificate` with a NEW
   Secret name: it is issued through the new entry point while `tlsSecret` keeps serving. When it is Ready, set
   `tlsSecret` to that name. Do it before the portal's own certificate is due: the first controller can no longer
   answer its challenge.

Open sessions are re-assigned once when the host moves: the affinity cookie is the new controller's own.

Upload size is limited by the portal alone here: Traefik does not apply nginx's `proxy-body-size`
([why](../traefik/README.md#differences-from-nginx)).

## Values

See `helm/values.yaml`. The defaults for annotations, paths and ports are those of the portal chart
(`deploy/helm/templates/memex-portal/ingress.yaml`); a change there belongs here too while a bridge is in use.
`deploy/traefik/test/run.sh` proves the routes on a throwaway cluster.
