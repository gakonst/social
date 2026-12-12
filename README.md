# social

A query-first CLI for Instagram, Meta Marketing and TikTok for Business.
One Zig binary, no SDKs or intermediary services. Linux and macOS.
The CLI uses fixed storage and returns JSON directly from platform APIs.

## Build and explore

Use Zig **0.15.2**.

```sh
zig build -Doptimize=ReleaseSafe
zig build test
export PATH="$PWD/zig-out/bin:$PATH"
social list
social list insights
mkdir -p state
social ig plan 123 example.json state
```

The example is offline. Replace the example URLs before publishing.
[queries.txt](queries.txt) is the embedded catalog, not an allowlist.
Use `get` for any other supported relative GET route. No leading slash,
version or query string. Give each argument as a separate `key=value`.
Quote field expansions, spaces, and JSON arrays in the shell.

## Connect

Supply tokens via a secret manager or environment, never in argv. Obtain and
renew them through your own developer app. There is no hosted OAuth callback.
Use the least-privileged token for the task; keep write credentials out of
read-only jobs.

| Command | Token | Version override | API |
| --- | --- | --- | --- |
| ig | SOCIAL_IG_TOKEN | SOCIAL_IG_VERSION (v27.0) | [Instagram Login](https://developers.facebook.com/docs/instagram-platform/instagram-api-with-instagram-login/) |
| meta | SOCIAL_META_TOKEN | SOCIAL_META_VERSION (v27.0) | [Facebook Graph and Marketing](https://developers.facebook.com/docs/marketing-apis/) |
| tt | SOCIAL_TT_TOKEN | SOCIAL_TT_VERSION (v1.3) | [TikTok for Business](https://business-api.tiktok.com/portal/docs/accounts-api-overview/v1.3) |

Instagram Login needs a professional account, basic access, and
`instagram_business_content_publish` for publishing. Comments, messaging,
insights and ads have additional permissions and eligibility checks.
For Facebook Login, use `meta pages` to find the linked Instagram account,
then use the Instagram read aliases under `meta`. The Instagram publisher uses
Instagram Login only. Use an advertiser-authorized token for ads; Business
Center and organic access are separate grants. Not all fields or edges are
available for every login, account, media type or API version.

## Query

```sh
social ig me
social ig profile "$IG"
social ig posts "$IG" --all | jq -c '.data[]'
social ig feed "$IG" limit=10
social ig comments "$MEDIA" --all
social ig replies "$COMMENT"
social ig insights "$MEDIA" metric=reach,saved,shares
social ig audience "$IG" period=day since=2026-10-01 until=2026-10-07
social ig inbox "$IG"
social ig messages "$THREAD"
social ig get "$IG/media" 'fields=id,permalink,comments.limit(5){text}' limit=10

social meta ad-accounts
social meta campaigns "act_$AD_ACCOUNT" --all
social meta spend "act_$AD_ACCOUNT" date_preset=last_30d
social meta report "$CAMPAIGN" 'breakdowns=publisher_platform'
social meta get "$AD" 'fields=id,creative{id,name},effective_status'

social tt posts business_id="$BUSINESS"
social tt campaigns advertiser_id="$ADVERTISER" --all
social tt get ad/get advertiser_id="$ADVERTISER" 'fields=["ad_id","ad_name"]'
social tt report advertiser_id="$ADVERTISER" report_type=BASIC data_level=AUCTION_AD \
  'dimensions=["ad_id"]' 'metrics=["spend","clicks"]' start_date=2026-10-01 end_date=2026-10-07
```

Default output is one JSON object. `--all` emits one object per page
(Graph after cursors, TikTok page_info or has_more/cursor). Nested edges
do not paginate automatically. Query them separately. Paging URLs and
access_token fields are removed; output may still contain private content.
Use `set -o pipefail` in scripts: a later page can fail after earlier output.
Nonzero exit means incomplete results. Errors go to stderr.

## Reaction-driven publishing

Maintain a queue of approved assets as in [example.json](example.json).
Use a stable unique key per asset, a topic shared by related assets, a
caption, and one externally fetchable HTTPS image or Reel URL. Keys and
topics are 1–64 ASCII letters, digits, dots, underscores or hyphens.
Keep the queue and state private. Use one durable local state directory
per deployment and one writer per account.

```sh
mkdir -p state && chmod 700 state
social ig plan "$IG" queue.json state
social ig tick "$IG" queue.json state --commit
social ig history "$IG" state
```

Run the tick from your scheduler every few minutes with a process timeout.
No daemon or scheduler is installed. Without `--commit` the tick only plans.
At or after hour_utc the first eligible tick creates a container. Later
ticks check readiness and publish it. No catch-up bursts. Once published,
the next decision waits for the next UTC day and configured hour.

At decision time, sample each unsampled managed post's likes and comments.
Score each topic by the sum of likes plus three times comments, divided by
the sample count plus two, in integer thousandths. Every fifth prior-post
count (including zero) selects the least sampled available topic. Queue
order breaks ties. Used keys never compete again. The policy selects
assets, not generated captions or media. It does not interpret comment
text as instructions. Missing counts halt selection, not count as zeros.
No paid spend is generated by this loop.

**Recovery:** the local journal records intent before sending either POST.
If a response is lost or the process dies mid-write, the next tick stops.
Inspect history, `ig status CONTAINER` and `ig posts ACCOUNT`. Resolve only
after checking the actual remote result. DAY is the integer UTC epoch day
in the pending record. Supply the verified published media ID, or
`not-published` only after ruling out publication. The latter releases the
key for a future attempt. Never delete the journal to retry a write.

```sh
social ig resolve "$IG" state "$DAY" "$VERIFIED_MEDIA_ID" --commit
```

## TikTok video publishing

Use an authorized TikTok Business account with Organic API publishing
and video list access. `BUSINESS_ID` is the account's open ID, **not** an
advertiser ID. Use a queue containing only `reel` URLs accessible to TikTok.
These commands use the same ranking policy as Instagram, but separate
`tt-ACCOUNT.json` journals and locks. The first committed tick submits the
video for publication. There is no implicit private or draft mode.

```sh
social tt plan "$BUSINESS_ID" videos.json state
social tt tick "$BUSINESS_ID" videos.json state --commit
social tt history "$BUSINESS_ID" state
```

Each subsequent tick polls `business/publish/status` using the returned
share ID. A completed upload without a post ID stays pending. An inbox
handoff reports `awaiting_creator`: finish in TikTok, then verify the post.
The CLI never resubmits while pending. After a lost response, inspect
`social tt posts business_id="$BUSINESS_ID"` and use `tt resolve` with the
same arguments as `ig resolve`. Only mark a submission not-published
after verifying it cannot still publish. The next selection samples
likes and comments from `business/video/list` for the exact post ID.
Mocked tests cover this flow; live use requires approved access.

## Other mutations

`post-json` and `delete-json` take a relative path and a JSON object on
stdin. POST sends a JSON body. DELETE encodes the object as query parameters
(use `{}` for none); do not put secrets in these parameters. These are direct API operations, not simulations. They require
`--commit`, do not enforce an ad budget, and never automatically retry.
Do not grant an unattended agent unrestricted write access. Example for
pausing a Meta campaign you control:

```sh
printf '%s' '{"status":"PAUSED"}' | social meta post-json "$CAMPAIGN" --commit
```

## Bounds and tests

All CLI-owned storage is static or stack-based. Zig's HTTP/TLS and JSON
interfaces use fixed-buffer allocators over static arrays, not a general
heap. Single-threaded; request results live until the next exchange.
Limits: 64 parameters, 32 KiB URL, 100 pages, 4 MiB decoded response,
1 MiB mutation body, 4 MiB per queue/journal, 4096 items and 4096 journal
entries. Complex data may exhaust scratch space before byte limits.
Use smaller pages. The transport requires direct HTTPS connectivity.

`zig build test` checks catalog resolution, encoding, HTTP headers against
a loopback peer, paging, policy, atomic storage and deterministic simulation.
The simulation runs the production state transitions against a seeded peer
and journal with response loss, storage faults, restarts and processing
delays. It replays every seed and compares the sequence of persisted states.
Tests need neither live credentials nor platform writes.


### Offline CLI checks

Run `zig build integration` with Python 3 (standard library only), or run
`zig build test` for both Zig and integration tests. The test build uses a
separate entry point restricted to a loopback port and a fixed clock.
The installed CLI has neither override. The harness supplies dummy tokens
and temporary directories, not your environment or account state.

It runs each catalog alias as a subprocess and checks the route, parameters,
headers, response and exit status. Scripted sequences exercise pagination,
mutations, photo and Reel publication, reaction-based ranking, and recovery
after lost responses. Each tick starts a new process. Any unexpected HTTP
request fails the test. Fixtures check the client contract, not whether a
platform has granted your app a scope or still accepts a field.

### Signed-in browser transport

`social ig web` is a bounded, one-step driver for a host with an Instagram tab.
The host passes JSON on stdin with `url`, an English accessibility `snapshot`
and, when needed, the exact `caption`. No login cookie is sent to the CLI.
The command prints a metric record or one JSON action for the host to perform.
It does not control a desktop or launch a browser by itself.

    social ig web profile HANDLE < profile.json
    social ig web insights MEDIA_ID < insights.json
    social ig web compose HANDLE verify < composer.json
    social ig web compose HANDLE share --commit < composer.json

Hold an exclusive tab, verify profile ownership, then use fresh snapshots for
`new post media crop portrait next cover sound next caption verify`. In each
native file picker, use `social ig web picker FOLDER FILE select` then `open`
on the refreshed sheet. Provide only the Instagram sheet, not other windows.
The host verifies the staged files, album, exact origin, names, and ownership.
Check that the original audio is on. The English editor may truncate long
captions: the check compares the visible prefix and character count, so retain
the original text in the host. Reserve the post durably before calling share.
Reconcile every submission against the actual permalink; never retry an
uncertain write. The browser bridge is separate from the Graph queue.

For Graph Reels, optional `cover_url` (HTTPS) and `share_to_feed` (boolean)
are passed through on creation. Omission preserves platform defaults.
