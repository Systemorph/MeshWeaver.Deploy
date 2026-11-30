using System.Globalization;
using MeshWeaver.PluginCatalog;
using Microsoft.Extensions.Options;
using Microsoft.Net.Http.Headers;

namespace MeshWeaver.PackageHost;

/// <summary>
/// The package host's routes — ONLY these (deploy/packages/README.md):
/// <code>
/// GET /healthz                                             anonymous
/// GET /v1/{identity}/{source}/index.json                   granted subset + sidecars
/// GET /v1/{identity}/{source}/{package}/{version}          the sealed bundle (.zip)
/// GET /v1/{identity}/{source}/{package}/{version}/module   the package's sealed module (.module.nupkg)
/// </code>
/// Status codes in this order: 400 (a segment that is not a bare name), 401 (no key, not an
/// <c>mwi_</c> key, or the registry refuses it), 403 (<c>denied</c>), 402 (<c>plan-required</c>),
/// 404 (licensed, but no COMPLETE publication lists the package at that version), 503 + Retry-After
/// (the registry is unavailable, or a file the seal just listed was gone at the open). The licence
/// is checked BEFORE existence, so an unlicensed caller learns nothing about what is sealed.
/// </summary>
public static class PackageEndpoints
{
    /// <summary>The package id the index asks the registry about when the publication lists none —
    /// so even an empty answer is given only to a key the registry accepts. Its outcome is never read.</summary>
    public const string KeyCheckPackage = "keycheck";

    /// <summary>Maps the routes.</summary>
    public static void MapPackageHost(this IEndpointRouteBuilder app)
    {
        app.MapGet("/healthz", (PublicationShelf shelf) =>
        {
            var (healthy, reason) = shelf.Health();
            return Results.Json(new { status = healthy ? "ok" : "unavailable", reason },
                statusCode: healthy ? StatusCodes.Status200OK : StatusCodes.Status503ServiceUnavailable);
        });

        var v1 = app.MapGroup("/v1");
        // The literal `index.json` segment wins over {package}: a package called `index.json` is not
        // a bare package id anyway.
        v1.MapGet("/{identity}/{source}/index.json", Index);
        v1.MapGet("/{identity}/{source}/{package}/{version}", Bundle);
        v1.MapGet("/{identity}/{source}/{package}/{version}/module", Module);
    }

    // ─────────────────────────────── the index ───────────────────────────────

    private static async Task<IResult> Index(
        HttpContext http, string identity, string source,
        PublicationShelf shelf, EntitlementClient entitlement, IOptions<PackageHostOptions> options)
    {
        if (NotBare(identity, source) is { } bad)
            return bad;
        var (key, refusal) = EntitlementClient.KeyOf(http.Request);
        if (key is null)
            return Unauthorized(refusal!);

        var reading = shelf.Complete(identity, source);
        var bundles = reading?.Bundles?.Where(b => b.EndsWith(".zip", StringComparison.OrdinalIgnoreCase)).ToList() ?? [];

        // Every listed bundle is asked about (in chunks of at most 256) — or, when nothing is listed,
        // one probe, so the key is still verified before any answer is given.
        var asked = bundles.Count > 0
            ? bundles.Select(b => new PackageRef(source, PublicationShelf.PackageOf(b))).ToList()
            : [new PackageRef(source, KeyCheckPackage)];
        var answer = await entitlement.DecideAsync(key, asked, http.RequestAborted);
        if (Refused(http, answer, options.Value) is { } refused)
            return refused;
        if (bundles.Count == 0)
            return Results.Json(EmptyIndex(identity, source));

        var decisions = ((EntitlementAnswer.Decided)answer).Decisions;
        var granted = bundles
            .Where((_, i) => decisions[i].IsGranted && ServesFrom(decisions[i], source))
            .ToList();
        // A caller granted none of them is answered exactly as a source with nothing sealed.
        if (granted.Count == 0)
            return Results.Json(EmptyIndex(identity, source));

        var publication = reading!.Directory!;
        var sourceDirectory = shelf.SourceDirectory(identity, source)!;
        var modules = PublishedBundleCatalogue.SealedModulesOf(sourceDirectory);
        var moduleSet = modules.Modules?.ToHashSet(StringComparer.OrdinalIgnoreCase);
        var moduleDirectory = Path.Combine(modules.Directory ?? publication, PublishedBundleCatalogue.ModulesDirectoryName);

        try
        {
            var entries = granted.Select(bundle =>
            {
                var package = PublicationShelf.PackageOf(bundle);
                var path = Path.Combine(publication, bundle);
                var moduleName = ServedModuleBytes.BundleNameFor(package);
                var listedModule = moduleSet?.FirstOrDefault(m => string.Equals(m, moduleName, StringComparison.OrdinalIgnoreCase));
                return new
                {
                    package,
                    file = bundle,
                    version = PublicationShelf.VersionOf(publication, bundle),
                    size = new FileInfo(path).Length,
                    sha256 = shelf.HashOf(path),
                    module = listedModule is null ? null : new
                    {
                        file = listedModule,
                        size = new FileInfo(Path.Combine(moduleDirectory, listedModule)).Length,
                        sha256 = shelf.HashOf(Path.Combine(moduleDirectory, listedModule)),
                    },
                };
            }).ToList();

            var sidecars = new List<object>();
            foreach (var name in PublicationShelf.PassThroughSidecars)
            {
                byte[] bytes;
                try
                {
                    bytes = await File.ReadAllBytesAsync(Path.Combine(publication, name), http.RequestAborted);
                }
                catch (Exception ex) when (ex is FileNotFoundException or DirectoryNotFoundException)
                {
                    continue;
                }
                sidecars.Add(new { name, contentBase64 = Convert.ToBase64String(bytes) });
            }
            if (PublicationShelf.GrantedPackagesListing(publication, granted.ToHashSet(StringComparer.Ordinal)) is { } listing)
                sidecars.Add(new { name = PublicationShelf.PackagesListingFileName, contentBase64 = Convert.ToBase64String(listing) });

            return Results.Json(new
            {
                identity,
                source,
                generation = reading.Generation,
                // True when the publication seals a module set (modules/_index) — the consumer then
                // writes its own modules/_index listing the modules it received, possibly none.
                modulesIndexed = modules.Modules is not null,
                bundles = entries,
                sidecars,
            });
        }
        catch (Exception ex) when (ex is FileNotFoundException or DirectoryNotFoundException)
        {
            return BeingReplaced(http, options.Value, sourceDirectory,
                $"a file the seal of '{source}' under identity '{identity}' listed a moment ago was gone at the open — the publication is being replaced");
        }
    }

