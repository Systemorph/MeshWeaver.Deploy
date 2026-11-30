using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Nodes;
using MeshWeaver.PluginCatalog;
using Microsoft.Extensions.Options;

namespace MeshWeaver.PackageHost;

/// <summary>
/// The read side over the mounted published root. Every question of "is this publication complete,
/// which generation is it, which directory are its bytes in" is answered by the PLATFORM's reader
/// (<see cref="PublishedBundleCatalogue.SealedPublicationOf"/>, <see cref="SealedLaneBundles"/>,
/// <see cref="PublishedBundleCatalogue.SealedModulesOf"/>) — never by a rule restated here.
/// What this adds is only what serving needs: the package's sealed VERSION (one field of
/// <c>sealed-packages.json</c>), content hashes for the ETag, and the granted-subset sidecars.
/// </summary>
public sealed class PublicationShelf(IOptions<PackageHostOptions> options, ILogger<PublicationShelf> logger)
{
    /// <summary>The version token of a package whose publication recorded no version
    /// (sealed before <c>sealed-packages.json</c> carried one).</summary>
    public const string Unversioned = "unversioned";

    /// <summary>The per-package listing (core <c>SealedPublicationIndex.PackagesListingFileName</c>).</summary>
    public const string PackagesListingFileName = "sealed-packages.json";

    /// <summary>
    /// The sidecars passed through to the consumer byte for byte, when the publication carries them.
    /// None of them is part of the seeder's completeness rule; they are what the consumer's sealed
    /// index (<c>SealedPublicationIndex</c>) and satellite gates read beside the seal. The seal
    /// (<c>_complete</c>) and the module index (<c>modules/_index</c>) are NOT here: the consumer
    /// writes both itself, listing exactly the bundles it received (deploy/packages/README.md →
    /// "The consumer writes the seal").
    /// </summary>
    public static readonly IReadOnlyList<string> PassThroughSidecars =
        ["source-commit.txt", "repository.txt", "architecture.txt", "platform-surface.json", "platform-set.json"];

    private readonly ConcurrentDictionary<(string Path, long Length, DateTime Written), string> hashes = new();

    /// <summary>The configured published root.</summary>
    public string Root => options.Value.PublishedRoot;

    /// <summary>Whether the published root is configured, present and enumerable.</summary>
    public (bool Healthy, string Reason) Health()
    {
        var root = Root;
        if (string.IsNullOrWhiteSpace(root))
            return (false, "no published root is configured (PackageHost__PublishedRoot)");
        try
        {
            using var entries = Directory.EnumerateFileSystemEntries(root).GetEnumerator();
            entries.MoveNext();
            return (true, "the published root is mounted and readable");
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            return (false, $"the published root '{root}' cannot be read ({ex.GetType().Name})");
        }
    }

    /// <summary>
    /// <c>&lt;root&gt;/&lt;identity&gt;/&lt;source&gt;</c>, the source directory matched
    /// case-insensitively (the publication prefix is lowercase, a registry source name need not be —
    /// the same comparison <see cref="SealedLaneBundles"/> makes), or null when there is none.
    /// </summary>
    public string? SourceDirectory(string identity, string source)
    {
        var identityDirectory = Path.Combine(Root, identity);
        try
        {
            return Directory.EnumerateDirectories(identityDirectory)
                .Where(d => string.Equals(Path.GetFileName(d), source, StringComparison.OrdinalIgnoreCase))
                .OrderBy(d => d, StringComparer.Ordinal)
                .FirstOrDefault();
        }
        catch (DirectoryNotFoundException)
        {
            return null;
        }
    }

    /// <summary>The complete publication of one source, through the platform's reader — or null
    /// when there is no source directory or no COMPLETE publication in it.</summary>
    public SealedPublicationReading? Complete(string identity, string source)
    {
        var directory = SourceDirectory(identity, source);
        if (directory is null)
            return null;
        var reading = PublishedBundleCatalogue.SealedPublicationOf(directory, logger);
        return reading.Bundles is null ? null : reading;
    }

