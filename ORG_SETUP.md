# Cashew — Organization build (7 board members)

This fork customizes Cashew for **one organization**: all income/expense
data (accounts, transactions, budgets, goals, categories) is shared by
7 board members. Everyone can view everything; only the admin manages
configuration and deletes; members the admin promotes to **editor** can
add/edit entries (but not delete). Every create/edit/delete by anyone
is recorded in an immutable **activity log** visible to all members.

## Roles

| Capability | Admin | Editor | Viewer (board member) |
|---|---|---|---|
| View dashboard, all income/expense, budgets, goals | ✅ | ✅ | ✅ |
| Add transaction | ✅ | ✅ | ❌ |
| Edit any transaction | ✅ | ✅ | ❌ |
| Delete transaction / budget / account / goal / category | ✅ | ❌ | ❌ |
| Create/edit accounts, budgets, goals, categories | ✅ | ❌ | ❌ |
| Invite members, change roles, remove members | ✅ | ❌ | ❌ |
| View activity log | ✅ | ✅ | ✅ |

Permissions are enforced in three layers: UI (buttons/messages),
local database gates (`lib/database/tables.dart`), and Firestore
security rules (`budget/firestore.rules`). The rules are the real
security boundary — always deploy them to your own project.

## One-time setup (your own Firebase project)

Do **not** use the upstream Cashew Firebase project. Create your own:

1. Firebase Console → create project (e.g. `board-org-cashew`).
2. Add **Android app** (package `com.budget.tracker_app`, or change the
   applicationId in `budget/android/app/build.gradle` to your own) →
   download `google-services.json` →
   `budget/android/app/google-services.json` (replace existing).
3. Add **Web app** → register its config. Regenerate
   `budget/lib/firebase_options.dart` against your project:
   `dart pub global activate flutterfire_cli` then
   `flutterfire configure` (from `budget/`). Commit the result.
   (For Android-only distribution, the Android config above is enough,
   but the checked-in `firebase_options.dart` must still point at your
   project for web builds.)
4. Enable **Authentication → Sign-in method → Google**. Also add the
   SHA-1/SHA-256 fingerprints of your release signing key
   (`./gradlew signingReport`) so Google sign-in works in release APKs.
5. Enable **Firestore Database** (production mode is fine — our rules
   replace the defaults; deploy them in step 7).
6. In Firestore, create the organization document:
   `organizations/board-org` with one string field:
   `adminEmail = <admin's Gmail>`.
   Only that email can create the first admin member (enforced by
   rules). Optionally also set `OrgConfig.adminEmail` in
   `budget/lib/struct/orgConfig.dart` to the same value before building.
7. Deploy the rules:
   `cd budget && firebase use <your-project> && firebase deploy --only firestore:rules`
8. (Web) optionally `firebase deploy --only hosting` after a web build.

## First run / invite flow

1. Admin installs the app, signs in with Google (More → Login/Backup,
   or pull-to-refresh on Home). The app syncs, sees the configured
   `adminEmail`, creates the admin member, and pushes the admin
   device's existing data as the organization dataset.
2. Admin opens **More → Organization Members**, enters each board
   member's Gmail, picks a role (Viewer default, Editor for writers),
   taps **Invite member**.
3. Each member installs the app, signs in with that Gmail, and pulls
   to refresh (or reopens the app). Their invitation is claimed, the
   shared data downloads, and a "joined" entry appears in **More →
   Organization Activity**.
4. To promote/demote/remove: Organization Members → tap **Change
   role** / **Remove** (admin only). Changes take effect on the
   member's next sync. Every change is written to the activity log.

## How sync works (v1)

- Firestore `organizations/{orgId}/...` is the source of truth; the
  local SQLite (Drift) DB is the offline cache.
- On login / pull-to-refresh / app load, the app reconciles: pulls
  newer remote records, then pushes local changes (new/edited records
  and deletes propagated via the existing local DeleteLogs turned into
  Firestore tombstones). Pushes also append activity-log entries with
  actor, role, timestamp, and per-field old → new changes.