    private static object EmptyIndex(string identity, string source) => new
    {
        identity,
        source,
        generation = (string?)null,
        modulesIndexed = false,
        bundles = Array.Empty<object>(),
        sidecars = Array.Empty<object>(),
    };

    // ─────────────────────────────── a bundle ───────────────────────────────

    private static Task<IResult> Bundle(
        HttpContext http, string identity, string source, string package, string version,
        PublicationShelf shelf, EntitlementClient entitlement, IOptions<PackageHostOptions> options) =>
        Serve(http, identity, source, package, version, module: false, shelf, entitlement, options.Value);

    private static Task<IResult> Module(
        HttpContext http, string identity, string source, string package, string version,
        PublicationShelf shelf, EntitlementClient entitlement, IOptions<PackageHostOptions> options) =>
        Serve(http, identity, source, package, version, module: true, shelf, entitlement, options.Value);

    private static async Task<IResult> Serve(
        HttpContext http, string identity, string source, string package, string version, bool module,
        PublicationShelf shelf, EntitlementClient entitlement, PackageHostOptions options)
    {
        if (NotBare(identity, source, package, version) is { } bad)
            return bad;
        var (key, refusal) = EntitlementClient.KeyOf(http.Request);
        if (key is null)
            return Unauthorized(refusal!);

        // THE LICENCE FIRST: nothing below this line runs for a caller the registry does not grant.
        var answer = await entitlement.DecideAsync(key, [new PackageRef(source, package)], http.RequestAborted);
        if (Refused(http, answer, options) is { } refused)
            return refused;
        var decision = ((EntitlementAnswer.Decided)answer).Decisions[0];
        switch (decision.Outcome)
        {
            case EntitlementDecision.Granted:
                break;
            case EntitlementDecision.PlanRequired:
                return Results.Json(new
                {
                    error = $"{source}/{package} requires the plan '{decision.PackageTier}'; this instance holds '{decision.HeldTier}'",
                    package = $"{source}/{package}",
                    packageTier = decision.PackageTier,
                    heldTier = decision.HeldTier,
                }, statusCode: StatusCodes.Status402PaymentRequired);
            default:
                // `denied`, and — fail closed — any outcome this service does not know.
                return Results.Json(new
                {
                    error = $"this instance holds no licence for {source}/{package}",
                    package = $"{source}/{package}",
                    missingLicence = $"{source}/{package} or {source}/*",
                }, statusCode: StatusCodes.Status403Forbidden);
        }

        // The grant binds a publication source; bytes of another source are never served under it.
        if (!ServesFrom(decision, source))
            return NotFound(identity, source, package, version,
                $"{source}/{package} is published under source '{decision.PublicationSource}', not '{source}'", null);

        var located = SealedLaneBundles.Locate(shelf.Root, identity, package, source);
        if (located is not { } bundle)
            return NotFound(identity, source, package, version,
                $"no complete publication of '{source}' under framework identity '{identity}' lists {package}", null);
        var publication = Path.GetDirectoryName(bundle.Path)!;
        var sealedVersion = PublicationShelf.VersionOf(publication, bundle.BundleName);
        if (!string.Equals(sealedVersion, version, StringComparison.Ordinal))
            return NotFound(identity, source, package, version,
                $"{package} is sealed for framework identity '{identity}' at version {sealedVersion}, not {version}", sealedVersion);

        var path = bundle.Path;
        var contentType = "application/zip";
        var downloadName = bundle.BundleName;
        if (module)
        {
            var sourceDirectory = shelf.SourceDirectory(identity, source)!;
            var modules = PublishedBundleCatalogue.SealedModulesOf(sourceDirectory);
            var moduleName = ServedModuleBytes.BundleNameFor(package);
            var listed = modules.Modules?.FirstOrDefault(m => string.Equals(m, moduleName, StringComparison.OrdinalIgnoreCase));
            if (listed is null)
                return NotFound(identity, source, package, version,
                    $"the publication of '{source}' under framework identity '{identity}' seals no module for {package}", sealedVersion);
            path = Path.Combine(modules.Directory ?? publication, PublishedBundleCatalogue.ModulesDirectoryName, listed);
            contentType = "application/octet-stream";
            downloadName = listed;
        }

        FileStream bytes;
        string hash;
        try
        {
            hash = shelf.HashOf(path);
            bytes = PublicationShelf.OpenShared(path);
        }
        catch (Exception ex) when (ex is FileNotFoundException or DirectoryNotFoundException)
        {
            // The SOURCE directory decides 503 vs 404 — in the flat layout the publication directory
            // is the source directory itself, and its parent (the identity directory) outlives retention.
            return BeingReplaced(http, options, shelf.SourceDirectory(identity, source) ?? publication,
                $"'{downloadName}' was listed by the seal read a moment ago and was gone at the open — the publication of '{source}' under identity '{identity}' is being replaced");
        }

        var etag = new EntityTagHeaderValue($"\"{bundle.Generation ?? "nogeneration"}.{hash[..32]}\"");
        var ifNoneMatch = http.Request.GetTypedHeaders().IfNoneMatch;
        if (ifNoneMatch.Any(t => !t.IsWeak && t.Tag == etag.Tag || t.Equals(EntityTagHeaderValue.Any)))
        {
            await bytes.DisposeAsync();
            http.Response.Headers.ETag = etag.ToString();
            return Results.StatusCode(StatusCodes.Status304NotModified);
        }
        return Results.File(bytes, contentType, downloadName, entityTag: etag);
    }

