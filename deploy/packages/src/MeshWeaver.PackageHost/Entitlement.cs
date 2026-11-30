using System.Collections.Concurrent;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Microsoft.Extensions.Options;

namespace MeshWeaver.PackageHost;

/// <summary>One (source, package) the caller asks about.</summary>
public readonly record struct PackageRef(string Source, string Package);

/// <summary>The registry's decision for one package (<c>POST /api/instances/entitlement</c>).</summary>
public sealed record EntitlementDecision(
    [property: JsonPropertyName("source")] string? Source,
    [property: JsonPropertyName("package")] string? Package,
    [property: JsonPropertyName("outcome")] string? Outcome,
    [property: JsonPropertyName("packageTier")] string? PackageTier,
    [property: JsonPropertyName("heldTier")] string? HeldTier,
    [property: JsonPropertyName("publicationSource")] string? PublicationSource)
{
    /// <summary>The outcome that licenses a serve.</summary>
    public const string Granted = "granted";

    /// <summary>No licence at all (403).</summary>
    public const string Denied = "denied";

    /// <summary>A matching grant whose plan is below the package's tier (402).</summary>
    public const string PlanRequired = "plan-required";

    /// <summary>True when the package may be served.</summary>
    public bool IsGranted => string.Equals(Outcome, Granted, StringComparison.Ordinal);
}

/// <summary>What one entitlement round answered.</summary>
public abstract record EntitlementAnswer
{
    private EntitlementAnswer() { }

    /// <summary>The registry refused the key (401) — or the key never reached it (malformed, absent, an <c>mwa_</c> token).</summary>
    public sealed record Unauthorized(string Reason) : EntitlementAnswer;

    /// <summary>The registry could not answer (unreachable, timed out, 503) — the caller is answered 503 + Retry-After.</summary>
    public sealed record Unavailable(string Reason) : EntitlementAnswer;

    /// <summary>The registry refused the REQUEST as malformed (400) — a defect of this service, never of the caller.</summary>
    public sealed record Rejected(string Reason) : EntitlementAnswer;

    /// <summary>One decision per asked package, in the order asked.</summary>
    public sealed record Decided(IReadOnlyList<EntitlementDecision> Decisions) : EntitlementAnswer;
}

/// <summary>
/// The short cache of <c>granted</c> decisions (design review, Systemorph/Memex#1188):
/// <list type="bullet">
/// <item>ONLY <c>granted</c> is stored. Every <c>denied</c>, <c>plan-required</c>, 401 and registry
/// error is asked again on the next request, so a new grant takes effect at once.</item>
/// <item>For at most <see cref="PackageHostOptions.MaxCacheSeconds"/> — a revocation reaches this
/// host within that bound.</item>
/// <item>Keyed on (SHA-256 of the presented key, source, package). The key itself is never
/// stored: <see cref="KeyHash"/> is the only thing derived from it that is kept.</item>
/// </list>
/// </summary>
public sealed class GrantCache(IOptions<PackageHostOptions> options, TimeProvider clock)
{
    /// <summary>The most entries held at once. At the bound, expired entries are swept and, if it is
    /// still full, the new decision is simply not cached — one caller can never flush another's grants.</summary>
    internal int Capacity { get; set; } = 50_000;
    private readonly ConcurrentDictionary<(string KeyHash, string Source, string Package), (EntitlementDecision Decision, DateTimeOffset Expires)> entries = new();

