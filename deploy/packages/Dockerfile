# syntax=docker/dockerfile:1.7
# packages — the package host behind packages.<fleet domain>: a standalone REST service that checks a
# consumer's licence with the registry and serves sealed publication bytes off a READ-ONLY mount of
# the published root. Design of record: deploy/packages/README.md.
#
#   docker build --build-context platform=../MeshWeaver -t packages:dev deploy/packages
#
# 🚨 TWO CONTEXTS. The default context is this directory; `platform` is a Systemorph/MeshWeaver
# checkout, because the service compiles the platform's own sealed-publication reader
# (MeshWeaver.PluginCatalog) instead of restating the seal/generation rule. packages-image.yml checks
# the platform out at a DECLARED ref and records the commit as an image label.
#
# The registry image is built by CI (.github/workflows/packages-image.yml), never by hand.
#
# 🚨 A GREEN BUILD IS THE TEST: the test stage runs the whole suite (one test per status code,
# ETag/304, healthz, the cache rules) and the publish stage depends on it, so an image cannot exist
# for a red tree.

# mcr.microsoft.com/dotnet/sdk:11.0 and aspnet:11.0, resolved 2026-11-30 with `crane digest`
# (multi-arch index digests).
ARG SDK_IMAGE=mcr.microsoft.com/dotnet/sdk:11.0@sha256:2794448a07118a6eaf00f29ab5d2bf44928517ce5ff86505a63a69230374f599
ARG RUNTIME_IMAGE=mcr.microsoft.com/dotnet/aspnet:11.0@sha256:ca396ece3f2a2e62c7a03f1d7d710b8bc7e8c9dea5597d091178d9f5bfca13f0

FROM ${SDK_IMAGE} AS build
ENV DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1 DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1
# The platform's build files and sources — read, never vendored into this repository.
COPY --from=platform Directory.Build.props Directory.Packages.props nuget.config global.json \
     MeshWeaverModulePackageVersion.targets MeshWeaverSurfaceManifest.targets \
     BannedSymbols*.txt /platform/
COPY --from=platform src /platform/src
COPY --from=platform test /platform/test
WORKDIR /svc
COPY Directory.Build.props Directory.Packages.props ./
COPY src ./src
COPY test ./test
RUN dotnet build test/MeshWeaver.PackageHost.Test/MeshWeaver.PackageHost.Test.csproj -c Release \
      -warnaserror -p:MeshWeaverRoot=/platform

FROM build AS test
# The verdict is the printed summary, never the exit code alone: a non-zero total and zero failures.
RUN set -eu; \
    out=$(test/MeshWeaver.PackageHost.Test/bin/Release/net11.0/MeshWeaver.PackageHost.Test 2>&1) || { printf '%s\n' "$out"; exit 1; }; \
    printf '%s\n' "$out"; \
    summary=$(printf '%s\n' "$out" | grep -E 'Total: [0-9]+, Errors: 0, Failed: 0' | tail -1); \
    [ -n "$summary" ] || { echo "no green Total/Errors/Failed summary — an exit code is not a verdict"; exit 1; }; \
    total=$(printf '%s' "$summary" | sed -E 's/.*Total: ([0-9]+).*/\1/'); \
    [ "$total" -ge 31 ] || { echo "only $total test(s) ran, the floor is 31 — a test went missing"; exit 1; }; \
    touch /tests-passed

FROM build AS publish
# Depends on the test stage: BuildKit skips an unreferenced stage, so the marker is copied.
COPY --from=test /tests-passed /tests-passed
RUN dotnet publish src/MeshWeaver.PackageHost/MeshWeaver.PackageHost.csproj -c Release --no-build \
      -p:MeshWeaverRoot=/platform -o /out

FROM ${RUNTIME_IMAGE}
ARG PLATFORM_COMMIT=unknown
LABEL org.opencontainers.image.title="packages" \
      org.opencontainers.image.source="https://github.com/Systemorph/MeshWeaver.Deploy" \
      org.meshweaver.platform-commit="${PLATFORM_COMMIT}"
RUN useradd --uid 10001 --no-create-home --shell /usr/sbin/nologin packages
COPY --from=publish /out /app
WORKDIR /app
# A read-only root file system: nothing is written but /tmp (an emptyDir in the chart).
ENV ASPNETCORE_HTTP_PORTS=8080 \
    DOTNET_EnableDiagnostics=0 \
    DOTNET_CLI_TELEMETRY_OPTOUT=1 \
    TMPDIR=/tmp \
    HOME=/tmp
USER 10001
EXPOSE 8080
ENTRYPOINT ["dotnet", "/app/MeshWeaver.PackageHost.dll"]