    // ─────────────────────────────── shared answers ───────────────────────────────

    private static bool ServesFrom(EntitlementDecision decision, string source) =>
        string.IsNullOrWhiteSpace(decision.PublicationSource)
        || string.Equals(decision.PublicationSource, source, StringComparison.OrdinalIgnoreCase);

    private static IResult? NotBare(params string[] segments) =>
        segments.All(SealedLaneBundles.IsBareName)
            ? null
            : Results.Json(new { error = "every path segment must be a bare name (no '/', '\\', ':', '.' or '..')" },
                statusCode: StatusCodes.Status400BadRequest);

    private static IResult Unauthorized(string reason) =>
        Results.Json(new { error = reason }, statusCode: StatusCodes.Status401Unauthorized);

    /// <summary>The answers that end a request before the decision is read: 401, 503, and a
    /// registry that refused this service's own request (502 — a defect here, not the caller's).</summary>
    private static IResult? Refused(HttpContext http, EntitlementAnswer answer, PackageHostOptions options) =>
        answer switch
        {
            EntitlementAnswer.Unauthorized u => Unauthorized(u.Reason),
            EntitlementAnswer.Unavailable u => Unavailable(http, options, u.Reason),
            EntitlementAnswer.Rejected r => Results.Json(new { error = r.Reason }, statusCode: StatusCodes.Status502BadGateway),
            _ => null,
        };

    private static IResult Unavailable(HttpContext http, PackageHostOptions options, string reason)
    {
        http.Response.Headers.RetryAfter = options.RetryAfterSeconds.ToString(CultureInfo.InvariantCulture);
        return Results.Json(new { error = reason }, statusCode: StatusCodes.Status503ServiceUnavailable);
    }

    /// <summary>The portal prebuilt route's BeingRepublished: 503 + Retry-After while the source
    /// directory is there, 404 once retention removed it.</summary>
    private static IResult BeingReplaced(HttpContext http, PackageHostOptions options, string sourceDirectory, string reason) =>
        Directory.Exists(sourceDirectory)
            ? Unavailable(http, options, reason)
            : Results.Json(new { error = reason }, statusCode: StatusCodes.Status404NotFound);

    private static IResult NotFound(
        string identity, string source, string package, string version, string reason, string? sealedVersion) =>
        Results.Json(new
        {
            error = reason,
            package = $"{source}/{package}",
            version,
            identity,
            sealedAtOtherVersion = sealedVersion is not null && !string.Equals(sealedVersion, version, StringComparison.Ordinal),
            sealedVersion,
        }, statusCode: StatusCodes.Status404NotFound);
}
