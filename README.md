# Bonfire RSS: an extension architecture walkthrough

`bonfire_rss` is a small but complete Bonfire Social extension: it adds a feed preset, two header components, an import source, background jobs, subscriptions, and tests without adding a database schema or a route. This write-up follows those seams so you can reuse them in your own extension.

This extension **imports** external RSS/Atom feeds. Bonfire's separate outbound RSS/Atom feeds for profiles and public feed presets are documented in [`docs/user_guides/rss.md`](../../docs/user_guides/rss.md).

## What it does

- Adds `/feed/rss`, the **External feeds** preset, listing imported posts tagged `#rss` and excluding likes, votes, follows, and requests.
- Puts an RSS menu in that feed's header with **Add an RSS feed**, **Manage my feeds**, and **Export a circle's feed**. The add/edit form accepts an RSS or Atom URL or feed, requires one of the subscriber's own circles, offers a small filter-rule generator (action, field, phrase), bot authorship, and fetch interval.
- Stages each entry, then imports it in an Oban job with its title, markup, source link, and original publication date. Existing canonical links and entries rejected by the subscription's filter rules are skipped before any post job is queued. Each post uses the `"private"` boundary addressed to that circle (and to the subscriber when the bot is the author).
- Always keeps header subscriptions in sync for the signed-in user; the default interval is daily (1,440 minutes). The generic importer's link picker cannot supply a circle, so RSS imports there fail closed with the circle-required error; use `/feed/rss` to subscribe.
- Can publish through one instance-wide `RSS bot` service character instead of the subscriber, and persists that choice for later syncs.
- **Manage my feeds** lists the person's RSS feeds with their fetched status and imported count, and a gear button opens an inline editor for circle, rules, bot setting, interval, **Fetch recent titles**, **Fetch authors**, **Sync now**, and **Stop syncing**. The preview lists titles/authors/categories with quick rule buttons (`+ Title rule`, `+ Author rule`, and category-name rules); **Fetch authors** reuses the current preview and reads article pages for missing authors and categories (JSON-LD `articleSection`, `article:section`, or `rc.section`), with a nearest-title-neighbor fallback for categories when page metadata is unavailable. Imported posts record their source feed so counts work for both user-authored and bot-authored imports.
- **Export a circle's feed** lists the person's own circles with Copy/Open links for signed RSS and Atom URLs. `/rss/circles/:circle_id/feed.:format` serves only the circle owner (via signed `rss_circle` token or session), using `FeedLoader` with `subject_circles` so post boundaries still apply. Tokens are bearer credentials; rotating subscription links in settings invalidates them.

The main flow is:

```text
URL → detect/fetch → Floki parse → staged files → Oban materialize job
    → one job per entry → publish_imported/3 → #rss post → /feed/rss
                                      ↘ per-user subscription → later syncs
```

## Architecture map

Bonfire extensions are Mix dependencies, not plugins loaded from arbitrary directories. [`mix.exs`](mix.exs) names the `:bonfire_rss` OTP app, enables the Surface compiler, and loads dependency declarations through `Mess`; [`deps.git`](deps.git) needs only three Bonfire dependencies:

```elixir
bonfire_common = "https://github.com/bonfire-networks/bonfire_common"
bonfire_ui_common = "https://github.com/bonfire-networks/bonfire_ui_common"
bonfire_posts = "https://github.com/bonfire-networks/bonfire_posts"
```

During development, the app root's `config/current_flavour/deps.path` maps `bonfire_rss = "extensions/bonfire_rss"`. The flavour's `config/current_flavour/deps.git` also carries a `bonfire_rss` entry so the flavour declares it as a dependency; use the appropriate repository URL when distributing your own extension.

