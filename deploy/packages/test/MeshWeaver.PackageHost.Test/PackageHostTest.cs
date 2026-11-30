using System.Net;
using System.Text;
using System.Text.Json.Nodes;

namespace MeshWeaver.PackageHost.Test;

/// <summary>
/// The package host's contract (deploy/packages/README.md), one test per status code, plus the
/// ETag/304, the health probe, the index's granted subset and the cache rules the design review
/// pinned (Systemorph/Memex#1188): only <c>granted</c> is cached, never the key.
/// </summary>
public sealed class PackageHostTest
{
    private const string Bundle = $"/v1/{Publication.Identity}/{Publication.Source}/Essentials/1.4.0";
    private const string Index = $"/v1/{Publication.Identity}/{Publication.Source}/index.json";

    // ───────────── status codes, in their order ─────────────

    [Fact]
    public async Task A_segment_that_is_not_a_bare_name_is_400_before_anything_else()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);

        var response = await host.GetAsync($"/v1/a:b/{Publication.Source}/Essentials/1.4.0", key: null);

        response.StatusCode.Should().Be(HttpStatusCode.BadRequest);
        host.Registry.Calls.Should().BeEmpty();
    }

    [Fact]
    public async Task No_key_is_401_and_the_registry_is_never_asked()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);

        (await host.GetAsync(Bundle, key: null)).StatusCode.Should().Be(HttpStatusCode.Unauthorized);
        (await host.GetAsync(Index, key: null)).StatusCode.Should().Be(HttpStatusCode.Unauthorized);
        host.Registry.Calls.Should().BeEmpty();
    }

    [Fact]
    public async Task An_mwa_sync_token_is_401_by_name()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);

        var response = await host.GetAsync(Bundle, key: "mwa_short-lived-sync-token");

        response.StatusCode.Should().Be(HttpStatusCode.Unauthorized);
        (await Host.JsonOf(response))["error"]!.GetValue<string>().Should().Contain("mwa_");
        host.Registry.Calls.Should().BeEmpty();
    }

    [Fact]
    public async Task A_key_the_registry_refuses_is_401_and_is_forwarded_unchanged()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);

        var response = await host.GetAsync(Bundle, key: "mwi_revoked");

        response.StatusCode.Should().Be(HttpStatusCode.Unauthorized);
        host.Registry.Calls.Should().HaveCount(1);
        host.Registry.Calls[0].Authorization.Should().Be("Bearer mwi_revoked");
    }

    [Fact]
    public async Task Denied_is_403_naming_the_package_and_the_missing_licence()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);
        host.Registry.Outcomes["Essentials"] = "denied";

        var response = await host.GetAsync(Bundle);

        response.StatusCode.Should().Be(HttpStatusCode.Forbidden);
        var body = await Host.JsonOf(response);
        body["package"]!.GetValue<string>().Should().Be("plugins/Essentials");
        body["missingLicence"]!.GetValue<string>().Should().Be("plugins/Essentials or plugins/*");
    }

    [Fact]
    public async Task The_licence_is_checked_before_existence__an_unlicensed_caller_of_an_unknown_package_reads_403()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);

        var response = await host.GetAsync($"/v1/{Publication.Identity}/{Publication.Source}/NoSuchPackage/9.9.9");

        response.StatusCode.Should().Be(HttpStatusCode.Forbidden);
    }

    [Fact]
    public async Task Plan_required_is_402_naming_the_package_its_tier_and_the_held_tier()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);
        host.Registry.Outcomes["Essentials"] = "plan-required";

        var response = await host.GetAsync(Bundle);

        response.StatusCode.Should().Be(HttpStatusCode.PaymentRequired);
        var body = await Host.JsonOf(response);
        body["package"]!.GetValue<string>().Should().Be("plugins/Essentials");
        body["packageTier"]!.GetValue<string>().Should().Be("enterprise");
        body["heldTier"]!.GetValue<string>().Should().Be("pro");
    }

    [Fact]
    public async Task Licensed_but_sealed_at_another_version_is_404_saying_so()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);
        host.Registry.Outcomes["Essentials"] = "granted";

        var response = await host.GetAsync($"/v1/{Publication.Identity}/{Publication.Source}/Essentials/1.3.9");

        response.StatusCode.Should().Be(HttpStatusCode.NotFound);
        var body = await Host.JsonOf(response);
        body["package"]!.GetValue<string>().Should().Be("plugins/Essentials");
        body["version"]!.GetValue<string>().Should().Be("1.3.9");
        body["identity"]!.GetValue<string>().Should().Be(Publication.Identity);
        body["sealedAtOtherVersion"]!.GetValue<bool>().Should().BeTrue();
        body["sealedVersion"]!.GetValue<string>().Should().Be("1.4.0");
    }

    [Fact]
    public async Task Licensed_under_a_wildcard_for_an_unknown_name_is_404__not_special_cased()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);
        host.Registry.Outcomes["NoSuchPackage"] = "granted";

        var response = await host.GetAsync($"/v1/{Publication.Identity}/{Publication.Source}/NoSuchPackage/1.0.0");

        response.StatusCode.Should().Be(HttpStatusCode.NotFound);
        (await Host.JsonOf(response))["sealedAtOtherVersion"]!.GetValue<bool>().Should().BeFalse();
    }

    [Fact]
    public async Task A_publication_without_its_seal_is_not_complete__404()
    {
        using var publication = new Publication();
        publication.Unseal();
        await using var host = await Host.StartAsync(publication.Root);
        host.Registry.Outcomes["Essentials"] = "granted";

        (await host.GetAsync(Bundle)).StatusCode.Should().Be(HttpStatusCode.NotFound);
    }

    [Fact]
    public async Task A_torn_publication_is_not_complete__404()
    {
        using var publication = new Publication();
        File.Delete(Path.Combine(publication.SourceDirectory, "Pro.zip"));
        await using var host = await Host.StartAsync(publication.Root);
        host.Registry.Outcomes["Essentials"] = "granted";

        (await host.GetAsync(Bundle)).StatusCode.Should().Be(HttpStatusCode.NotFound);
    }

    [Fact]
    public async Task A_bundle_gone_at_the_open_is_503_with_Retry_After()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);
        host.Registry.Outcomes["Essentials"] = "granted";
        host.Shelf.BeforeOpen = File.Delete;

        var response = await host.GetAsync(Bundle);

        response.StatusCode.Should().Be(HttpStatusCode.ServiceUnavailable);
        response.Headers.RetryAfter.Should().NotBeNull();
    }

    [Fact]
    public async Task A_source_removed_under_the_read_is_404__not_503_forever()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);
        host.Registry.Outcomes["Essentials"] = "granted";
        host.Shelf.BeforeOpen = _ => Directory.Delete(publication.SourceDirectory, recursive: true);

        (await host.GetAsync(Bundle)).StatusCode.Should().Be(HttpStatusCode.NotFound);
    }

    [Fact]
    public async Task A_share_that_cannot_be_read_is_503_with_Retry_After__never_a_500()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);
        host.Registry.Outcomes["Essentials"] = "granted";
        host.Shelf.BeforeOpen = _ => throw new IOException("share fault (test)");

        var response = await host.GetAsync(Bundle);

        response.StatusCode.Should().Be(HttpStatusCode.ServiceUnavailable);
        response.Headers.RetryAfter.Should().NotBeNull();
    }

    [Fact]
    public async Task An_unreachable_registry_is_503_with_Retry_After()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);
        host.Registry.Unreachable = true;

        var response = await host.GetAsync(Bundle);

        response.StatusCode.Should().Be(HttpStatusCode.ServiceUnavailable);
        response.Headers.RetryAfter.Should().NotBeNull();
    }

    [Fact]
    public async Task A_registry_answering_503_is_503_with_Retry_After()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);
        host.Registry.Status = HttpStatusCode.ServiceUnavailable;

        var bundle = await host.GetAsync(Bundle);
        var index = await host.GetAsync(Index);

        bundle.StatusCode.Should().Be(HttpStatusCode.ServiceUnavailable);
        bundle.Headers.RetryAfter.Should().NotBeNull();
        index.StatusCode.Should().Be(HttpStatusCode.ServiceUnavailable);
    }

    // ───────────── 200, ETag, 304 ─────────────

    [Fact]
    public async Task A_granted_sealed_bundle_is_served_with_a_strong_ETag_and_304_on_If_None_Match()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);
        host.Registry.Outcomes["Essentials"] = "granted";

        var first = await host.GetAsync(Bundle);

        first.StatusCode.Should().Be(HttpStatusCode.OK);
        (await first.Content.ReadAsStringAsync(TestContext.Current.CancellationToken)).Should().Be("bytes of Essentials");
        var etag = first.Headers.ETag;
        etag.Should().NotBeNull();
        etag!.IsWeak.Should().BeFalse();

        var second = await host.GetAsync(Bundle, ifNoneMatch: etag.Tag);
        second.StatusCode.Should().Be(HttpStatusCode.NotModified);

        // A reseal is a new generation, so the same bytes under a new seal are a new ETag.
        File.SetLastWriteTimeUtc(Path.Combine(publication.SourceDirectory, "_complete"), DateTime.UtcNow.AddMinutes(5));
        var third = await host.GetAsync(Bundle, ifNoneMatch: etag.Tag);
        third.StatusCode.Should().Be(HttpStatusCode.OK);
        third.Headers.ETag!.Tag.Should().NotBe(etag.Tag);
    }

    [Fact]
    public async Task The_module_route_serves_the_sealed_module_of_a_granted_package()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);
        host.Registry.Outcomes["Essentials"] = "granted";
        host.Registry.Outcomes["Pro"] = "granted";

        var module = await host.GetAsync(Bundle + "/module");
        var none = await host.GetAsync($"/v1/{Publication.Identity}/{Publication.Source}/Pro/2.0.1/module");

        module.StatusCode.Should().Be(HttpStatusCode.OK);
        (await module.Content.ReadAsStringAsync(TestContext.Current.CancellationToken)).Should().Be("module bytes");
        none.StatusCode.Should().Be(HttpStatusCode.NotFound);
    }

    // ───────────── healthz ─────────────

    [Fact]
    public async Task Healthz_is_200_when_the_share_is_readable_and_needs_no_key()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);

        (await host.GetAsync("/healthz", key: null)).StatusCode.Should().Be(HttpStatusCode.OK);
    }

    [Fact]
    public async Task Healthz_is_503_when_the_share_is_absent_or_unconfigured()
    {
        await using var absent = await Host.StartAsync(Path.Combine(Path.GetTempPath(), "pkghost-absent-" + Guid.NewGuid().ToString("N")));
        await using var unconfigured = await Host.StartAsync(null);

        (await absent.GetAsync("/healthz", key: null)).StatusCode.Should().Be(HttpStatusCode.ServiceUnavailable);
        (await unconfigured.GetAsync("/healthz", key: null)).StatusCode.Should().Be(HttpStatusCode.ServiceUnavailable);
    }

    [Fact]
    public async Task Only_the_declared_routes_exist()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);

        (await host.GetAsync("/", key: null)).StatusCode.Should().Be(HttpStatusCode.NotFound);
        (await host.GetAsync("/api/plugins", key: null)).StatusCode.Should().Be(HttpStatusCode.NotFound);
    }

    // ───────────── the index ─────────────

    [Fact]
    public async Task The_index_lists_only_granted_bundles_and_narrows_the_per_package_listing_to_them()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);
        host.Registry.Outcomes["Essentials"] = "granted";
        host.Registry.Outcomes["Pro"] = "plan-required";

        var response = await host.GetAsync(Index);

        response.StatusCode.Should().Be(HttpStatusCode.OK);
        var body = await Host.JsonOf(response);
        var bundles = body["bundles"]!.AsArray();
        bundles.Select(b => b!["package"]!.GetValue<string>()).Should().Equal("Essentials");
        bundles[0]!["version"]!.GetValue<string>().Should().Be("1.4.0");
        bundles[0]!["module"]!["file"]!.GetValue<string>().Should().Be("essentials.module.nupkg");
        body["modulesIndexed"]!.GetValue<bool>().Should().BeTrue();
        body["generation"]!.GetValue<string>().Length.Should().BeGreaterThan(0);

        var sidecars = body["sidecars"]!.AsArray().ToDictionary(
            s => s!["name"]!.GetValue<string>(),
            s => Encoding.UTF8.GetString(Convert.FromBase64String(s!["contentBase64"]!.GetValue<string>())));
        sidecars.Keys.Should().Contain("source-commit.txt");
        sidecars.Keys.Should().NotContain("_complete");
        var listing = JsonNode.Parse(sidecars["sealed-packages.json"])!;
        listing["packages"]!.AsArray().Select(p => p!["package"]!.GetValue<string>()).Should().Equal("Essentials");
        listing["schema"]!.GetValue<int>().Should().Be(1);
        sidecars["sealed-packages.json"].Should().NotContain("Pro");
    }

    [Fact]
    public async Task An_index_with_nothing_granted_reads_exactly_like_a_source_with_nothing_sealed()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);

        var nothingGranted = await host.GetAsync(Index);
        var nothingSealed = await host.GetAsync($"/v1/{Publication.Identity}/education/index.json");

        nothingGranted.StatusCode.Should().Be(HttpStatusCode.OK);
        nothingSealed.StatusCode.Should().Be(HttpStatusCode.OK);
        var granted = (await Host.JsonOf(nothingGranted)).ToJsonString();
        var sealedNone = (await Host.JsonOf(nothingSealed)).ToJsonString().Replace("education", "plugins");
        granted.Should().Be(sealedNone);
    }

    [Fact]
    public async Task An_index_over_nothing_sealed_still_verifies_the_key()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);

        var response = await host.GetAsync($"/v1/{Publication.Identity}/education/index.json", key: "mwi_unknown");

        response.StatusCode.Should().Be(HttpStatusCode.Unauthorized);
    }

    [Fact]
    public async Task The_index_asks_the_registry_in_chunks_of_at_most_256()
    {
        var many = Enumerable.Range(0, 300).Select(i => ($"P{i:D3}", "1.0.0")).ToArray();
        using var publication = new Publication(many);
        await using var host = await Host.StartAsync(publication.Root);
        foreach (var (package, _) in many)
            host.Registry.Outcomes[package] = "granted";

        var response = await host.GetAsync(Index);

        response.StatusCode.Should().Be(HttpStatusCode.OK);
        host.Registry.Calls.Select(c => c.Packages.Count).Should().Equal(256, 44);
        (await Host.JsonOf(response))["bundles"]!.AsArray().Count.Should().Be(300);
    }

    // ───────────── the cache ─────────────

    [Fact]
    public async Task A_granted_decision_is_cached_for_at_most_60_seconds()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);
        host.Registry.Outcomes["Essentials"] = "granted";

        await host.GetAsync(Bundle);
        await host.GetAsync(Bundle);
        host.Registry.Calls.Should().HaveCount(1);

        host.Clock.Now += TimeSpan.FromSeconds(61);
        await host.GetAsync(Bundle);
        host.Registry.Calls.Should().HaveCount(2);
    }

    [Fact]
    public async Task A_negative_is_never_cached__a_new_grant_takes_effect_at_once()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);
        host.Registry.Outcomes["Essentials"] = "denied";

        (await host.GetAsync(Bundle)).StatusCode.Should().Be(HttpStatusCode.Forbidden);
        host.Registry.Outcomes["Essentials"] = "plan-required";
        (await host.GetAsync(Bundle)).StatusCode.Should().Be(HttpStatusCode.PaymentRequired);
        host.Registry.Outcomes["Essentials"] = "granted";
        (await host.GetAsync(Bundle)).StatusCode.Should().Be(HttpStatusCode.OK);

        host.Registry.Calls.Should().HaveCount(3);
        host.Cache.Count.Should().Be(1);
    }

    [Fact]
    public async Task A_registry_error_is_never_cached()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);
        host.Registry.Outcomes["Essentials"] = "granted";
        host.Registry.Status = HttpStatusCode.ServiceUnavailable;

        (await host.GetAsync(Bundle)).StatusCode.Should().Be(HttpStatusCode.ServiceUnavailable);
        host.Registry.Status = null;
        (await host.GetAsync(Bundle)).StatusCode.Should().Be(HttpStatusCode.OK);
        host.Registry.Calls.Should().HaveCount(2);
    }

    [Fact]
    public async Task The_cache_never_stores_the_key__only_its_hash()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);
        host.Registry.Outcomes["Essentials"] = "granted";

        await host.GetAsync(Bundle);

        var stored = host.Cache.Keys.ToList();
        stored.Should().HaveCount(1);
        stored[0].KeyHash.Should().Be(GrantCache.KeyHash(FakeRegistry.GoodKey));
        stored[0].KeyHash.Should().NotContain(FakeRegistry.GoodKey);
        stored[0].KeyHash.Should().NotContain("mwi_");
        stored.Any(s => s.Source.Contains("mwi_") || s.Package.Contains("mwi_")).Should().BeFalse();
    }

    [Fact]
    public async Task A_full_cache_never_flushes_another_callers_grants()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);
        host.Registry.Outcomes["Essentials"] = "granted";
        host.Registry.Outcomes["Pro"] = "granted";
        host.Cache.Capacity = 1;

        await host.GetAsync(Bundle);
        await host.GetAsync($"/v1/{Publication.Identity}/{Publication.Source}/Pro/2.0.1");
        await host.GetAsync(Bundle);

        // Essentials stayed cached (two Essentials requests, one registry call); Pro was not stored.
        host.Registry.Calls.Count(c => c.Packages.Contains("plugins/Essentials")).Should().Be(1);
        host.Cache.Count.Should().Be(1);
    }

    [Fact]
    public async Task A_grant_cached_for_one_key_does_not_serve_another()
    {
        using var publication = new Publication();
        await using var host = await Host.StartAsync(publication.Root);
        host.Registry.Outcomes["Essentials"] = "granted";

        (await host.GetAsync(Bundle)).StatusCode.Should().Be(HttpStatusCode.OK);
        (await host.GetAsync(Bundle, key: "mwi_someone-else")).StatusCode.Should().Be(HttpStatusCode.Unauthorized);
    }
}
