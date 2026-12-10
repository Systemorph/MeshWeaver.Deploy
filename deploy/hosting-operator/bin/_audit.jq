# _audit.jq — the detection behind hosting-audit. Pure: manifest objects + live objects in, one
# LiveOnlyConfigReport out. Sourced by hosting-audit, never run on its own.
#
# Inputs (jq -n … -f _audit.jq):
#   $manifest[0]  the helm manifest + hooks as an ARRAY of Kubernetes objects (the truth)
#   $live[0]      every live object in the namespace, every kind, as ONE array
#   $namespace $release $deployment $container $revision $chart $auditedAt $skipped
#   $owned[0]     objects COMMITTED ELSEWHERE that this namespace holds on purpose — each the object a
#                 declared committed manifest names, carrying `.source` (the file). Empty when the
#                 caller declares none (HOSTING_AUDIT_OWNED_MANIFESTS in hosting-audit).
#   $persistence  the release's user-supplied `persistence` values — the Deployment record's
#                 volumes[] as HelmValues rendered them (claimName + size per volume). The one
#                 RECORD-vs-live comparison here: a claim's live capacity below what the record
#                 declares is drift the manifest cannot show, because on this fleet the portal's
#                 claims are not helm-managed and a bigger `size` changes nothing until
#                 hosting-pv-resize applies it.
#
# 🚨 NAMES, NEVER VALUES. A ConfigMap value is compared here and never emitted; an env entry's
# `value` decides whether it is a plain value and is never emitted. The report is written to a node
# and shown on a page — a value leaking through it would be the secret-in-the-pod-spec finding all
# over again, one level up.