| File | Layer | Responsibility |
| --- | --- | --- |
| [`lib/integration.ex`](lib/integration.ex) | Extension identity | `Bonfire.Rss` uses `declare_extension/2` to contribute the name, icon, description, and default navigation. It also exposes `repo/0`. |
| [`lib/runtime_config.ex`](lib/runtime_config.ex) | Runtime configuration | Implements `Bonfire.Common.ConfigModule`; configures HTML sanitising and contributes the `:rss` feed preset, including `page_header_aside`. |
| [`lib/filter.ex`](lib/filter.ex) | Domain rules | Pure structured rule parser and entry matcher (action, field, phrase); normalizes legacy include/exclude rules; no Repo, LiveView, Oban, or localisation dependencies. |
| [`lib/import/rss.ex`](lib/import/rss.ex) | Domain/import framework | Implements `Bonfire.Common.ImportModule`: link detection, fetch, parse (including RSS/Atom categories), staging, materialization/filtering, metadata recording, and `perform_import/3`. |
| [`lib/feeds.ex`](lib/feeds.ex) | Feed manager domain | Lists a person's RSS feeds with parsed circle/rules/bot/interval and accurate imported counts; updates/stops subscriptions; records `imported_from`/`imported_for` on posts and initial `last_fetched`. |
| [`lib/feed_export.ex`](lib/feed_export.ex) + [`lib/web/routes.ex`](lib/web/routes.ex) | Outbound circle export | Signs circle-scoped `rss_circle` URL tokens, validates circle ownership, and registers the extension route `/rss/circles/:circle_id/feed.:format`. |
| [`lib/web/views/export_feed_controller.ex`](lib/web/views/export_feed_controller.ex) + [`lib/web/views/export_feed_view.ex`](lib/web/views/export_feed_view.ex) + templates | Outbound circle export | Loads a circle's boundary-filtered posts via `FeedLoader` and renders RSS/Atom through core entry templates. |
| [`lib/bot.ex`](lib/bot.ex) | Domain identity | Gets or creates the single `RSS bot` service character on first use. It has no account, cannot sign in, and is unlisted. |
| [`lib/web/rss_live_handler.ex`](lib/web/rss_live_handler.ex) | Web events | Shared `Bonfire.Rss.LiveHandler` for namespaced events: `subscribe`, `update_feed`, and `delete_feed`, including authentication, circle/filter validation, resubmission preservation, and error flash messages. |
| [`lib/web/components/rss_subscribe_button_live.ex`](lib/web/components/rss_subscribe_button_live.ex) + [`.sface`](lib/web/components/rss_subscribe_button_live.sface) | Stateless Surface UI | Renders the collapsed RSS menu with add/manage/export modals, feed list, edit forms, status/count text, signed circle export links, and interval options. |
| [`lib/web/components/rss_rule_builder_live.ex`](lib/web/components/rss_rule_builder_live.ex) + [`.sface`](lib/web/components/rss_rule_builder_live.sface) | Stateless Surface UI | Alpine-powered structured filter-rule generator reused by the add and edit modals; listens for quick rules dispatched from the feed preview. |
| [`lib/web/components/rss_feed_preview_button_live.ex`](lib/web/components/rss_feed_preview_button_live.ex) + [`.sface`](lib/web/components/rss_feed_preview_button_live.sface) | Stateful Surface UI | Fetches up to 20 recent entries, enriches missing authors from article metadata on request, and queues an immediate sync from inside an open modal. |
| [`lib/web/components/rss_feed_preview_live.ex`](lib/web/components/rss_feed_preview_live.ex) + [`.sface`](lib/web/components/rss_feed_preview_live.sface) | Stateless Surface UI | Shows fetched titles/authors/categories with quick `+ Title/Author/Category: <name>` buttons that append editable rows to the rule generator; it never emits an empty category rule. |
| [`lib/migrations.ex`](lib/migrations.ex) | Data boilerplate | Empty generated migration helper. This feature stores posts and subscriptions through existing extensions, so it defines no schema or migration of its own. |

`config/runtime.exs` calls `Bonfire.Rss.RuntimeConfig.config/0`; the `ConfigModule` behaviour also makes runtime configuration discoverable at application startup. There is no new Bonfire Settings form: the extension's setting is OTP config populated from `BONFIRE_RSS_SANITISE`.

