# SurrounSync Realms backend

A small Cloudflare Worker that keeps each Realm's newest world between sessions and decides who hosts.
- **D1** (database): Realms, members, invites, the host lease, the generation list.
- **R2** (storage): the world files (`realms/<id>/world/<gen>`). Characters stay on each player's PC.

Players never touch this. Their SurrounSync bridge talks to it.

## One-time setup (about 10 minutes)

1. Create a free account at https://dash.cloudflare.com/sign-up. Use it only for SurrounSync.
2. In the dashboard, open **R2** and click **Enable R2**. It may ask for a payment method even on the free plan.
   The free amount should be far more than Realms need. Check the current limits at https://developers.cloudflare.com/r2/pricing/.
3. In this folder:
   ```
   npm install
   npx wrangler login
   npx wrangler d1 create surrounsync-realms
   ```
   Copy the `database_id` it prints into `wrangler.toml` (it replaces the zeros).
4. Make the storage bucket and the tables, then publish:
   ```
   npx wrangler r2 bucket create surrounsync-realms
   npm run db:remote
   npm run deploy
   ```
   `deploy` prints the address, for example `https://surrounsync-realms.<you>.workers.dev`. The mod's bridge
   needs that address; nothing else is secret.
5. Check it: open `https://surrounsync-realms.<you>.workers.dev/v1` in a browser. It shows
   `{"service":"surrounsync-realms",...}`.

## Local test

```
rm -rf .wrangler/test-state && npm run db:local
npx wrangler dev --local --port 8787 --persist-to .wrangler/test-state --var LEASE_SECONDS:3
python -I test/test_api.py           # in a second terminal
```

## API (all under /v1; JSON unless noted)

Auth header for member calls: `Authorization: Member <member_id>:<key>`.

| Call | Who | What |
|---|---|---|
| `POST /realms` | anyone (5/day/IP) | create; returns code, owner member id + key |
| `GET /realms/<code>` | member | name, newest generation, who is hosting, members |
| `PATCH` / `DELETE /realms/<code>` | owner | rename / delete everything |
| `PUT /realms/<code>/rules` | owner | the game rules every host plays by (`{"rules": "pvp off players 4 ..."}`); `GET` and the heartbeat return them |
| `POST /realms/<code>/lease` | member | claim the host lease. 200 = you host; 409 = someone does (their SteamID) |
| `POST .../lease/heartbeat`, `DELETE .../lease` | host (`X-Lease-Token`) | keep (every ~60 s; it expires after 120 s) / release |
| `PUT .../world/<gen>` | host (`X-Lease-Token`, `X-Sha256`) | upload generation head+1 (binary, ≤16 MB); the last 10 are kept |
| `GET .../world`, `GET .../world/<gen>`, `GET .../generations` | member | download newest / a kept one / list |
| `POST .../invites` | member | one-time invite code, valid 7 days |
| `POST /invites/redeem` | invitee (20/h/IP) | invite → member id + key |
| `POST .../key` | member | new key (the old one stops working) |
| `POST /recover` | anyone (6/h/IP) | start a Steam sign-in for a lost key; returns `{state, expires_in}` (5.5 min, one use) |
| `POST /recover/finish` | holder of the state (30/h/IP) | `{state, openid, have}`: Steam's OpenID 2.0 answer, checked with Steam. A new key for each invited membership of that SteamID (skipping `have` and ones hosting right now): `{steam_id, realms, hosting}` |
| `DELETE .../members/<id>`, `POST .../members/<id>/owner` | owner (or yourself to leave) | remove / hand over ownership |
| `GET /motd` | anyone | the message of the day (`{"id": null}` when none); every bridge asks every minute (0.14.2 and older: every 10 min) |
| `PUT` / `DELETE /motd` | admin (`Authorization: Admin <token>`, 30/h/IP) | set (`{"text": "...", "hours": 48}` or `"minutes": 30`, 1-500 characters, the expiry optional, not both) / clear. Only exists once the `MOTD_TOKEN` secret is set; `tools/motd.ps1` does all of it |

Message of the day, once: `tools\motd.ps1 -Setup` (makes `tools\motd-token.txt`, not in git), then
`tools\MOTD-setup-server.cmd` (the motd table, that token as the `MOTD_TOKEN` secret, `npx wrangler deploy`).
All of it in a window (current message, send with an expiry, clear, Make token, Set up server): double-click `tools\MOTD.cmd`.

Keys and invite codes are random; only their sha256 is stored. Steam IDs are as the client claims them
(display and connection only, not proof of identity).

## A lost key (VERIFY WITH STEAM)

The one place a Steam ID is proven: the connector listens on the player's own loopback address, the player signs in at
Steam, and the worker asks Steam whether it really signed the answer (`check_authentication`). The answer must be for
`http://localhost:<port>/surrounsync/<this server's host>/<state>`, so one made for another website, another Realms
server or another sign-in is refused.

What it goes by is the `steam_id` sent when the Realm was made or the invite taken. Hosting doesn't change it. A membership
made under another Steam account can't be got back this way. The old key stops working on every PC that still had it.

Memberships from before 2026-12-29 (`members.legacy` = 1) hold the account that hosted last, which may be a friend with a
borrowed key. So for those:

- hosting still updates the account, and
- getting one back replaces no key: each account that signs in has one of its own (`recovered_keys`) beside the first, so
  nobody's sign-in locks anybody else out, and that account gets it back again later, whoever hosted since.
- a changed key (`POST .../key`) shuts out all of them, and the membership can't be got back with Steam until its next game,
  which ties it to that account for good.

Back to a worker from before (`npx wrangler rollback <version>`): it runs on with the migrated database, but it lets whoever
hosts take the account again, so run `UPDATE members SET legacy = 1 WHERE legacy = 0` right before deploying this one anew.

A database made before 2026-12-29 needs its migration first, then the worker (the other way round every call fails):

```
npx wrangler d1 execute surrounsync-realms --remote --file migrations/2026-12-29-recover.sql
npm run deploy
```
