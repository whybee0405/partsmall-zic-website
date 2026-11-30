# CloudIA CMS 1.14.0 → 2.1.0 (skzic.co.za)

Prepared on 2026-11-30 on branch `cms-2.1-prep`. Nothing has been deployed or restarted. The
owner runs the steps below. Server: parts-mall.co.za. Compose project: `partsmall-zic-website`
(docker-compose.prod.yml). Container: `partsmall-zic-cms`. Host helper instance: `skzic`. The
helper is shared with `partsmall`.

## Done on the branch

- `cloudia/cms-version` raised from 1.8.0 to 1.14.0, the version running now.
- `brand { name, emailFromName }` added to `cloudia/cloudia.config.ts`, both set to "SK ZIC South
  Africa". 1.14.0's `cloudia-cms check` passes with no warnings. The vendored client 1.7.0 has no
  type for `brand`, so the config adds one; `tsc --noEmit` passes. The site is in English, so
  there's no `locales`.
- `scripts/deploy-cms.sh` replaced with the 2.x template, with this site's settings, and made
  executable. Before this it was committed as mode 644, so `deploy.sh` failed at that step.
  `./scripts/deploy-cms.sh version` prints 1.14.0 and detects host-helper mode.

## TRUST_PROXY=1 (add to cloudia/cms.env with the upgrade)

In 1.14 `server/auth.ts`, TRUST_PROXY=n takes the n-th X-Forwarded-For entry from the right.
TRUST_PROXY is unset today, so the CMS sees nginx's (docker-proxy's) address for every visitor.
That means one shared form throttle (5 per 5 minutes) for the whole site, and visitor counts
collapse into a single visitor.

- Browser → nginx → CMS (`/admin`, `/api/*`): nginx appends `$proxy_add_x_forwarded_for`, so the
  last entry is the client.
- Browser → nginx → Next.js `/api/enquire` → CMS `/api/enquiries`: the app copies nginx's
  X-Forwarded-For without appending, so the last entry is still the client.
- There's no CDN in front (DNS points straight at the server; `Server: nginx`) and no Next.js
  rewrite of `/api`.

So exactly one proxy appends. With 2, the CMS would trust an X-Forwarded-For value that the
client chose itself.

## Upload limit

The live vhost matches `nginx/skzic.co.za`. `/admin/` and `/api/` have `client_max_body_size 10m`,
which meets 2.x's MEDIA_MAX_MB of 9. There's no Caddy in front: the repo's Caddyfile isn't used
in production. Still to check with `sudo nginx -T` for anything outside this vhost.

## Morning, in order

**Don't merge this branch by accident:** it starts from `cms-photos-six-products`, which isn't in
master yet. Merging it is the owner's call.

1. `sudo cloudia-updater check --instance skzic`. This refreshes the tag list. 2.1.0 came out at
   about 19:15 UTC on 30 Nov, after the last refresh at 17:55, so it should appear now.
2. `sudo docker manifest inspect ghcr.io/whybee0405/cloudia-cms:2.1.0`. Root's registry login (the
   one the helper uses) may still work. If it does, a new token is needed only for the docker
   steps run without sudo.
3. Only if needed: `docker login ghcr.io` (user jamie's stored login is refused).
4. Read `/app/docs/UPGRADING-2.md` and the CHANGELOG from the image, and run 2.1.0's
   `cloudia-cms check` against this config.
5. `sudo nginx -T | grep -n client_max_body_size`
6. Back up with the running 1.14.0, check the archive lists the database, and copy it off the
   server. Daily backups are in /home/jamie/cms-backups/skzic.
7. Dry run on a copy of the live database, with this branch's config.
8. Add `TRUST_PROXY=1` to cloudia/cms.env.
9. `sudo cloudia-updater update 2.1.0 --instance skzic`
10. Raise `cloudia/cms-version` to 2.1.0, commit and push.
11. Verify: /api/health, content counts, /admin sign-in, the site's content, that an enquiry email
    still arrives through Resend as before (From "SK ZIC Website"), and that
    the partsmall-africa containers were not touched.
12. Upgrade the helper once (1.7.0 → 1.10.0, shared with partsmall), after checking that the
    partsmall instance is idle.

## 2.x changes that matter here

Admins become owners. Entry writes refuse unknown fields with a 400: check the `cloudia-skzic` MCP
writes and the site's enquiry POST, which sends only `accept` fields. MEDIA_MAX_MB is 9. The email
sender comes from `brand`. Migrations 16–21 can't be undone, so back up first.

## Open questions

- Form emails: cloudia/cms.env has no `SMTP_*`, so the CMS sends no email. Enquiry emails come
  from the site (`lib/mailer.ts`, Resend, From "SK ZIC Website"). `brand.emailFromName` only
  matters if SMTP is added. The "form email From name" check should test the Resend email.
- The sender name in `brand` is a placeholder until the owner confirms it (TODO in the config).
- This branch starts from `cms-photos-six-products` (pushed, not yet merged into master), so
  merging it also brings in that commit.
