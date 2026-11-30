# SearXNG

Private search appliance: `https://searxng.diceninjagaming.com` (Traefik,
whitelist-only). Serves the SearXNG GUI, Hermes' `web_search` backend
(`search_backend: searxng`), and fastcrw's upstream.

Upstream docs: <https://docs.searxng.org/admin/settings/settings.html>

## Configuration model

- `settings.yml` is generated from `apps/searxng/configmap-searxng.yaml` and
  **subPath-mounted** — changes never hot-reload. After any ConfigMap change:
  `kubectl rollout restart deployment -n searxng searxng`. Image-tag bumps do
  NOT need this (ArgoCD rolls new pods automatically).
- `use_default_settings` uses the mapping form so engines can be pruned via
  `engines.remove` while inheriting upstream defaults.
- A user `engines:` block with a matching `name` merges over the default
  definition (`update_dict` recursion in `searx/settings_loader.py`): use it
  to flip `disabled: false` and/or override `categories`.
- **Category discipline:** everything in category `general` fires on every
  default search (latency + upstream query-volume flagging — that is what got
  the WAN IP flagged in 2026-09). Add-ons live in `it`, `images`, `movies`,
  `weather`, etc., firing only on their tab or `!bang`. Engines upstream
  categorizes as `general` get a `categories: [it]` (or similar) override.

## Engine inventory (2026-11-30, image 2026.11.29-254cb8159)

Every engine below was live-verified from the cluster's egress IP before
enabling (method: `docs/troubleshooting.md` → SearXNG → engine verification).

### Default search (`general`)

| engine | enabled | notes |
|---|---|---|
| google cse | upstream default | Google results via cse.google.com element endpoint, no API key; CX is a public default |
| duckduckgo | re-enabled 2026-11-30 (PR #79) | removed 2026-09-03 after CAPTCHA blocks; IP flag decayed, upstream fix 2d500cb in image |
| bing | override | upstream disables it (public-instance reliability); works from our IP |
| brave | override | upstream disables it; fix d47cb96 in 2026.11.29 |
| yahoo | override | upstream disables it; engine replay verified |
| mojeek, wikipedia, google news/videos/scholar, others | upstream defaults | inherited |
| google (scrape engine) | upstream-disabled + broken | see troubleshooting: JS wall, upstream #6835. Leave alone; google cse covers it |

### IT tab (19 engines)

microsoft learn, hackernews, huggingface (+ datasets, spaces), npm, gitlab,
gitea.com, alpine linux packages, nuget, nvd, ollama, pkg.go.dev, crates.io,
pi-hole.community, free software directory, lobste.rs, discuss.python.
The upstream-`general` ones carry `categories: [it]` overrides.
Useful bangs: `!nvd` (CVEs), `!pi` (Pi-hole forums), `!alp`, `!nuget`,
`!gitea`, `!fsd`, `!hug`, `!npm`, `!msl`.

### Images / icons / movies / weather / misc

| tab | engines |
|---|---|
| images | google images, devicons, flaticon, iconify, material icons, imgur, public domain image archive, pixabay images (+ upstream defaults) |
| movies | imdb (suggestion API), rottentomatoes, tmdb |
| weather | duckduckgo weather, openmeteo |
| other | goodreads, steam |

## Deliberately NOT enabled (with evidence — do not re-add without re-verifying)

| engine | reason (verified 2026-11-30 unless noted) | revisit when |
|---|---|---|
| startpage | 13/14 public searx.space instances failing; hard-blocks bots | upstream fix lands |
| karmasearch | HTTP 403 to our IP since 2026-09-03 | unknown |
| qwant | DataDome 403 from our IP (engine replay) | upstream/unblock changes |
| google (scrape) | JS redirect wall for everyone (upstream #6835; 8/9 public instances failing) | upstream engine fix + image bump |
| bitbucket | anonymous repo search is an Atlassian login shell | never, effectively |
| codeberg | API search 429 (Codeberg capacity, not a block) | retry later |
| sourcehut | engine endpoint `sr.ht/query/repos` 404s — engine broken upstream | upstream fix |
| giphy | engine scrapes API key from giphy.com HTML; scrape found no key | upstream fix |
| wiki* (books/quote/source/species/University/voyage) | category `general` — six extra calls on every default search for marginal gain | if wanted: override categories to `wikimedia` |
| marginalia | api2 requires an API key (public instances share one) | n/a |
| repology | web search 403 from our IP | unknown |
| mwmbl | works but low value vs per-search cost in `general` | if wanted: recategorize to `it` |

## Verifying engine health

See `docs/troubleshooting.md` → **SearXNG** for the full method (per-engine
loop, fresh-query rule, replay technique, decision order). Quick loop:

```bash
for e in "duckduckgo" "google cse" brave bing mojeek; do
  curl -sS "https://searxng.diceninjagaming.com/search?q=<FRESH REAL QUERY>&format=json&engines=$e" \
    | python3 -c "import sys,json;print('$e:',len(json.load(sys.stdin).get('results',[])))"
done
```

After engine-config changes also verify the **default** search (no `engines=`
pin — pins bypass the disabled flag and lie):

```bash
curl -sS "https://searxng.diceninjagaming.com/search?q=<FRESH QUERY>&format=json" \
  | python3 -c "import sys,json,collections;d=json.load(sys.stdin);print(len(d.get('results',[])));print(collections.Counter(r.get('engine') for r in d.get('results',[]) if r.get('engine')))"
```

## Housekeeping

- **GUI cookie gotcha:** browser Preferences store the enabled-engine set in a
  cookie. After server-side engine changes, GUI → Preferences → **Restore
  defaults**, or the browser keeps searching with its stale saved set.
- Two replicas → two independent in-memory engine-suspension states; a rollout
  restart clears them.
- Valkey caches successful query results — re-testing with a recently-used
  query proves nothing. Always use a fresh query.
- Image policy: pin `docker.io/searxng/searxng:<date>-<sha8>` (matches
  upstream releases). Engine breakage is frequently fixed upstream within
  weeks — bump the image before blaming the network.

## Related

- `docs/troubleshooting.md` → SearXNG (engine triage method)
- `docs/solutions/runtime-errors/searxng-engine-ip-blocking.md` (2026-09-03
  incident, the original pruning rationale)
- `docs/solutions/runtime-errors/metallb-hairpin-networkpolicy-egress.md`
  (in-cluster pods reaching SearXNG via its external FQDN)
