using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Text.RegularExpressions;
using Xunit;

namespace MeshWeaver.Deploy.ChartGuards;

/// <summary>
/// 🚨 The headscale chart's DEFAULT network policy lets a member reach another member's machines on
/// TCP 443 and on nothing else — never on 8443, 8444 or 8446.
///
/// <para><b>Why this guard exists.</b> TCP 443 is the one way into a Mac's published portal: the
/// <c>memex-local publish</c> section of <c>deploy/homebrew/README.md</c> says the network policy must let
/// members reach ONLY 443, never 8443, 8444 or 8446. The chart's default rule was
/// <c>autogroup:member → autogroup:member:*</c> — every port — and <c>templates/configmap.yaml</c> renders
/// <c>policy</c> verbatim into <c>policy.hujson</c>, so an installation that kept the default served
/// exactly that. Nothing read the policy's CONTENT: the image lane's smoke proves headscale accepts a
/// policy, not what it allows.</para>
///
/// <para><b>What it reads.</b> The <c>policy: |</c> block of <c>deploy/headscale/helm/values.yaml</c>,
/// parsed as HuJSON (comments, trailing commas). Every <c>accept</c> rule whose source and destination
/// may name a member — anything but a <c>tag:</c> or <c>autogroup:internet</c>, so <c>*</c>, a group, a
/// user and an address range count — is evaluated with its ports expanded (<c>*</c>, ranges, lists) and
/// its <c>proto</c> read. Together they must open exactly TCP 443.</para>
///
/// <para><b>Negative control, in the guard itself.</b>
/// <see cref="TheEveryPortDefault_IsRefusedByTheSameCheck"/> runs the SAME evaluation on the rule this
/// default replaced and asserts it is refused on 8443, 8444 and 8446, so the check cannot pass over a
/// policy it failed to read. <see cref="TheSmokePolicy_CarriesTheSameMemberRule"/> keeps the image's
/// smoke policy on the same rule, so the build's configtest proves headscale accepts it.</para>
/// </summary>
public class HeadscaleDefaultPolicyGuard
{
    private const string ValuesFile = "deploy/headscale/helm/values.yaml";
    private const string ConfigMapTemplate = "deploy/headscale/helm/templates/configmap.yaml";
    private const string SmokePolicyFile = "deploy/headscale/test/policy.hujson";

    /// <summary>A published Mac's other ports: never a member's to reach.</summary>
    private static readonly int[] NeverReachable = [8443, 8444, 8446];

    /// <summary>The rule this default replaced: every member reaches every port of every member.</summary>
    private const string EveryPortDefault = """
        {
          "acls": [
            { "action": "accept", "src": ["autogroup:member"], "dst": ["autogroup:member:*"] }
          ]
        }
        """;

    [Fact]
    public void TheConfigMap_ServesTheValuesPolicyVerbatim()
    {
        var template = File.ReadAllText(ChartRoots.ChartFile(ConfigMapTemplate));
        var verbatim = new Regex(
            @"^[ \t]*policy\.hujson:[ \t]*\|[ \t]*\r?\n[ \t]*\{\{-?[ \t]*\.Values\.policy[ \t]*\|[ \t]*nindent[ \t]+\d+[ \t]*-?\}\}",
            RegexOptions.Multiline);
        Assert.True(verbatim.IsMatch(template),
            $"{ConfigMapTemplate} no longer renders `.Values.policy` verbatim as policy.hujson — this guard reads "
            + $"the policy from {ValuesFile}, so it must be pointed at whatever the template serves now");
    }

    [Fact]
    public void TheDefaultPolicy_OpensOnlyTcp443BetweenMembers()
    {
        var violations = Violations(DefaultPolicy());
        Assert.True(violations.Count == 0,
            $"the default `policy` in {ValuesFile} opens more than TCP 443 between members:\n"
            + string.Join("\n", violations));
    }

