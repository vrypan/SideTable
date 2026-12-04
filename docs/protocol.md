# Protocol compatibility

[Documentation](README.md) · [Protocol snapshot](../PROTOCOL.md) · [Extension snapshot](../EXTENSIONS.md)

`PROTOCOL.md` is the unmodified upstream specification reviewed for this implementation:

- Repository: https://github.com/shazow/apron
- Revision: `29d93608df404229c980c7cf560cbc44facec2f9`
- Protocol version: 11; reviewed 2026-12-03. Upstream document updated 2026-11-28.
- Previous reviewed revision: `74f999d60d85e6610b1ad4690f4ee056d8707773` (2026-11-28). Earlier changes are recorded below and in [the v9 migration](../plans/010-protocol-v9.md).
- License: CC0-1.0 for `PROTOCOL.md`; the upstream MIT license for `EXTENSIONS.md` is reproduced in [third-party notices](../THIRD_PARTY_NOTICES.md). The extension snapshot uses the same current revision: `EXTENSIONS.md` is now an index, and each extension is copied verbatim under [`extensions/`](../extensions/). The 19 replay fixtures remain at `24b36eaba4ea1c6910b16fe43cbb26faab104b77`, with fixture licenses recorded in [third-party notices](../THIRD_PARTY_NOTICES.md).

## Push restructure, webhooks, and account removal: v11 (2026-12-03)

Reviewed `74f999d6` to `29d93608`. The version is now 11. Its breaking changes are all in push (§4.9), which SideTable does not implement, so v11 servers are accepted without a compatibility warning.

| Upstream change | SideTable implementation |
| --- | --- |
| Wire version 11 | Versions 8–11 are reviewed. Other positive numeric versions continue with a compatibility warning. |
| Push restructured: `server.push.<kind>.triggers` replaces `wake`, `vapid_key` replaces `key`, `push_register` sends `triggers` and `subscription_keys`, `badge` becomes the trigger `unread`, results carry `state` and `reason`, and `push_unregister` without `url` removes a whole kind | Not implemented. SideTable never registers for push, and notifies only while connected. |
| `relay` retires | Not implemented, so nothing to remove. A future native push path would need its own Web Push receiver. |
| `webhook` push kind (§4.9.4): signed Standard Webhooks calls carrying records, a short-lived `token`, and frames run from the 2xx response; new trigger `records` | Not applicable. Webhooks are for accounts that run only when called, such as bots; SideTable keeps a connection open. |
| A `user` notification with `new: {}` and `old` removes that account and its records (§3.3.3) | The store forgets the user, their messages, their reactions and reactions to their messages, their memberships and member entries, aliases to or from them, and their read receipts. Replies to removed messages keep `reply_to` and show "Earlier message", as for any message not loaded. |
| Byte-stream transports skip empty lines (§1) | Not applicable: SideTable uses WebSocket only. |
| TypeScript classes for errors, listings, memberships, history, and reactions; editorial changes | No behavior change. Upstream replay fixtures changed only their version fields; the checked-in fixtures stay at `24b36eab`. |

### Read position across devices (§4.6)

Servers may keep each user's latest `read_message_id` and send it to the user's connections, also after a listing. SideTable now uses its own cursor from another device: it moves the saved read position forward (never back), sets the room's unread count to the later messages from others that it holds, and closes delivered notifications for messages up to the cursor. It sends nothing in reply. Cursors that move back, repeat, or belong to other users change nothing here; other users' cursors remain read receipts. On servers that don't relay cursors, read state stays local, as before.

## OAuth sign-in, passkey page, and extensions (2026-11-28)

Reviewed `687605b6` to `74f999d6`. The version stays 10, but v10 itself changed: external sign-in became an OAuth 2.1 profile, which current servers (apron-server-go, apron-server-cloudflare) require.

