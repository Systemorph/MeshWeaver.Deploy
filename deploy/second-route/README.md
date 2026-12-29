# One host's plain routes on a second entry point

Renders one Ingress (path to Service) for a second ingress controller such as [`deploy/traefik`](../traefik/README.md),
for a host that needs no sticky sessions: a container registry, for example. The release that owns the host, its Ingress
and its DNS stay as they are. A portal has [`deploy/second-entry`](../second-entry/README.md) instead.

The steps for moving a host, and for its certificate, are [the same](../second-entry/README.md#moving-a-host): test at
the new address, change DNS, then `certificate` with a new Secret name, then `tlsSecret`.

Request bodies are streamed and not limited. On `deploy/traefik` one request may take `readTimeout` in total (3600 s),
not `readTimeout` of silence as on nginx: a single image layer that uploads for longer than that is cut off.

`deploy/traefik/test/run.sh` proves the routes on a throwaway cluster.