    [Fact]
    public void TheSmokePolicy_CarriesTheSameMemberRule()
    {
        var violations = Violations(File.ReadAllText(ChartRoots.ChartFile(SmokePolicyFile)));
        Assert.True(violations.Count == 0,
            $"{SmokePolicyFile} is the image's configtest copy of the chart's default; its member rule must be "
            + "the default's, or the build proves headscale accepts a policy the chart does not ship:\n"
            + string.Join("\n", violations));
    }

    [Fact]
    public void TheEveryPortDefault_IsRefusedByTheSameCheck()
    {
        var violations = Violations(EveryPortDefault);
        foreach (var port in NeverReachable)
            Assert.Contains(violations, v => v.Contains($"port {port} ", StringComparison.Ordinal));
    }

    [Theory]
    [InlineData("*", 8443, true)]
    [InlineData("8000-9000", 8446, true)]
    [InlineData("22,443", 8444, false)]
    [InlineData("22, 443", 443, true)]
    [InlineData("443", 443, true)]
    [InlineData("443", 8443, false)]
    public void ThePortReader_ExpandsWildcardsRangesAndLists(string ports, int port, bool opened)
    {
        Assert.Equal(opened, PortRanges(ports).Any(r => r.Lo <= port && port <= r.Hi));
    }

    [Fact]
    public void AProtoThatIsNotAString_IsNamedAsWritten()
    {
        const string policy = """
            {
              "acls": [
                { "action": "accept", "proto": ["tcp", "udp"], "src": ["autogroup:member"], "dst": ["autogroup:member:443"] }
              ]
            }
            """;
        var violations = Violations(policy);
        Assert.Contains(violations, v => v.Contains("over `[", StringComparison.Ordinal) && v.Contains("TCP only", StringComparison.Ordinal));
        Assert.DoesNotContain(violations, v => v.Contains("no `proto`", StringComparison.Ordinal));
    }

    /// <summary>
    /// What the policy opens between members beyond TCP 443 — one line per finding; empty when it opens
    /// exactly TCP 443.
    /// </summary>
    internal static List<string> Violations(string hujson)
    {
        using var document = JsonDocument.Parse(hujson, new JsonDocumentOptions
        {
            CommentHandling = JsonCommentHandling.Skip,
            AllowTrailingCommas = true,
        });
        var root = document.RootElement;
        var violations = new List<string>();
        if (root.ValueKind != JsonValueKind.Object)
        {
            violations.Add("the policy is not a JSON object");
            return violations;
        }
        if (root.TryGetProperty("grants", out _))
            violations.Add("the policy has a `grants` block; this guard reads `acls` only and cannot tell what a "
                + "grant opens, so access between members is declared as `acls`");
        if (!root.TryGetProperty("acls", out var acls) || acls.ValueKind != JsonValueKind.Array)
        {
            violations.Add("the policy has no `acls` array, so no member reaches TCP 443 of another");
            return violations;
        }

        var opened = new List<(int Lo, int Hi, string Rule)>();
        foreach (var rule in acls.EnumerateArray())
        {
            var text = rule.GetRawText();
            if (rule.ValueKind != JsonValueKind.Object)
            {
                violations.Add($"acl entry {text} is not an object");
                continue;
            }
            if (!string.Equals(Text(rule, "action"), "accept", StringComparison.Ordinal)
                || !Strings(rule, "src").Any(MayNameAMember))
                continue;
            // A `proto` that is not a JSON string (a list, a number) is named as written, never read as an
            // absent `proto`; only the single string `tcp` passes.
            var proto = rule.TryGetProperty("proto", out var protoValue)
                ? (protoValue.ValueKind == JsonValueKind.String ? protoValue.GetString() : protoValue.GetRawText())
                : null;
            foreach (var destination in Strings(rule, "dst"))
            {
                var colon = destination.LastIndexOf(':');
                if (colon <= 0 || colon == destination.Length - 1)
                {
                    violations.Add($"{text}: destination '{destination}' names no port");
                    continue;
                }
                if (!MayNameAMember(destination[..colon]))
                    continue;
                if (!string.Equals(proto, "tcp", StringComparison.OrdinalIgnoreCase))
                    violations.Add($"{text} opens '{destination}' between members over "
                        + (proto is null ? "every protocol (no `proto`)" : $"`{proto}`") + " — TCP only");
                foreach (var (lo, hi) in PortRanges(destination[(colon + 1)..]))
                    opened.Add((lo, hi, text));
            }
        }

        foreach (var port in NeverReachable)
            foreach (var hit in opened.Where(r => r.Lo <= port && port <= r.Hi))
                violations.Add($"{hit.Rule} lets a member reach port {port} of another member — never a member's to reach");
        foreach (var wider in opened.Where(r => r.Lo != 443 || r.Hi != 443))
            violations.Add($"{wider.Rule} opens "
                + (wider.Lo == wider.Hi ? $"port {wider.Lo}" : $"ports {wider.Lo}-{wider.Hi}")
                + " between members; the chart's default opens TCP 443 only, an estate adds what its fleet needs in its overlay");
        if (!opened.Any(r => r.Lo == 443 && r.Hi == 443))
            violations.Add("no accept rule lets a member reach TCP 443 of another member, the one way into a published Mac");
        return violations;
    }