| Upstream change | SideTable implementation |
| --- | --- |
| External sign-in is OAuth 2.1 with PKCE (§4.12); proposals, `return_url`, and typed external codes are gone | Begin with `{"scheme":"external"}` and read `external.url`. Open it in the default browser with `response_type=code`, `client_id` `chat.sidetable.mac`, `redirect_uri` `chat.sidetable.mac:/signed-in`, an S256 challenge, random `state`, and `resource` derived from the connected address; the page's query is kept verbatim. A matching, unexpired, single-use state redeems `code`, `code_verifier`, `redirect_uri`, and `client_id` on any connection. `access_denied` and other errors end the attempt. Offered on v10 and newer only. `issuer` is not needed because codes are redeemed on the connection. Adding an identity to a signed-in account is not offered. |
| Passkey page (§4.10.1) | SideTable is not an associated app for any RP ID, so it never runs a WebAuthn ceremony. Passkey sign-in and registration begin with `webauthn` and open the begin result's `external.url` through the same OAuth flow, then finish with `action`, `step: finish`, and the code. A begin without a page leaves nothing pending and explains why. RP ID checks and `prf`/`largeBlob` removal apply only to native ceremonies, which are not implemented. |
| `server.labels` | Sign-in headings use "Sign in with <label>", single-line and bounded. |
| `room_set` merges; empty values clear | Edit Room sends `title` (empty when cleared) and `description` only. |
| Tokens go only to the address that issued them (§3.2.1) | Any address change signs out and deletes saved tokens; sign-in links must name the exact normalized address. The public server’s sign-in links name `wss://server.apron.chat/`; a saved `/ws` address from 0.6.1–0.6.2 moves back once, signing out. |
| New messages with no text and no embeds are `invalid_params` | The composer never sends an empty message. |
| Soft line breaks render as hard breaks; rendering both formats is no longer required | Already rendered as line breaks. |
| Reactions keep their first order (§4.7) | Chips follow the earliest position at which each key appeared (log ID, then index within the user's set), kept across removals. |
| `auth` may carry `ext` | Used for `ext:auth_external` only. |
| `ext:auth_external` | One button per option (two or more valid options) under the `labels.external` heading; the choice is sent as `ext.auth_external.prefer` only when listed. |
| `ext:command_list` | Requested when a draft starts with `/`, kept per account for a day. Commands complete on the first line with hint and description; `reply_to`-requiring commands appear only while replying. |
| `ext:markdown` | Tables, strikethrough, task lists, code languages, and soft breaks already matched. `\|\|spoilers\|\|` are hidden until clicked and shown as `[spoiler]` in unrendered previews. Bare `apron:?` links are linked without trailing punctuation when navigation would review them. |
| `ext:bio` may link URLs | Already linked. |
| `ext:oauth`, trusted federation (`ext:remote`, draft), native passkey recipe | Not implemented: SideTable redeems codes on its connection, federation is a draft, and native ceremonies require an associated domain. |
| Editorial changes and the conformance suite | No behavior change. Upstream replay fixtures changed only their version fields; the checked-in fixtures stay at `24b36eab`. |

## Editing, recovery, mutes, and receipts (2026-11-08)

- `ext:editors`: show `edited_by` attribution. Authors can grant/revoke text editing by current mentioned users in the composer and editor. A grantee's save contains only `body.text` and destination IDs; mention lists, format, embeds, reply context, grants, and server attribution are never sent by that path. Saves revalidate the current snapshot, account, and capability. Unknown grant keys/values confer no access.
- History `retry_after`: keep applied pages and the last contiguous checkpoint, apply buffered live records, wait for the cooldown, and retry the refused read with the same bounds. Disconnect and cancellation stop the wait. Hard failures remain failures; the older regression cases now use `internal_error`, matching upstream's conformance clarification.
- Room mutes allow explicit mentions through; global mute and Do Not Disturb still suppress notifications. Replies without an explicit mention remain muted. Push unread counts remain server policy; push registration is still unsupported.
- `ext:settings.read_receipts`: consume delivered read cursors monotonically and show readers below outgoing messages. No receipt is inferred from the setting, room membership, or absence of activity. Cursors are transient, bounded, and cleared on connection/account changes and room removal. Invisible users are not displayed. The server controls which rooms share receipts; `read_cursors: false` continues to suppress outgoing cursors.

The checked-in replay fixture revision is unchanged. New scripted session tests cover the latest rate-limit behavior rather than treating the wire-session fixtures as reducer replays.

## Streaming display (2026-11-03)

Reviewed the streaming changes through `23636cc4`: embeds wait without a URL until the writer starts, then acquire a live URL; writer disconnect ends the text. SideTable renders append text inline after `body.text`, preserving Markdown and applying scalar backspace/form-feed edits only to streamed text. Terminal embeds open a separate, read-only 80×40 output window supporting ANSI colors, attributes, cursor movement, erasure, and scrolling. Saved `output` replaces the live screen from its initial state. Unknown control functions are discarded; no terminal function changes the app or clipboard.

Live GETs use only the chat server's HTTP(S) origin, without cookies, credentials, caches, or redirects. Reconnect responses replace the displayed stream rather than duplicating its prefix. EOF and failure retain displayed content pending the authoritative message snapshot. The waiting state, cancellation, account isolation, malformed UTF-8, and terminal controls have regression coverage. Stream writing is not implemented.

Other changes in this snapshot clarify upload responses and compatibility warnings (existing behavior). The recommendation to preserve first-appearance reaction order is not yet implemented; reaction chips remain sorted.

## Earlier review: v10 at `24b36eab`

Reviewed the v10 protocol, history, schema, extensions, and all 19 replay fixtures at `24b36eaba4ea1c6910b16fe43cbb26faab104b77`.

| Upstream change | SideTable implementation |
| --- | --- |
| Wire version 10 | Versions 8–10 are reviewed. Other positive numeric versions continue with a compatibility warning, once per server/version per app session. Browser sign-in remains available on v9 and newer when advertised. |
| `embed:stream` replaced by `embed:append` and `embed:terminal` | Live append display and passive terminal output windows are supported as described above. Completed append text uses the authoritative message replacement; completed terminal output renders from its saved record. Sending streams remains unsupported. |
| Unknown embed fallback | Use OpenGraph when present; otherwise show the kind, title, and safe URL link. Do not download unknown embeds as files; terminal control handling is confined to the supported terminal renderer. |
| Stale embed IDs rejected on save | Preserve embed IDs on edits; existing changed-message validation rejects a draft after append completion. Server errors remain visible without retrying the save. Removing append/terminal embeds warns about removing hosted content. |
| `@&role` convention | Expand typed role mentions to known current room members with matching roles, on sends and edits. Incomplete member listings cannot resolve members the client does not know. No role completion UI is added. |
| Passkey RP ID validation | Native WebAuthn remains unsupported; browser sign-in can use website passkeys. |
| Extensions | Only version examples and avatar section references changed. |

## Earlier review: `6a3425f` to `b8f2b263`

[shazow/apron#100](https://github.com/shazow/apron/pull/100) adds server metadata, rendering and reaction rules, and publishes `EXTENSIONS.md`, without a version bump.

| Upstream change | SideTable implementation |
| --- | --- |
| Normalized server address is identity | Normalize default ports, percent-encoded unreserved characters, escape case, and dot segments, while retaining distinct paths and queries. Compare existing saved addresses through the same normalization without rewriting credentials or account storage. |
| Live server `title`, `description`, `avatar` | Show current title/avatar in the sidebar and sign-in view, and description on sign-in, with the address always visible when selecting/signing in. Descriptions and welcome text use bounded CommonMark. Missing title falls back to the address; replacement frames remove omitted metadata without dropping content. Avatar loading uses the existing bounded raster-only loader. |
| Text direction | Isolate displayed labels and inline mention names; discard U+202A–U+202E at native text rendering. Keep wire text, identifiers, link targets, and Copy Text source unchanged. Native text paragraphs use natural writing direction. |
| Reaction equivalence and keys | Aggregate and toggle reactions without U+FE0F, counting each user once. Preserve raw records and unrecognized keys in outgoing sets. Unknown keys appear as placeholders with their key on hover. |
| `ext:permissions` | Use typed `write`, `add_members`, and `move_any` with the documented defaults. Commands remain available with `write: false`. Keep legacy guest-posting fallback only when `ext:permissions` is absent. |
| `ext:settings` | Honor read-cursor suppression centrally and hide/disable restricted member/room actions. Count only joined, non-thread private rooms for `private_rooms`. |
| `ext:limits` | Enforce account-scoped cooldowns for write groups, new uploads, and individual read methods. Unsupported or mismatched categories fall back to method cooldowns. Reject locally during cooldown; never silently replay writes. |
| `ext:media` | Gate media origins by capability. Match MIME patterns case-insensitively, using only the most specific limits. Check staged upload type/size before submission and send the same explicit Content-Type on PUT. Avatar and emoji command uploads select their own limits. Image resizing remains server-side. |
| `ext:bio` | Existing bounded plain-text bios already match the definition. |
| `ext:emoji` | Load the catalog on demand in a separate server/account cache. Render known keys in messages, CommonMark descriptions/welcome text, and reactions; preserve code and copyable keys. Animate bounded raster images, honor Reduce Motion, exclude hidden entries from the searchable categorized picker and completion list, and preserve text/placeholder fallbacks for unknown or unavailable keys. |
| `/server` commands and avatar dimensions | Existing slash-command uploads can send the suggested commands. Recommended image dimensions are server-side guidance, not a new rejection rule for clients. |

## Earlier review: `dc137a1` to `6a3425f`

One upstream change, [shazow/apron#99](https://github.com/shazow/apron/pull/99), without a version bump:

| Upstream change | SideTable implementation |
| --- | --- |
| `history` without `room_id` queries the combined log of every room the connection receives. Servers SHOULD support it; others reply `unsupported`, and clients fall back to one request per room. | No change needed. Room-capable servers always receive an explicit `room_id`, for sign-in catch-up and older pages alike. Only servers without the `rooms` capability receive the room-less form, and their single conversation is the combined log. Covered by a session test of request scope with and without `rooms`. A single combined catch-up request would be an optional optimization, not a compatibility requirement. |
| The slice is of the log, not the room; compaction folds memberships per room; the combined log's lower bound is the server's | Editorial for per-room requests, which are the only scoped requests SideTable sends. |

## Earlier review: `75a6149` to `dc137a1`

| Upstream change | SideTable implementation |
| --- | --- |
| Chosen status versus shown presence; optional offline `seen` | Preserve the signed-in user's chosen status from `you`. Display valid current offline timestamps in profiles. Discard stale timestamps on presence transitions and sign-in; never use recorded message authors as presence data. |
| Reject unoffered authentication schemes | Already enforced before authentication/proposal requests, including automatic token and guest sign-in. |
| A.4 share links and security rules | Existing HTTPS sharing, form encoding, first repeated value, unknown-key tolerance, destination review, token restrictions, and explicit token-scheme sign-in remain in place. Message and thread-description links now resolve omitted servers against their source server. Opening a link does not itself send a message or join a room. |
| Room delivery fields survive omission; historical rooms cannot overwrite them | Already implemented and covered by history regression tests. |
| History without `room_id` follows server policy | Room-capable servers receive explicit room IDs. Minimal servers use the unscoped history path and accept returned room IDs. |
| `room_list` user filtering is optional; joins at sign-in need not notify | No reliance on user filtering or initial join notifications: bootstrap obtains a room listing. |
| RTC delivery `null`, sign-in reset, and `refresh_after` replacing `ice_expires` | RTC remains unsupported; no RTC requests or ICE expiry logic exist to migrate. |
| Protocol licensing and editorial/security clarifications | Exact CC0 specification retained locally. Transport and external sign-in URL validation remain enforced. |

## Scope

The snapshot records the reviewed specification, not a claim that every optional capability is implemented. Native WebAuthn ceremonies, push registration, RTC, `ext:oauth`, and the experimental actions extension remain outside this update. External sign-in and the passkey page use the OAuth flow above, returning to `chat.sidetable.mac:/signed-in`. Matching callbacks redeem on the original session; missing, stale, or unknown state is rejected, and callbacks never select a server. Unsolicited HTTPS token links require explicit review and use the `token` scheme. Reviewed wire versions are 8, 9, and 10. Older and newer versions are allowed with a warning; malformed or missing version announcements are rejected. Sending append/terminal streams remains unsupported.

## Future updates

Compare upstream `PROTOCOL.md` against the checked-in snapshot, including changes that do not bump the protocol version. Implement applicable changes, add regression coverage, then replace the snapshot verbatim and update this revision and compatibility record together. Keep fixture provenance separate unless fixtures are also refreshed.

## Compatibility-warning verification

- `make test-core`: 92 tests passed, including authentication on older/newer unreviewed versions, browser sign-in on v11, and rejection of malformed version announcements.
- `make test-app`: 286 tests passed, including warning dismissal, reconnect suppression, and independent warnings for another server or version.
- `git diff --check`: passed.

## V10 verification

- `make test-core`: 90 tests passed, including all 19 upstream replay fixtures, v10 authentication/browser-code sign-in, future-version rejection (subsequently replaced by warning-and-continue behavior), role mentions, and append completion.
- `make test-app`: 282 tests passed, including unsupported-embed presentation and live-embed edit identity, removal, role mentions, and stale-draft rejection. This also built the app.
- Both specification snapshots and all 19 replay fixtures are byte-identical to the pinned upstream files.
- `git diff --check`: passed. No live-server integration, visual inspection, or UI automation was run for this update.

## Previous review verification

- `make test-core`: 70 tests passed, including normalized addresses, reaction equivalence, permission defaults/enforcement, live metadata replacement, private-room limits, and cooldown scope.
- `make test-app`: 205 tests passed, including custom emoji catalog validation, account/catalog invalidation, bounded image concurrency/cache size, animation, native attachments/selection/copying, and completion.
- Both snapshots are byte-identical to the files at the recorded revision.
- Rendered and visually inspected the sign-in preview with server metadata. Custom emoji previews cover messages/reactions and the picker.
- `git diff --check`: passed. No live-server integration or UI automation was run for this update.
