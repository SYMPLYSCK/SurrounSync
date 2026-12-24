# Writes where bug reports go into a generated .cs file: the Realm server, which keeps each report and posts it to the
# makers' Discord with its own webhook (the worker secret REPORT_WEBHOOK). The webhook's address is never built into the
# connector: a program holding a Discord webhook that uploads a zip of the PC's files is what password stealers look
# like, and Defender flagged the mod for it (GitHub #3 / #7).
# A build sends reports only on the makers' PC: tools/report-webhook.txt (not in git) holds the webhook for
# `npx wrangler secret put REPORT_WEBHOOK`; without it (a build from the public source) nothing is sent.
$Repo = Split-Path $PSScriptRoot -Parent
$HookFile = Join-Path $Repo 'tools\report-webhook.txt'
$Hook = ''
if (Test-Path $HookFile) { $Hook = (Get-Content $HookFile -Raw).Trim() }
if ($Hook -and $Hook -notmatch '^https://(discord\.com|discordapp\.com|ptb\.discord\.com|canary\.discord\.com)/api/webhooks/\d+/[A-Za-z0-9_-]+$') {
    throw "tools\report-webhook.txt doesn't hold a Discord webhook URL (https://discord.com/api/webhooks/<id>/<token>)"
}
$Store = if ($Hook) { 'https://surrounsync-realms.surrounsync-realms.workers.dev' } else { '' }
$Out = Join-Path $env:TEMP 'SurrounSync-ReportTarget.cs'
Set-Content $Out ("namespace SurrounSyncShared { static class ReportTarget { public const string Store = `"" + $Store + "`"; } }") -Encoding ascii
if (-not $Store) { Write-Host "Bug reports: NOT sent automatically (no tools\report-webhook.txt)" } else { Write-Host "Bug reports: sent to the Realm server (it posts them to Discord)" }
$Out