- **Live sync:** after the first successful sync, the app keeps
  Firestore snapshot listeners on every org collection (including
  members, so role changes apply live) and watches the local database
  tables for edits. Both feed a debounced (1.2s) reconcile, so an
  entry added/edited by one member appears on the other members'
  devices within a few seconds while the app is open — no manual
  pull-to-refresh needed. Live sync needs the app in the foreground
  with internet; if the app is backgrounded/killed, changes sync on
  next open or pull-to-refresh. There are no push notifications in v1
  (add FCM later if needed).
- Google Drive backup/sync is bypassed in org mode (per-account Drive
  files would conflict across members). Don't mix the two on the same
  install.
- Data that existed on a member's device *before* they joined is not
  uploaded (only the admin's device seeds the organization). Entries
  created after joining sync normally.
- Conflict policy is last-write-wins per record (by `dateTimeModified`);
  with 7 users this is fine. Both conflicting edits still appear in
  the activity log.
- Not synced in v1: smart labels/associated titles, email/notification
  scanner templates, attachments. Legacy per-budget "shared budgets"
  are unused in org mode.
- Known cosmetic issue: if a member created custom categories before
  joining, category identity is reconciled by name on sync — keep
  category names consistent (and same app language) on all devices.

## Build & distribute

Local (needs Flutter 3.24.x matching `pubspec.yaml` constraints):

```bash
cd budget
flutter pub get
flutter build apk --release        # Android APK for sideloading
flutter build web --release        # Web app
```

`.github/workflows/build-org-apk.yml` builds a release APK + web zip on
manual trigger (Actions → "Build organization APK"). It expects your
Firebase config files committed in the repo (steps 2–3 above); no
secrets are needed because client Firebase configs are not secret —
access control lives in the security rules.

Install the APK on all 7 phones, sign in (admin first), invite, done.

## Testing checklist (before inviting real members)

Use throwaway test Gmails for editor/viewer:

- [ ] Admin signs in → becomes admin, existing data appears for others.
- [ ] Viewer signs in after invite → sees all data; Add/Edit/Delete
      actions are blocked with a message; direct attempts still fail.
- [ ] Editor adds/edits an entry (including the admin's) → syncs to
      all; activity log shows actor, role, and amount old → new.
- [ ] Editor tries to delete → blocked in UI and by rules.
- [ ] Admin deletes an entry → disappears everywhere after sync;
      activity log shows the delete with the entry name.
- [ ] Admin changes a role (viewer → editor) → takes effect after
      the member's next sync; activity log records it.
- [ ] Remove a member → their next sync loses access (role none).
- [ ] Offline edit on editor phone → reconnect → syncs without
      duplicates.

## Files changed vs upstream

- `lib/struct/orgConfig.dart` — org id, admin email, master switch.
- `lib/struct/orgSync.dart` — membership/roles, Firestore reconcile
  sync, tombstone deletes, activity-log writes.
- `lib/pages/orgMembersPage.dart`, `lib/pages/orgActivityPage.dart` —
  members/roles UI and activity viewer (More page tiles).
- `lib/database/tables.dart` — role gates on create/update/delete and
  batch paths (admin-only deletes/config; viewer read-only).
- `lib/struct/syncClient.dart`, `lib/widgets/accountAndBackup.dart` —
  Drive sync/backup bypassed in org mode.
- `lib/pages/addTransactionPage.dart` — viewer save blocked with a
  message.
- `lib/struct/defaultPreferences.dart` — org settings defaults
  (`orgMode: true`, role cache, join/sync timestamps).
- `budget/firestore.rules` (+ `firebase.json` entry) — deployable
  security rules for the org workspace.

License note: Cashew is GPL-3.0. Internal organization use of a
modified build is fine; if you distribute modified builds outside the
organization, keep the source available under the GPL terms.