    /// <summary>The hex SHA-256 of a presented key — the only form of it the cache holds.</summary>
    public static string KeyHash(string key) =>
        Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(key)));

    /// <summary>The number of live entries (tests).</summary>
    internal int Count => entries.Count;

    /// <summary>Every stored cache key (tests: proves the key itself is never stored).</summary>
    internal IEnumerable<(string KeyHash, string Source, string Package)> Keys => entries.Keys;

    /// <summary>A cached <c>granted</c> decision, or null.</summary>
    public EntitlementDecision? Get(string keyHash, PackageRef package)
    {
        var slot = Slot(keyHash, package);
        if (!entries.TryGetValue(slot, out var entry))
            return null;
        if (entry.Expires > clock.GetUtcNow())
            return entry.Decision;
        entries.TryRemove(slot, out _);
        return null;
    }

    /// <summary>Stores <paramref name="decision"/> when — and only when — it is <c>granted</c>.</summary>
    public void Offer(string keyHash, PackageRef package, EntitlementDecision decision)
    {
        var lifetime = options.Value.CacheLifetime;
        if (!decision.IsGranted || lifetime <= TimeSpan.Zero)
            return;
        var now = clock.GetUtcNow();
        if (entries.Count >= Capacity)
        {
            foreach (var expired in entries.Where(e => e.Value.Expires <= now).Select(e => e.Key).ToList())
                entries.TryRemove(expired, out _);
            if (entries.Count >= Capacity)
                return;
        }
        entries[Slot(keyHash, package)] = (decision, now + lifetime);
    }

    private static (string, string, string) Slot(string keyHash, PackageRef package) =>
        (keyHash, package.Source.ToLowerInvariant(), package.Package.ToLowerInvariant());
}

