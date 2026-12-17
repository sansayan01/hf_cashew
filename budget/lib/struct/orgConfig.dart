// Organization customization config.
//
// This build of Cashew is customized for a single organization with
// multiple board members sharing the same income/expense data.
//
// Before distributing the app:
// 1. Create YOUR OWN Firebase project (Google login + Firestore enabled).
// 2. Replace the Firebase config files with that project's config:
//    - Android: budget/android/app/google-services.json
//    - Web/original: regenerate budget/lib/firebase_options.dart
//      (flutterfire configure, see ORG_SETUP.md at the repo root)
// 3. Publish budget/firestore.rules to that project (firebase deploy).
// 4. (Recommended) Set [adminEmail] to the admin's Gmail below. That email
//    becomes the organization admin on first login and can invite the
//    other board members. If left empty, the first user who signs in to an
//    empty organization becomes admin -- so the admin must install first.

class OrgConfig {
  /// Master switch for organization mode (roles, Firestore org sync,
  /// activity log). Turn off to fall back to upstream single-user
  /// behaviour with Google Drive sync.
  static const bool enabled = true;

  /// Firestore organization document id:
  /// organizations/{orgId}/...
  static const String orgId = "board-org";

  /// Display name shown in the organization pages.
  static const String orgName = "Humanity Foundation";

  /// Gmail of the organization admin (bootstrap). Empty = first user
  /// to join an empty organization becomes admin.
  static const String adminEmail = "humanityfoundation25@gmail.com";
}