    /// <summary>The port ranges a destination's port part opens: <c>*</c>, <c>n</c>, <c>a-b</c>, comma-separated.</summary>
    internal static IEnumerable<(int Lo, int Hi)> PortRanges(string ports)
    {
        foreach (var part in ports.Split(',', StringSplitOptions.TrimEntries))
        {
            if (part == "*")
            {
                yield return (0, 65535);
                continue;
            }
            var bounds = part.Split('-');
            if (bounds.Length is 1 or 2
                && Port(bounds[0]) is int lo
                && Port(bounds[^1]) is int hi
                && lo <= hi)
            {
                yield return (lo, hi);
                continue;
            }
            throw new FormatException(
                $"port '{part}' in '{ports}' is not *, a port or a range; the guard cannot tell what it opens");
        }
    }

    /// <summary>The <c>policy: |</c> block of the chart's values file, de-indented — what the ConfigMap serves.</summary>
    private static string DefaultPolicy()
    {
        var lines = File.ReadAllLines(ChartRoots.ChartFile(ValuesFile));
        var header = new Regex(@"^policy:[ \t]*\|[-+]?[ \t]*$");
        var start = Array.FindIndex(lines, l => header.IsMatch(l));
        Assert.True(start >= 0,
            $"{ValuesFile} has no top-level `policy: |` block — the guard's subject moved; point it at where the default lives now");
        var block = lines.Skip(start + 1)
            .TakeWhile(l => l.Length == 0 || char.IsWhiteSpace(l[0]))
            .ToList();
        var indent = block.Where(l => l.Trim().Length > 0)
            .Select(l => l.Length - l.TrimStart().Length)
            .DefaultIfEmpty(0)
            .Min();
        var policy = string.Join("\n", block.Select(l => l.Length > indent ? l[indent..] : string.Empty));
        Assert.False(string.IsNullOrWhiteSpace(policy), $"the `policy` block in {ValuesFile} is empty");
        return policy;
    }

    private static bool MayNameAMember(string alias) =>
        !alias.StartsWith("tag:", StringComparison.Ordinal)
        && !string.Equals(alias, "autogroup:internet", StringComparison.Ordinal);

    private static string? Text(JsonElement rule, string name) =>
        rule.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;

    private static IEnumerable<string> Strings(JsonElement rule, string name) =>
        rule.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.Array
            ? value.EnumerateArray().Where(e => e.ValueKind == JsonValueKind.String).Select(e => e.GetString()!)
            : Enumerable.Empty<string>();

    private static int? Port(string text) =>
        int.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out var port) && port <= 65535 ? port : null;
}