    /// <summary>The package's sealed version per <c>sealed-packages.json</c>, or
    /// <see cref="Unversioned"/> when the publication records none for it.</summary>
    public static string VersionOf(string publicationDirectory, string bundleFileName)
    {
        JsonNode? listing;
        try
        {
            listing = JsonNode.Parse(File.ReadAllText(Path.Combine(publicationDirectory, PackagesListingFileName)));
        }
        catch (Exception ex) when (ex is FileNotFoundException or DirectoryNotFoundException or JsonException)
        {
            return Unversioned;
        }
        if (listing?["packages"] is not JsonArray entries)
            return Unversioned;
        foreach (var entry in entries.OfType<JsonObject>())
        {
            var package = entry["package"]?.GetValue<string>();
            var bundle = entry["bundle"]?.GetValue<string>() ?? (package is null ? null : package + ".zip");
            if (string.Equals(bundle, bundleFileName, StringComparison.Ordinal)
                && entry["version"] is JsonValue v && v.TryGetValue<string>(out var version)
                && !string.IsNullOrWhiteSpace(version))
                return version;
        }
        return Unversioned;
    }

    /// <summary>The package id a sealed bundle file name carries (<c>Essentials.zip</c> → <c>Essentials</c>).</summary>
    public static string PackageOf(string bundleFileName) =>
        bundleFileName.EndsWith(".zip", StringComparison.OrdinalIgnoreCase) ? bundleFileName[..^4] : bundleFileName;

    /// <summary>Opens a file the seal listed for reading, without blocking the publisher (it may
    /// delete or replace it under the read). Throws <see cref="FileNotFoundException"/> /
    /// <see cref="DirectoryNotFoundException"/> when it is gone at the open.</summary>
    public static FileStream OpenShared(string path) =>
        new(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 81920, FileOptions.SequentialScan);

    /// <summary>Test seam: runs before a listed file is hashed and opened, so a test can remove it
    /// exactly inside the window a publisher's replace would (the gone-at-the-open 503).</summary>
    internal Action<string>? BeforeOpen { get; set; }

    /// <summary>The hex SHA-256 of one file (cached per path, length and write time).</summary>
    public string HashOf(string path)
    {
        BeforeOpen?.Invoke(path);
        var info = new FileInfo(path);
        if (!info.Exists)
            throw new FileNotFoundException("listed file is gone", path);
        var slot = (path, info.Length, info.LastWriteTimeUtc);
        if (hashes.TryGetValue(slot, out var known))
            return known;
        using var stream = OpenShared(path);
        var hash = Convert.ToHexStringLower(SHA256.HashData(stream));
        if (hashes.Count > 10_000)
            hashes.Clear();
        hashes[slot] = hash;
        return hash;
    }

    /// <summary>
    /// <c>sealed-packages.json</c> narrowed to the GRANTED bundles: every other top-level member is
    /// kept as published, the <c>packages</c> array keeps only the entries for
    /// <paramref name="grantedBundles"/>. Null when the publication carries no such listing.
    /// </summary>
    public static byte[]? GrantedPackagesListing(string publicationDirectory, IReadOnlySet<string> grantedBundles)
    {
        string text;
        try
        {
            text = File.ReadAllText(Path.Combine(publicationDirectory, PackagesListingFileName));
        }
        catch (Exception ex) when (ex is FileNotFoundException or DirectoryNotFoundException)
        {
            return null;
        }
        var root = JsonNode.Parse(text) as JsonObject
                   ?? throw new InvalidDataException($"{PackagesListingFileName} is not a JSON object");
        if (root["packages"] is JsonArray entries)
        {
            var kept = new JsonArray();
            foreach (var entry in entries.OfType<JsonObject>())
            {
                var package = entry["package"]?.GetValue<string>();
                var bundle = entry["bundle"]?.GetValue<string>() ?? (package is null ? null : package + ".zip");
                if (bundle is not null && grantedBundles.Contains(bundle))
                    kept.Add(entry.DeepClone());
            }
            root["packages"] = kept;
        }
        return JsonSerializer.SerializeToUtf8Bytes(root, new JsonSerializerOptions { WriteIndented = true });
    }
}