/// <summary>
/// The registry's licence decision: <c>POST {RegistryUrl}/api/instances/entitlement</c> with the
/// CONSUMER's own key forwarded as <c>Authorization: Bearer</c>. Licensing is decided there and
/// nowhere else — this service holds no licence model of its own.
/// </summary>
public sealed class EntitlementClient(
    HttpClient http, GrantCache cache, IOptions<PackageHostOptions> options, ILogger<EntitlementClient> logger)
{
    /// <summary>The registry route.</summary>
    public const string Route = "api/instances/entitlement";

    /// <summary>The prefix of the durable instance key — the only credential accepted.</summary>
    public const string InstanceKeyPrefix = "mwi_";

    /// <summary>The prefix of a short-lived sync token, refused here by name.</summary>
    public const string SyncTokenPrefix = "mwa_";

    /// <summary>
    /// The bearer key of a request, or the reason it is refused before any registry call: absent, not a
    /// bearer, an <c>mwa_</c> sync token, or not shaped like an <c>mwi_</c> instance key.
    /// </summary>
    public static (string? Key, string? Refusal) KeyOf(HttpRequest request)
    {
        var header = request.Headers.Authorization.ToString();
        if (string.IsNullOrWhiteSpace(header))
            return (null, "an instance key is required (Authorization: Bearer mwi_…)");
        if (!AuthenticationHeaderValue.TryParse(header, out var parsed)
            || !string.Equals(parsed.Scheme, "Bearer", StringComparison.OrdinalIgnoreCase)
            || string.IsNullOrWhiteSpace(parsed.Parameter))
            return (null, "the Authorization header is not a bearer instance key");
        var key = parsed.Parameter.Trim();
        if (key.StartsWith(SyncTokenPrefix, StringComparison.Ordinal))
            return (null, "an mwa_ sync token is not accepted here — present the instance's durable mwi_ key");
        if (!key.StartsWith(InstanceKeyPrefix, StringComparison.Ordinal) || key.Length <= InstanceKeyPrefix.Length)
            return (null, "the presented credential is not an mwi_ instance key");
        return (key, null);
    }

    /// <summary>
    /// The decision for every package in <paramref name="packages"/>, in the order given: cached
    /// <c>granted</c> answers first, the rest asked in registry calls of at most
    /// <see cref="PackageHostOptions.MaxEntitlementBatch"/> entries.
    /// </summary>
    public async Task<EntitlementAnswer> DecideAsync(
        string key, IReadOnlyList<PackageRef> packages, CancellationToken cancellationToken)
    {
        var keyHash = GrantCache.KeyHash(key);
        var decided = new EntitlementDecision?[packages.Count];
        var ask = new List<int>();
        for (var i = 0; i < packages.Count; i++)
        {
            decided[i] = cache.Get(keyHash, packages[i]);
            if (decided[i] is null)
                ask.Add(i);
        }

        foreach (var chunk in ask.Chunk(PackageHostOptions.MaxEntitlementBatch))
        {
            var asked = chunk.Select(i => packages[i]).ToList();
            var answer = await AskAsync(key, asked, cancellationToken);
            if (answer is not EntitlementAnswer.Decided { Decisions: var decisions })
                return answer;
            for (var j = 0; j < chunk.Length; j++)
            {
                decided[chunk[j]] = decisions[j];
                cache.Offer(keyHash, packages[chunk[j]], decisions[j]);
            }
        }

        return new EntitlementAnswer.Decided(decided.Select(d => d!).ToList());
    }

    private async Task<EntitlementAnswer> AskAsync(
        string key, IReadOnlyList<PackageRef> packages, CancellationToken cancellationToken)
    {
        var registry = options.Value.RegistryUrl;
        if (string.IsNullOrWhiteSpace(registry))
            return new EntitlementAnswer.Unavailable("no registry is configured (PackageHost__RegistryUrl)");

        using var request = new HttpRequestMessage(HttpMethod.Post, new Uri(new Uri(registry.TrimEnd('/') + "/"), Route))
        {
            Content = JsonContent.Create(new
            {
                packages = packages.Select(p => new { source = p.Source, package = p.Package }).ToArray(),
            }),
        };
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", key);

        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        timeout.CancelAfter(TimeSpan.FromSeconds(Math.Max(1, options.Value.RegistryTimeoutSeconds)));
        HttpResponseMessage response;
        try
        {
            response = await http.SendAsync(request, timeout.Token);
        }
        catch (Exception ex) when (ex is HttpRequestException
                                       || (ex is OperationCanceledException && !cancellationToken.IsCancellationRequested))
        {
            logger.LogWarning(ex, "The registry's entitlement decision could not be reached");
            return new EntitlementAnswer.Unavailable($"the registry's licence check could not be reached ({ex.GetType().Name})");
        }

        using (response)
        {
            switch (response.StatusCode)
            {
                case HttpStatusCode.Unauthorized:
                    return new EntitlementAnswer.Unauthorized("the registry does not accept this instance key");
                case HttpStatusCode.BadRequest:
                    var body = await SafeBodyAsync(response, cancellationToken);
                    logger.LogError("The registry refused the entitlement request as malformed: {Body}", body);
                    return new EntitlementAnswer.Rejected($"the registry refused this service's licence request as malformed: {body}");
                case HttpStatusCode.OK:
                    break;
                default:
                    logger.LogWarning("The registry's entitlement decision answered {Status}", (int)response.StatusCode);
                    return new EntitlementAnswer.Unavailable(
                        $"the registry's licence check answered {(int)response.StatusCode}");
            }

            EntitlementResponse? parsed;
            try
            {
                parsed = await response.Content.ReadFromJsonAsync<EntitlementResponse>(cancellationToken);
            }
            catch (JsonException ex)
            {
                logger.LogWarning(ex, "The registry's entitlement answer could not be parsed");
                return new EntitlementAnswer.Unavailable("the registry's licence answer could not be read");
            }

            return Align(packages, parsed?.Decisions ?? []) is { } aligned
                ? new EntitlementAnswer.Decided(aligned)
                : new EntitlementAnswer.Unavailable(
                    "the registry's licence answer does not carry one decision per asked package");
        }
    }

    /// <summary>One decision per asked package, matched by (source, package) — never by position
    /// alone, so a reordered answer cannot attach one package's grant to another.</summary>
    private static IReadOnlyList<EntitlementDecision>? Align(
        IReadOnlyList<PackageRef> asked, IReadOnlyList<EntitlementDecision> decisions)
    {
        var result = new List<EntitlementDecision>(asked.Count);
        foreach (var p in asked)
        {
            var match = decisions.FirstOrDefault(d =>
                string.Equals(d.Source, p.Source, StringComparison.OrdinalIgnoreCase)
                && string.Equals(d.Package, p.Package, StringComparison.OrdinalIgnoreCase));
            if (match is null)
                return null;
            result.Add(match);
        }
        return result;
    }

    private static async Task<string> SafeBodyAsync(HttpResponseMessage response, CancellationToken cancellationToken)
    {
        try
        {
            var text = await response.Content.ReadAsStringAsync(cancellationToken);
            return text.Length > 512 ? text[..512] : text;
        }
        catch (Exception ex) when (ex is HttpRequestException or IOException)
        {
            return "(no body)";
        }
    }

    private sealed record EntitlementResponse(
        [property: JsonPropertyName("instanceId")] string? InstanceId,
        [property: JsonPropertyName("decisions")] IReadOnlyList<EntitlementDecision>? Decisions);
}