## The import pipeline, piece by piece

### 1. Detection and staging

`detect_link/2` gives a direct `application/rss+xml` or `application/atom+xml` answer score 100. A web page's declared alternate feeds receive score 90. `stage_link/2` validates an HTTP(S) URL and fetches through `Bonfire.Common.HTTP`; `stage/1` also permits a local file, which makes parser tests simple.

`Floki.parse_document!/1` handles both RSS and Atom. Staging writes `items_index.term` plus one `items/<n>.term` file per importable entry, then schedules staging-directory cleanup. Materialization and jobs therefore read small files instead of parsing the whole feed again. The current implementation reads the initial feed body whole into memory, and an already imported link is skipped rather than updated.

### 2. From item options to persistent bot authorship

The staged item declares this real option:

```elixir
[%{key: :as_bot, label: l("Publish as a bot instead of you"), default: false}]
```

The rest of the chain is easy to miss because it crosses framework boundaries:

1. `Import.queue_import/6` records ticked option names in its materialize-job args.
2. The framework's private `option_flags/4` matches those names against options actually offered, producing `as_bot: true` and leaving out options the user was not offered.
3. `materialize/3` turns that into `%{"dir" => dir, "n" => n, "as_bot" => true}` for each entry job.
4. `perform_import/3` selects `Bot.user()` instead of `opts[:current_user]`, then calls `Bonfire.Posts.publish_imported/3`.
5. `Import.keep_importing/4` persists the remaining options on the user's subscription. `Subscriptions.sync/1` later converts the saved strings back to existing atoms and passes them to `import_staged/3`, so every sync replays `as_bot: true`.
6. The circle chosen in the form is sent as `to_circles: [circle_id]` to `Import.stage_link_or_detect/3`, which keeps it in `staged[:stage_options]`; `materialize/3` revalidates ownership against the subscriber and carries it in each job's args; `perform_import/3` passes `boundary: "private"` and `to_circles: [...]` to `publish_imported/3`. When the bot is author, the subscriber is added as a `participate` recipient so they can still read the imported posts.

The header always adds `"keep_importing"` in `ticked_keys/2`; it adds `"as_bot"` when checked or already set on the same-link subscription. Publishing itself appends the entry's source link and `#rss`, and `publish_imported/3` backdates the object and records its canonical URL.

### 3. Per-subscription filtering

`Bonfire.Rss.Filter` parses structured rules `%{"rules" => [...]}` (and still accepts the earlier free-text `%{"include" => [...], "exclude" => [...]}` shape for stored subscriptions). Each rule is a JSON-safe `{"action", "field", "value"}` map: action `skip` or `include`; field `any`, `title`, `text`, `author`, `link`, or `category`; one literal phrase. Blank rules are ignored, duplicates collapse case-insensitively, rules cap at 25 and phrases at 1,000 UTF-8 bytes. `any` searches title, stripped text, author, URL, and categories; `text` searches HTML-stripped summary/body; `category` searches parsed RSS `<category>` text and Atom `<category term/label>` values. Markup uses `Floki.parse_document/1` and `Floki.text/1` only; plain fields are not HTML-decoded again.

The modal's Alpine rule generator adds editable rows with action/field selects and a phrase input. The handler reads the parallel `filter_actions[]`, `filter_fields[]`, and `filter_values[]` arrays, validates before fetch, and returns localized flash errors. Skip rules are ORed and win; include rules are ORed and require at least one match when present. Rules travel in `stage_options[:filter]` and persist/replay through `keep_importing/4` and `Subscriptions.sync/1`. In `materialize/3`, already-imported canonical URLs are partitioned first; with no rules the index-only fast path runs without reading item files; with rules each candidate item file is read and `Filter.decision/2` either imports it or counts it in an aggregate excluded/not-included skip line. Filtered entries create no job, post, or canonical-URL record, so relaxing rules can reconsider still-offered entries on a later sync or resubmission. Invalid persisted rules return an error and queue no item jobs (sync ignores the return value, matching core's existing import-changes contract).

