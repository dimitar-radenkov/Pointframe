#Requires -Version 7.0
<#
Repeatable Pointframe usage report from Azure Application Insights (resource pointframe-monitoring).

  pwsh scripts/usage-report.ps1                         # text report: last 8 complete UTC weeks of cohorts
  pwsh scripts/usage-report.ps1 -Json                   # one machine-readable object instead of text
  pwsh scripts/usage-report.ps1 -OutFile report.txt     # also write the output to a file
  pwsh scripts/usage-report.ps1 -From 2026-08-10 -To 2026-10-05
  pwsh scripts/usage-report.ps1 -SandboxView            # add percentages with sandbox-like installs removed
  pwsh scripts/usage-report.ps1 -SelfTest               # offline: result shaping on scripts/tests/usage-report fixtures
  pwsh scripts/usage-report.ps1 -Growth -OwnerFilter owner.json [-SampleIds 5] [-AppendWeekly weekly.csv]
                                                        # weekly active capturers and input metrics; owner.json is local, never committed:
                                                        # {"roleInstances":[],"roleSubstrings":[],"locations":[{"country":"","city":""}]}

Needs `az` logged in (exit 2 otherwise). Read-only: every query goes to the data API
(az rest --resource https://api.applicationinsights.io ... /v1/apps/<appId>/query); the ARM /api/query path does
not work for this resource. Exit 1 when any section fails (the rest is still printed), 2 on bad arguments or login.

An install is identified by customDimensions.install_id. App events are customEvents whose name does not start
with "website"; website events start with "website_". Activated = the install ever sent capture_completed (not auto_save),
recording_completed (explicit output; auto_save, beautify and pin do not count). Sandbox-like (heuristic only) = lifetime under 2 minutes and only startup events; raw numbers
are always shown. Excluded installs (-ExcludeInstallId, or any install that ever reported -ExcludeRoleInstance) are
removed from every app query.
#>
[CmdletBinding()]
param(
    [string]$AppId = '6733b212-1b3a-482e-97f0-6e21d94207fe',
    [string]$From,
    [string]$To,
    [string]$ExcludeRoleInstance = 'MITKO-ROG-STRIX',
    [string[]]$ExcludeInstallId = @(),
    [string]$InternalAgentIdsFile,
    [switch]$SandboxView,
    [switch]$Json,
    [string]$OutFile,
    [switch]$SelfTest,
    [switch]$Growth,
    [string]$OwnerFilter,
    [int]$SampleIds = 0,
    [string]$AppendWeekly
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
Set-StrictMode -Version Latest

$LoginHint = 'az login --use-device-code --tenant 19b3ded3-8748-441b-bc1b-08a986f52ae0'

# ---------------------------------------------------------------- KQL builders

function ConvertTo-KqlString([string]$Value)
{
    if ($Value -notmatch '^[\w.\- ]*$')
    {
        throw "Unsupported characters in '$Value'; only letters, digits, space, '.', '-' and '_' are allowed."
    }
    '"' + $Value + '"'
}

function ConvertTo-KqlDatetime([datetime]$Value)
{
    'datetime(' + $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture) + ')'
}

function Expand-Kql([string]$Template, [hashtable]$Ctx)
{
    $ids = @($Ctx.ExcludeInstallId | Where-Object { $_ } | ForEach-Object { ConvertTo-KqlString $_ })
    $idList = if ($ids.Count -gt 0) { $ids -join ', ' } else { '""' }
    $text = $Template.Replace('{{STARTUP}}', $StartupEventsKql).Replace('{{OUTPUT}}', $ExplicitOutputKql).Replace('{{EXCLUDE_IDS}}', $idList)
    $internalIds = @(if ($Ctx.ContainsKey('InternalAgentIds')) { @($Ctx.InternalAgentIds | Where-Object { $_ } | ForEach-Object { ConvertTo-KqlString $_ }) })
    $text = $text.Replace('{{INTERNAL_AGENT_IDS}}', $(if ($internalIds.Count -gt 0) { $internalIds -join ', ' } else { '""' }))
    $text = $text.Replace('{{EXCLUDE_ROLE}}', (ConvertTo-KqlString ([string]$Ctx.ExcludeRoleInstance)))
    $text = $text.Replace('{{FROM}}', (ConvertTo-KqlDatetime $Ctx.From))
    $text = $text.Replace('{{TO}}', (ConvertTo-KqlDatetime $Ctx.To))
    $text.Trim()
}

# One definition each, expanded into the existing report and the -Growth report as {{STARTUP}} and {{OUTPUT}}.
$StartupEventsKql = '"app_started", "startup_completed", "app_heartbeat", "app_closed", "update_available", "update_applied", "onboarding_shown", "hotkey_status"'
$ExplicitOutputKql = '(name == "capture_completed" and tostring(customDimensions.action) != "auto_save") or name == "recording_completed"'

$AppEventsKql = @'
let excludedIds = dynamic([{{EXCLUDE_IDS}}]);
let excludedRole = {{EXCLUDE_ROLE}};
let roleInstalls = customEvents
| where isnotempty(excludedRole) and cloud_RoleInstance =~ excludedRole
| extend install = tostring(customDimensions.install_id)
| where isnotempty(install)
| distinct install;
let AppEvents = customEvents
| where name !startswith "website"
| extend install = tostring(customDimensions.install_id)
| where isnotempty(install) and install !in (excludedIds)
| join kind=leftanti roleInstalls on install;
'@

$InstallsKql = @'
let startupEvents = dynamic([{{STARTUP}}]);
let Installs = AppEvents
| summarize firstSeen = min(timestamp), lastSeen = max(timestamp),
    starts = countif(name == "app_started"),
    snips = countif(name == "snip_started"),
    cancels = countif(name == "snip_cancelled"),
    closes = countif(name == "capture_closed"),
    annotatedCloses = countif(name == "capture_closed" and tostring(customDimensions.annotated) == "true"),
    nonStartup = countif(name !in (startupEvents)),
    activatedAt = minif(timestamp, {{OUTPUT}}),
    activeDays = dcount(startofday(timestamp)),
    firstStart = minif(strcat(format_datetime(timestamp, "yyyyMMddHHmmss"), "|", tostring(customDimensions.version), "|", tostring(customDimensions.os_build)), name == "app_started")
    by install
| extend parts = split(firstStart, "|")
| extend version = tostring(parts[1]), osBuild = tostring(parts[2])
| extend versionParts = split(version, ".")
| extend minor = iff(array_length(versionParts) >= 2, strcat(versionParts[0], ".", versionParts[1]), "unknown")
| extend buildParts = split(osBuild, ".")
| extend buildNumber = toint(iff(array_length(buildParts) >= 3, tostring(buildParts[2]), tostring(buildParts[array_length(buildParts) - 1])))
| extend os = case(isnull(buildNumber), "unknown", buildNumber >= 22000, "Win11", "Win10")
| extend activated = isnotnull(activatedAt)
| extend sandboxLike = (lastSeen - firstSeen) < 2m and nonStartup == 0;
'@

function Get-Prelude
{
    $AppEventsKql + "`n" + $InstallsKql
}

function Get-OwnerExpressions([hashtable]$Filter)
{
    $roles = @($Filter.roleInstances | Where-Object { $_ } | ForEach-Object { ConvertTo-KqlString ([string]$_) })
    $parts = @($Filter.roleSubstrings | Where-Object { $_ } | ForEach-Object { 'cloud_RoleInstance contains ' + (ConvertTo-KqlString ([string]$_)) })
    $places = @($Filter.locations | Where-Object { $_ } | ForEach-Object { '(country =~ ' + (ConvertTo-KqlString ([string]$_.country)) + ' and city =~ ' + (ConvertTo-KqlString ([string]$_.city)) + ')' })
    @{
        Role = $(if ($roles.Count) { '(cloud_RoleInstance in~ (' + ($roles -join ', ') + '))' } else { 'false' })
        Part = $(if ($parts.Count) { '(' + ($parts -join ' or ') + ')' } else { 'false' })
        Location = $(if ($places.Count) { '(' + ($places -join ' or ') + ')' } else { 'false' })
    }
}

function Get-GrowthPrelude([hashtable]$Ctx, [string]$Rule)
{
    $o = Get-OwnerExpressions $Ctx.OwnerFilter
    $strict = if ($Rule -eq 'strict') { ' and single * 4 >= cInstalls * 3' } else { '' }
    $text = @'
let startupEvents = dynamic([{{STARTUP}}]);
let App = customEvents
| where timestamp >= {{FROM}} and timestamp < {{TO}}
| where name !startswith "website" and name != "agent_operation" and cloud_RoleInstance !in~ ("mcp", "cli")
| extend iid = tostring(customDimensions.install_id)
| where isnotempty(iid)
| extend sid = tostring(customDimensions.session_id), ver = tostring(customDimensions.version)
| extend isOut = {{OUTPUT}}
| extend roleHit = {{ROLE}}, partHit = {{PART}};
let Installs = App
| summarize firstSeen = min(timestamp), lastSeen = max(timestamp), nonStartup = countif(name !in (startupEvents)), activatedAt = minif(timestamp, isOut),
    outs = countif(isOut), sessions = dcount(sid), roleHit = countif(roleHit) > 0, partHit = countif(partHit) > 0 by iid
| extend activated = isnotnull(activatedAt), sandboxLike = (lastSeen - firstSeen) < 2m and nonStartup == 0;
let FirstStart = App
| where name == "app_started"
| summarize arg_min(timestamp, ver, osb = tostring(customDimensions.os_build), country = tostring(client_CountryOrRegion), city = tostring(client_City)) by iid
| project iid, firstVer = ver, osb, country, city;
let I2 = Installs
| join kind=leftouter FirstStart on iid
| extend locHit = {{LOCATION}}
| extend ownerLike = roleHit or partHit or locHit;
let Clusters = I2
| where not(sandboxLike) and not(ownerLike)
| summarize cInstalls = count(), cDays = dcount(startofday(firstSeen)), single = countif(sessions == 1) by country, city, firstVer, osb
| where cInstalls >= 4 and cDays >= 3{{STRICT}}
| extend clusterKey = strcat(country, "|", city, "|", firstVer, "|", osb);
let IC = I2
| join kind=leftouter (Clusters | project country, city, firstVer, osb, clusterKey) on country, city, firstVer, osb
| extend cls = case(ownerLike, "owner_like", sandboxLike, "sandbox_like", isnotempty(clusterKey), "cluster", "filtered");
'@
    $text = $text.Replace('{{STARTUP}}', $StartupEventsKql).Replace('{{OUTPUT}}', $ExplicitOutputKql)
    $text = $text.Replace('{{ROLE}}', $o.Role).Replace('{{PART}}', $o.Part).Replace('{{LOCATION}}', $o.Location).Replace('{{STRICT}}', $strict)
    $text.Replace('{{FROM}}', (ConvertTo-KqlDatetime $Ctx.From)).Replace('{{TO}}', (ConvertTo-KqlDatetime $Ctx.To))
}

$GrowthKinds = @('ownerRules', 'classes', 'classesStrict', 'weekly', 'weeklyStrict', 'return', 'returnStrict', 'firstAttempt', 'sample')

$GrowthBodies = @{
    ownerRules = @'
I2
| summarize roleIds = countif(roleHit), substringIds = countif(partHit), locationIds = countif(locHit), ownerLikeIds = countif(ownerLike)
'@
    classes = @'
IC
| summarize ids = count(), activated = countif(activated) by cls
| order by cls asc
'@
    weekly = @'
// WAC = distinct ids with an explicit output that week; weeks start on Sunday (startofweek); only complete weeks inside the window.
let Cls = IC | project iid, cls;
let Wac = App
| where isOut
| join kind=inner Cls on iid
| where cls != "owner_like"
| summarize wacBroad = dcount(iid), wacFiltered = dcountif(iid, cls == "filtered"), wacCluster = dcountif(iid, cls == "cluster"),
    shotFiltered = dcountif(iid, cls == "filtered" and name == "capture_completed"), recFiltered = dcountif(iid, cls == "filtered" and name == "recording_completed")
    by week = startofweek(timestamp);
let NewIds = IC
| where cls != "owner_like"
| summarize newAll = count(), newExSandbox = countif(cls != "sandbox_like"), newFiltered = countif(cls == "filtered"),
    act7Filtered = countif(cls == "filtered" and activated and activatedAt - firstSeen <= 7d)
    by week = startofweek(firstSeen);
Wac
| join kind=fullouter NewIds on week
| extend week = coalesce(week, week1)
| where week >= {{FROM}} and week + 7d <= {{TO}}
| project week = format_datetime(week, "yyyy-MM-dd"), wacBroad, wacFiltered, wacCluster, shotFiltered, recFiltered, newAll, newExSandbox, newFiltered, act7Filtered
| order by week asc
'@
    return = @'
// Capture return: filtered ids activated up to 28 days before the window end; return = an explicit output 7..28 days after the activation day.
let Act = IC
| where cls == "filtered" and activated and activatedAt >= {{FROM}} and activatedAt <= {{TO}} - 28d
| project iid, actDay = startofday(activatedAt);
App
| join kind=inner Act on iid
| summarize returned = countif(isOut and startofday(timestamp) >= actDay + 7d and startofday(timestamp) <= actDay + 28d) > 0 by iid
| summarize n = count(), returned = countif(returned)
'@
    firstAttempt = @'
// First attempt (v2-q4): episode = first snip_started to the second snip_started in the same session; success = explicit output in the episode.
let Base = IC
| where cls in ("filtered", "cluster") and firstSeen >= {{FROM}} and parse_version(firstVer) >= parse_version("6.7.53")
| project iid, cls;
let S = App
| where name == "snip_started"
| join kind=inner Base on iid
| project iid, cls, sid, t = timestamp, src = tostring(customDimensions.source)
| sort by iid asc, t asc
| extend rn = row_number(1, prev(iid) != iid)
| where rn <= 2
| summarize firstAt = minif(t, rn == 1), secondAt = minif(t, rn == 2), firstSid = take_anyif(sid, rn == 1), src = take_anyif(src, rn == 1) by iid, cls;
let O = App
| where isOut or name in ("capture_closed", "snip_cancelled", "recording_started")
| join kind=inner Base on iid
| project iid, osid = sid, at = timestamp, oname = name, oOut = isOut;
S
| join kind=leftouter O on iid
| extend inEp = isnotnull(at) and at >= firstAt and (isnull(secondAt) or at < secondAt) and osid == firstSid
| summarize ok = countif(inEp and oOut) > 0, closedX = countif(inEp and oname == "capture_closed") > 0, cancelledX = countif(inEp and oname == "snip_cancelled") > 0,
    recX = countif(inEp and oname == "recording_started") > 0, anyX = countif(inEp) > 0 by iid, cls, src
| summarize n = count(), okN = countif(ok), closedNoOut = countif(closedX and not(ok)), cancelledOnly = countif(cancelledX and not(ok) and not(closedX)),
    recNoOut = countif(recX and not(ok)), noOutcome = countif(not(anyX)) by cls, src
| order by cls asc, src asc
'@
    sample = @'
IC
| project cls, iid, firstSeen = format_datetime(firstSeen, "yyyy-MM-dd"), lastSeen = format_datetime(lastSeen, "yyyy-MM-dd"), sessions, outs
| extend r = rand()
| sort by cls asc, r asc
| extend rn = row_number(1, prev(cls) != cls)
| where rn <= {{SAMPLE}}
| project cls, iid, firstSeen, lastSeen, sessions, outs
'@
}

function Get-GrowthKql([string]$Kind, [hashtable]$Ctx)
{
    if ($Kind -notin $GrowthKinds) { throw "Unknown growth query $Kind" }
    $rule = if ($Kind.EndsWith('Strict')) { 'strict' } else { 'v2' }
    $bodyName = $Kind -replace 'Strict$', ''
    $sample = if ($Ctx.ContainsKey('SampleIds')) { [int]$Ctx.SampleIds } else { 0 }
    $body = $GrowthBodies[$bodyName].Replace('{{SAMPLE}}', "$sample")
    $body = $body.Replace('{{FROM}}', (ConvertTo-KqlDatetime $Ctx.From)).Replace('{{TO}}', (ConvertTo-KqlDatetime $Ctx.To))
    ((Get-GrowthPrelude $Ctx $rule) + $body).Trim()
}

$QueryBuilders = [ordered]@{
    totals = {
        param($Ctx)
        Expand-Kql ((Get-Prelude) + @'

Installs
| summarize installs = count(), activated = countif(activated), sandboxLike = countif(sandboxLike)
'@) $Ctx
    }
    active = {
        param($Ctx)
        Expand-Kql ((Get-Prelude) + @'

Installs
| where activated
| summarize active1d = countif(lastSeen > ago(1d)), active7d = countif(lastSeen > ago(7d)), active30d = countif(lastSeen > ago(30d))
'@) $Ctx
    }
    cohorts = {
        param($Ctx)
        Expand-Kql ((Get-Prelude) + @'

Installs
| where firstSeen >= {{FROM}} and firstSeen < {{TO}}
| extend weekIndex = toint((firstSeen - {{FROM}}) / 7d)
| summarize size = count(), sandboxLike = countif(sandboxLike),
    sandboxActivated24h = countif(sandboxLike and activated and activatedAt - firstSeen <= 1d),
    activated24h = countif(activated and activatedAt - firstSeen <= 1d),
    activated7d = countif(activated and activatedAt - firstSeen <= 7d)
    by weekIndex
| order by weekIndex asc
'@) $Ctx
    }
    splitOs = {
        param($Ctx)
        Expand-Kql ((Get-Prelude) + @'

Installs
| where firstSeen >= {{FROM}} and firstSeen < {{TO}} and firstSeen <= now() - 7d
| summarize size = count(), sandboxLike = countif(sandboxLike), activated7d = countif(activated and activatedAt - firstSeen <= 7d) by key = os
| order by key asc
'@) $Ctx
    }
    splitMinor = {
        param($Ctx)
        Expand-Kql ((Get-Prelude) + @'

Installs
| where firstSeen >= {{FROM}} and firstSeen < {{TO}} and firstSeen <= now() - 7d
| summarize size = count(), sandboxLike = countif(sandboxLike), activated7d = countif(activated and activatedAt - firstSeen <= 7d) by key = minor
| order by key asc
'@) $Ctx
    }
    funnel = {
        param($Ctx)
        Expand-Kql ((Get-Prelude) + @'

Installs
| where not(activated)
| summarize never = count(),
    startedOnce = countif(starts >= 1),
    startedTwicePlus = countif(starts >= 2),
    ranOver10Min = countif(lastSeen - firstSeen > 10m),
    startedSnip = countif(snips > 0),
    allSnipsCancelled = countif(snips > 0 and cancels >= snips),
    closedWithoutOutput = countif(closes > 0),
    annotatedBeforeClosing = countif(annotatedCloses > 0),
    sandboxLike = countif(sandboxLike)
'@) $Ctx
    }
    retention = {
        param($Ctx)
        Expand-Kql ((Get-Prelude) + @'

Installs
| where activated
| summarize activated = count(), days2Plus = countif(activeDays >= 2), days5Plus = countif(activeDays >= 5), span30Plus = countif(lastSeen - firstSeen >= 30d)
'@) $Ctx
    }
    onboardingShown = {
        param($Ctx)
        Expand-Kql ($AppEventsKql + @'

AppEvents
| where name == "onboarding_shown"
| summarize events = count(), installs = dcount(install)
'@) $Ctx
    }
    onboardingActions = {
        param($Ctx)
        Expand-Kql ($AppEventsKql + @'

AppEvents
| where name == "onboarding_action"
| summarize events = count(), installs = dcount(install) by action = tostring(customDimensions.action)
| order by events desc
'@) $Ctx
    }
    hotkeyStatus = {
        param($Ctx)
        Expand-Kql ($AppEventsKql + @'

AppEvents
| where name == "hotkey_status"
| summarize events = count(), installs = dcount(install) by status = tostring(customDimensions.status)
| order by events desc
'@) $Ctx
    }
    onboardingSnips = {
        param($Ctx)
        Expand-Kql ($AppEventsKql + @'

// first_capture_completed has no source; attribute by the onboarding snip's session instead.
let Sessions = AppEvents | extend session = tostring(customDimensions.session_id) | where isnotempty(session);
let Snips = Sessions
| where name == "snip_started" and tostring(customDimensions.source) == "onboarding"
| summarize snipAt = min(timestamp) by install, session;
Snips
| join kind=leftouter (Sessions | extend isOut = {{OUTPUT}} | where isOut or name in ("first_capture_completed", "annotation_committed", "capture_pinned", "snip_cancelled") | project session, name, isOut, at = timestamp) on session
| extend after = isnotempty(at) and at >= snipAt
| summarize captured = countif(after and isOut),
    firstCapture = countif(after and name == "first_capture_completed"),
    engaged = countif(after and name in ("annotation_committed", "capture_pinned")),
    cancelled = countif(after and name == "snip_cancelled") by install
| summarize snipInstalls = count(), capturedInstalls = countif(captured > 0), firstCaptureInstalls = countif(firstCapture > 0),
    engagedNoCaptureInstalls = countif(captured == 0 and engaged > 0), cancelledInstalls = countif(captured == 0 and engaged == 0 and cancelled > 0)
'@) $Ctx
    }
    exceptions = {
        param($Ctx)
        Expand-Kql ($AppEventsKql + @'

AppEvents
| where timestamp > ago(30d) and name == "unhandled_exception"
| summarize events = count(), installs = dcount(install) by version = tostring(customDimensions.version), exceptionType = tostring(customDimensions.exception_type)
| order by events desc
| take 15
'@) $Ctx
    }
    recordingFailed = {
        param($Ctx)
        Expand-Kql ($AppEventsKql + @'

AppEvents
| where timestamp > ago(30d) and name == "recording_failed"
| summarize events = count(), installs = dcount(install) by version = tostring(customDimensions.version), phase = tostring(customDimensions.phase), reason = tostring(customDimensions.reason)
| order by events desc
'@) $Ctx
    }
    website = {
        param($Ctx)
        Expand-Kql @'
customEvents
| where timestamp > ago(90d) and name startswith "website_"
| summarize sessions = dcount(tostring(customDimensions.session_id)),
    ctaClicks = countif(name == "website_cta_clicked"),
    ctaSessions = dcountif(tostring(customDimensions.session_id), name == "website_cta_clicked")
'@ $Ctx
    }
    # Agent telemetry (CLI and MCP) carries agent_install_id, not install_id, so it never enters AppEvents.
    agentTotal = {
        param($Ctx)
        Expand-Kql @'
customEvents
| where timestamp > ago(30d) and name == "agent_operation"
| summarize events = count()
'@ $Ctx
    }
    agent = {
        param($Ctx)
        Expand-Kql @'
let internalIds = dynamic([{{INTERNAL_AGENT_IDS}}]);
customEvents
| where timestamp > ago(30d) and name == "agent_operation"
| extend agentId = tostring(customDimensions.agent_install_id)
| extend cohort = case(isempty(agentId), "unidentified", agentId in (internalIds), "internal", "external")
| summarize events = count() by cohort, op = tostring(customDimensions.name), outcome = tostring(customDimensions.outcome), version = tostring(customDimensions.version)
| order by cohort asc, events desc
'@ $Ctx
    }
}

# ------------------------------------------------------------ transport and parsing

function Invoke-AppInsightsQuery([string]$AppId, [string]$Kql)
{
    $bodyFile = Join-Path ([IO.Path]::GetTempPath()) ("usage-report-" + [guid]::NewGuid().ToString('N') + '.json')
    try
    {
        [IO.File]::WriteAllText($bodyFile, (@{ query = $Kql } | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))
        $url = "https://api.applicationinsights.io/v1/apps/$AppId/query"
        $output = & az rest --method post --resource https://api.applicationinsights.io --url $url --body "@$bodyFile" 2>&1
        $text = ($output | ForEach-Object { "$_" }) -join "`n"
        if ($LASTEXITCODE -ne 0)
        {
            throw "az rest failed (exit $LASTEXITCODE): $($text.Trim())"
        }
        $text | ConvertFrom-Json
    }
    finally
    {
        Remove-Item -LiteralPath $bodyFile -Force -ErrorAction SilentlyContinue
    }
}

function ConvertTo-Rows($Response)
{
    $errorProp = $Response.PSObject.Properties['error']
    if ($null -ne $errorProp -and $null -ne $errorProp.Value)
    {
        $e = $errorProp.Value
        $message = if ($e.PSObject.Properties['message']) { $e.message } else { "$e" }
        $code = if ($e.PSObject.Properties['code']) { $e.code } else { 'error' }
        throw "API error ${code}: $message"
    }
    $tablesProp = $Response.PSObject.Properties['tables']
    if ($null -eq $tablesProp -or @($tablesProp.Value).Count -eq 0)
    {
        return @()
    }
    $table = @($tablesProp.Value)[0]
    $names = @($table.columns | ForEach-Object { $_.name })
    $rows = foreach ($row in @($table.rows))
    {
        $obj = [ordered]@{}
        for ($i = 0; $i -lt $names.Count; $i++)
        {
            $obj[$names[$i]] = $row[$i]
        }
        [pscustomobject]$obj
    }
    $rows
}

function Get-Value($Row, [string]$Name)
{
    if ($null -eq $Row)
    {
        return 0
    }
    $p = $Row.PSObject.Properties[$Name]
    if ($null -eq $p -or $null -eq $p.Value)
    {
        return 0
    }
    $p.Value
}

# ------------------------------------------------------------------ window and shaping

function Resolve-Window([string]$From, [string]$To, [datetime]$Now)
{
    $style = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
    $parse = {
        param($s, $label)
        $parsed = [datetime]::MinValue
        if (-not [datetime]::TryParse($s, [cultureinfo]::InvariantCulture, $style, [ref]$parsed))
        {
            throw "Cannot parse -$label '$s' as a date."
        }
        $parsed
    }
    $nowUtc = $Now.ToUniversalTime()
    $daysSinceMonday = (([int]$nowUtc.DayOfWeek) + 6) % 7
    $thisMonday = $nowUtc.Date.AddDays(-$daysSinceMonday)
    $toValue = if ($To) { & $parse $To 'To' } else { $thisMonday }
    $fromValue = if ($From) { & $parse $From 'From' } else { $toValue.AddDays(-56) }
    if ($fromValue -ge $toValue)
    {
        throw "-From ($fromValue) must be earlier than -To ($toValue)."
    }
    @{ From = $fromValue; To = $toValue }
}

# The private list of agent install IDs that belong to this project's own CLI and MCP runs. Only the count ever
# leaves this function's callers; IDs are embedded in the query but never printed.
function Read-InternalAgentIds([string]$Path)
{
    $result = @{ Found = $false; Ids = @(); Skipped = 0 }
    if (-not $Path -or -not (Test-Path -LiteralPath $Path))
    {
        return $result
    }
    $result.Found = $true
    try
    {
        $document = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
        $listed = if ($null -ne $document.PSObject.Properties['agentInstallIds']) { @($document.agentInstallIds) } else { @() }
    }
    catch
    {
        $result.Skipped = 1
        return $result
    }
    $valid = [Collections.Generic.List[string]]::new()
    foreach ($id in $listed)
    {
        if ($id -is [string] -and $id -match '^[0-9a-fA-F]{32}$')
        {
            $valid.Add($id.ToLowerInvariant())
        }
        else
        {
            $result.Skipped++
        }
    }
    $result.Ids = @($valid | Select-Object -Unique)
    $result
}

function Get-Percent($Part, $Whole)
{
    if ($null -eq $Whole -or [double]$Whole -le 0)
    {
        return $null
    }
    [math]::Round(100.0 * [double]$Part / [double]$Whole, 1)
}

function Format-Percent($Value)
{
    if ($null -eq $Value) { return '-' }
    ('{0:0.0}%' -f $Value)
}

function Get-CohortRows($Rows, [datetime]$From, [datetime]$To, [datetime]$Now)
{
    $nowUtc = $Now.ToUniversalTime()
    $out = foreach ($r in $Rows)
    {
        $index = [int](Get-Value $r 'weekIndex')
        $start = $From.AddDays(7 * $index)
        $end = $start.AddDays(7)
        if ($end -gt $To) { $end = $To }
        $size = [int](Get-Value $r 'size')
        $sandbox = [int](Get-Value $r 'sandboxLike')
        $mature24 = $end.AddDays(1) -le $nowUtc
        $mature7 = $end.AddDays(7) -le $nowUtc
        $a24 = [int](Get-Value $r 'activated24h')
        $a7 = [int](Get-Value $r 'activated7d')
        $sandboxActivated = [int](Get-Value $r 'sandboxActivated24h')
        [pscustomobject][ordered]@{
            weekStart = $start.ToString('yyyy-MM-dd')
            size = $size
            sandboxLike = $sandbox
            activated24h = if ($mature24) { $a24 } else { $null }
            activated7d = if ($mature7) { $a7 } else { $null }
            activation7dPct = if ($mature7) { Get-Percent $a7 $size } else { $null }
            activation7dPctExSandbox = if ($mature7) { Get-Percent ($a7 - $sandboxActivated) ($size - $sandbox) } else { $null }
            immature = (-not $mature7)
        }
    }
    , @($out)
}

function Get-SplitRows($Rows)
{
    $out = foreach ($r in $Rows)
    {
        $size = [int](Get-Value $r 'size')
        $sandbox = [int](Get-Value $r 'sandboxLike')
        $a7 = [int](Get-Value $r 'activated7d')
        [pscustomobject][ordered]@{
            key = [string](Get-Value $r 'key')
            size = $size
            sandboxLike = $sandbox
            activated7d = $a7
            activation7dPct = Get-Percent $a7 $size
            activation7dPctExSandbox = Get-Percent $a7 ($size - $sandbox)
        }
    }
    , @($out)
}

function Get-Single($Rows)
{
    $list = @($Rows)
    if ($list.Count -eq 0) { return $null }
    $list[0]
}

function Get-Section([scriptblock]$Body)
{
    try
    {
        $result = & $Body
        @{ ok = $true; data = $result; error = $null }
    }
    catch
    {
        @{ ok = $false; data = $null; error = $_.Exception.Message }
    }
}

function New-Report([scriptblock]$Runner, [hashtable]$Ctx, [datetime]$Now)
{
    $q = {
        param($name)
        $kql = & $QueryBuilders[$name] $Ctx
        ConvertTo-Rows (& $Runner $name $kql)
    }
    $report = [ordered]@{}
    $report.generatedAt = $Now.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
    $report.window = [ordered]@{ from = $Ctx.From.ToString('yyyy-MM-dd'); to = $Ctx.To.ToString('yyyy-MM-dd') }
    $report.exclusions = [ordered]@{ roleInstance = $Ctx.ExcludeRoleInstance; installIds = @($Ctx.ExcludeInstallId).Count }

    $report.totals = Get-Section {
        $r = Get-Single (& $q 'totals')
        $installs = [int](Get-Value $r 'installs')
        $activated = [int](Get-Value $r 'activated')
        $sandbox = [int](Get-Value $r 'sandboxLike')
        [ordered]@{
            installs = $installs
            activated = $activated
            activationPct = Get-Percent $activated $installs
            sandboxLike = $sandbox
            installsExSandbox = $installs - $sandbox
            activationPctExSandbox = Get-Percent $activated ($installs - $sandbox)
        }
    }
    $report.active = Get-Section {
        $r = Get-Single (& $q 'active')
        [ordered]@{
            days1 = [int](Get-Value $r 'active1d')
            days7 = [int](Get-Value $r 'active7d')
            days30 = [int](Get-Value $r 'active30d')
        }
    }
    $report.cohorts = Get-Section { Get-CohortRows (& $q 'cohorts') $Ctx.From $Ctx.To $Now }
    $report.splitOs = Get-Section { Get-SplitRows (& $q 'splitOs') }
    $report.splitMinor = Get-Section { Get-SplitRows (& $q 'splitMinor') }
    $report.funnel = Get-Section {
        $r = Get-Single (& $q 'funnel')
        [ordered]@{
            neverActivated = [int](Get-Value $r 'never')
            startedOnce = [int](Get-Value $r 'startedOnce')
            startedTwicePlus = [int](Get-Value $r 'startedTwicePlus')
            ranOver10Min = [int](Get-Value $r 'ranOver10Min')
            startedSnip = [int](Get-Value $r 'startedSnip')
            allSnipsCancelled = [int](Get-Value $r 'allSnipsCancelled')
            closedWithoutOutput = [int](Get-Value $r 'closedWithoutOutput')
            annotatedBeforeClosing = [int](Get-Value $r 'annotatedBeforeClosing')
            sandboxLike = [int](Get-Value $r 'sandboxLike')
        }
    }
    $report.retention = Get-Section {
        $r = Get-Single (& $q 'retention')
        $activated = [int](Get-Value $r 'activated')
        [ordered]@{
            activated = $activated
            days2Plus = [int](Get-Value $r 'days2Plus')
            days2PlusPct = Get-Percent (Get-Value $r 'days2Plus') $activated
            days5Plus = [int](Get-Value $r 'days5Plus')
            days5PlusPct = Get-Percent (Get-Value $r 'days5Plus') $activated
            span30Plus = [int](Get-Value $r 'span30Plus')
            span30PlusPct = Get-Percent (Get-Value $r 'span30Plus') $activated
        }
    }
    $report.onboarding = Get-Section {
        $shown = Get-Single (& $q 'onboardingShown')
        $actions = @(& $q 'onboardingActions')
        $hotkeys = @(& $q 'hotkeyStatus')
        $snips = Get-Single (& $q 'onboardingSnips')
        $shownEvents = [int](Get-Value $shown 'events')
        $snipInstalls = [int](Get-Value $snips 'snipInstalls')
        [ordered]@{
            hasData = ($shownEvents -gt 0 -or $actions.Count -gt 0 -or $hotkeys.Count -gt 0 -or $snipInstalls -gt 0)
            shownEvents = $shownEvents
            shownInstalls = [int](Get-Value $shown 'installs')
            actions = @($actions | ForEach-Object { [ordered]@{ action = [string](Get-Value $_ 'action'); events = [int](Get-Value $_ 'events'); installs = [int](Get-Value $_ 'installs') } })
            hotkeyStatus = @($hotkeys | ForEach-Object { [ordered]@{ status = [string](Get-Value $_ 'status'); events = [int](Get-Value $_ 'events'); installs = [int](Get-Value $_ 'installs') } })
            onboardingSnipInstalls = $snipInstalls
            onboardingCapturedInstalls = [int](Get-Value $snips 'capturedInstalls')
            onboardingFirstCaptureInstalls = [int](Get-Value $snips 'firstCaptureInstalls')
            onboardingEngagedNoCaptureInstalls = [int](Get-Value $snips 'engagedNoCaptureInstalls')
            onboardingCancelledInstalls = [int](Get-Value $snips 'cancelledInstalls')
        }
    }
    $report.exceptions = Get-Section {
        $rows = @(& $q 'exceptions')
        $failed = @(& $q 'recordingFailed')
        [ordered]@{
            unhandled = @($rows | ForEach-Object { [ordered]@{ version = [string](Get-Value $_ 'version'); exceptionType = [string](Get-Value $_ 'exceptionType'); events = [int](Get-Value $_ 'events'); installs = [int](Get-Value $_ 'installs') } })
            recordingFailed = @($failed | ForEach-Object { [ordered]@{ version = [string](Get-Value $_ 'version'); phase = [string](Get-Value $_ 'phase'); reason = [string](Get-Value $_ 'reason'); events = [int](Get-Value $_ 'events'); installs = [int](Get-Value $_ 'installs') } })
        }
    }
    $report.website = Get-Section {
        $r = Get-Single (& $q 'website')
        [ordered]@{
            sessions = [int](Get-Value $r 'sessions')
            ctaClicks = [int](Get-Value $r 'ctaClicks')
            ctaSessions = [int](Get-Value $r 'ctaSessions')
            ctaSessionPct = Get-Percent (Get-Value $r 'ctaSessions') (Get-Value $r 'sessions')
        }
    }
    $report.agent = Get-Section {
        $raw = [int](Get-Value (Get-Single (& $q 'agentTotal')) 'events')
        $rows = @(& $q 'agent' | ForEach-Object {
                [pscustomobject][ordered]@{
                    cohort = [string](Get-Value $_ 'cohort')
                    op = [string](Get-Value $_ 'op')
                    outcome = [string](Get-Value $_ 'outcome')
                    version = [string](Get-Value $_ 'version')
                    events = [int](Get-Value $_ 'events')
                }
            })
        $sum = { param($cohort) $total = 0; foreach ($r in $rows) { if ($r.cohort -eq $cohort) { $total += $r.events } }; $total }
        $internal = & $sum 'internal'
        $external = & $sum 'external'
        $unidentified = & $sum 'unidentified'
        $warnings = [Collections.Generic.List[string]]::new()
        if (-not $Ctx.InternalAgentIdsFound)
        {
            $warnings.Add('plan/telemetry-internal-agent-ids.json is absent: every identified agent is counted as external (provisional).')
        }
        elseif (@($Ctx.InternalAgentIds | Where-Object { $_ }).Count -eq 0)
        {
            $warnings.Add('The internal agent id list is empty or unreadable: every identified agent is counted as external (provisional).')
        }
        [ordered]@{
            raw = $raw
            internal = $internal
            external = $external
            unidentified = $unidentified
            reconciled = (($internal + $external + $unidentified) -eq $raw)
            internalIdsConfigured = @($Ctx.InternalAgentIds | Where-Object { $_ }).Count
            warnings = @($warnings)
            rows = $rows
        }
    }
    $report
}

# ------------------------------------------------------------------------ growth shaping

# Wilson score interval, z = 1.645 (90%). A total of 0 has no rate.
function Get-Rate($Count, $Total)
{
    $k = [int]$Count
    $n = [int]$Total
    if ($n -le 0)
    {
        return [ordered]@{ count = $k; total = $n; percent = $null; low = $null; high = $null; text = 'n/a' }
    }
    $z = 1.645
    $p = [double]$k / $n
    $z2 = $z * $z
    $d = 1 + $z2 / $n
    $center = ($p + $z2 / (2 * $n)) / $d
    $half = $z * [math]::Sqrt($p * (1 - $p) / $n + $z2 / (4 * $n * $n)) / $d
    $percent = [math]::Round(100 * $p, 1)
    $low = [math]::Round(100 * [math]::Max(0.0, [double]($center - $half)), 1)
    $high = [math]::Round(100 * [math]::Min(1.0, [double]($center + $half)), 1)
    $inv = [cultureinfo]::InvariantCulture
    [ordered]@{ count = $k; total = $n; percent = $percent; low = $low; high = $high; text = [string]::Format($inv, '{0}/{1} ({2:0.0}%, 90% CI {3:0.0}-{4:0.0}%)', $k, $n, $percent, $low, $high) }
}

function ConvertTo-UtcDay([string]$Text)
{
    $style = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
    [datetime]::ParseExact($Text.Substring(0, 10), 'yyyy-MM-dd', [cultureinfo]::InvariantCulture, $style)
}

function Get-GrowthWeeks($Rows, [datetime]$From, [datetime]$To)
{
    $out = foreach ($r in @($Rows | Where-Object { $null -ne $_ }))
    {
        $start = ConvertTo-UtcDay ([string](Get-Value $r 'week'))
        if ($start -lt $From -or $start.AddDays(7) -gt $To) { continue }
        $final = ($start.AddDays(14) -le $To)
        [pscustomobject][ordered]@{
            week = $start.ToString('yyyy-MM-dd')
            wacBroad = [int](Get-Value $r 'wacBroad')
            wacFiltered = [int](Get-Value $r 'wacFiltered')
            wacFilteredScreenshots = [int](Get-Value $r 'shotFiltered')
            wacFilteredRecordings = [int](Get-Value $r 'recFiltered')
            wacCluster = [int](Get-Value $r 'wacCluster')
            newAll = [int](Get-Value $r 'newAll')
            newExSandbox = [int](Get-Value $r 'newExSandbox')
            newFiltered = [int](Get-Value $r 'newFiltered')
            activated7dFiltered = $(if ($final) { [int](Get-Value $r 'act7Filtered') } else { $null })
            sevenDaysElapsed = $final
        }
    }
    , @($out | Sort-Object week)
}

function Get-PooledI2($Weeks)
{
    $used = @($Weeks | Where-Object { $_.sevenDaysElapsed } | Sort-Object week -Descending | Select-Object -First 4 | Sort-Object week)
    $new = 0
    $act = 0
    foreach ($w in $used) { $new += $w.newFiltered; $act += $w.activated7dFiltered }
    [ordered]@{ weeks = @($used | ForEach-Object { $_.week }); rate = Get-Rate $act $new }
}

function Get-ClassCount($Rows, [string]$Class, [string]$Column)
{
    $row = @($Rows) | Where-Object { [string](Get-Value $_ 'cls') -eq $Class } | Select-Object -First 1
    [int](Get-Value $row $Column)
}

function New-GrowthReport([scriptblock]$Runner, [hashtable]$Ctx, [datetime]$Now)
{
    $q = {
        param($name)
        $kql = Get-GrowthKql $name $Ctx
        @(ConvertTo-Rows (& $Runner $name $kql))
    }
    $report = [ordered]@{}
    $report.generatedAt = $Now.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
    $report.window = [ordered]@{ from = $Ctx.From.ToString('yyyy-MM-dd'); to = $Ctx.To.ToString('yyyy-MM-dd') }
    $report.ownerRules = Get-Section {
        $r = Get-Single (& $q 'ownerRules')
        [ordered]@{ roleInstances = [int](Get-Value $r 'roleIds'); roleSubstrings = [int](Get-Value $r 'substringIds'); locations = [int](Get-Value $r 'locationIds'); ownerLike = [int](Get-Value $r 'ownerLikeIds') }
    }
    $report.waterfall = Get-Section {
        $rows = & $q 'classes'
        $strict = & $q 'classesStrict'
        [ordered]@{
            rows = @('owner_like', 'sandbox_like', 'cluster', 'filtered' | ForEach-Object { [ordered]@{ cls = $_; ids = Get-ClassCount $rows $_ 'ids'; activated = Get-ClassCount $rows $_ 'activated' } })
            strictRows = @('owner_like', 'sandbox_like', 'cluster', 'filtered' | ForEach-Object { [ordered]@{ cls = $_; ids = Get-ClassCount $strict $_ 'ids'; activated = Get-ClassCount $strict $_ 'activated' } })
        }
    }
    $report.weeks = Get-Section {
        $primary = Get-GrowthWeeks (& $q 'weekly') $Ctx.From $Ctx.To
        $strict = Get-GrowthWeeks (& $q 'weeklyStrict') $Ctx.From $Ctx.To
        $merged = foreach ($w in $primary)
        {
            $s = @($strict | Where-Object { $_.week -eq $w.week }) | Select-Object -First 1
            $m = $w.PSObject.Copy()
            Add-Member -InputObject $m -NotePropertyName wacFilteredStrict -NotePropertyValue $(if ($s) { $s.wacFiltered } else { 0 })
            Add-Member -InputObject $m -NotePropertyName newFilteredStrict -NotePropertyValue $(if ($s) { $s.newFiltered } else { 0 })
            Add-Member -InputObject $m -NotePropertyName activated7dFilteredStrict -NotePropertyValue $(if (-not $w.sevenDaysElapsed) { $null } elseif ($s) { $s.activated7dFiltered } else { 0 })
            $m
        }
        , @($merged | Where-Object { $_ })
    }
    $report.i2 = Get-Section {
        $weeks = @($report.weeks.data | Where-Object { $_ })
        $primary = Get-PooledI2 $weeks
        $strictWeeks = @($weeks | ForEach-Object { [pscustomobject]@{ week = $_.week; sevenDaysElapsed = $_.sevenDaysElapsed; newFiltered = $_.newFilteredStrict; activated7dFiltered = $_.activated7dFilteredStrict } })
        [ordered]@{ weeks = $primary.weeks; rate = $primary.rate; strictRate = (Get-PooledI2 $strictWeeks).rate }
    }
    $report.i3 = Get-Section {
        $r = Get-Single (& $q 'return')
        $s = Get-Single (& $q 'returnStrict')
        [ordered]@{ rate = Get-Rate (Get-Value $r 'returned') (Get-Value $r 'n'); strictRate = Get-Rate (Get-Value $s 'returned') (Get-Value $s 'n') }
    }
    $report.firstAttempt = Get-Section {
        $rows = @(& $q 'firstAttempt' | ForEach-Object {
                [ordered]@{
                    cls = [string](Get-Value $_ 'cls'); source = [string](Get-Value $_ 'src'); ids = [int](Get-Value $_ 'n')
                    success = Get-Rate (Get-Value $_ 'okN') (Get-Value $_ 'n')
                    closedWithoutOutput = [int](Get-Value $_ 'closedNoOut'); cancelOnly = [int](Get-Value $_ 'cancelledOnly')
                    recordingNotFinished = [int](Get-Value $_ 'recNoOut'); noOutcome = [int](Get-Value $_ 'noOutcome')
                    successCount = [int](Get-Value $_ 'okN')
                }
            })
        $totals = foreach ($cls in @('filtered', 'cluster'))
        {
            $mine = @($rows | Where-Object { $_.cls -eq $cls })
            $n = 0; $ok = 0
            foreach ($m in $mine) { $n += $m.ids; $ok += $m.successCount }
            [ordered]@{ cls = $cls; ids = $n; success = Get-Rate $ok $n }
        }
        [ordered]@{ rows = $rows; totals = @($totals) }
    }
    $report.strictRule = Get-Section {
        $w = $report.waterfall.data
        $v2Cluster = [int]@($w.rows | Where-Object { $_.cls -eq 'cluster' })[0].ids
        $strictCluster = [int]@($w.strictRows | Where-Object { $_.cls -eq 'cluster' })[0].ids
        [ordered]@{ clusterIds = $v2Cluster; strictClusterIds = $strictCluster; movedToFiltered = ($v2Cluster - $strictCluster) }
    }
    $report.samples = Get-Section {
        if ([int]$Ctx.SampleIds -le 0) { return , @() }
        , @(& $q 'sample' | ForEach-Object { [ordered]@{ cls = [string](Get-Value $_ 'cls'); id = [string](Get-Value $_ 'iid'); firstSeen = [string](Get-Value $_ 'firstSeen'); lastSeen = [string](Get-Value $_ 'lastSeen'); sessions = [int](Get-Value $_ 'sessions'); explicitOutputs = [int](Get-Value $_ 'outs') } })
    }
    $report
}

# ------------------------------------------------------------------------ text output

function Format-TextTable($Rows, [string[]]$Headers, [scriptblock]$Cells)
{
    $matrix = @(, $Headers)
    foreach ($row in @($Rows))
    {
        $matrix += , @(& $Cells $row | ForEach-Object { "$_" })
    }
    $widths = for ($c = 0; $c -lt $Headers.Count; $c++)
    {
        ($matrix | ForEach-Object { $_[$c].Length } | Measure-Object -Maximum).Maximum
    }
    $lines = foreach ($m in $matrix)
    {
        $padded = for ($c = 0; $c -lt $Headers.Count; $c++)
        {
            if ($c -eq 0) { $m[$c].PadRight($widths[$c]) } else { $m[$c].PadLeft($widths[$c]) }
        }
        '  ' + ($padded -join '  ').TrimEnd()
    }
    $lines -join "`n"
}

function Format-Count($Value)
{
    if ($null -eq $Value) { 'n/a' } else { "$Value" }
}

function Format-ReportText($Report, [bool]$SandboxView)
{
    $sb = [Text.StringBuilder]::new()
    $add = { param($t) [void]$sb.AppendLine($t) }
    $section = {
        param($title, $s, [scriptblock]$render)
        & $add ''
        & $add $title
        if (-not $s.ok)
        {
            & $add "  ERROR: $($s.error)"
        }
        else
        {
            & $add (& $render $s.data)
        }
    }
    & $add "Pointframe usage report, generated $($Report.generatedAt) UTC"
    & $add "Cohort window $($Report.window.from) to $($Report.window.to) (UTC, to exclusive). Excluded: role instance '$($Report.exclusions.roleInstance)', $($Report.exclusions.installIds) install id(s)."

    & $section '1. Totals (lifetime, raw)' $Report.totals {
        param($d)
        $text = "  installs $($d.installs), activated $($d.activated), activation $(Format-Percent $d.activationPct)"
        $text += "`n  sandbox-like (heuristic: lifetime < 2 min, startup events only): $($d.sandboxLike)"
        if ($SandboxView)
        {
            $text += "`n  excluding sandbox-like: installs $($d.installsExSandbox), activation $(Format-Percent $d.activationPctExSandbox)"
        }
        $text
    }
    & $section '2. Active activated installs (any event in the last N days)' $Report.active {
        param($d)
        "  1 day $($d.days1), 7 days $($d.days7), 30 days $($d.days30)"
    }
    & $section '3. Weekly cohorts by first event' $Report.cohorts {
        param($d)
        if (@($d).Count -eq 0) { return '  no installs first seen in the window' }
        $headers = @('week of', 'size', 'sandbox', 'act 24h', 'act 7d', 'act 7d %')
        if ($SandboxView) { $headers += 'act 7d % ex-sandbox' }
        $table = Format-TextTable $d $headers {
            param($c)
            $cells = @($c.weekStart, $c.size, $c.sandboxLike, (Format-Count $c.activated24h), (Format-Count $c.activated7d), $(if ($c.immature) { 'immature' } else { Format-Percent $c.activation7dPct }))
            if ($SandboxView) { $cells += $(if ($c.immature) { 'immature' } else { Format-Percent $c.activation7dPctExSandbox }) }
            $cells
        }
        $table + "`n  immature = fewer than 7 days since the cohort's last day; 7-day activation is not final."
    }
    foreach ($pair in @(@('4a. 7-day activation by OS (mature installs; Win11 = build >= 22000)', $Report.splitOs), @('4b. 7-day activation by minor version (first seen version)', $Report.splitMinor)))
    {
        & $section $pair[0] $pair[1] {
            param($d)
            if (@($d).Count -eq 0) { return '  no data' }
            $headers = @('key', 'installs', 'sandbox', 'act 7d', 'act 7d %')
            if ($SandboxView) { $headers += 'ex-sandbox %' }
            Format-TextTable $d $headers {
                param($r)
                $cells = @($r.key, $r.size, $r.sandboxLike, $r.activated7d, (Format-Percent $r.activation7dPct))
                if ($SandboxView) { $cells += (Format-Percent $r.activation7dPctExSandbox) }
                $cells
            }
        }
    }
    & $section '5. Funnel for never-activated installs' $Report.funnel {
        param($d)
        $rows = @(
            @('never activated', $d.neverActivated), @('started once or more', $d.startedOnce), @('started 2+ times', $d.startedTwicePlus),
            @('ran longer than 10 min', $d.ranOver10Min), @('started a snip', $d.startedSnip), @('all snips cancelled', $d.allSnipsCancelled),
            @('closed a capture without output', $d.closedWithoutOutput), @('annotated before closing', $d.annotatedBeforeClosing),
            @('(sandbox-like, heuristic)', $d.sandboxLike))
        Format-TextTable $rows @('step', 'installs') { param($r) $r }
    }
    & $section '6. Retention of activated installs' $Report.retention {
        param($d)
        $rows = @(
            @('activated', $d.activated, ''), @('used on 2+ days', $d.days2Plus, (Format-Percent $d.days2PlusPct)),
            @('used on 5+ days', $d.days5Plus, (Format-Percent $d.days5PlusPct)), @('active span >= 30 days', $d.span30Plus, (Format-Percent $d.span30PlusPct)))
        Format-TextTable $rows @('measure', 'installs', '%') { param($r) $r }
    }
    & $section '7. Onboarding' $Report.onboarding {
        param($d)
        if (-not $d.hasData) { return '  no data yet' }
        $text = "  onboarding_shown: $($d.shownEvents) events, $($d.shownInstalls) installs"
        $text += "`n  installs that started a snip from onboarding: $($d.onboardingSnipInstalls)"
        $text += "`n    made an explicit output (copy or save, or a finished recording) later in that session: $($d.onboardingCapturedInstalls) (first capture: $($d.onboardingFirstCaptureInstalls))"
        $text += "`n    annotated or pinned without copy/save: $($d.onboardingEngagedNoCaptureInstalls); only cancelled: $($d.onboardingCancelledInstalls)"
        $text += "`n  onboarding_action by action:`n" + $(if (@($d.actions).Count -eq 0) { '  no data yet' } else { Format-TextTable $d.actions @('action', 'events', 'installs') { param($r) @($r.action, $r.events, $r.installs) } })
        $text += "`n  hotkey_status by status:`n" + $(if (@($d.hotkeyStatus).Count -eq 0) { '  no data yet' } else { Format-TextTable $d.hotkeyStatus @('status', 'events', 'installs') { param($r) @($r.status, $r.events, $r.installs) } })
        $text
    }
    & $section '8. Failures (last 30 days)' $Report.exceptions {
        param($d)
        $text = '  unhandled_exception by version and type:'
        $text += "`n" + $(if (@($d.unhandled).Count -eq 0) { '  none' } else { Format-TextTable $d.unhandled @('version', 'type', 'events', 'installs') { param($r) @($r.version, $r.exceptionType, $r.events, $r.installs) } })
        $text += "`n  recording_failed by version, phase, and reason:"
        $text += "`n" + $(if (@($d.recordingFailed).Count -eq 0) { '  no data yet' } else { Format-TextTable $d.recordingFailed @('version', 'phase', 'reason', 'events', 'installs') { param($r) @($r.version, $r.phase, $r.reason, $r.events, $r.installs) } })
        $text
    }
    & $section '9. Website (last 90 days)' $Report.website {
        param($d)
        "  sessions $($d.sessions), CTA clicks $($d.ctaClicks), sessions with a CTA click $($d.ctaSessions) ($(Format-Percent $d.ctaSessionPct))"
    }
    & $section '10. Agent operations (CLI and MCP, last 30 days)' $Report.agent {
        param($d)
        $lines = @($d.warnings | ForEach-Object { "  WARNING: $_" })
        $lines += "  raw $($d.raw) = internal $($d.internal) + external (provisional) $($d.external) + unidentified $($d.unidentified)$(if (-not $d.reconciled) { '  (DOES NOT RECONCILE)' })"
        $lines += '  external (provisional) = has an agent_install_id that is not in the internal list; unidentified = no agent_install_id.'
        foreach ($cohort in @(@('internal', 'internal'), @('external', 'external (provisional)'), @('unidentified', 'unidentified')))
        {
            $cohortRows = @($d.rows | Where-Object { $_.cohort -eq $cohort[0] })
            $lines += ''
            $lines += "  $($cohort[1]):"
            $lines += $(if ($cohortRows.Count -eq 0) { '  none' } else { Format-TextTable $cohortRows @('op', 'outcome', 'version', 'events') { param($r) @($r.op, $r.outcome, $r.version, $r.events) } })
        }
        $lines -join "`n"
    }
    $sb.ToString().TrimEnd()
}

# ------------------------------------------------------------------- growth output

# The owner filter is a local, never-committed JSON file: roleInstances, roleSubstrings, locations[{country, city}].
function Read-OwnerFilter([string]$Path)
{
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "-OwnerFilter file '$Path' was not found." }
    $document = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    foreach ($key in @('roleInstances', 'roleSubstrings', 'locations'))
    {
        if ($null -eq $document.PSObject.Properties[$key]) { throw "-OwnerFilter file is missing the key '$key'." }
    }
    $places = @($document.locations | ForEach-Object {
            if ($null -eq $_.PSObject.Properties['country'] -or $null -eq $_.PSObject.Properties['city']) { throw "-OwnerFilter locations need both 'country' and 'city'." }
            @{ country = [string]$_.country; city = [string]$_.city }
        })
    @{ roleInstances = @($document.roleInstances | ForEach-Object { [string]$_ }); roleSubstrings = @($document.roleSubstrings | ForEach-Object { [string]$_ }); locations = $places }
}

$WeeklyColumns = @('weekStart', 'wacBroad', 'wacFiltered', 'wacFilteredScreenshots', 'wacFilteredRecordings', 'wacCluster', 'newAll', 'newExSandbox', 'newFiltered', 'activated7dFiltered', 'wacFilteredStrict', 'newFilteredStrict', 'activated7dFilteredStrict')

# Appends one row per week whose start date is not yet in the first column. Existing bytes are never rewritten,
# so a week is appended only once its 7-day activation window has elapsed (week start + 14 days <= the window end).
function Add-WeeklyRows([string]$Path, $Weeks)
{
    $existing = if (Test-Path -LiteralPath $Path) { [IO.File]::ReadAllText($Path) } else { $null }
    $eol = if ($existing -and $existing.Contains("`n") -and -not $existing.Contains("`r`n")) { "`n" } else { "`r`n" }
    $known = @{}
    if ($existing)
    {
        foreach ($line in ($existing -split "`r?`n")) { if ($line) { $known[($line -split ',')[0]] = $true } }
    }
    $text = ''
    if ([string]::IsNullOrEmpty($existing)) { $text = ($WeeklyColumns -join ',') + $eol }
    elseif (-not $existing.EndsWith("`n")) { $text = $eol }
    $added = 0
    foreach ($w in @($Weeks | Sort-Object week))
    {
        if ($known.ContainsKey($w.week) -or -not $w.sevenDaysElapsed) { continue }
        $text += (@($w.week, $w.wacBroad, $w.wacFiltered, $w.wacFilteredScreenshots, $w.wacFilteredRecordings, $w.wacCluster, $w.newAll, $w.newExSandbox, $w.newFiltered, $w.activated7dFiltered, $w.wacFilteredStrict, $w.newFilteredStrict, $w.activated7dFilteredStrict) -join ',') + $eol
        $added++
    }
    if ($added -gt 0) { [IO.File]::AppendAllText($Path, $text, [Text.UTF8Encoding]::new($false)) }
    elseif ($null -eq $existing -or $existing -eq '') { [IO.File]::AppendAllText($Path, $text, [Text.UTF8Encoding]::new($false)) }
    $added
}

function Format-GrowthText($Report)
{
    $lines = [Collections.Generic.List[string]]::new()
    $add = { param($t) $lines.Add($t) }
    $section = {
        param($title, $s, [scriptblock]$render)
        & $add ''
        & $add $title
        if (-not $s.ok) { & $add "  ERROR: $($s.error)" } else { & $add (& $render $s.data) }
    }
    & $add "Pointframe growth report, generated $($Report.generatedAt) UTC"
    & $add "Window $($Report.window.from) to $($Report.window.to) (UTC, to exclusive). Weeks run Sunday to Saturday; only complete weeks are shown."
    & $add 'Rates are count/total (percent, 90% Wilson interval). Activation = explicit output: capture_completed other than auto_save, or recording_completed.'
    & $section '1. Owner rules (ids removed; the values are never printed)' $Report.ownerRules {
        param($d)
        "  by role instance $($d.roleInstances), by role substring $($d.roleSubstrings), by location $($d.locations); owner-like ids in total $($d.ownerLike)"
    }
    & $section '2. Exclusion waterfall (ids / activated ids per class)' $Report.waterfall {
        param($d)
        $strict = @{}
        foreach ($r in $d.strictRows) { $strict[$r.cls] = $r }
        Format-TextTable $d.rows @('class', 'ids', 'activated', 'ids (strict)', 'activated (strict)') { param($r) @($r.cls, $r.ids, $r.activated, $strict[$r.cls].ids, $strict[$r.cls].activated) }
    }
    & $section '3. Weekly active capturers (WAC) and new ids (I1)' $Report.weeks {
        param($d)
        if (@($d).Count -eq 0) { return '  no complete week in the window' }
        $table = Format-TextTable $d @('week of', 'WAC all', 'WAC filtered', 'WAC filtered (strict)', 'shots', 'recs', 'WAC cluster', 'new all', 'new ex-sandbox', 'new filtered', 'activated 7d', 'activated 7d (strict)') {
            param($w) @($w.week, $w.wacBroad, $w.wacFiltered, $w.wacFilteredStrict, $w.wacFilteredScreenshots, $w.wacFilteredRecordings, $w.wacCluster, $w.newAll, $w.newExSandbox, $w.newFiltered, $w.activated7dFiltered, $w.activated7dFilteredStrict)
        }
        $note = "`n  WAC all = every id except owner-like; filtered = the heuristic real class; shots and recs are subtotals of filtered; (strict) = the stricter cluster rule."
        $open = @($d | Where-Object { -not $_.sevenDaysElapsed } | ForEach-Object { $_.week })
        if ($open.Count -gt 0) { $note += "`n  7-day columns are blank and not final for the week of $($open -join ', '): its 7 days end after the window end." }
        $table + $note
    }
    & $section '4. I2: 7-day activation of newly observed filtered ids' $Report.i2 {
        param($d)
        $weeks = if (@($d.weeks).Count -eq 0) { 'no week has had its 7 days yet' } else { 'pooled over weeks of ' + (@($d.weeks) -join ', ') }
        "  $($d.rate.text)  ($weeks)`n  stricter cluster rule: $($d.strictRate.text)"
    }
    & $section '5. I3: capture return (explicit output 7 to 28 days after the activation day)' $Report.i3 {
        param($d)
        "  $($d.rate.text)`n  stricter cluster rule: $($d.strictRate.text)"
    }
    & $section '6. First-attempt success by snip source (filtered and cluster ids on the onboarding build)' $Report.firstAttempt {
        param($d)
        if (@($d.rows).Count -eq 0) { return '  no first attempts in the window' }
        $table = Format-TextTable $d.rows @('class', 'source', 'ids', 'success', 'closed no output', 'cancel only', 'recording not finished', 'no outcome') {
            param($r) @($r.cls, $r.source, $r.ids, $r.success.text, $r.closedWithoutOutput, $r.cancelOnly, $r.recordingNotFinished, $r.noOutcome)
        }
        $totals = @($d.totals | ForEach-Object { "  all sources, $($_.cls): $($_.success.text)" })
        $table + "`n" + ($totals -join "`n")
    }
    & $section '7. Stricter cluster rule (also 75% of a cluster ids have exactly one session)' $Report.strictRule {
        param($d)
        "  cluster ids $($d.clusterIds) -> $($d.strictClusterIds); $($d.movedToFiltered) ids move from cluster to filtered. The primary rule stays the headline; strict numbers are in sections 2, 3, 4 and 5."
    }
    if ($Report.samples.ok -and @($Report.samples.data).Count -gt 0 -or -not $Report.samples.ok)
    {
        & $section '8. Sample ids for hand-checking' $Report.samples {
            param($d)
            Format-TextTable $d @('class', 'id', 'first seen', 'last seen', 'sessions', 'explicit outputs') { param($r) @($r.cls, $r.id, $r.firstSeen, $r.lastSeen, $r.sessions, $r.explicitOutputs) }
        }
    }
    $lines -join "`n"
}

# ---------------------------------------------------------------------------- self-test

function Invoke-SelfTest
{
    $fixtureDir = Join-Path $PSScriptRoot 'tests/usage-report'
    $failures = [Collections.Generic.List[string]]::new()
    $counter = @{ n = 0 }
    $check = {
        param([bool]$Condition, [string]$Message)
        $counter.n++
        if (-not $Condition) { $failures.Add($Message) }
    }
    $utc = { param($y, $m, $d, $h, $mi, $s) [datetime]::new($y, $m, $d, $h, $mi, $s, [DateTimeKind]::Utc) }

    $now = & $utc 2026 10 5 12 0 0
    $window = Resolve-Window '' '' $now
    $internalAgentId = '0123456789abcdef0123456789abcdef'
    $ctx = @{ From = $window.From; To = $window.To; ExcludeRoleInstance = 'HOST-1'; ExcludeInstallId = @('abc123', 'def456'); InternalAgentIds = @($internalAgentId); InternalAgentIdsFound = $true }

    # UTC boundaries
    & $check ($window.To -eq (& $utc 2026 10 5 0 0 0)) 'default To is Monday 2026-10-05 UTC'
    & $check ($window.From -eq (& $utc 2026 8 10 0 0 0)) 'default From is 8 weeks earlier'
    $sundayLate = Resolve-Window '' '' (& $utc 2026 10 4 23 59 59)
    & $check ($sundayLate.To -eq (& $utc 2026 9 28 0 0 0)) 'Sunday 23:59:59 UTC still belongs to the week that began 2026-09-28'
    $explicit = Resolve-Window '2026-08-10' '2026-09-07T12:00:00+02:00' $now
    & $check ($explicit.To -eq (& $utc 2026 9 7 10 0 0)) 'explicit To with an offset converts to UTC'
    $threw = $false
    try { [void](Resolve-Window '2026-10-05' '2026-10-05' $now) } catch { $threw = $true }
    & $check $threw 'From must be earlier than To'
    & $check ((ConvertTo-KqlDatetime $window.From) -eq 'datetime(2026-08-10T00:00:00Z)') 'KQL datetime literal is UTC'

    # KQL builders
    foreach ($name in $QueryBuilders.Keys)
    {
        $kql = & $QueryBuilders[$name] $ctx
        $open = ($kql.ToCharArray() | Where-Object { $_ -eq '(' }).Count
        $close = ($kql.ToCharArray() | Where-Object { $_ -eq ')' }).Count
        $quotes = ($kql.ToCharArray() | Where-Object { $_ -eq '"' }).Count
        & $check ($kql -notmatch '\{\{|\}\}') "$name leaves no unexpanded placeholder"
        & $check ($open -eq $close) "$name has balanced parentheses"
        & $check (($quotes % 2) -eq 0) "$name has balanced quotes"
        & $check ($kql -notmatch '\b(first|real)\s*=') "$name does not name a column with a KQL reserved word"
        if ($name -notin @('website', 'agent', 'agentTotal'))
        {
            & $check ($kql.Contains('"abc123", "def456"') -and $kql.Contains('"HOST-1"')) "$name embeds both exclusions"
            & $check ($kql.Contains('name !startswith "website"')) "$name keeps website events out of app queries"
        }
    }
    & $check ((& $QueryBuilders['cohorts'] $ctx).Contains('datetime(2026-08-10T00:00:00Z)')) 'cohorts query uses the window start'
    & $check ((& $QueryBuilders['totals'] $ctx).Contains('cloud_RoleInstance =~ excludedRole') -and -not (& $QueryBuilders['totals'] $ctx).Contains('cloud_RoleInstance == excludedRole')) 'owner role exclusion is case insensitive'
    $totalsKql = & $QueryBuilders['totals'] $ctx
    & $check ($totalsKql.Contains('activatedAt = minif(timestamp, ' + $ExplicitOutputKql + ')')) 'existing activation uses explicit output'
    $onboardingKql = & $QueryBuilders['onboardingSnips'] $ctx
    & $check ($onboardingKql.Contains('isOut = ' + $ExplicitOutputKql) -and $onboardingKql.Contains('captured = countif(after and isOut)')) 'the onboarding outcome uses the shared explicit output'
    & $check (-not $onboardingKql.Contains('scrolling_capture_completed') -and ([regex]::Matches($onboardingKql, 'name == "capture_completed"').Count -eq 1)) 'the onboarding query has no bare capture_completed test and does not count scrolling_capture_completed'
    & $check (-not $totalsKql.Contains('screenshot_beautified') -and -not $totalsKql.Contains('activationEvents')) 'existing activation no longer counts beautify events or auto-save'

    # Growth KQL: v2 logic with an invented owner filter
    $growthCtx = @{ From = (& $utc 2026 9 6 0 0 0); To = (& $utc 2026 12 6 0 0 0); SampleIds = 3; OwnerFilter = @{ roleInstances = @('invented-host'); roleSubstrings = @('invented-part'); locations = @(@{ country = 'Inventedland'; city = 'Invented City' }) } }
    foreach ($kind in $GrowthKinds)
    {
        $gk = Get-GrowthKql $kind $growthCtx
        $gOpen = ($gk.ToCharArray() | Where-Object { $_ -eq '(' }).Count
        $gClose = ($gk.ToCharArray() | Where-Object { $_ -eq ')' }).Count
        $gQuotes = ($gk.ToCharArray() | Where-Object { $_ -eq '"' }).Count
        & $check ($gk -notmatch '\{\{|\}\}') "growth $kind leaves no unexpanded placeholder"
        & $check ($gOpen -eq $gClose -and ($gQuotes % 2) -eq 0) "growth $kind has balanced parentheses and quotes"
        & $check ($gk.Contains('where timestamp >= datetime(2026-09-06T00:00:00Z) and timestamp < datetime(2026-12-06T00:00:00Z)')) "growth $kind filters timestamp to the window"
        & $check ($gk.Contains('"invented-host"') -and $gk.Contains('"invented-part"') -and $gk.Contains('"Inventedland"') -and $gk.Contains('"Invented City"')) "growth $kind embeds the invented owner values, quoted"
        & $check ($gk.Contains('cloud_RoleInstance in~ ("invented-host")') -and $gk.Contains('cloud_RoleInstance contains "invented-part"') -and $gk.Contains('country =~ "Inventedland" and city =~ "Invented City"')) "growth $kind matches owner values case-insensitively"
    }
    $gv2 = Get-GrowthKql 'weekly' $growthCtx
    & $check ($gv2.Contains('sandboxLike = (lastSeen - firstSeen) < 2m and nonStartup == 0')) 'growth sandbox rule: lifetime under 2 minutes and only startup events'
    $startupLine = 'startupEvents = dynamic([' + $StartupEventsKql + '])'
    & $check ($gv2.Contains($startupLine) -and $totalsKql.Contains($startupLine)) 'growth and the existing report build the same startup event list'
    $selfSource = [IO.File]::ReadAllText($PSCommandPath)
    & $check (([regex]::Matches($selfSource, 'startup_' + 'completed').Count -eq 1) -and ([regex]::Matches($selfSource, '!= "auto_' + 'save"').Count -eq 1)) 'the startup list and the explicit-output text are each written once in the script'
    & $check ($gv2.Contains('where cInstalls >= 4 and cDays >= 3') -and $gv2.Contains('by country, city, firstVer, osb') -and $gv2.Contains('dcount(startofday(firstSeen))')) 'growth cluster key: 4+ ids first seen on 3+ days by country, city, first build, OS build'
    & $check (-not $gv2.Contains('single * 4')) 'the primary cluster rule has no session condition'
    & $check ($gv2.Contains('isOut = ' + $ExplicitOutputKql) -and $totalsKql.Contains($ExplicitOutputKql)) 'growth and the existing report use the same explicit output text'
    & $check ($gv2.Contains('startofweek(timestamp)') -and $gv2.Contains('startofweek(firstSeen)') -and $gv2.Contains('week + 7d <= datetime(2026-12-06T00:00:00Z)') -and $gv2.Contains('week >= datetime(2026-09-06T00:00:00Z)')) 'growth weeks start on Sunday and only complete weeks are kept'
    & $check ($gv2.Contains('activatedAt - firstSeen <= 7d')) 'growth 7-day activation rule'
    & $check ($gv2.Contains('cls != "owner_like"') -and $gv2.Contains('newExSandbox = countif(cls != "sandbox_like")') -and $gv2.Contains('newFiltered = countif(cls == "filtered")')) 'growth I1 counts non-owner, without sandbox, and filtered ids'
    $gstrict = Get-GrowthKql 'weeklyStrict' $growthCtx
    & $check ($gstrict.Contains('where cInstalls >= 4 and cDays >= 3 and single * 4 >= cInstalls * 3') -and $gstrict.Contains('single = countif(sessions == 1)') -and $gstrict.Contains('sessions = dcount(sid)')) 'strict cluster rule needs 75% of ids with exactly one session'
    $greturn = Get-GrowthKql 'return' $growthCtx
    & $check ($greturn.Contains('activatedAt <= datetime(2026-12-06T00:00:00Z) - 28d') -and $greturn.Contains('startofday(timestamp) >= actDay + 7d and startofday(timestamp) <= actDay + 28d') -and $greturn.Contains('cls == "filtered"')) 'growth I3: filtered ids, activated up to 28 days before the end, explicit output on day 7 to 28'
    $gfirst = Get-GrowthKql 'firstAttempt' $growthCtx
    & $check ($gfirst.Contains('rn <= 2') -and $gfirst.Contains('osid == firstSid') -and $gfirst.Contains('at < secondAt') -and $gfirst.Contains('closedNoOut = countif(closedX and not(ok))') -and $gfirst.Contains('recNoOut') -and $gfirst.Contains('"recording_started"')) 'growth first attempt keeps the v2-q4 episode definition'
    $threwKind = $false
    try { [void](Get-GrowthKql 'nope' $growthCtx) } catch { $threwKind = $true }
    & $check $threwKind 'an unknown growth query is rejected'
    $badOwner = $false
    try { [void](Get-GrowthKql 'weekly' @{ From = $growthCtx.From; To = $growthCtx.To; OwnerFilter = @{ roleInstances = @('x" | drop'); roleSubstrings = @(); locations = @() } }) } catch { $badOwner = $true }
    & $check $badOwner 'an owner value with quotes is rejected by the KQL string quoting'
    $emptyOwner = Get-GrowthKql 'weekly' @{ From = $growthCtx.From; To = $growthCtx.To; OwnerFilter = @{ roleInstances = @(); roleSubstrings = @(); locations = @() } }
    & $check ($emptyOwner.Contains('roleHit = false, partHit = false') -and $emptyOwner.Contains('locHit = false')) 'an empty owner filter matches nothing instead of an empty literal'
    $bad = $false
    try { [void](Expand-Kql '{{EXCLUDE_IDS}}' @{ ExcludeInstallId = @('x" | drop'); ExcludeRoleInstance = 'a'; From = $window.From; To = $window.To }) } catch { $bad = $true }
    & $check $bad 'an install id with quotes is rejected'
    $noRole = Expand-Kql '{{EXCLUDE_IDS}}|{{EXCLUDE_ROLE}}' @{ ExcludeInstallId = @(); ExcludeRoleInstance = ''; From = $window.From; To = $window.To }
    & $check ($noRole -eq '""|""') 'no exclusions expand to empty literals'

    # Shaping from fixtures
    $load = {
        param($name)
        $path = Join-Path $fixtureDir "$name.json"
        if (-not (Test-Path -LiteralPath $path)) { return [pscustomobject]@{ tables = @() } }
        Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    }
    $runner = { param($name, $kql) & $load $name }
    $report = New-Report $runner $ctx $now
    & $check ($report.totals.ok -and $report.totals.data.installs -eq 706 -and $report.totals.data.activated -eq 116) 'totals read from fixture'
    & $check ($report.totals.data.activationPct -eq 16.4) 'activation rate rounds to 16.4'
    & $check ($report.totals.data.installsExSandbox -eq 656 -and $report.totals.data.activationPctExSandbox -eq 17.7) 'sandbox view removes the sandbox-like count'
    & $check ($report.active.data.days1 -eq 13 -and $report.active.data.days7 -eq 33 -and $report.active.data.days30 -eq 54) 'active 1/7/30 read from fixture'

    $cohorts = @($report.cohorts.data)
    & $check ($cohorts.Count -eq 3) 'three cohort rows'
    & $check ($cohorts[0].weekStart -eq '2026-08-10' -and $cohorts[1].weekStart -eq '2026-08-17') 'week starts are From + 7 days per index'
    & $check ($cohorts[0].activation7dPct -eq 20.0 -and -not $cohorts[0].immature) 'old cohort shows 7-day activation'
    & $check ($cohorts[2].weekStart -eq '2026-09-28' -and $cohorts[2].immature -and $null -eq $cohorts[2].activated7d -and $null -eq $cohorts[2].activation7dPct) 'week of 2026-09-28 is immature on 2026-10-05 and withholds 7-day numbers'
    & $check ($null -eq $cohorts[2].activated24h -and $cohorts[1].activated24h -eq 10) '24 h activation is withheld until 24 h after the cohort ends'
    $row = @([pscustomobject]@{ weekIndex = 0; size = 10; sandboxLike = 0; activated24h = 1; activated7d = 2; sandboxActivated24h = 0 })
    $weekEnd = $window.From.AddDays(7)
    $edge = Get-CohortRows $row $window.From $weekEnd (& $utc 2026 8 24 0 0 0)
    & $check (-not $edge[0].immature) 'a cohort whose last day ended exactly 7 days ago is mature'
    $edge2 = Get-CohortRows $row $window.From $weekEnd (& $utc 2026 8 23 23 59 59)
    & $check ($edge2[0].immature) 'one second earlier it is still immature'

    & $check (@($report.splitOs.data).Count -eq 2 -and $report.splitOs.data[0].key -eq 'Win10' -and $report.splitOs.data[1].activation7dPct -eq 25.0) 'OS split'
    & $check ($report.splitMinor.data[0].key -eq '6.7') 'minor split'
    & $check ($report.funnel.data.neverActivated -eq 590 -and $report.funnel.data.allSnipsCancelled -eq 12 -and $report.funnel.data.closedWithoutOutput -eq 30 -and $report.funnel.data.annotatedBeforeClosing -eq 18) 'funnel'
    & $check ($report.retention.data.days2PlusPct -eq 50.0 -and $report.retention.data.span30Plus -eq 20) 'retention'
    & $check ($report.onboarding.ok -and -not $report.onboarding.data.hasData) 'absent onboarding events mean no data yet'
    $snipFixture = '{"tables":[{"name":"PrimaryResult","columns":[{"name":"snipInstalls","type":"long"},{"name":"capturedInstalls","type":"long"},{"name":"firstCaptureInstalls","type":"long"},{"name":"engagedNoCaptureInstalls","type":"long"},{"name":"cancelledInstalls","type":"long"}],"rows":[[9,1,1,3,1]]}]}' | ConvertFrom-Json
    $snipReport = New-Report { param($name, $kql) if ($name -eq 'onboardingSnips') { $snipFixture } else { & $load $name } } $ctx $now
    $sd = $snipReport.onboarding.data
    & $check ($sd.hasData -and $sd.onboardingSnipInstalls -eq 9 -and $sd.onboardingCapturedInstalls -eq 1 -and $sd.onboardingEngagedNoCaptureInstalls -eq 3) 'onboarding snips are attributed by session'
    & $check ((Format-ReportText $snipReport $false) -match 'started a snip from onboarding: 9') 'text shows onboarding snip installs'
    & $check ($report.exceptions.data.unhandled[0].exceptionType -eq 'AggregateException' -and @($report.exceptions.data.recordingFailed).Count -eq 0) 'exceptions, and no recording_failed'
    & $check ($report.website.data.sessions -eq 145 -and $report.website.data.ctaSessions -eq 26) 'website'

    $text = Format-ReportText $report $true
    & $check ($text -match 'no data yet') 'text says "no data yet" for onboarding'
    & $check ($text -match 'immature') 'text labels the immature cohort'
    & $check ($text -match 'excluding sandbox-like') 'text shows the sandbox view when asked'
    & $check ((Format-ReportText $report $false) -notmatch 'excluding sandbox-like') 'sandbox view is off by default'
    $roundTrip = $report | ConvertTo-Json -Depth 8 | ConvertFrom-Json
    & $check ($roundTrip.totals.data.installs -eq 706) 'report serializes to JSON'

    # Agent section: internal / external / unidentified split that reconciles with the raw count
    $agent = $report.agent
    & $check ($agent.ok -and $agent.data.raw -eq 41) 'agent raw count read from fixture'
    & $check ($agent.data.internal -eq 25 -and $agent.data.external -eq 7 -and $agent.data.unidentified -eq 9) 'agent events split into internal, external, and unidentified'
    & $check ($agent.data.reconciled -and ($agent.data.internal + $agent.data.external + $agent.data.unidentified) -eq $agent.data.raw) 'agent split reconciles with the raw count'
    & $check (@($agent.data.warnings).Count -eq 0 -and $agent.data.internalIdsConfigured -eq 1) 'a present internal list gives no warning'
    $agentKql = & $QueryBuilders['agent'] $ctx
    & $check ($agentKql.Contains("`"$internalAgentId`"") -and $agentKql.Contains('name == "agent_operation"')) 'agent query embeds the internal id list'
    & $check ($agentKql -match 'isempty\(agentId\), "unidentified"') 'an event without agent_install_id is unidentified'
    $agentText = Format-ReportText $report $false
    & $check ($agentText -match 'external \(provisional\)' -and $agentText -match 'raw 41 = internal 25 \+ external \(provisional\) 7 \+ unidentified 9') 'text labels the external cohort provisional and shows the reconciliation'
    & $check ($agentText -match 'verification_failed' -and $agentText -match 'desktop_restart_app') 'text lists agent operations by op and outcome'
    & $check (-not $agentText.Contains($internalAgentId) -and -not ($report | ConvertTo-Json -Depth 8).Contains($internalAgentId)) 'agent install ids are never printed'
    $missingCtx = $ctx.Clone()
    $missingCtx.InternalAgentIds = @()
    $missingCtx.InternalAgentIdsFound = $false
    $missingReport = New-Report $runner $missingCtx $now
    & $check ($missingReport.agent.data.warnings[0] -match 'absent' -and (Format-ReportText $missingReport $false) -match 'WARNING: plan/telemetry-internal-agent-ids.json is absent') 'an absent internal list gives a warning'
    $mismatchRunner = { param($name, $kql) if ($name -eq 'agentTotal') { [pscustomobject]@{ tables = @([pscustomobject]@{ name = 'PrimaryResult'; columns = @([pscustomobject]@{ name = 'events'; type = 'long' }); rows = @(, @(42)) }) } } else { & $load $name } }
    $mismatch = New-Report $mismatchRunner $ctx $now
    & $check (-not $mismatch.agent.data.reconciled -and (Format-ReportText $mismatch $false) -match 'DOES NOT RECONCILE') 'a split that does not add up to the raw count is flagged'
    $idsDir = Join-Path ([IO.Path]::GetTempPath()) ('usage-report-ids-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $idsDir | Out-Null
    try
    {
        $idsFile = Join-Path $idsDir 'ids.json'
        [IO.File]::WriteAllText($idsFile, ('{"agentInstallIds":["' + $internalAgentId.ToUpperInvariant() + '","' + $internalAgentId + '","not an id","x\" | drop"]}'))
        $loaded = Read-InternalAgentIds $idsFile
        & $check ($loaded.Found -and @($loaded.Ids).Count -eq 1 -and $loaded.Ids[0] -eq $internalAgentId -and $loaded.Skipped -eq 2) 'the id list is validated, lower-cased, and de-duplicated'
        [IO.File]::WriteAllText($idsFile, '{ broken')
        $broken = Read-InternalAgentIds $idsFile
        & $check ($broken.Found -and @($broken.Ids).Count -eq 0) 'an unreadable id list yields no ids'
        $absent = Read-InternalAgentIds (Join-Path $idsDir 'absent.json')
        & $check (-not $absent.Found -and @($absent.Ids).Count -eq 0) 'an absent id list is reported as absent'
    }
    finally
    {
        Remove-Item -LiteralPath $idsDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    # Empty results: every section degrades to zeros or "no data", never an error
    $emptyRunner = { param($n, $k) [pscustomobject]@{ tables = @([pscustomobject]@{ name = 'PrimaryResult'; columns = @(); rows = @() }) } }
    $empty = New-Report $emptyRunner $ctx $now
    $broken = @($empty.Keys | Where-Object { $empty[$_] -is [hashtable] -and -not $empty[$_].ok })
    & $check ($broken.Count -eq 0) 'empty tables produce no section errors'
    & $check ($empty.totals.data.installs -eq 0 -and $null -eq $empty.totals.data.activationPct) 'empty totals have no percentage'
    & $check (@($empty.cohorts.data).Count -eq 0) 'empty cohorts'
    & $check ((Format-ReportText $empty $false) -match 'no installs first seen in the window') 'text explains an empty cohort window'

    # API error: one failing query is reported in its section and the rest still run
    $errorRunner = {
        param($name, $kql)
        if ($name -eq 'funnel') { return (& $load 'error') }
        & $load $name
    }
    $withError = New-Report $errorRunner $ctx $now
    & $check (-not $withError.funnel.ok -and $withError.funnel.error -match 'BadArgumentError' -and $withError.funnel.error -match 'Failed to resolve') 'API error becomes a section error with the API message'
    & $check ($withError.totals.ok -and $withError.retention.ok) 'other sections still succeed'
    & $check ((Format-ReportText $withError $false) -match 'ERROR: API error BadArgumentError') 'text shows the section error'

    # Growth report shaping from fixtures
    $w29 = Get-Rate 29 85
    & $check ($w29.low -ge 26.0 -and $w29.low -le 26.6 -and $w29.high -ge 42.8 -and $w29.high -le 43.3 -and $w29.percent -eq 34.1) "Wilson 90% interval for 29/85 is about 26-43% (got $($w29.text))"
    & $check ($w29.text -match '^29/85 \(34\.1%, 90% CI 26\.\d-4[23]\.\d%\)$') 'a rate prints count/total (percent, 90% CI low-high)'
    & $check ((Get-Rate 0 0).text -eq 'n/a' -and $null -eq (Get-Rate 0 0).percent) 'a rate with total 0 prints n/a'
    $r0 = Get-Rate 0 10
    $r10 = Get-Rate 10 10
    & $check ($r0.low -eq 0 -and $r0.high -gt 0 -and $r10.high -eq 100 -and $r10.low -lt 100) "Wilson bounds stay inside 0 and 100 at the extremes (got $($r0.text) and $($r10.text))"
    $owner = @{ roleInstances = @('invented-host'); roleSubstrings = @('invented-part'); locations = @(@{ country = 'Inventedland'; city = 'Invented City' }) }
    $gctx = @{ From = (& $utc 2026 10 4 0 0 0); To = (& $utc 2026 12 2 0 0 0); OwnerFilter = $owner; SampleIds = 2 }
    $gnow = & $utc 2026 12 3 9 0 0
    $loadGrowth = { param($name, $kql) & $load "growth-$name" }
    $growth = New-GrowthReport $loadGrowth $gctx $gnow
    $growthBroken = @($growth.Keys | Where-Object { $growth[$_] -is [hashtable] -and -not $growth[$_].ok })
    & $check ($growthBroken.Count -eq 0) 'every growth section is read from fixtures'
    $gweeks = @($growth.weeks.data)
    & $check ($gweeks.Count -eq 8 -and $gweeks[0].week -eq '2026-10-04' -and $gweeks[7].week -eq '2026-11-22') 'growth keeps only the 8 complete weeks inside the window'
    & $check (-not ($gweeks | Where-Object { $_.week -eq '2026-11-29' }) -and -not ($gweeks | Where-Object { $_.week -eq '2026-09-27' })) 'the incomplete current week and the week before the window are left out'
    & $check ($gweeks[3].wacBroad -eq 24 -and $gweeks[3].wacFiltered -eq 14 -and $gweeks[3].wacFilteredScreenshots -eq 12 -and $gweeks[3].wacFilteredRecordings -eq 3 -and $gweeks[3].wacCluster -eq 6 -and $gweeks[3].newAll -eq 32 -and $gweeks[3].newExSandbox -eq 27 -and $gweeks[3].newFiltered -eq 22) 'weekly WAC and new-id numbers are read from fixtures'
    & $check ($gweeks[3].wacFilteredStrict -eq 16 -and $gweeks[3].newFilteredStrict -eq 25) 'the stricter cluster rule is joined to each week'
    & $check (($gweeks | Where-Object { $_.sevenDaysElapsed } | Measure-Object).Count -eq 7 -and -not $gweeks[7].sevenDaysElapsed -and $gweeks[6].sevenDaysElapsed) 'a week has its 7 days only when its week plus 14 days is not after the window end'
    & $check (@($growth.i2.data.weeks).Count -eq 4 -and (@($growth.i2.data.weeks) -join ',') -eq '2026-10-25,2026-11-01,2026-11-08,2026-11-15') 'I2 pools exactly the 4 most recent weeks whose 7 days have elapsed'
    & $check ($growth.i2.data.rate.count -eq 29 -and $growth.i2.data.rate.total -eq 85 -and $growth.i2.data.rate.low -ge 26.0 -and $growth.i2.data.rate.high -le 43.3) 'I2 pools 29/85 with its interval'
    & $check ($growth.i2.data.strictRate.count -eq 33 -and $growth.i2.data.strictRate.total -eq 97) 'I2 under the stricter cluster rule is pooled over the same weeks'
    & $check ($growth.i3.data.rate.text -match '^21/60 ' -and $growth.i3.data.strictRate.text -match '^24/66 ') 'I3 and its stricter-rule variant are read from fixtures'
    & $check ($growth.waterfall.data.rows[0].cls -eq 'owner_like' -and ($growth.waterfall.data.rows | Where-Object { $_.cls -eq 'filtered' }).ids -eq 300 -and ($growth.waterfall.data.rows | Where-Object { $_.cls -eq 'filtered' }).activated -eq 90) 'the exclusion waterfall lists ids and activated ids per class'
    & $check ($growth.strictRule.data.clusterIds -eq 40 -and $growth.strictRule.data.strictClusterIds -eq 25 -and $growth.strictRule.data.movedToFiltered -eq 15) "the stricter rule reports how many ids move from cluster to filtered (got $($growth.strictRule.error) $($growth.strictRule.data.clusterIds)/$($growth.strictRule.data.strictClusterIds))"
    & $check ($growth.ownerRules.data.roleInstances -eq 2 -and $growth.ownerRules.data.roleSubstrings -eq 3 -and $growth.ownerRules.data.locations -eq 4 -and $growth.ownerRules.data.ownerLike -eq 5) 'owner rules report only how many ids each removed'
    $filteredTotal = $growth.firstAttempt.data.totals | Where-Object { $_.cls -eq 'filtered' }
    $onboardingRow = $growth.firstAttempt.data.rows | Where-Object { $_.cls -eq 'filtered' -and $_.source -eq 'onboarding' }
    & $check ($filteredTotal.ids -eq 85 -and $filteredTotal.success.count -eq 42 -and $onboardingRow.closedWithoutOutput -eq 10 -and $onboardingRow.cancelOnly -eq 6 -and $onboardingRow.recordingNotFinished -eq 2 -and $onboardingRow.noOutcome -eq 7) 'first-attempt success and failure types are shaped by snip source'
    & $check (@($growth.samples.data).Count -eq 2 -and $growth.samples.data[1].explicitOutputs -eq 7) 'sample ids are read from fixtures'
    $growthText = Format-GrowthText $growth
    & $check ($growthText -match '29/85 \(34\.1%, 90% CI' -and $growthText -match 'I2' -and $growthText -match 'moves? from cluster to filtered|move from cluster to filtered') 'growth text shows I2 with its interval and the cluster delta'
    & $check ($growthText -match 'bbbbbbbb-0000-4000-8000-000000000002' -and $growthText -notmatch 'invented|Inventedland') 'growth text prints sample ids and never an owner value'
    $growthJson = $growth | ConvertTo-Json -Depth 10
    & $check ($growthJson -notmatch 'invented|Inventedland' -and ($growthJson | ConvertFrom-Json).i2.data.rate.count -eq 29) 'growth JSON carries the same content and no owner value'
    $emptyGrowth = New-GrowthReport { param($n, $k) [pscustomobject]@{ tables = @([pscustomobject]@{ name = 'PrimaryResult'; columns = @(); rows = @() }) } } $gctx $gnow
    & $check (@($emptyGrowth.Keys | Where-Object { $emptyGrowth[$_] -is [hashtable] -and -not $emptyGrowth[$_].ok }).Count -eq 0 -and $emptyGrowth.i2.data.rate.text -eq 'n/a' -and $emptyGrowth.i3.data.rate.text -eq 'n/a') "empty growth results give n/a rates and no section errors (failed: $((@($emptyGrowth.Keys | Where-Object { $emptyGrowth[$_] -is [hashtable] -and -not $emptyGrowth[$_].ok } | ForEach-Object { "$_ $($emptyGrowth[$_].error)" })) -join '; '); i2 $($emptyGrowth.i2.data.rate.text))"
    & $check ((Format-GrowthText $emptyGrowth) -match 'no complete week in the window') 'text explains a window without complete weeks'
    $weekLines = @($growthText -split "`n")
    $weekHeader = @($weekLines | Where-Object { $_ -match '^\s+week of\s+WAC all\s+WAC filtered\s+WAC filtered \(strict\)' })
    $weekNov15 = @($weekLines | Where-Object { $_ -match '^\s+2026-11-15\s' })
    $weekNov22 = @($weekLines | Where-Object { $_ -match '^\s+2026-11-22\s' })
    & $check ($weekHeader.Count -eq 1 -and $weekNov15.Count -eq 1 -and $weekNov15[0] -match '^\s+2026-11-15\s+30\s+18\s+20\s' -and $weekNov22.Count -eq 1 -and $weekNov22[0] -match '^\s+2026-11-22\s+31\s+19\s+21\s') 'the text weekly table has a strict filtered WAC column filled from fixtures'
    & $check ($weekNov22[0] -match '33\s+28\s+23$' -and $weekNov15[0] -match '35\s+30\s+23\s+10\s+11$' -and $growthText -match '7-day columns are blank and not final for the week of 2026-11-22') 'the week whose 7 days are still open has blank 7-day columns and a footnote'
    & $check ($growthText -match 'strict numbers are in sections 2, 3, 4 and 5') 'section 7 names the sections that hold strict numbers'
    & $check (($growthJson | ConvertFrom-Json).weeks.data[7].activated7dFiltered -eq $null -and ($growthJson | ConvertFrom-Json).weeks.data[6].activated7dFiltered -eq 10) 'the JSON report marks a not final week with null 7-day numbers'

    # Owner filter file and -AppendWeekly
    $growthDir = Join-Path ([IO.Path]::GetTempPath()) ('usage-report-growth-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $growthDir | Out-Null
    try
    {
        $ownerFile = Join-Path $growthDir 'owner.json'
        [IO.File]::WriteAllText($ownerFile, '{"roleInstances":["invented-host"],"roleSubstrings":["invented-part"],"locations":[{"country":"Inventedland","city":"Invented City"}]}')
        $readOwner = Read-OwnerFilter $ownerFile
        & $check ($readOwner.roleInstances[0] -eq 'invented-host' -and $readOwner.roleSubstrings[0] -eq 'invented-part' -and $readOwner.locations[0].city -eq 'Invented City') 'the owner filter file is read'
        [IO.File]::WriteAllText($ownerFile, '{"roleInstances":[]}')
        $missingKey = $false
        try { [void](Read-OwnerFilter $ownerFile) } catch { $missingKey = $true }
        & $check $missingKey 'an owner filter without all three keys is rejected'
        $missingFile = $false
        try { [void](Read-OwnerFilter (Join-Path $growthDir 'absent.json')) } catch { $missingFile = $true }
        & $check $missingFile 'an absent owner filter file is rejected'

        $csv = Join-Path $growthDir 'weekly.csv'
        $ctxDec3 = $gctx.Clone(); $ctxDec3.To = & $utc 2026 12 3 0 0 0
        $ctxDec7 = $gctx.Clone(); $ctxDec7.To = & $utc 2026 12 7 0 0 0
        $weeksDec3 = @((New-GrowthReport $loadGrowth $ctxDec3 $gnow).weeks.data)
        $weeksDec7 = @((New-GrowthReport $loadGrowth $ctxDec7 $gnow).weeks.data)
        & $check ($weeksDec3.Count -eq 8 -and $null -eq $weeksDec3[7].activated7dFiltered -and $null -eq $weeksDec3[7].activated7dFilteredStrict -and $weeksDec3[6].activated7dFiltered -eq 10) 'the newest complete week keeps its report row but its 7-day numbers are null until final'
        $first = Add-WeeklyRows $csv $weeksDec3
        $bytes1 = [IO.File]::ReadAllBytes($csv)
        $lines1 = @([IO.File]::ReadAllText($csv) -split "`r?`n" | Where-Object { $_ })
        & $check ($first -eq 7 -and $lines1.Count -eq 8 -and $lines1[0] -eq ($WeeklyColumns -join ',')) 'a missing weekly file is created with a header and one row per week whose 7 days have elapsed'
        & $check ($lines1[7] -match '^2026-11-15,' -and -not ($lines1 | Where-Object { $_ -like '2026-11-22,*' }) -and $lines1[1] -match '^2026-10-04,20,12,10,3,5,30,25,20,6,14,23,7$') 'with To 2026-12-03 the week of 2026-11-22 (7 days end 2026-12-06) is not appended'
        $second = Add-WeeklyRows $csv $weeksDec3
        & $check ($second -eq 0 -and [Convert]::ToBase64String([IO.File]::ReadAllBytes($csv)) -eq [Convert]::ToBase64String($bytes1)) 'a second run appends nothing and leaves the file byte-identical'
        $third = Add-WeeklyRows $csv $weeksDec7
        $bytes3 = [IO.File]::ReadAllBytes($csv)
        $lines3 = @([IO.File]::ReadAllText($csv) -split "`r?`n" | Where-Object { $_ })
        & $check ($third -eq 1 -and $lines3.Count -eq 9 -and $lines3[8] -eq '2026-11-22,31,19,16,5,8,33,28,23,7,21,26,8' -and -not ($lines3 | Where-Object { $_ -like '2026-11-29,*' })) 'a later run with To 2026-12-07 appends the week of 2026-11-22 with final 7-day numbers and not the still open 2026-11-29'
        & $check ($bytes3.Length -gt $bytes1.Length -and [Convert]::ToBase64String($bytes3, 0, $bytes1.Length) -eq [Convert]::ToBase64String($bytes1)) 'earlier rows stay byte-identical when a later week is appended'
        & $check ((Add-WeeklyRows $csv $weeksDec7) -eq 0 -and [Convert]::ToBase64String([IO.File]::ReadAllBytes($csv)) -eq [Convert]::ToBase64String($bytes3)) 'a third identical run appends nothing'

        $csv2 = Join-Path $growthDir 'existing.csv'
        $seed = ($WeeklyColumns -join ',') + "`n" + '2026-11-08,1,1,1,1,1,1,1,1,1,1,1,1' + "`n" + '2026-10-04,9,9,9,9,9,9,9,9,9,9,9,9'
        [IO.File]::WriteAllText($csv2, $seed)
        $seedBytes = [IO.File]::ReadAllBytes($csv2)
        $added = Add-WeeklyRows $csv2 $gweeks
        $afterBytes = [IO.File]::ReadAllBytes($csv2)
        $prefixSame = $afterBytes.Length -gt $seedBytes.Length -and [Convert]::ToBase64String($afterBytes, 0, $seedBytes.Length) -eq [Convert]::ToBase64String($seedBytes)
        $afterText = [IO.File]::ReadAllText($csv2)
        & $check ($added -eq 5 -and $prefixSame -and $afterText.Contains('2026-11-08,1,1,1,1,1,1,1,1,1,1,1,1') -and $afterText.Contains('2026-10-04,9,9') -and @($afterText -split "`n" | Where-Object { $_ -like '2026-10-04,*' }).Count -eq 1) 'existing rows stay untouched and only the missing weeks are appended'
        $afterBytes2 = [IO.File]::ReadAllBytes($csv2)
        $again = Add-WeeklyRows $csv2 $gweeks
        & $check ($again -eq 0 -and [Convert]::ToBase64String([IO.File]::ReadAllBytes($csv2)) -eq [Convert]::ToBase64String($afterBytes2)) 'appending to an existing file is idempotent'
    }
    finally
    {
        Remove-Item -LiteralPath $growthDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    # -Growth without -OwnerFilter stops with an error that names the parameter
    $pwshPath = (Get-Process -Id $PID).Path
    $childOutput = (& $pwshPath -NoProfile -File $PSCommandPath -Growth 2>&1 | Out-String)
    $childExit = $LASTEXITCODE
    & $check ($childExit -ne 0 -and $childOutput.Contains('-OwnerFilter')) '-Growth without -OwnerFilter exits non-zero and names the parameter'
    $childOutput2 = (& $pwshPath -NoProfile -File $PSCommandPath -SampleIds 3 2>&1 | Out-String)
    & $check ($LASTEXITCODE -ne 0 -and $childOutput2.Contains('-Growth')) '-SampleIds without -Growth is rejected'

    foreach ($f in $failures) { Write-Host "FAIL: $f" }
    if ($failures.Count -gt 0)
    {
        Write-Host "usage-report self-test FAILED: $($failures.Count) of $($counter.n) checks."
        exit 1
    }
    Write-Host "usage-report self-test passed: $($counter.n) checks."
    exit 0
}

# ------------------------------------------------------------------------------- main

if ($SelfTest)
{
    Invoke-SelfTest
}

if (-not $Growth -and ($OwnerFilter -or $SampleIds -ne 0 -or $AppendWeekly))
{
    Write-Host 'Bad arguments: -OwnerFilter, -SampleIds and -AppendWeekly only apply with -Growth.'
    exit 2
}
if ($Growth -and -not $OwnerFilter)
{
    Write-Host 'Bad arguments: -Growth needs -OwnerFilter <path to a local JSON file with roleInstances, roleSubstrings and locations>.'
    exit 2
}
if ($Growth -and ($SampleIds -lt 0 -or $SampleIds -gt 50))
{
    Write-Host 'Bad arguments: -SampleIds must be between 0 and 50.'
    exit 2
}
if ($Growth)
{
    try
    {
        $now = [datetime]::UtcNow
        $window = Resolve-Window $From $To $now
        $ownerValues = Read-OwnerFilter $OwnerFilter
        $growthCtx = @{ From = $window.From; To = $window.To; OwnerFilter = $ownerValues; SampleIds = $SampleIds }
        foreach ($name in $GrowthKinds) { [void](Get-GrowthKql $name $growthCtx) }
    }
    catch
    {
        Write-Host "Bad arguments: $($_.Exception.Message)"
        exit 2
    }
    if (-not (Get-Command az -ErrorAction SilentlyContinue))
    {
        Write-Host "az CLI not found. Install it, then run: $LoginHint"
        exit 2
    }
    $null = & az account show 2>&1
    if ($LASTEXITCODE -ne 0)
    {
        Write-Host "az is not logged in. Run: $LoginHint"
        exit 2
    }
    $appIdValue = $AppId
    $growthRunner = { param($name, $kql) Invoke-AppInsightsQuery $appIdValue $kql }
    $growthReport = New-GrowthReport $growthRunner $growthCtx $now
    if ($AppendWeekly)
    {
        try
        {
            if (-not $growthReport.weeks.ok) { throw 'the weekly section failed' }
            $appended = Add-WeeklyRows ([IO.Path]::GetFullPath($AppendWeekly, (Get-Location).Path)) @($growthReport.weeks.data | Where-Object { $_ })
            Write-Host "Appended $appended weekly row(s) to $AppendWeekly."
        }
        catch
        {
            Write-Host "-AppendWeekly failed: $($_.Exception.Message)"
            exit 1
        }
    }
    $output = if ($Json) { $growthReport | ConvertTo-Json -Depth 10 } else { Format-GrowthText $growthReport }
    if ($OutFile)
    {
        [IO.File]::WriteAllText([IO.Path]::GetFullPath($OutFile, (Get-Location).Path), $output + "`n", [Text.UTF8Encoding]::new($false))
    }
    Write-Output $output
    $failedGrowth = @($growthReport.Keys | Where-Object { $growthReport[$_] -is [hashtable] -and -not $growthReport[$_].ok })
    exit $(if ($failedGrowth.Count -gt 0) { 1 } else { 0 })
}

if (-not (Get-Command az -ErrorAction SilentlyContinue))
{
    Write-Host "az CLI not found. Install it, then run: $LoginHint"
    exit 2
}
$null = & az account show 2>&1
if ($LASTEXITCODE -ne 0)
{
    Write-Host "az is not logged in. Run: $LoginHint"
    exit 2
}

try
{
    $now = [datetime]::UtcNow
    $window = Resolve-Window $From $To $now
    $internalFile = if ($InternalAgentIdsFile) { $InternalAgentIdsFile } else { Join-Path $PSScriptRoot '../plan/telemetry-internal-agent-ids.json' }
    $internal = Read-InternalAgentIds $internalFile
    if (-not $internal.Found)
    {
        Write-Warning 'plan/telemetry-internal-agent-ids.json is absent: agent operations cannot be split into internal and external.'
    }
    $ctx = @{ From = $window.From; To = $window.To; ExcludeRoleInstance = $ExcludeRoleInstance; ExcludeInstallId = @($ExcludeInstallId); InternalAgentIds = @($internal.Ids); InternalAgentIdsFound = $internal.Found }
    foreach ($name in $QueryBuilders.Keys) { [void](& $QueryBuilders[$name] $ctx) }
}
catch
{
    Write-Host "Bad arguments: $($_.Exception.Message)"
    exit 2
}

$appIdValue = $AppId
$runner = { param($name, $kql) Invoke-AppInsightsQuery $appIdValue $kql }
$report = New-Report $runner $ctx $now
$output = if ($Json) { $report | ConvertTo-Json -Depth 8 } else { Format-ReportText $report $SandboxView.IsPresent }
if ($OutFile)
{
    [IO.File]::WriteAllText([IO.Path]::GetFullPath($OutFile, (Get-Location).Path), $output + "`n", [Text.UTF8Encoding]::new($false))
}
Write-Output $output
$failed = @($report.Keys | Where-Object { $report[$_] -is [hashtable] -and -not $report[$_].ok })
exit $(if ($failed.Count -gt 0) { 1 } else { 0 })