def oname: "\(.kind)/\(.metadata.name)";
def owned: ((.metadata.ownerReferences // []) | length) > 0;
def csi_synced: (((.metadata.labels // {})["secrets-store.csi.k8s.io/managed"]) // "") == "true";

# What is NOT configuration anyone put on the cluster, and so is not a finding:
#   owned objects (ReplicaSets, CronJob-spawned Jobs, CSI-synced Secrets) exist because of their
#   owner; helm's own release records and ServiceAccount tokens are the machinery; kube-root-ca.crt
#   and the `default` ServiceAccount are created by Kubernetes in every namespace.
def excluded:
    owned
    or (.kind == "Secret" and ((.type // "") | (. == "helm.sh/release.v1" or . == "kubernetes.io/service-account-token")))
    or csi_synced
    or (.kind == "ConfigMap" and .metadata.name == "kube-root-ca.crt")
    or (.kind == "ServiceAccount" and .metadata.name == "default");

# GENERATED objects: made by a controller or by a governed action's own run, never configuration
# anyone put there (Systemorph/Memex#148 — 15 of memex-cloud's 66 findings were these):
#   * a `memex-migration-roll-<version>` Job that COMPLETED — the Roll action's migration run, one
#     per rolled version, kept as history. A running or failed one stays a finding: a migration that
#     did not complete is exactly what an operator has to see;
#   * a cert-manager TLS Secret (type kubernetes.io/tls, annotated cert-manager.io/certificate-name)
#     that a live Ingress in the namespace names in spec.tls[].secretName. One NO Ingress names stays
#     a finding: cert-manager leaves the Secret behind when its Certificate goes, and an orphaned
#     certificate is the very thing to clean up;
#   * the azurefile CSI driver's storage-account Secret: named `azure-storage-account-<account>-secret`
#     AND carrying the driver's own keys (`azurestorageaccountname`, `azurestorageaccountkey` — key NAMES
#     only; no value is read). A Secret that only borrows the name stays a finding. What this cannot
#     tell is whether a live volume still uses the account: the reference sits on cluster-scoped
#     PersistentVolumes, which this namespace audit does not list.
def generated($ingressTls):
    (.kind == "Job" and (.metadata.name | startswith("memex-migration-roll-"))
       and ([.status.conditions[]? | select(.type == "Complete" and .status == "True")] | length > 0))
    or (.kind == "Secret" and (.type // "") == "kubernetes.io/tls"
       and (((.metadata.annotations // {})["cert-manager.io/certificate-name"] // "") != "")
       and (.metadata.name as $n | ($ingressTls | index($n)) != null))
    or (.kind == "Secret" and (.metadata.name | test("^azure-storage-account-[a-z0-9]+-secret$"))
       and ((.data // {}) | has("azurestorageaccountname") and has("azurestorageaccountkey")));

# The helm release another chart installed into this namespace (a ChartRelease record's own release,
# e.g. a speech service beside the portal), or "" when the object names none or names THIS release.
# Its objects are that release's to audit, not configuration living only on the cluster. An object
# annotated with THIS release that the manifest does not render stays a finding: helm says it is
# ours and the chart no longer renders it.
def sibling_release: ((.metadata.annotations // {})["meta.helm.sh/release-name"] // "") as $r
    | if $r == "" or $r == $release then "" else $r end;

# A configuration NAME that looks like it carries a credential, judged on its LEAF — the last
# `__`-separated segment that is not an array index — because the leaf is what the value IS; the
# sections above it only say where it lives. Name-based on purpose: the VALUE is what must not be
# read, so the name is the only honest signal (an EMPTY value is skipped by the caller — it carries
# nothing). Measured false positives this rules out (Systemorph/Memex#148, every instance):
#   * counts and limits — `…ContextWindowTokens__0__Tokens`, `…__Model`, `MaxOutputTokens`;
#   * identifiers and references — `Apple__KeyId`, `SecretWriterClientId`, `SecretNamespace`,
#     `TokenFile`, `SecretConfigKey` (the NAME of another config key), `SecretExecutor`;
#   * flags — `RequireInstanceKey` (a verb-led leaf ending in a bare `key`; a verb-led leaf ending in a
#     credential word — `UseApiKey`, `RequiredSecret`, `IsToken` — still matches);
#   * the operator's own plumbing under `Hosting__Operator__`, whose entries name vault objects, files
#     and service accounts (`Environment__AZ_POSTGRES_PASSWORD_SECRET` holds a vault object NAME).
# What still matches (the negative control in run-tests.sh): a leaf ENDING in password, secret,
# token, key, apikey, credential(s) or connectionstring, and every key under `ConnectionStrings__`;
# under `Hosting__Operator__` only the strong endings (password, apikey, clientsecret, privatekey,
# accesskey, connectionstring) still match.
def leaf_of: (split("__") | map(select(test("^[0-9]+$") | not))) as $segs
    | if ($segs | length) == 0 then "" else $segs[-1] end;
def secretish:
    . as $name
    | ($name | leaf_of | ascii_downcase | gsub("[_.-]"; "")) as $leaf
    | if ($name | test("(^|__)ConnectionStrings__"; "i")) then true
      elif ($name | test("^Hosting__Operator__"; "i")) then
        ($leaf | test("(password|apikey|clientsecret|privatekey|accesskey|connectionstring)$"))
      elif ($leaf | test("^(require|enable|disable|use|allow|is|has|skip)"))
           and ($leaf | test("(password|passwd|secret|token|apikey|credentials?|connectionstring)$") | not) then false
      elif ($leaf | test("(configkey|keyname|secretname|tokenname)$")) then false
      else ($leaf | test("(password|passwd|secret|token|key|credentials?|connectionstring)$"))
      end;

# A JDBC URL that CANNOT carry a credential: `jdbc:<driver>://<host>[:<port>][/<database>]` and nothing
# else — no user-info (`@`), no query (`?`), no `;` properties, which are the only places a JDBC URL
# puts a user or a password. The record renders MEMEX_JDBCCONNECTIONSTRING in exactly this shape
# (MeshWeaver.Plugins HelmValues.JdbcConnectionString: host, port and database, never a credential),
# and its name ends in "connectionstring", so the name rule alone flagged it on every instance
# (Systemorph/Memex#1319, items 6-7 — two entries per Reconcile of every namespace). The VALUE is
# read here only to decide, exactly as the empty-value skip reads it, and is never emitted. A
# JDBC-named entry whose value carries ANY parameter stays a finding (the negative control in
# run-tests.sh).
def credential_free_jdbc($name; $value):
    ($name | leaf_of | ascii_downcase | gsub("[_.-]"; "") | endswith("jdbcconnectionstring"))
    and (($value | type) == "string")
    and ($value | test("^jdbc:[a-z0-9]+://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9_.-]*)?$"));

# a minus b, as sorted unique names
def only(a; b): [a[] | select(. as $x | (b | index($x)) == null)] | unique;

# Kubernetes serialises quantities and ports as strings or numbers depending on who wrote them
# (`cpu: 4` in a template, `"4"` back from the API). Compare shapes, not spellings.
def norm: walk(if type == "number" then tostring else . end);
def compact: tojson | if length > 120 then .[:117] + "…" else . end;

# A Kubernetes quantity as a number of bytes, or null when it is not one. Both unit families
# occur: the record writes binary units (128Gi), and a provisioner may answer in either.
def quantity_bytes:
  (tostring) as $q
  | if ($q | test("^[0-9]+(\\.[0-9]+)?(Ki|Mi|Gi|Ti|Pi|Ei|k|M|G|T|P|E)?$")) | not then null
    else ($q | capture("^(?<n>[0-9]+(\\.[0-9]+)?)(?<u>[A-Za-z]*)$")) as $m
      | ($m.n | tonumber) * ({"": 1, "k": 1000, "M": 1000000, "G": 1000000000, "T": 1000000000000,
                              "P": 1000000000000000, "E": 1000000000000000000,
                              "Ki": 1024, "Mi": 1048576, "Gi": 1073741824, "Ti": 1099511627776,
                              "Pi": 1125899906842624, "Ei": 1152921504606846976}[$m.u])
    end;

# 🚨 lifecycle values are REDACTED to their shape. Every other compared pod-spec field carries
# placement and sizing (replicas, selectors, quantities, probe numbers) — but a lifecycle hook
# holds COMMAND LINES, and a command line can embed anything, tokens included. The comparison uses
# the full value; the report shows the structure with every string scalar replaced, which is enough
# to see THAT a hook was patched and WHERE without quoting what it runs.
def redact($f): if ($f | endswith(".lifecycle")) then walk(if type == "string" then "…" else . end) else . end;

def container($c): ((.spec.template.spec.containers // []) | map(select(.name == $c)) | .[0]);
def env_names: (.env // []) | map(.name);
def env_from: (.envFrom // []) | map(.secretRef.name // .configMapRef.name // empty);
def mounts: (.volumeMounts // []) | map(.mountPath);
def volumes: (.spec.template.spec.volumes // []) | map(.name);
def containers: ((.spec.template.spec.containers // []) | map(.name)) + ((.spec.template.spec.initContainers // []) | map(.name));
# `kubectl.kubernetes.io/restartedAt` is what `kubectl rollout restart` (the Restart action) writes
# into the template; it records WHEN a restart happened and configures nothing, so it is no finding.
def annotations: (.spec.template.metadata.annotations // {}) | keys | map(select(. != "kubectl.kubernetes.io/restartedAt"));

($manifest[0]) as $m
| ($live[0]) as $l
| ($m | map(oname)) as $managed
| ($m | map(select(.kind == "Deployment" and .metadata.name == $deployment)) | .[0]) as $md
| ($l | map(select(.kind == "Deployment" and .metadata.name == $deployment)) | .[0]) as $ld
| if $md == null then error("the manifest of release " + $release + " renders no Deployment/" + $deployment + " — pass --deployment naming the portal Deployment the chart renders") else . end
| if $ld == null then error("no live Deployment/" + $deployment + " in " + $namespace + " — the release is deployed but its portal is not running, which is a finding this audit cannot express as drift") else . end
| ($md | container($container)) as $mc
| ($ld | container($container)) as $lc
| if $mc == null then error("the manifest's Deployment/" + $deployment + " has no container named " + $container) else . end
| if $lc == null then error("the live Deployment/" + $deployment + " has no container named " + $container + " — a container renamed live is a finding this audit cannot express as drift") else . end

# ── the portal Deployment, field by field ──────────────────────────────────────────────────────
| only($lc | env_names; $mc | env_names) as $envLiveOnly
| only($mc | env_names; $lc | env_names) as $envManifestOnly
| only($lc | env_from; $mc | env_from) as $envFromLiveOnly
| only($ld | volumes; $md | volumes) as $volumesLiveOnly
| only($lc | mounts; $mc | mounts) as $mountsLiveOnly
| only($ld | containers; $md | containers) as $containersLiveOnly
| only($ld | annotations; $md | annotations) as $podAnnotationsLiveOnly

# replicas belong to the autoscaler when the manifest renders one for this Deployment — the chart
# then deliberately writes no replicas field, and comparing would blame KEDA for doing its job.
| ($m | map(select((.kind == "ScaledObject" or .kind == "HorizontalPodAutoscaler")
                   and (.spec.scaleTargetRef.name // "") == $deployment)) | length > 0) as $autoscaled
| ([
    (if $autoscaled then empty else
      {field: ".spec.replicas", live: ($ld.spec.replicas // 1), manifest: ($md.spec.replicas // 1)} end),
    {field: ".spec.template.spec.nodeSelector", live: ($ld.spec.template.spec.nodeSelector // {}), manifest: ($md.spec.template.spec.nodeSelector // {})},
    {field: ".spec.template.spec.tolerations", live: ($ld.spec.template.spec.tolerations // []), manifest: ($md.spec.template.spec.tolerations // [])},
    {field: ".spec.template.spec.affinity", live: ($ld.spec.template.spec.affinity // {}), manifest: ($md.spec.template.spec.affinity // {})},
    {field: ".spec.template.spec.serviceAccountName", live: ($ld.spec.template.spec.serviceAccountName // "default"), manifest: ($md.spec.template.spec.serviceAccountName // "default")},
    {field: ".spec.template.spec.terminationGracePeriodSeconds", live: ($ld.spec.template.spec.terminationGracePeriodSeconds // 30), manifest: ($md.spec.template.spec.terminationGracePeriodSeconds // 30)},
    {field: "containers[\($container)].resources", live: ($lc.resources // {}), manifest: ($mc.resources // {})},
    {field: "containers[\($container)].lifecycle", live: ($lc.lifecycle // {}), manifest: ($mc.lifecycle // {})},
    {field: "containers[\($container)].startupProbe.periodSeconds", live: ($lc.startupProbe.periodSeconds // 10), manifest: ($mc.startupProbe.periodSeconds // 10)},
    {field: "containers[\($container)].startupProbe.failureThreshold", live: ($lc.startupProbe.failureThreshold // 3), manifest: ($mc.startupProbe.failureThreshold // 3)}
  ]
  | map(select((.live | norm) != (.manifest | norm)))
  | map(.field as $f
      | {field: $f, live: (.live | redact($f) | compact), manifest: (.manifest | redact($f) | compact)})) as $podSpecDiffs

# ── the chart's ConfigMaps ─────────────────────────────────────────────────────────────────────
| ($m | map(select(.kind == "ConfigMap")) | map(
    .metadata.name as $n
    | (.data // {}) as $mdata
    | ($l | map(select(.kind == "ConfigMap" and .metadata.name == $n)) | .[0]) as $lcm
    | if $lcm == null then
        {name: $n, missingLive: true, liveOnlyKeys: [], manifestOnlyKeys: ($mdata | keys), differingKeys: []}
      else
        (($lcm.data // {}) as $ldata
        | {name: $n, missingLive: false,
           liveOnlyKeys: only($ldata | keys; $mdata | keys),
           manifestOnlyKeys: only($mdata | keys; $ldata | keys),
           differingKeys: ([($ldata | keys[]) | select(($mdata[.] != null) and ($ldata[.] != $mdata[.]))] | sort)})
      end)) as $configMaps
| ($configMaps | map((.liveOnlyKeys | length) + (.manifestOnlyKeys | length) + (.differingKeys | length)
                     + (if .missingLive then 1 else 0 end)) | add // 0) as $configMapCount

# ── objects the chart does not own ─────────────────────────────────────────────────────────────
# Three classes leave the finding list: machinery (`excluded`), GENERATED objects, and objects OWNED
# ELSEWHERE — by a sibling helm release, or by a declared committed manifest. The last two are
# reported in `ownedElsewhere` with their owner, never silently dropped, so a reader can still see
# what the namespace holds and who answers for it.
| ([$l[] | select(.kind == "Ingress") | (.spec.tls // [])[] | .secretName // empty] | unique) as $ingressTls
| (($owned[0] // []) | map({key: "\(.kind)/\(.metadata.name)", value: (.source // "a committed manifest")}) | from_entries) as $ownedBy
| ($l | map(select(excluded | not))
      | map(select(oname as $n | ($managed | index($n)) == null))
      | map(select(generated($ingressTls) | not))) as $notChart
| ($notChart
      | map(sibling_release as $r | (oname) as $n
            | if $r != "" then {kind, name: .metadata.name, owner: ("helm release " + $r)}
              elif $ownedBy[$n] != null then {kind, name: .metadata.name, owner: ("committed manifest " + $ownedBy[$n])}
              else empty end)
      | sort_by(.kind, .name)) as $ownedFromReleaseAndManifest
| ($notChart
      | map(select(sibling_release == "" and $ownedBy[oname] == null))
      | group_by(.kind)
      | map({kind: .[0].kind, names: (map(.metadata.name) | sort | unique)})) as $unmanagedObjects
| ($unmanagedObjects | map(.names | length) | add // 0) as $unmanagedCount

# ── secrets the live pod reads that nobody renders ─────────────────────────────────────────────
| ([ ($ld.spec.template.spec.containers // [])[]
     | ((.envFrom // [])[] | .secretRef.name // empty), ((.env // [])[] | .valueFrom.secretKeyRef.name // empty) ]
   + [ ($ld.spec.template.spec.volumes // [])[] | .secret.secretName // empty ]
   | unique
   | map(select(. as $s | ($managed | index("Secret/" + $s)) == null))
   | map(select(. as $s | ($l | map(select(.kind == "Secret" and .metadata.name == $s and csi_synced)) | length) == 0))) as $podSecrets
# A Secret the pod reads that a DECLARED committed manifest names is owned elsewhere, like any other object
# that manifest names: reported under `ownedElsewhere` with its file, never counted. It is settled HERE and not
# by the `$notChart` list above, because `excluded` drops every kubernetes.io/service-account-token Secret
# (the machinery) - a Secret like hosting-jobrunner-token, which the portal mounts, never reaches that list and
# was reported through this one alone, as a finding no declaration could clear (Systemorph/Memex#1319). A
# Secret the pod reads that NO declared manifest names stays a finding.
| ($podSecrets | map(select(. as $s | $ownedBy["Secret/" + $s] != null))) as $ownedPodSecrets
| ($podSecrets | map(select(. as $s | $ownedBy["Secret/" + $s] == null))) as $unmanagedSecrets
| ($ownedPodSecrets
      | map(select(. as $s | ($ownedFromReleaseAndManifest | map(select(.kind == "Secret" and .name == $s)) | length) == 0))
      | map({kind: "Secret", name: ., owner: ("committed manifest " + $ownedBy["Secret/" + .])})) as $ownedPodSecretsExtra
| (($ownedFromReleaseAndManifest + $ownedPodSecretsExtra) | sort_by(.kind, .name)) as $ownedElsewhere

# ── secret-shaped names carried as plain values ────────────────────────────────────────────────
| ([ ($ld.spec.template.spec.containers // [])[] | .name as $c
     | (.env // [])[] | select(.value != null and .value != "") | select(.name | secretish)
     | select(credential_free_jdbc(.name; .value) | not) | "env:\($c):\(.name)" ]
   + [ $l[] | select(.kind == "ConfigMap") | select(oname as $n | ($managed | index($n)) != null)
       | .metadata.name as $n | ((.data // {}) | to_entries[]) | select(.value != null and .value != "")
       | select(.key | secretish) | select(credential_free_jdbc(.key; .value) | not)
       | .key | "configmap:\($n)/\(.)" ]
   | unique) as $plainSecretEntries

# ── claims below the capacity the record declares ──────────────────────────────────────────────
# The record's volumes[] arrive as the release's `persistence` values. Every entry with a claimName
# AND a size is compared against the live claim's status.capacity (what the volume IS, not what
# was asked for). Below → a finding; absent → a finding (the pod could not have mounted it);
# unreadable on either side → a finding rather than a silent pass, because "could not compare"
# must never read as "matches". At or above → nothing: a claim larger than its record is the
# record's problem to state, and hosting-pv-resize refuses to shrink it.
| ([ ($persistence // {}) | to_entries[]
     | .key as $volume | .value as $spec
     | select(($spec | type) == "object" and (($spec.claimName // "") != "") and (($spec.size // "") != ""))
     | ($l | map(select(.kind == "PersistentVolumeClaim" and .metadata.name == $spec.claimName)) | .[0]) as $pvc
     | ($spec.size | quantity_bytes) as $declared
     | (if $pvc == null then null else ($pvc.status.capacity.storage // $pvc.spec.resources.requests.storage // null) end) as $liveQ
     | (if $liveQ == null then null else ($liveQ | quantity_bytes) end) as $live
     | select($pvc == null or $declared == null or $live == null or $live < $declared)
     | {volume: $volume, claimName: $spec.claimName, declared: ($spec.size | tostring),
        live: (if $pvc == null then "absent" else ($liveQ // "unknown" | tostring) end)} ]
   | sort_by(.volume)) as $volumeCapacityBelowRecord

# ── the verdict — derived from the lists, and re-derived by the mesh ───────────────────────────
| (($envLiveOnly | length) + ($envManifestOnly | length) + ($envFromLiveOnly | length)
   + ($volumesLiveOnly | length) + ($mountsLiveOnly | length) + ($containersLiveOnly | length)
   + ($podAnnotationsLiveOnly | length) + ($podSpecDiffs | length) + $configMapCount
   + $unmanagedCount + ($unmanagedSecrets | length) + ($plainSecretEntries | length)
   + ($volumeCapacityBelowRecord | length)) as $findingCount
| {
    namespace: $namespace,
    release: $release,
    deploymentName: $deployment,
    containerName: $container,
    helmRevision: $revision,
    chartVersion: (if $chart == "" then null else $chart end),
    auditedAt: $auditedAt,
    managedObjectCount: ($managed | length),
    runningImage: ($lc.image // null),
    manifestImage: ($mc.image // null),
    skippedKinds: ($skipped | split(" ") | map(select(length > 0))),
    envLiveOnly: $envLiveOnly,
    envManifestOnly: $envManifestOnly,
    envFromLiveOnly: $envFromLiveOnly,
    volumesLiveOnly: $volumesLiveOnly,
    mountsLiveOnly: $mountsLiveOnly,
    containersLiveOnly: $containersLiveOnly,
    podAnnotationsLiveOnly: $podAnnotationsLiveOnly,
    podSpecDiffs: $podSpecDiffs,
    configMaps: $configMaps,
    unmanagedObjects: $unmanagedObjects,
    ownedElsewhere: $ownedElsewhere,
    unmanagedSecrets: $unmanagedSecrets,
    plainSecretEntries: $plainSecretEntries,
    volumeCapacityBelowRecord: $volumeCapacityBelowRecord,
    findingCount: $findingCount,
    verdict: (if $findingCount == 0 then "clean" else "drift" end)
  }