Resubmitting the same link updates its circle and rules while preserving its interval and existing bot setting from the ownership-checked subscription; to turn bot publishing off, stop syncing the feed first.

## How it was built

The implementation follows [`docs/building/create-a-new-extension.md`](../../docs/building/create-a-new-extension.md):

1. **Generate the skeleton** with `just mix bonfire.gen.extension bonfire_rss`, keeping the conventional Mix, integration, runtime-config, support-case, and licence files.
2. **Declare dependencies and enable the extension** in the flavour's dependency files and `config/current_flavour/deps.path`. A local directory alone does not register it with Mix.
3. **Declare integration and runtime config** with `declare_extension/2` and `Bonfire.Common.ConfigModule`. Add only extension-owned config; reuse existing repositories and contexts.
4. **Register the feed preset** with a plain filter map. The loader validates it as `FeedFilters`, while `bonfire_social` does not need to reference this extension.
5. **Implement the import behaviour**, starting with pure staging/materialization, then the Oban-performed `perform_import/3` callback and subscription options.
6. **Add stateless components and one shared LiveHandler**. `use Bonfire.UI.Common.Web, :stateless_component` supplies Surface helpers; the handler uses `:live_handler`.
7. **Wire the existing feed route and settings page**, then exercise the complete flow rather than introducing a parallel page.
8. **Add backend and LiveView tests** before manual verification, using local fixtures and mocked HTTP.

### Decisions and rejected alternatives

| Decision | Why this shape |
| --- | --- |
| Preset `assigns: page_header_aside` | `FeedsLive` already merges preset assigns and its layout renders these components. Editing `FeedsLive` or `FeedDetailsButtonLive` would couple generic social UI to RSS. |
| `filters: %{tags: ["rss"], time_limit: 0}` | The existing tag filter expresses exactly the desired query. A `base_query_fun` would duplicate feed machinery and also prevent the preset from being saved as a custom feed in `FeedsLive`. |
| Per-user subscriptions | Ownership and **My feeds** stay meaningful. The framework's `scope: :instance_wide` path is restricted to instance block-list imports, not RSS posts. |
| Bot choice as item options | Reuses validated `option_flags/4`, job args, and subscription persistence instead of adding a parallel setting or a second import operation. |
| Circle as the import boundary | `publish_imported/3` gets `boundary: "private"` and `to_circles: [...]`, matching the composer's `toggle_audience_circle` invariant. The circle rides `stage_options`, is required at staging and revalidated at materialization, and the bot case grants the subscriber `participate`; no circle means no import. Generic link picker and legacy circle-less subscriptions fail at staging. |
| Structured rules in `stage_options.filter` | Small field/action generator avoids free-text syntax; skip/include OR semantics match the approved v1 design; materialize gate keeps filtering before jobs/posts/dedupe with no core edits and preserves the no-filter fast path. Legacy free-text filters still parse. |
| Reuse `/settings/user/import` for non-RSS imports; RSS gets its own manager modal in the header | The RSS manager adds accurate counts (including bot-authored posts), feed-source metadata, and inline circle/rules/bot/interval editing without changing core settings UI or adding a route. |
| `Floki` + small RFC 822 parser | Floki already parses the XML/HTML shapes needed here. `DatesTimes.to_date_time/1` handles ISO 8601 but not RSS `pubDate`, so `rfc822_date/1` normalises it to ISO first instead of adding a date dependency. |

The feed/header connection is only configuration:

```elixir
page_header_aside: [
  {Bonfire.Rss.Web.RssSubscribeButtonLive, []}
]
```

The modal submits a Module:event string, while the handler—not the component—owns authorisation:

