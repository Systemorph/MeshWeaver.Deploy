using System.Net;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Extensions.DependencyInjection;

namespace MeshWeaver.PackageHost.Test;

/// <summary>A clock a test moves by hand.</summary>
public sealed class ManualClock : TimeProvider
{
    public DateTimeOffset Now { get; set; } = new(2026, 11, 30, 12, 0, 0, TimeSpan.Zero);
    public override DateTimeOffset GetUtcNow() => Now;
}

/// <summary>
/// The fake registry: answers <c>POST /api/instances/entitlement</c> from a per-test rule, and
/// records every call (the presented key and the packages asked).
/// </summary>
public sealed class FakeRegistry : HttpMessageHandler
{
    public const string GoodKey = "mwi_good-instance-key-0123456789";

    /// <summary>The outcome per package (case-insensitive); unlisted packages read <c>denied</c>.</summary>
    public Dictionary<string, string> Outcomes { get; } = new(StringComparer.OrdinalIgnoreCase);

    /// <summary>When set, the registry answers this status and no decisions.</summary>
    public HttpStatusCode? Status { get; set; }

    /// <summary>When set, the call throws (an unreachable registry).</summary>
    public bool Unreachable { get; set; }

    public List<(string? Authorization, List<string> Packages)> Calls { get; } = [];

    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
    {
        var body = JsonNode.Parse(await request.Content!.ReadAsStringAsync(cancellationToken))!;
        var packages = body["packages"]!.AsArray()
            .Select(p => (Source: p!["source"]!.GetValue<string>(), Package: p["package"]!.GetValue<string>()))
            .ToList();
        Calls.Add((request.Headers.Authorization?.ToString(), packages.Select(p => $"{p.Source}/{p.Package}").ToList()));
        if (Unreachable)
            throw new HttpRequestException("connection refused (fake)");
        if (Status is { } status)
            return new HttpResponseMessage(status);
        if (request.Headers.Authorization?.Parameter != GoodKey)
            return new HttpResponseMessage(HttpStatusCode.Unauthorized);
        if (packages.Count is < 1 or > 256)
            return new HttpResponseMessage(HttpStatusCode.BadRequest) { Content = new StringContent("1..256 packages") };
        var decisions = packages.Select(p =>
        {
            var outcome = Outcomes.GetValueOrDefault(p.Package, "denied");
            return new
            {
                source = p.Source,
                package = p.Package,
                outcome,
                packageTier = outcome == "plan-required" ? "enterprise" : (string?)null,
                heldTier = outcome == "plan-required" ? "pro" : (string?)null,
                publicationSource = outcome == "granted" ? p.Source.ToLowerInvariant() : null,
            };
        });
        return new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new StringContent(
                JsonSerializer.Serialize(new { instanceId = "acme-test", decisions }), Encoding.UTF8, "application/json"),
        };
    }
}

/// <summary>
/// A temp-directory published root with ONE sealed publication of source <c>plugins</c> under
/// identity <see cref="Identity"/>, laid out exactly as publish-bake-bundles.sh writes it (flat
/// layout): two bundles, their per-package listing, the markers, a module set for one of them.
/// </summary>
public sealed class Publication : IDisposable
{
    public const string Identity = "s0123456789abcdef";
    public const string Source = "plugins";

    public string Root { get; } = Path.Combine(Path.GetTempPath(), "pkghost-" + Guid.NewGuid().ToString("N"));
    public string SourceDirectory => Path.Combine(Root, Identity, Source);

    public Publication(params (string Package, string Version)[] packages)
    {
        if (packages.Length == 0)
            packages = [("Essentials", "1.4.0"), ("Pro", "2.0.1")];
        Directory.CreateDirectory(Path.Combine(SourceDirectory, "modules"));
        foreach (var (package, _) in packages)
            File.WriteAllText(Path.Combine(SourceDirectory, package + ".zip"), $"bytes of {package}");
        File.WriteAllText(Path.Combine(SourceDirectory, "sealed-packages.json"), JsonSerializer.Serialize(new
        {
            schema = 1,
            packages = packages.Select(p => new { package = p.Package, bundle = p.Package + ".zip", version = p.Version, sourceCommit = "abc123", carried = false }),
        }));
        File.WriteAllText(Path.Combine(SourceDirectory, "source-commit.txt"), "abc123\n");
        File.WriteAllText(Path.Combine(SourceDirectory, "repository.txt"), "acme/plugins\n");
        File.WriteAllText(Path.Combine(SourceDirectory, "modules", "essentials.module.nupkg"), "module bytes");
        File.WriteAllText(Path.Combine(SourceDirectory, "modules", "_index"), "essentials.module.nupkg\n");
        Seal(packages.Select(p => p.Package + ".zip"));
    }

    public void Seal(IEnumerable<string> listed) =>
        File.WriteAllLines(Path.Combine(SourceDirectory, "_complete"), listed.Order(StringComparer.Ordinal));

    public void Unseal() => File.Delete(Path.Combine(SourceDirectory, "_complete"));

    public void Dispose()
    {
        try { Directory.Delete(Root, recursive: true); } catch (IOException) { }
    }
}

/// <summary>The service on a TestServer, wired to the fake registry, the publication and the clock.</summary>
public sealed class Host : IAsyncDisposable
{
    private readonly WebApplication app;

    public FakeRegistry Registry { get; } = new();
    public ManualClock Clock { get; } = new();
    public HttpClient Client { get; private set; } = null!;
    public GrantCache Cache => app.Services.GetRequiredService<GrantCache>();
    public PublicationShelf Shelf => app.Services.GetRequiredService<PublicationShelf>();

    private Host(string? publishedRoot)
    {
        app = PackageHostApp.Create([], builder =>
        {
            builder.WebHost.UseTestServer();
            builder.Configuration["PackageHost:PublishedRoot"] = publishedRoot ?? "";
            builder.Configuration["PackageHost:RegistryUrl"] = "http://registry.test:8080";
            builder.Configuration["PackageHost:CacheSeconds"] = "60";
            builder.Services.AddSingleton<TimeProvider>(Clock);
            builder.Services.AddHttpClient<EntitlementClient>().ConfigurePrimaryHttpMessageHandler(() => Registry);
        });
    }

    /// <summary>Starts the service on a TestServer.</summary>
    public static async Task<Host> StartAsync(string? publishedRoot)
    {
        var host = new Host(publishedRoot);
        await host.app.StartAsync(TestContext.Current.CancellationToken);
        host.Client = host.app.GetTestClient();
        return host;
    }

    public Task<HttpResponseMessage> GetAsync(string path, string? key = FakeRegistry.GoodKey, string? ifNoneMatch = null)
    {
        var request = new HttpRequestMessage(HttpMethod.Get, path);
        if (key is not null)
            request.Headers.TryAddWithoutValidation("Authorization", "Bearer " + key);
        if (ifNoneMatch is not null)
            request.Headers.TryAddWithoutValidation("If-None-Match", ifNoneMatch);
        return Client.SendAsync(request, TestContext.Current.CancellationToken);
    }

    public static async Task<JsonNode> JsonOf(HttpResponseMessage response) =>
        JsonNode.Parse(await response.Content.ReadAsStringAsync(TestContext.Current.CancellationToken))!;

    public async ValueTask DisposeAsync()
    {
        Client.Dispose();
        await app.DisposeAsync();
    }
}
