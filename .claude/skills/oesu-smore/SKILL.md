---
name: oesu-smore
description: OESU's Smore (SchoolStatus) newsletter platform. Who publishes for each school, public archive links, how archives work, and how to audit them. Use for anything about Smore newsletters, newsletter archives, the "Newsletters" area of the OESU website, or Smore account/vendor questions.
---

# OESU Smore newsletters

Smore (owned by SchoolStatus) is OESU's family newsletter platform. OESU has a **Smore for Teams** account named
"Orange East Supervisory Union". Jeff Jamele (Director of Technology) is the account owner/admin.
Heather Lawler and Blythe Talley have also sent team invites.

## How archives work

- Every Smore user has a public profile at `https://app.smore.com/u/<handle>`. The profile lists that user's
  newsletters, **but only the ones the author has made public / shown on their profile.**
- Handles are `first.last` or `first.last<N>` (e.g. `heather.lawler7`). Common names collide with other
  districts' users (there are many `laurie.smith*`, `kelly.smith*`), so always confirm by opening a listed newsletter.
- A single newsletter lives at `https://app.smore.com/n/<5-char id>`. Its page source has
  `author:{name:"..."}` and a `<title>`, which identify who wrote it and which school it belongs to.
- There is **no single team-wide public archive page** and no known public API. Each school's archive is its
  publisher's profile page. (Open question for SchoolStatus rep Jade Messias, only if we need it: does
  Smore for Teams offer an org-level archive page, RSS feed or export?)
- An archive link only works if the publisher keeps posting from the **same Smore user**. If a school changes
  who writes the newsletter, the archive link changes too.

## School → publisher → archive (audited 2026-12-01)

| School | Newsletter title | Publisher | Profile / archive | Status |
|---|---|---|---|---|
| OESU (Superintendent) | Orange East Supervisory Union | Heather Lawler | https://app.smore.com/u/heather.lawler7 | Works: 19 newsletters listed. Heather adds an "OESU Newsletter Archive" button to each issue. |
| River Bend CTC | Around the River Bend | Tracy Puffer (Leanna Tomlinson emails it out) | https://app.smore.com/u/tracy.puffer | Partial: 5 listed. Newer issues (e.g. Dec `w8fd9`) are not shown. |
| Thetford Elementary | Thetford Elementary School News | Bridget Veracka | https://app.smore.com/u/bridget.veracka | Profile exists, **nothing public**. |
| Bradford Elementary (BES) | BES Family Newsletter | Edith Fogarty | https://app.smore.com/u/edith.fogarty | Profile exists, **nothing public**. |
| Newbury Elementary (NES) | Friday Flash | Loretta Cruz | https://app.smore.com/u/loretta.cruz | Shows only 2 old "Monday Message" issues. **Friday Flash isn't public.** |
| Waits River Valley (WRVS) | WRVS Newsletter | Kelly Smith | unknown: several `kelly.smith*` profiles exist, none show WRVS | Need handle from Smore team admin. |
| Oxbow High School | — | — | — | No Smore newsletter found. |
| Blue Mountain Union | — | — | — | No Smore newsletter found. |

Other OESU staff with Smore profiles (nothing public): blythe.talley, leigh.guenther, timothy.boyle,
catherine.beaton, jeanne.segretto, sabrina.brown, jeff.jamele, megan.sullivan1.

Example issue IDs (useful for re-checking authorship): BES `3nm4z`; NES Friday Flash `90evm`, `9te7v`;
TES `azjyf`, `9gm4d`; WRVS `gw83z`, `zaw2u`; RBCTC `w8fd9`, `0zvj7`; OESU `du5jf`, `59jba`.

## How newsletters reach families

- **OESU:** Heather publishes in Smore, then sends the link through Infinite Campus Messenger
  (from `messenger@orangeeastsupervisoryvt.mg.infinitecampus.org`) and emails it to allstaff/allboards.
- **RBCTC:** Leanna Tomlinson emails the link to oesustaff each month.
- **TES:** Bridget Veracka posts the link to the Thetford community listserv (lists.vitalcommunities.org).
- **Website:** Katy Bean (Executive Assistant) maintains oesu.org (Finalsite). "Supervisory Union News" is in the
  quick links and the main menu. As of 2026-12-01 Heather wants the website to list all schools' newsletters.

## Auditing archives

Run the read-only checker (needs network access to app.smore.com):

```bash
python3 tools/smore/smore_audit.py
```

It fetches each known profile and lists the newsletters that are publicly visible. Use
`--issue <id>` to identify the author and title of a newsletter. It only reads public pages, never logs in.

## Making a school's archive work

Privacy is set **per newsletter**: open the published newsletter, click the small gray gear icon above the view
count, set Newsletter Privacy to **Public**, and click "Save Settings". Public newsletters are listed on the author's
profile; Private ones aren't, even though anyone with the URL can still open them.

- **Admin route:** Smore's help says Team Owners/Admins can open and edit any team member's newsletter from the
  Management Dashboard. The privacy gear is part of the newsletter's settings, so an admin should be able to flip it.
  **Confirmed 2026-12-01:** Jeff set Bridget's TES `azjyf` to Public from his admin login, and it then appeared on
  her profile.
- **Future newsletters:** each publisher's profile has Edit Profile > Privacy Settings > "Make newsletters private by
  default". If that's on, every new issue will be private again. Turn it off.
- **Possible single archive:** Smore for Teams has a "Share a Public Folder" feature (help article
  "Smore for Teams | Share a Public Folder"). A public team folder holding every school's newsletters might give one
  link for the whole website. Not yet tested.

After changes, re-run the audit and confirm the profile lists the issues.

## Vendor

- SchoolStatus (Smore): Jade Messias (account rep), Daniel Jansen. Billing: INV-SS-8732 (was past due in fall 2026).