```elixir
form_opts={%{"phx-submit" => "Bonfire.Rss:subscribe"}}

with %{} = user <- current_user_required!(socket),
     {:ok, circle_id} <- chosen_circle_id(user, params),
     {:ok, rules} <- filter_rules(params),
     settings <- existing_settings(user, link),
     {:ok, staged} <-
       Import.stage_archive(
         :rss,
         {:url, link},
         [to_circles: [circle_id]] ++ Filter.stage_options(rules)
       ),
     {:ok, _job} <-
       Import.queue_import(
         user,
         staged,
         [:items],
         ticked_keys(params, settings),
         preserved_fields(settings),
         []
       ) do
```

`Bonfire.UI.Common.LiveHandlers` splits `"Bonfire.Rss:subscribe"` and delegates `"subscribe"` to `Bonfire.Rss.LiveHandler`, so any component can reuse the event without defining its own callback.

## Testing the extension

The suite contains **59 tests**: [`test/filter_test.exs`](test/filter_test.exs) has **15** pure rule tests; [`test/import/rss_test.exs`](test/import/rss_test.exs) defines `Bonfire.Rss.ImportTest` with **29 backend tests** using `Bonfire.Rss.DataCase`; [`test/web/rss_subscribe_test.exs`](test/web/rss_subscribe_test.exs) defines `Bonfire.Rss.Web.SubscribeTest` with **15 UI tests** using `Bonfire.Rss.ConnCase`. Backend and UI suites use `async: false`; they mock HTTP and drain shared background work.

- Filter coverage: structured parsing/blank handling/case-insensitive dedupe, malformed fields/actions, rule and phrase caps, legacy include/exclude compatibility, skip precedence, include OR, per-field matching including categories, markup/entity handling, no-filter fast path, string-keyed options, invalid persisted rules, all-filtered subscriptions, resubmission, and sync replay. Preview/manager coverage: imported counts for user/bot posts, last-fetched tracking, editing feed circle/rules/bot/interval, stopping sync, preview title/category fetching, article-page author and category enrichment, nearest-neighbor category suggestions, no empty category quick rules, and sync queuing.
- Backend coverage: RSS/Atom staging and category parsing, CDATA/entities, time zones and missing dates, GUID and alternate-link selection, invalid inputs, detection scores, stage-link circle requirement, materialized jobs, strict circle validation, bot args, canonical-link deduplication, `#rss` feed filtering, circle-only visibility, daily subscriptions, persisted bot authorship, sync circle replay, and legacy circle-less sync refusal.
- UI coverage: collapsed RSS menu with theme icons (no emoji), manage-feed status/count and edit gear, preview fetching and quick-rule markup, fetch-authors enriching authors/categories, sync-now control, signed circle export links, circle-feed RSS/Atom serving and ownership/token checks, bot publishing from the add modal, circle ownership checks, rule-generator markup, filter validation and persistence, preservation of interval/bot settings on resubmission, a useful fetch error with no subscription, and imported entries appearing after a fresh `/feed/rss` visit.
- [`test/fixtures/feed_rss.xml`](test/fixtures/feed_rss.xml), [`feed_atom.xml`](test/fixtures/feed_atom.xml), and [`page.html`](test/fixtures/page.html) make parsing deterministic. `Tesla.Mock.mock/1` serves those bodies only at the expected test URL and returns 404 elsewhere.

Imports have two job levels: the first materializes the staged import and creates the subscription; recursive jobs publish entries. Drain the whole queue before asserting either result:

```elixir
assert %{success: _, failure: 0} =
         Oban.drain_queue(queue: :import, with_recursion: true)
```

The UI's feed contents also load after mount. Its `wait_for/3` helper renders, checks for text, then retries up to 50 times with `Process.sleep(100)` rather than sleeping once and hoping the work finished. Drain Oban for database assertions; poll LiveView for rendered assertions.

From the app root, `test/test_helper.exs` calls `Bonfire.Common.Testing.configure_start_test(migrate: true)`, which creates/migrates the test database and configures ExUnit and the SQL sandbox. The build/test/manual workflow used for this extension is:

