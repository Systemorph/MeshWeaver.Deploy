namespace MeshWeaver.PackageHost;

/// <summary>
/// The package host's configuration (section <c>PackageHost</c>, environment
/// <c>PackageHost__*</c>). Every value is DECLARED by the deployment; nothing is derived.
/// </summary>
public sealed class PackageHostOptions
{
    /// <summary>The configuration section.</summary>
    public const string SectionName = "PackageHost";

    /// <summary>The longest a <c>granted</c> decision may be cached (decided: at most 60 s).</summary>
    public const int MaxCacheSeconds = 60;

    /// <summary>The largest entitlement request the registry accepts (1..256 entries).</summary>
    public const int MaxEntitlementBatch = 256;

    /// <summary>The published root — the share holding <c>&lt;root&gt;/&lt;identity&gt;/&lt;source&gt;/…</c>,
    /// mounted read-only.</summary>
    public string PublishedRoot { get; set; } = "";

    /// <summary>The registry's base URL — the in-cluster portal Service, e.g.
    /// <c>http://memex-portal-service.memex-cloud.svc.cluster.local:8080</c>.</summary>
    public string RegistryUrl { get; set; } = "";

    /// <summary>How long a <c>granted</c> decision is cached, in seconds; clamped to
    /// [0, <see cref="MaxCacheSeconds"/>]. 0 disables the cache.</summary>
    public int CacheSeconds { get; set; } = MaxCacheSeconds;

    /// <summary>How long one registry call may take before it is answered as unavailable.</summary>
    public int RegistryTimeoutSeconds { get; set; } = 10;

    /// <summary>The <c>Retry-After</c> every 503 carries, in seconds.</summary>
    public int RetryAfterSeconds { get; set; } = 30;

    /// <summary>The effective cache lifetime.</summary>
    public TimeSpan CacheLifetime => TimeSpan.FromSeconds(Math.Clamp(CacheSeconds, 0, MaxCacheSeconds));
}