```sh
MIX_ENV=dev FLAVOUR=community just mix compile
MIX_ENV=test TEST_UI_ASYNC=no mix test extensions/bonfire_rss/test/filter_test.exs extensions/bonfire_rss/test/import/rss_test.exs extensions/bonfire_rss/test/web/rss_subscribe_test.exs
FLAVOUR=community SERVER_PORT=4010 just dev
```

The last command serves the community flavour at `http://localhost:4010`; sign in, open `/feed/rss`, subscribe to a public test feed, and inspect **My feeds** and `/settings/user/import_status`.

## Gotchas and lessons learned

- **CDATA markers can survive parsing** — `first_text/2` calls `unmarshal_cdata/1` in [`lib/import/rss.ex`](lib/import/rss.ex). Mochiweb keeps markers around text-only CDATA (such as titles), though it drops them around markup.
- **RFC 822 is not ISO 8601** — `rfc822_date/1` maps month and zone names, adds missing seconds, and only then calls `DatesTimes.to_date_time/1`. Invalid dates become `nil`.
- **Backdated imports need `time_limit: 0`** — [`lib/runtime_config.ex`](lib/runtime_config.ex) disables the normal 30-day default. Otherwise old feed entries import successfully but remain outside the preset's time window.
- **Plain text and markup need different entity handling** — `plain_text/2` decodes titles/authors so storage does not escape `&amp;` a second time; bodies stay markup for the sanitiser. The integration test confirms a stored title is HTML-escaped once (`Script Dependencies &amp; Third Parties`) and decodes back to the original.
- **Submitting does not create a subscription synchronously** — subscription creation happens inside the materialize Oban job. Drain recursively before querying it, and poll when asserting asynchronously rendered feed content.
- **Module:event strings pass the guest guard** — `Bonfire.UI.Common.LiveHandlers` permits a binary event containing `:` before delegation. `current_user_required!(socket)` in [`lib/web/rss_live_handler.ex`](lib/web/rss_live_handler.ex) is therefore a security boundary, not optional decoration.
- **`l/1` in `RuntimeConfig` runs at boot** — config strings are evaluated under the default locale. Bonfire relocalises known display keys such as `name`, `description`, and `feedback_title` at display time; do not assume boot-time `l/1` alone provides per-request translation.
- **Header aside order is significant** — the layout renders the list in order, and `FeedsLive.configure_widgets/1` appends **About this feed**. Here the order is the RSS menu, then details; its heading code removes old details buttons before rebuilding to avoid duplicates.
- **Imported count needs metadata** — `publish_imported/3` alone only stores the canonical URI. RSS also records `imported_from` (feed link) and `imported_for` (subscriber) on each post's `extra_info`, and sets `last_fetched` on the subscription from the first item job, so the manager and core kept-link rows show real counts including bot-authored posts.
- **Preview does not stage** — `RssImport.preview/1` reuses the same URL validation, HTTP client, and parser as staging, filters to importable entries, and returns up to 20 titles/authors/categories/URLs without creating files or jobs. `RssImport.add_details/1` fetches article pages for entries missing an author or category and extracts JSON-LD or meta metadata with a small bounded worker pool; missing categories fall back to the nearest title-neighbor among preview entries that already have a category. Quick preview buttons dispatch an Alpine event to the matching rule builder id, adding an editable rule row without a server round trip; quick rules with an empty value are ignored. Header/menu controls use theme Iconify icons (`ph:`), not emoji.
- **Export tokens are bearer credentials** — circle export URLs use the core `URIAuthToken` with scope circle id and feed name `rss_circle`; ownership is checked again at request time and FeedLoader applies boundaries. Resetting subscription links in settings invalidates old export URLs; there is no per-circle token revocation UI yet.
- **Circle is required at staging and materialization** — `stage_link/2` refuses a link with no non-empty `to_circles` before fetching, so the generic link picker shows the error and a legacy subscription saved without a circle returns an error on sync; uploaded files use `stage/1` and still fail closed in `materialize/3`.
- **Filtering is evaluated only after canonical dedupe** — `materialize/3` partitions imported URLs first, then applies rules; with no rules it keeps the index-only fast path and never opens item files. Filtered entries are not imported or recorded, so a later sync/resubmit can admit them while the publisher still lists them. Categories come from RSS `<category>` text and Atom `<category term/label>` attributes during staging.
- **Legacy filter rules are normalized** — stored `%{"include" => [...], "exclude" => [...]}` maps still parse into `include`/`skip` rules on field `any` with the old field limits; new UI submissions use `%{"rules" => [...]}` with the 25-rule / 1,000-byte limits.
- **Sync ignores materialize errors** — core `Subscriptions.import_changes/6` ignores `import_staged/3` errors; invalid persisted rules fail closed with zero jobs, and the subscription remains saved.
- **Registration is per flavour** — check both `config/current_flavour/deps.path` for local development and the flavour's `deps.git` for dependency declaration when an extension does not appear.

## Try it, then build your own

1. Register and compile the extension, then run the dev command above.
2. Visit `/feed/rss`, open the RSS menu, add an RSS/Atom URL with a circle, optional rules, bot authorship, and interval, or use **Manage my feeds** to edit, preview recent titles, sync now, or stop existing feeds.
3. Open `/settings/user/import` to change the interval, sync now, or stop syncing. Stopping leaves already imported posts in place.
4. Optionally set `BONFIRE_RSS_SANITISE` to `strict`, `page`, `unsafe`, or the default `imported`. Treat `unsafe` as trusting the feed's HTML completely.

To adapt the architecture:

- [ ] Generate a conventional extension and register it in the active flavour.
- [ ] Put identity in `integration.ex` and extension-owned runtime defaults in a `ConfigModule`.
- [ ] Prefer an existing feed filter and `page_header_aside` over editing generic feed UI.
- [ ] Implement `Bonfire.Common.ImportModule` when the import picker, Oban status page, and subscriptions should come for free.
- [ ] Pass durable per-item choices through declared options; authorise every event in its LiveHandler.
- [ ] Reuse existing routes/settings where their ownership model already fits.
- [ ] Test parsing separately, then drain Oban and test the complete UI flow.

Useful repository docs:

- [`docs/building/create-a-new-extension.md`](../../docs/building/create-a-new-extension.md) — generation, local registration, and distribution.
- [`docs/building/add-an-extension-settings.md`](../../docs/building/add-an-extension-settings.md) and [`docs/topics/SETTINGS_SYSTEM.md`](../../docs/topics/SETTINGS_SYSTEM.md) — settings declarations, scopes, and UI.
- [`docs/building/HOWTO_add_feed_preset.md`](../../docs/building/HOWTO_add_feed_preset.md) — feed filters, permissions, and assigns.
- [`docs/building/routing.md`](../../docs/building/routing.md) — adding a route when reuse is not enough.
- [`docs/user_guides/rss.md`](../../docs/user_guides/rss.md) — Bonfire's outbound RSS/Atom feeds.

Framework references for deeper reading: [`deps/bonfire_common/lib/import/import.ex`](../../deps/bonfire_common/lib/import/import.ex), [`deps/bonfire_common/lib/modularity/extension_behaviours/import_module.ex`](../../deps/bonfire_common/lib/modularity/extension_behaviours/import_module.ex), [`deps/bonfire_social/lib/import/subscriptions.ex`](../../deps/bonfire_social/lib/import/subscriptions.ex), [`deps/bonfire_ui_social/lib/views/feeds/feeds_live.ex`](../../deps/bonfire_ui_social/lib/views/feeds/feeds_live.ex), and [`deps/bonfire_ui_common/lib/web.ex`](../../deps/bonfire_ui_common/lib/web.ex).

## Copyright and License

Copyright (c) 2025 Bonfire Contributors

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as
published by the Free Software Foundation, either version 3 of the
License, or (at your option) any later version.

This program is distributed in the hope that it will be useful, but
WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
Affero General Public License for more details.

You should have received a copy of the GNU Affero General Public
License along with this program.  If not, see <https://www.gnu.org/licenses/>.
