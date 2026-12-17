// Organization sync + roles + activity log.
//
// Design (v1, single-organization deployment):
// - Source of truth for shared data is Firestore:
//     organizations/{orgId}/members/{uid}
//     organizations/{orgId}/invitations/{sanitizedEmail}
//     organizations/{orgId}/wallets/{walletPk}
//     organizations/{orgId}/categories/{categoryPk}
//     organizations/{orgId}/budgets/{budgetPk}
//     organizations/{orgId}/objectives/{objectivePk}
//     organizations/{orgId}/categoryBudgetLimits/{categoryLimitPk}
//     organizations/{orgId}/transactions/{transactionPk}
//     organizations/{orgId}/activity_logs/{autoId}
//   All primary keys in Cashew are UUIDs, so the same id is used as the
//   Firestore document id on every device (no id mapping needed).
// - The local Drift database stays as the offline cache / working copy.
// - Sync is reconcile-on-sync: pull newer remote records, then push local
//   records that differ from the remote snapshot. Deletes propagate via
//   the existing DeleteLogs table turned into Firestore tombstones.
// - Live sync: Firestore snapshot listeners on every org collection plus
//   Drift watch streams on the local tables feed a debounced (1.2s)
//   scheduleOrgSync(), so an edit on one device appears on the others
//   within seconds while the app is open. See _ensureOrgLiveSyncStarted.
// - Every pushed create/update/delete also appends an immutable entry to
//   activity_logs (see firestore.rules: activity_logs can never be
//   updated or deleted).
// - Roles: "admin" (manage everything incl. deletes + members),
//   "editor" (create/edit all entries, no deletes, no member/config
//   management), "viewer" (read-only). Roles are enforced in the UI,
//   in tables.dart gates, AND in firestore.rules.
// - Google Drive backup sync is bypassed while org mode is on
//   (see syncClient.dart), because per-account Drive files would
//   conflict between members. Data created before a member joined is
//   not pushed (orgJoinedAt gate), except the bootstrap admin device
//   which seeds the organization (orgSeedAll).

import 'dart:async';
import 'dart:convert';

import 'package:budget/database/tables.dart';
import 'package:budget/struct/databaseGlobal.dart';
import 'package:budget/struct/firebaseAuthGlobal.dart';
import 'package:budget/struct/orgConfig.dart';
import 'package:budget/struct/settings.dart';
import 'package:cloud_firestore/cloud_firestore.dart' hide Transaction;
import 'package:drift/drift.dart' hide Column, Query;
import 'package:firebase_auth/firebase_auth.dart';

const List<String> orgCollections = [
  "wallets",
  "categories",
  "budgets",
  "objectives",
  "categoryBudgetLimits",
  "transactions",
];

/// ---------------------------------------------------------------- helpers

bool orgModeEnabled() =>
    OrgConfig.enabled && appStateSettings["orgMode"] == true;

String orgId() {
  String? fromSettings = appStateSettings["orgId"]?.toString();
  if (fromSettings != null && fromSettings.isNotEmpty) return fromSettings;
  return OrgConfig.orgId;
}

String orgCurrentRole() => (appStateSettings["orgRole"] ?? "none").toString();

bool orgHasRole() => ["admin", "editor", "viewer"].contains(orgCurrentRole());
bool orgIsAdmin() => orgCurrentRole() == "admin";
bool orgIsEditor() => orgCurrentRole() == "editor";
bool orgIsViewer() => orgCurrentRole() == "viewer";
bool orgCanWriteTransactions() => orgIsAdmin() || orgIsEditor();
bool orgCanManage() => orgIsAdmin();
bool _orgSyncRunning = false;
bool orgSyncInProgress() => _orgSyncRunning;

Future<void> _setSetting(
  String key,
  dynamic value, {
  List<int> pages = const [0, 1, 2, 3],
}) async {
  // Skip no-op writes entirely: live sync runs often, and refreshing
  // pages for an unchanged value would rebuild screens for nothing.
  if (appStateSettings[key] == value) return;
  await updateSettings(
    key,
    value,
    updateGlobalState: false,
    pagesNeedingRefresh: pages,
  );
}

DateTime? _orgJoinedAt() {
  String? raw = appStateSettings["orgJoinedAt"]?.toString();
  if (raw == null || raw.isEmpty) return null;
  return DateTime.tryParse(raw);
}

bool _orgSeedAll() => appStateSettings["orgSeedAll"] == true;

bool _orgEligible(DateTime? modified, DateTime? created) {
  if (_orgSeedAll()) return true;
  DateTime? joined = _orgJoinedAt();
  if (joined == null) return true;
  // DateTime(0) is Cashew's "never modified" sentinel for seeded rows;
  // ignore it and fall back to the creation date.
  DateTime ref = (modified != null && modified.year >= 2000
          ? modified
          : null) ??
      created ??
      DateTime.fromMillisecondsSinceEpoch(0);
  return ref.isAfter(joined);
}

CollectionReference<Map<String, dynamic>> _col(
  FirebaseFirestore db,
  String name,
) => db.collection("organizations").doc(orgId()).collection(name);

Future<FirebaseFirestore?> orgDb() async {
  if (FirebaseAuth.instance.currentUser != null) {
    return FirebaseFirestore.instance;
  }
  return await firebaseGetDBInstance();
}

String _currentEmail() =>
    (FirebaseAuth.instance.currentUser?.email ?? "").toLowerCase().trim();

String _currentName() {
  User? user = FirebaseAuth.instance.currentUser;
  return user?.displayName ?? _currentEmail();
}

DateTime? _toDate(dynamic v) {
  if (v == null) return null;
  if (v is Timestamp) return v.toDate();
  if (v is DateTime) return v;
  if (v is String) return DateTime.tryParse(v);
  if (v is int) return DateTime.fromMillisecondsSinceEpoch(v);
  return null;
}

double _toDouble(dynamic v, double fallback) {
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v) ?? fallback;
  return fallback;
}

int _toInt(dynamic v, int fallback) {
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v) ?? fallback;
  return fallback;
}

bool _toBool(dynamic v, bool fallback) {
  if (v is bool) return v;
  return fallback;
}

T? _enumAt<T extends Enum>(List<T> values, dynamic v) {
  int? index;
  if (v is int) {
    index = v;
  } else if (v is num) {
    index = v.toInt();
  } else if (v is String) {
    index = int.tryParse(v);
  }
  if (index == null || index < 0 || index >= values.length) return null;
  return values[index];
}

List<String>? _stringListFrom(dynamic v) {
  if (v is List) return v.map((e) => e.toString()).toList();
  return null;
}

List<HomePageWidgetDisplay>? _widgetDisplayFrom(dynamic v) {
  if (v is! List) return null;
  return v
      .map((e) => _enumAt(HomePageWidgetDisplay.values, e))
      .whereType<HomePageWidgetDisplay>()
      .toList();
}

List<BudgetTransactionFilters>? _filtersFrom(dynamic v) {
  if (v is! List) return null;
  return v
      .map((e) => _enumAt(BudgetTransactionFilters.values, e))
      .whereType<BudgetTransactionFilters>()
      .toList();
}

dynamic _norm(dynamic v) {
  if (v is Timestamp) return v.millisecondsSinceEpoch;
  if (v is DateTime) return v.millisecondsSinceEpoch;
  if (v is Map) {
    return v.map((key, value) => MapEntry(key.toString(), _norm(value)));
  }
  if (v is List) return v.map((e) => _norm(e)).toList();
  return v;
}

String _fmtVal(dynamic v) {
  if (v == null) return "-";
  dynamic n = _norm(v);
  if (n is int && v is Timestamp) {
    return DateTime.fromMillisecondsSinceEpoch(n).toString();
  }
  String s = n.toString();
  if (s.length > 70) s = "${s.substring(0, 70)}...";
  return s;
}

const Set<String> _diffExcludeKeys = {
  "updatedAt",
  "lastEditedAt",
  "lastEditedBy",
  "dateTimeModified",
  "_deleted",
  "deletedBy",
  "deletedAt",
  "categoryName",
  "walletName",
};

Map<String, String> _diffChanges(
  Map<String, dynamic> fields,
  Map<String, dynamic> remote,
) {
  Map<String, String> changes = {};
  fields.forEach((key, value) {
    if (_diffExcludeKeys.contains(key)) return;
    if (jsonEncode(_norm(remote[key])) != jsonEncode(_norm(value))) {
      changes[key] = "${_fmtVal(remote[key])} → ${_fmtVal(value)}";
    }
  });
  return changes;
}

/// ---------------------------------------------------------------- activity

Future<void> _writeActivity(
  FirebaseFirestore db, {
  required String action,
  required String entityType,
  String entityId = "",
  String entityName = "",
  String summary = "",
  Map<String, String> changes = const {},
}) async {
  try {
    User? user = FirebaseAuth.instance.currentUser;
    await _col(db, "activity_logs").add({
      "actorUid": user?.uid ?? "",
      "actorEmail": _currentEmail(),
      "actorName": _currentName(),
      "actorRole": orgCurrentRole(),
      "action": action,
      "entityType": entityType,
      "entityId": entityId,
      "entityName": entityName,
      "summary": summary,
      "changes": changes,
      "timestamp": Timestamp.now(),
    });
  } catch (e) {
    print("Org activity write failed: $e");
  }
}

/// Public helper for pages (member invites, role changes, ...).
Future<void> logOrgActivity({
  required String action,
  required String entityType,
  String entityId = "",
  String entityName = "",
  String summary = "",
  Map<String, String> changes = const {},
}) async {
  if (!orgModeEnabled()) return;
  FirebaseFirestore? db = await orgDb();
  if (db == null) return;
  await _writeActivity(
    db,
    action: action,
    entityType: entityType,
    entityId: entityId,
    entityName: entityName,
    summary: summary,
    changes: changes,
  );
}

/// ---------------------------------------------------------------- members

/// Invitation document id is the email itself (Firestore ids allow dots
/// and "@"), so security rules can verify an invitation exists for the
/// signed-in user's email. See firestore.rules.
String orgSanitizeEmailId(String email) =>
    email.toLowerCase().trim().replaceAll("/", "_");

Future<String> ensureOrgMembership(FirebaseFirestore db) async {
  User? user = FirebaseAuth.instance.currentUser;
  if (user == null) return "none";
  String uid = user.uid;
  String email = _currentEmail();
  if (email.isEmpty) return "none";

  DocumentReference<Map<String, dynamic>> memberRef = _col(
    db,
    "members",
  ).doc(uid);
  DocumentSnapshot<Map<String, dynamic>> memberSnap = await memberRef.get();

  if (memberSnap.exists) {
    Map<String, dynamic> data = memberSnap.data() ?? {};
    String role = (data["role"] ?? "viewer").toString();
    String status = (data["status"] ?? "active").toString();
    if (status == "removed") {
      await _setSetting("orgRole", "none");
      await _setSetting("orgStatus", "removed");
      return "none";
    }
    await _setSetting("orgRole", role);
    await _setSetting("orgStatus", "active");
    // Keep email/name fresh (display name may have been empty before).
    if ((data["email"] ?? "") != email ||
        (user.displayName != null &&
            (data["name"] ?? "") != user.displayName)) {
      await memberRef.set({
        "email": email,
        if (user.displayName != null) "name": user.displayName,
        "lastSignedInAt": Timestamp.now(),
      }, SetOptions(merge: true));
    }
    return role;
  }

  // Claim a pending invitation for this email.
  QuerySnapshot<Map<String, dynamic>> invites = await _col(
    db,
    "invitations",
  ).where("email", isEqualTo: email).limit(1).get();
  if (invites.docs.isNotEmpty) {
    DocumentSnapshot<Map<String, dynamic>> invite = invites.docs.first;
    Map<String, dynamic> inviteData = invite.data() ?? {};
    String role = (inviteData["role"] ?? "viewer").toString();
    await memberRef.set({
      "email": email,
      "name": _currentName(),
      "role": role,
      "status": "active",
      "joinedAt": Timestamp.now(),
      "invitedBy": inviteData["invitedBy"] ?? "",
    });
    await invite.reference.delete();
    await _setSetting("orgRole", role);
    await _setSetting("orgStatus", "active");
    await _setSetting("orgJoinedAt", DateTime.now().toIso8601String());
    await _setSetting("orgSeedAll", false);
    await _writeActivity(
      db,
      action: "create",
      entityType: "Member",
      entityId: uid,
      entityName: email,
      summary: "$email joined the organization as $role",
    );
    return role;
  }

  // Bootstrap: configured admin email (compiled in OrgConfig, or the
  // adminEmail field on the organization document set by whoever deploys
  // firestore.rules - the rules only allow that email to create the
  // first admin), or first user of an empty org in dev setups.
  DocumentSnapshot<Map<String, dynamic>> orgSnap = await db
      .collection("organizations")
      .doc(orgId())
      .get();
  String orgDocAdminEmail = ((orgSnap.data()?["adminEmail"]) ?? "")
      .toString()
      .toLowerCase()
      .trim();
  bool isConfiguredAdmin =
      (OrgConfig.adminEmail.isNotEmpty &&
          email == OrgConfig.adminEmail.toLowerCase().trim()) ||
      (orgDocAdminEmail.isNotEmpty && email == orgDocAdminEmail);
  bool canBootstrap = OrgConfig.adminEmail.isEmpty && orgDocAdminEmail.isEmpty;
  if (canBootstrap && !isConfiguredAdmin) {
    QuerySnapshot<Map<String, dynamic>> existing = await _col(
      db,
      "members",
    ).limit(1).get();
    canBootstrap = existing.docs.isEmpty;
  }
  if (isConfiguredAdmin || canBootstrap) {
    await memberRef.set({
      "email": email,
      "name": _currentName(),
      "role": "admin",
      "status": "active",
      "joinedAt": Timestamp.now(),
      "invitedBy": "",
    });
    await _setSetting("orgRole", "admin");
    await _setSetting("orgStatus", "active");
    await _setSetting("orgSeedAll", true);
    await _setSetting("orgJoinedAt", DateTime(1970, 1, 1).toIso8601String());
    await _writeActivity(
      db,
      action: "create",
      entityType: "Member",
      entityId: uid,
      entityName: email,
      summary: "$email created the organization as admin",
    );
    return "admin";
  }

  await _setSetting("orgRole", "none");
  await _setSetting("orgStatus", "notMember");
  return "none";
}

Future<bool> orgInviteMember(
  FirebaseFirestore db,
  String email,
  String role,
) async {
  email = email.toLowerCase().trim();
  if (!email.contains("@")) return false;
  await _col(db, "invitations").doc(orgSanitizeEmailId(email)).set({
    "email": email,
    "role": role,
    "status": "invited",
    "invitedBy": _currentEmail(),
    "invitedAt": Timestamp.now(),
  }, SetOptions(merge: true));
  await _writeActivity(
    db,
    action: "create",
    entityType: "Member",
    entityId: email,
    entityName: email,
    summary: "${_currentEmail()} invited $email as $role",
  );
  return true;
}

Future<void> orgSetMemberRole(
  FirebaseFirestore db,
  String collection,
  String docId,
  String role,
) async {
  DocumentReference<Map<String, dynamic>> ref = _col(db, collection).doc(docId);
  DocumentSnapshot<Map<String, dynamic>> snap = await ref.get();
  String email = ((snap.data()?["email"]) ?? docId).toString();
  String oldRole = ((snap.data()?["role"]) ?? "").toString();
  await ref.update({"role": role});
  await _writeActivity(
    db,
    action: "update",
    entityType: "Member",
    entityId: docId,
    entityName: email,
    summary: "${_currentEmail()} changed $email's role",
    changes: {"role": "$oldRole → $role"},
  );
}

Future<void> orgRemoveMemberDoc(
  FirebaseFirestore db,
  String collection,
  String docId,
) async {
  DocumentReference<Map<String, dynamic>> ref = _col(db, collection).doc(docId);
  DocumentSnapshot<Map<String, dynamic>> snap = await ref.get();
  String email = ((snap.data()?["email"]) ?? docId).toString();
  await ref.delete();
  await _writeActivity(
    db,
    action: "delete",
    entityType: "Member",
    entityId: docId,
    entityName: email,
    summary: "${_currentEmail()} removed $email from the organization",
  );
}

/// ---------------------------------------------------------------- serializers

/// Cashew stores DateTime(0) (year 0) as the "never modified" sentinel
/// for seeded rows (see initializeDefaultDatabase.dart). Firestore
/// Timestamps only accept years 0001-9999 and Timestamp.fromDate
/// throws on the sentinel, so treat pre-2000 dates as missing.
Timestamp? _tsOrNull(DateTime? d) =>
    (d == null || d.year < 2000) ? null : Timestamp.fromDate(d);

Timestamp _updatedAtTs(DateTime? modified, DateTime? created) =>
    _tsOrNull(modified) ?? _tsOrNull(created) ?? Timestamp.now();

Map<String, dynamic> _walletToMap(TransactionWallet w) {
  String actor = _currentEmail();
  return {
    "name": w.name,
    "colour": w.colour,
    "iconName": w.iconName,
    "dateCreated": _tsOrNull(w.dateCreated) ?? Timestamp.now(),
    "dateTimeModified": _tsOrNull(w.dateTimeModified),
    "order": w.order,
    "currency": w.currency,
    "currencyFormat": w.currencyFormat,
    "decimals": w.decimals,
    "homePageWidgetDisplay": (w.homePageWidgetDisplay ?? [])
        .map((e) => e.index)
        .toList(),
    "_deleted": false,
    "updatedAt": _updatedAtTs(w.dateTimeModified, w.dateCreated),
    "lastEditedBy": actor,
    "lastEditedAt": Timestamp.now(),
  };
}

Map<String, dynamic> _categoryToMap(
  TransactionCategory c, {
  String? remoteMainPk,
}) {
  String actor = _currentEmail();
  return {
    "name": c.name,
    "colour": c.colour,
    "iconName": c.iconName,
    "emojiIconName": c.emojiIconName,
    "dateCreated": _tsOrNull(c.dateCreated) ?? Timestamp.now(),
    "dateTimeModified": _tsOrNull(c.dateTimeModified),
    "order": c.order,
    "income": c.income,
    "methodAdded": c.methodAdded?.index,
    "mainCategoryPk": remoteMainPk,
    "_deleted": false,
    "updatedAt": _updatedAtTs(c.dateTimeModified, c.dateCreated),
    "lastEditedBy": actor,
    "lastEditedAt": Timestamp.now(),
  };
}

Map<String, dynamic> _budgetToMap(
  Budget b, {
  required List<String> remoteCategoryFks,
  required List<String> remoteCategoryFksExclude,
  required List<String> remoteWalletFks,
  required String remoteWalletFk,
}) {
  String actor = _currentEmail();
  return {
    "name": b.name,
    "amount": b.amount,
    "colour": b.colour,
    "startDate": _tsOrNull(b.startDate) ?? Timestamp.now(),
    "endDate": _tsOrNull(b.endDate) ?? Timestamp.now(),
    "walletFks": remoteWalletFks,
    "categoryFks": remoteCategoryFks,
    "categoryFksExclude": remoteCategoryFksExclude,
    "income": b.income,
    "archived": b.archived,
    "addedTransactionsOnly": b.addedTransactionsOnly,
    "periodLength": b.periodLength,
    "reoccurrence": b.reoccurrence?.index,
    "dateCreated": _tsOrNull(b.dateCreated) ?? Timestamp.now(),
    "dateTimeModified": _tsOrNull(b.dateTimeModified),
    "pinned": b.pinned,
    "order": b.order,
    "walletFk": remoteWalletFk,
    "budgetTransactionFilters": (b.budgetTransactionFilters ?? [])
        .map((e) => e.index)
        .toList(),
    "memberTransactionFilters": b.memberTransactionFilters,
    "isAbsoluteSpendingLimit": b.isAbsoluteSpendingLimit,
    "_deleted": false,
    "updatedAt": _updatedAtTs(b.dateTimeModified, b.dateCreated),
    "lastEditedBy": actor,
    "lastEditedAt": Timestamp.now(),
  };
}

Map<String, dynamic> _objectiveToMap(
  Objective o, {
  required String remoteWalletFk,
}) {
  String actor = _currentEmail();
  return {
    "type": o.type.index,
    "name": o.name,
    "amount": o.amount,
    "order": o.order,
    "colour": o.colour,
    "dateCreated": _tsOrNull(o.dateCreated) ?? Timestamp.now(),
    "endDate": _tsOrNull(o.endDate),
    "dateTimeModified": _tsOrNull(o.dateTimeModified),
    "iconName": o.iconName,
    "emojiIconName": o.emojiIconName,
    "income": o.income,
    "pinned": o.pinned,
    "archived": o.archived,
    "walletFk": remoteWalletFk,
    "_deleted": false,
    "updatedAt": _updatedAtTs(o.dateTimeModified, o.dateCreated),
    "lastEditedBy": actor,
    "lastEditedAt": Timestamp.now(),
  };
}

Map<String, dynamic> _limitToMap(
  CategoryBudgetLimit l, {
  required String remoteCategoryFk,
}) {
  String actor = _currentEmail();
  return {
    "categoryFk": remoteCategoryFk,
    "budgetFk": l.budgetFk,
    "amount": l.amount,
    "dateTimeModified": _tsOrNull(l.dateTimeModified),
    "walletFk": l.walletFk,
    "_deleted": false,
    "updatedAt": _updatedAtTs(l.dateTimeModified, null),
    "lastEditedBy": actor,
    "lastEditedAt": Timestamp.now(),
  };
}

Map<String, dynamic> _transactionToMap(
  Transaction t, {
  required String remoteCategoryFk,
  String? remoteSubCategoryFk,
  required String remoteWalletFk,
  String? categoryName,
  String? walletName,
}) {
  String actor = _currentEmail();
  return {
    "pairedTransactionFk": t.pairedTransactionFk,
    "name": t.name,
    "amount": t.amount,
    "note": t.note,
    "categoryFk": remoteCategoryFk,
    "subCategoryFk": remoteSubCategoryFk,
    "walletFk": remoteWalletFk,
    "categoryName": categoryName,
    "walletName": walletName,
    "dateCreated": _tsOrNull(t.dateCreated) ?? Timestamp.now(),
    "dateTimeModified": _tsOrNull(t.dateTimeModified),
    "originalDateDue": _tsOrNull(t.originalDateDue),
    "income": t.income,
    "periodLength": t.periodLength,
    "reoccurrence": t.reoccurrence?.index,
    "endDate": _tsOrNull(t.endDate),
    "upcomingTransactionNotification": t.upcomingTransactionNotification,
    "type": t.type?.index,
    "paid": t.paid,
    "createdAnotherFutureTransaction": t.createdAnotherFutureTransaction,
    "skipPaid": t.skipPaid,
    "methodAdded": t.methodAdded?.index,
    "transactionOwnerEmail": t.transactionOwnerEmail,
    "transactionOriginalOwnerEmail": t.transactionOriginalOwnerEmail,
    "objectiveFk": t.objectiveFk,
    "objectiveLoanFk": t.objectiveLoanFk,
    "budgetFksExclude": t.budgetFksExclude,
    "_deleted": false,
    "updatedAt": _updatedAtTs(t.dateTimeModified, t.dateCreated),
    "lastEditedBy": actor,
    "lastEditedAt": Timestamp.now(),
  };
}

/// ---------------------------------------------------------------- deserializers

TransactionWallet _walletFromMap(String id, Map<String, dynamic> m) {
  return TransactionWallet(
    walletPk: id,
    name: _toStr(m["name"], "Account"),
    colour: m["colour"]?.toString(),
    iconName: m["iconName"]?.toString(),
    dateCreated: _toDate(m["dateCreated"]) ?? DateTime.now(),
    dateTimeModified: _toDate(m["dateTimeModified"]),
    order: _toInt(m["order"], 0),
    currency: m["currency"]?.toString(),
    currencyFormat: m["currencyFormat"]?.toString(),
    decimals: _toInt(m["decimals"], 2),
    homePageWidgetDisplay: _widgetDisplayFrom(m["homePageWidgetDisplay"]),
  );
}

String _toStr(dynamic v, String fallback) => v?.toString() ?? fallback;

TransactionCategory _categoryFromMap(
  String id,
  Map<String, dynamic> m, {
  String? localMainPk,
}) {
  return TransactionCategory(
    categoryPk: id,
    name: _toStr(m["name"], "Category"),
    colour: m["colour"]?.toString(),
    iconName: m["iconName"]?.toString(),
    emojiIconName: m["emojiIconName"]?.toString(),
    dateCreated: _toDate(m["dateCreated"]) ?? DateTime.now(),
    dateTimeModified: _toDate(m["dateTimeModified"]),
    order: _toInt(m["order"], 0),
    income: _toBool(m["income"], false),
    methodAdded: _enumAt(MethodAdded.values, m["methodAdded"]),
    mainCategoryPk: localMainPk,
  );
}

Budget _budgetFromMap(
  String id,
  Map<String, dynamic> m, {
  List<String>? localCategoryFks,
  List<String>? localCategoryFksExclude,
}) {
  return Budget(
    budgetPk: id,
    name: _toStr(m["name"], "Budget"),
    amount: _toDouble(m["amount"], 0),
    colour: m["colour"]?.toString(),
    startDate: _toDate(m["startDate"]) ?? DateTime.now(),
    endDate: _toDate(m["endDate"]) ?? DateTime.now(),
    walletFks: _stringListFrom(m["walletFks"]),
    categoryFks: localCategoryFks ?? _stringListFrom(m["categoryFks"]),
    categoryFksExclude:
        localCategoryFksExclude ?? _stringListFrom(m["categoryFksExclude"]),
    income: _toBool(m["income"], false),
    archived: _toBool(m["archived"], false),
    addedTransactionsOnly: _toBool(m["addedTransactionsOnly"], false),
    periodLength: _toInt(m["periodLength"], 1),
    reoccurrence: _enumAt(BudgetReoccurence.values, m["reoccurrence"]),
    dateCreated: _toDate(m["dateCreated"]) ?? DateTime.now(),
    dateTimeModified: _toDate(m["dateTimeModified"]),
    pinned: _toBool(m["pinned"], false),
    order: _toInt(m["order"], 0),
    walletFk: m["walletFk"]?.toString() ?? "0",
    budgetTransactionFilters: _filtersFrom(m["budgetTransactionFilters"]),
    memberTransactionFilters: _stringListFrom(m["memberTransactionFilters"]),
    sharedKey: null,
    sharedOwnerMember: null,
    sharedDateUpdated: null,
    sharedMembers: null,
    sharedAllMembersEver: null,
    isAbsoluteSpendingLimit: _toBool(m["isAbsoluteSpendingLimit"], false),
  );
}

Objective _objectiveFromMap(String id, Map<String, dynamic> m) {
  return Objective(
    objectivePk: id,
    type: _enumAt(ObjectiveType.values, m["type"]) ?? ObjectiveType.goal,
    name: _toStr(m["name"], "Goal"),
    amount: _toDouble(m["amount"], 0),
    order: _toInt(m["order"], 0),
    colour: m["colour"]?.toString(),
    dateCreated: _toDate(m["dateCreated"]) ?? DateTime.now(),
    endDate: _toDate(m["endDate"]),
    dateTimeModified: _toDate(m["dateTimeModified"]),
    iconName: m["iconName"]?.toString(),
    emojiIconName: m["emojiIconName"]?.toString(),
    income: _toBool(m["income"], false),
    pinned: _toBool(m["pinned"], true),
    archived: _toBool(m["archived"], false),
    walletFk: m["walletFk"]?.toString() ?? "0",
  );
}

CategoryBudgetLimit _limitFromMap(
  String id,
  Map<String, dynamic> m, {
  String? localCategoryFk,
}) {
  return CategoryBudgetLimit(
    categoryLimitPk: id,
    categoryFk: localCategoryFk ?? _toStr(m["categoryFk"], "0"),
    budgetFk: _toStr(m["budgetFk"], "0"),
    amount: _toDouble(m["amount"], 0),
    dateTimeModified: _toDate(m["dateTimeModified"]),
    walletFk: m["walletFk"]?.toString() ?? "0",
  );
}

Transaction _transactionFromMap(
  String id,
  Map<String, dynamic> m, {
  String? localCategoryFk,
  String? localSubCategoryFk,
}) {
  return Transaction(
    transactionPk: id,
    pairedTransactionFk: m["pairedTransactionFk"]?.toString(),
    name: _toStr(m["name"], ""),
    amount: _toDouble(m["amount"], 0),
    note: _toStr(m["note"], ""),
    categoryFk: localCategoryFk ?? _toStr(m["categoryFk"], "0"),
    subCategoryFk: localSubCategoryFk ?? m["subCategoryFk"]?.toString(),
    walletFk: m["walletFk"]?.toString() ?? "0",
    dateCreated: _toDate(m["dateCreated"]) ?? DateTime.now(),
    dateTimeModified: _toDate(m["dateTimeModified"]),
    originalDateDue: _toDate(m["originalDateDue"]),
    income: _toBool(m["income"], false),
    periodLength: m["periodLength"] == null
        ? null
        : _toInt(m["periodLength"], 1),
    reoccurrence: _enumAt(BudgetReoccurence.values, m["reoccurrence"]),
    endDate: _toDate(m["endDate"]),
    upcomingTransactionNotification:
        m["upcomingTransactionNotification"] == null
        ? null
        : _toBool(m["upcomingTransactionNotification"], true),
    type: _enumAt(TransactionSpecialType.values, m["type"]),
    paid: _toBool(m["paid"], false),
    createdAnotherFutureTransaction:
        m["createdAnotherFutureTransaction"] == null
        ? null
        : _toBool(m["createdAnotherFutureTransaction"], false),
    skipPaid: _toBool(m["skipPaid"], false),
    methodAdded: _enumAt(MethodAdded.values, m["methodAdded"]),
    transactionOwnerEmail: m["transactionOwnerEmail"]?.toString(),
    transactionOriginalOwnerEmail: m["transactionOriginalOwnerEmail"]
        ?.toString(),
    sharedKey: null,
    sharedOldKey: null,
    sharedStatus: null,
    sharedDateUpdated: null,
    sharedReferenceBudgetPk: null,
    objectiveFk: m["objectiveFk"]?.toString(),
    objectiveLoanFk: m["objectiveLoanFk"]?.toString(),
    budgetFksExclude: _stringListFrom(m["budgetFksExclude"]),
  );
}

/// ---------------------------------------------------------------- sync core

Future<Map<String, Map<String, dynamic>>> _fetchCollection(
  FirebaseFirestore db,
  String name,
) async {
  Map<String, Map<String, dynamic>> result = {};
  try {
    QuerySnapshot<Map<String, dynamic>> snap = await _col(db, name).get();
    for (DocumentSnapshot<Map<String, dynamic>> doc in snap.docs) {
      Map<String, dynamic>? data = doc.data();
      if (data != null) result[doc.id] = data;
    }
  } catch (e) {
    print("Org fetch $name failed: $e");
  }
  return result;
}

bool _remoteNewer(Map<String, dynamic> remote, DateTime? localModified) {
  DateTime? remoteModified =
      _toDate(remote["dateTimeModified"]) ?? _toDate(remote["updatedAt"]);
  if (remoteModified == null || localModified == null) return true;
  // Strictly newer (with a small tolerance for timestamp truncation
  // differences between SQLite and Firestore). Equal timestamps mean
  // "same version" - rewriting the row would only churn local watch
  // streams and rebuild the UI for no visible change.
  return remoteModified.isAfter(
    localModified.add(const Duration(milliseconds: 2)),
  );
}

/// Whether a remote record should overwrite the local row. Content-
/// identical records are skipped entirely: no DB write means no Drift
/// watch emission, so screens do not rebuild/flicker on echo syncs
/// (our own pushes coming back through listeners) or no-op syncs.
/// When content differs but the local row is newer (offline edit not
/// yet pushed), pull also skips - the push phase will upload it.
bool _shouldApplyRemote(
  Map<String, dynamic> remote,
  DateTime? localModified,
  Map<String, dynamic> localSerialized,
) {
  if (_diffChanges(localSerialized, remote).isEmpty) return false;
  return _remoteNewer(remote, localModified);
}

Future<void> _deleteLocalWalletCascade(String pk) async {
  await (database.delete(
    database.transactions,
  )..where((t) => t.walletFk.equals(pk))).go();
  await (database.delete(
    database.wallets,
  )..where((t) => t.walletPk.equals(pk))).go();
}

Future<void> _deleteLocalCategoryCascade(String pk) async {
  await (database.delete(
    database.transactions,
  )..where((t) => t.categoryFk.equals(pk) | t.subCategoryFk.equals(pk))).go();
  await (database.delete(
    database.categoryBudgetLimits,
  )..where((t) => t.categoryFk.equals(pk))).go();
  await (database.delete(
    database.categories,
  )..where((t) => t.categoryPk.equals(pk) | t.mainCategoryPk.equals(pk))).go();
}

Future<void> _deleteLocalBudgetCascade(String pk) async {
  await (database.delete(
    database.categoryBudgetLimits,
  )..where((t) => t.budgetFk.equals(pk))).go();
  await (database.delete(
    database.budgets,
  )..where((t) => t.budgetPk.equals(pk))).go();
}

Future<void> _deleteLocalObjectiveCascade(String pk) async {
  List<Transaction> affected =
      await (database.select(database.transactions)..where(
            (t) => t.objectiveFk.equals(pk) | t.objectiveLoanFk.equals(pk),
          ))
          .get();
  if (affected.isNotEmpty) {
    await database.batch((batch) {
      for (Transaction t in affected) {
        batch.insert(
          database.transactions,
          t
              .copyWith(objectiveFk: Value(null), objectiveLoanFk: Value(null))
              .toCompanion(true),
          mode: InsertMode.insertOrReplace,
        );
      }
    });
  }
  await (database.delete(
    database.objectives,
  )..where((t) => t.objectivePk.equals(pk))).go();
}

Future<int> _pullAll(
  Map<String, Map<String, Map<String, dynamic>>> remote,
) async {
  int appliedChanges = 0;
  // ---- wallets (id is the same everywhere, incl. default wallet "0")
  Map<String, TransactionWallet> localWallets = {
    for (TransactionWallet w in await database.getAllWallets()) w.walletPk: w,
  };
  for (MapEntry<String, Map<String, dynamic>> entry
      in remote["wallets"]!.entries) {
    Map<String, dynamic> data = entry.value;
    if (data["_deleted"] == true) {
      if (localWallets.containsKey(entry.key)) {
        await _deleteLocalWalletCascade(entry.key);
        appliedChanges++;
      }
      continue;
    }
    TransactionWallet? local = localWallets[entry.key];
    if (local == null ||
        _shouldApplyRemote(
          data,
          local.dateTimeModified ?? local.dateCreated,
          _walletToMap(local),
        )) {
      TransactionWallet wallet = _walletFromMap(entry.key, data);
      await database
          .into(database.wallets)
          .insert(wallet.toCompanion(true), mode: InsertMode.insertOrReplace);
      appliedChanges++;
    }
  }

  // ---- categories (dedupe by name+income, subcategories after mains)
  Map<String, String> catMap = {}; // remote pk -> local pk
  List<TransactionCategory> localCats = await database
      .select(database.categories)
      .get();
  Map<String, TransactionCategory> localCatsByPk = {
    for (TransactionCategory c in localCats) c.categoryPk: c,
  };
  Map<String, String> localCatKeyToPk = {};
  for (TransactionCategory c in localCats) {
    if (c.mainCategoryPk == null) {
      localCatKeyToPk["${c.name}|${c.income}|"] = c.categoryPk;
    }
  }
  List<MapEntry<String, Map<String, dynamic>>> catEntries =
      remote["categories"]!.entries.toList()..sort((a, b) {
        int am = a.value["mainCategoryPk"] == null ? 0 : 1;
        int bm = b.value["mainCategoryPk"] == null ? 0 : 1;
        return am.compareTo(bm);
      });
  for (MapEntry<String, Map<String, dynamic>> entry in catEntries) {
    Map<String, dynamic> data = entry.value;
    if (data["_deleted"] == true) {
      catMap[entry.key] = entry.key;
      if (localCatsByPk.containsKey(entry.key)) {
        await _deleteLocalCategoryCascade(entry.key);
        appliedChanges++;
      }
      continue;
    }
    String? remoteMain = data["mainCategoryPk"]?.toString();
    String? localMain = remoteMain == null
        ? null
        : (catMap[remoteMain] ?? remoteMain);
    TransactionCategory? localByPk = localCatsByPk[entry.key];
    if (localByPk != null) {
      catMap[entry.key] = entry.key;
      if (_shouldApplyRemote(
        data,
        localByPk.dateTimeModified ?? localByPk.dateCreated,
        _categoryToMap(localByPk, remoteMainPk: remoteMain),
      )) {
        TransactionCategory cat = _categoryFromMap(
          entry.key,
          data,
          localMainPk: localMain,
        );
        await database
            .into(database.categories)
            .insert(cat.toCompanion(true), mode: InsertMode.insertOrReplace);
        appliedChanges++;
      }
      continue;
    }
    String key =
        "${_toStr(data["name"], "")}|${_toBool(data["income"], false)}|${localMain ?? ""}";
    String? existingLocalPk = localCatKeyToPk[key];
    if (existingLocalPk != null) {
      catMap[entry.key] = existingLocalPk;
      continue;
    }
    TransactionCategory cat = _categoryFromMap(
      entry.key,
      data,
      localMainPk: localMain,
    );
    await database
        .into(database.categories)
        .insert(cat.toCompanion(true), mode: InsertMode.insertOrReplace);
    appliedChanges++;
    catMap[entry.key] = entry.key;
    localCatKeyToPk[key] = entry.key;
    localCatsByPk[entry.key] = cat;
  }

  // ---- budgets
  Map<String, Budget> localBudgets = {
    for (Budget b in await database.getAllBudgets()) b.budgetPk: b,
  };
  for (MapEntry<String, Map<String, dynamic>> entry
      in remote["budgets"]!.entries) {
    Map<String, dynamic> data = entry.value;
    if (data["_deleted"] == true) {
      if (localBudgets.containsKey(entry.key)) {
        await _deleteLocalBudgetCascade(entry.key);
        appliedChanges++;
      }
      continue;
    }
    Budget? local = localBudgets[entry.key];
    if (local == null ||
        _shouldApplyRemote(
          data,
          local.dateTimeModified ?? local.dateCreated,
          _budgetToMap(
            local,
            remoteCategoryFks: _stringListFrom(data["categoryFks"]) ?? [],
            remoteCategoryFksExclude:
                _stringListFrom(data["categoryFksExclude"]) ?? [],
            remoteWalletFks: _stringListFrom(data["walletFks"]) ?? [],
            remoteWalletFk: data["walletFk"]?.toString() ?? "0",
          ),
        )) {
      List<String>? remoteCatFks = _stringListFrom(data["categoryFks"]);
      List<String>? remoteCatFksExclude = _stringListFrom(
        data["categoryFksExclude"],
      );
      Budget budget = _budgetFromMap(
        entry.key,
        data,
        localCategoryFks: remoteCatFks?.map((pk) => catMap[pk] ?? pk).toList(),
        localCategoryFksExclude: remoteCatFksExclude
            ?.map((pk) => catMap[pk] ?? pk)
            .toList(),
      );
      await database
          .into(database.budgets)
          .insert(budget.toCompanion(true), mode: InsertMode.insertOrReplace);
      appliedChanges++;
    }
  }

  // ---- objectives
  Map<String, Objective> localObjectives = {
    for (Objective o in await database.select(database.objectives).get())
      o.objectivePk: o,
  };
  for (MapEntry<String, Map<String, dynamic>> entry
      in remote["objectives"]!.entries) {
    Map<String, dynamic> data = entry.value;
    if (data["_deleted"] == true) {
      if (localObjectives.containsKey(entry.key)) {
        await _deleteLocalObjectiveCascade(entry.key);
        appliedChanges++;
      }
      continue;
    }
    Objective? local = localObjectives[entry.key];
    if (local == null ||
        _shouldApplyRemote(
          data,
          local.dateTimeModified ?? local.dateCreated,
          _objectiveToMap(
            local,
            remoteWalletFk: data["walletFk"]?.toString() ?? "0",
          ),
        )) {
      Objective objective = _objectiveFromMap(entry.key, data);
      await database
          .into(database.objectives)
          .insert(
            objective.toCompanion(true),
            mode: InsertMode.insertOrReplace,
          );
      appliedChanges++;
    }
  }

  // ---- category budget limits
  Map<String, CategoryBudgetLimit> localLimits = {
    for (CategoryBudgetLimit l in await database.getAllCategorySpendingLimits())
      l.categoryLimitPk: l,
  };
  for (MapEntry<String, Map<String, dynamic>> entry
      in remote["categoryBudgetLimits"]!.entries) {
    Map<String, dynamic> data = entry.value;
    if (data["_deleted"] == true) {
      if (localLimits.containsKey(entry.key)) {
        await (database.delete(
          database.categoryBudgetLimits,
        )..where((t) => t.categoryLimitPk.equals(entry.key))).go();
        appliedChanges++;
      }
      continue;
    }
    CategoryBudgetLimit? local = localLimits[entry.key];
    if (local == null ||
        _shouldApplyRemote(
          data,
          local.dateTimeModified,
          _limitToMap(local, remoteCategoryFk: _toStr(data["categoryFk"], "0")),
        )) {
      String remoteCat = _toStr(data["categoryFk"], "0");
      CategoryBudgetLimit limit = _limitFromMap(
        entry.key,
        data,
        localCategoryFk: catMap[remoteCat] ?? remoteCat,
      );
      await database
          .into(database.categoryBudgetLimits)
          .insert(limit.toCompanion(true), mode: InsertMode.insertOrReplace);
      appliedChanges++;
    }
  }

  // ---- transactions
  Map<String, Transaction> localTxns = {
    for (Transaction t in await database.select(database.transactions).get())
      t.transactionPk: t,
  };
  for (MapEntry<String, Map<String, dynamic>> entry
      in remote["transactions"]!.entries) {
    Map<String, dynamic> data = entry.value;
    if (data["_deleted"] == true) {
      if (localTxns.containsKey(entry.key)) {
        await (database.delete(
          database.transactions,
        )..where((t) => t.transactionPk.equals(entry.key))).go();
        appliedChanges++;
      }
      continue;
    }
    Transaction? local = localTxns[entry.key];
    if (local == null ||
        _shouldApplyRemote(
          data,
          local.dateTimeModified ?? local.dateCreated,
          _transactionToMap(
            local,
            remoteCategoryFk: _toStr(data["categoryFk"], "0"),
            remoteSubCategoryFk: data["subCategoryFk"]?.toString(),
            remoteWalletFk: data["walletFk"]?.toString() ?? "0",
          ),
        )) {
      String remoteCat = _toStr(data["categoryFk"], "0");
      String? remoteSub = data["subCategoryFk"]?.toString();
      Transaction txn = _transactionFromMap(
        entry.key,
        data,
        localCategoryFk: catMap[remoteCat] ?? remoteCat,
        localSubCategoryFk: remoteSub == null
            ? null
            : (catMap[remoteSub] ?? remoteSub),
      );
      await database
          .into(database.transactions)
          .insert(txn.toCompanion(true), mode: InsertMode.insertOrReplace);
      appliedChanges++;
    }
  }
  return appliedChanges;
}

Future<bool> _localEntityExists(String collection, String pk) async {
  List<dynamic> rows;
  switch (collection) {
    case "wallets":
      rows = await (database.select(
        database.wallets,
      )..where((t) => t.walletPk.equals(pk))).get();
      break;
    case "categories":
      rows = await (database.select(
        database.categories,
      )..where((t) => t.categoryPk.equals(pk))).get();
      break;
    case "budgets":
      rows = await (database.select(
        database.budgets,
      )..where((t) => t.budgetPk.equals(pk))).get();
      break;
    case "objectives":
      rows = await (database.select(
        database.objectives,
      )..where((t) => t.objectivePk.equals(pk))).get();
      break;
    case "categoryBudgetLimits":
      rows = await (database.select(
        database.categoryBudgetLimits,
      )..where((t) => t.categoryLimitPk.equals(pk))).get();
      break;
    default:
      rows = await (database.select(
        database.transactions,
      )..where((t) => t.transactionPk.equals(pk))).get();
  }
  return rows.isNotEmpty;
}

String? _collectionForDeleteType(DeleteLogType type) {
  switch (type) {
    case DeleteLogType.TransactionWallet:
      return "wallets";
    case DeleteLogType.TransactionCategory:
      return "categories";
    case DeleteLogType.Budget:
      return "budgets";
    case DeleteLogType.CategoryBudgetLimit:
      return "categoryBudgetLimits";
    case DeleteLogType.Objective:
      return "objectives";
    case DeleteLogType.Transaction:
      return "transactions";
    default:
      return null;
  }
}

String _entityLabel(String collection) {
  switch (collection) {
    case "wallets":
      return "Account";
    case "categories":
      return "Category";
    case "budgets":
      return "Budget";
    case "objectives":
      return "Goal";
    case "categoryBudgetLimits":
      return "Budget Category Limit";
    default:
      return "Transaction";
  }
}

Future<void> _processDeleteLogs(
  FirebaseFirestore db,
  Map<String, Map<String, Map<String, dynamic>>> remote,
) async {
  if (!orgIsAdmin()) return; // only admin deletes propagate as tombstones
  List<DeleteLog> logs = await database.getAllDeleteLogs();
  List<String> processedLogPks = [];
  for (DeleteLog log in logs) {
    String? collection = _collectionForDeleteType(log.type);
    if (collection == null) continue;
    if (!_orgEligible(log.dateTimeModified, log.dateTimeModified)) continue;
    Map<String, Map<String, dynamic>> remoteMap = remote[collection]!;
    Map<String, dynamic>? remoteDoc = remoteMap[log.entryPk];
    if (remoteDoc != null && remoteDoc["_deleted"] == true) {
      processedLogPks.add(log.deleteLogPk);
      continue;
    }
    if (remoteDoc == null) {
      // Never existed in the organization on the server (e.g. a local
      // pre-join delete): nothing to propagate, safe to drop the log.
      processedLogPks.add(log.deleteLogPk);
      continue;
    }
    if (await _localEntityExists(collection, log.entryPk)) continue;
    String name = _toStr(remoteDoc["name"], log.entryPk);
    Map<String, dynamic> tombstone = {
      ...remoteDoc,
      "_deleted": true,
      "updatedAt": Timestamp.now(),
      "deletedBy": _currentEmail(),
      "deletedAt": Timestamp.now(),
    };
    try {
      await _col(
        db,
        collection,
      ).doc(log.entryPk).set(tombstone, SetOptions(merge: true));
      remoteMap[log.entryPk] = tombstone;
      processedLogPks.add(log.deleteLogPk);
      await _writeActivity(
        db,
        action: "delete",
        entityType: _entityLabel(collection),
        entityId: log.entryPk,
        entityName: name,
        summary:
            "${_currentEmail()} deleted ${_entityLabel(collection)} \"$name\"",
      );
    } catch (e) {
      print("Org tombstone push failed $collection/${log.entryPk}: $e");
    }
  }
  if (processedLogPks.isNotEmpty) {
    await (database.delete(
      database.deleteLogs,
    )..where((t) => t.deleteLogPk.isIn(processedLogPks))).go();
  }
}

Future<void> _pushEntity(
  FirebaseFirestore db,
  String collection,
  Map<String, Map<String, dynamic>> remoteMap,
  String docId,
  Map<String, dynamic> fields,
  bool eligible,
  String entityType,
  String entityName,
) async {
  Map<String, dynamic>? remoteDoc = remoteMap[docId];
  try {
    if (remoteDoc == null) {
      if (!eligible) return;
      await _col(db, collection).doc(docId).set(fields);
      remoteMap[docId] = fields;
      await _writeActivity(
        db,
        action: "create",
        entityType: entityType,
        entityId: docId,
        entityName: entityName,
        summary: "${_currentEmail()} created $entityType \"$entityName\"",
      );
      return;
    }
    if (remoteDoc["_deleted"] == true) {
      if (!eligible) return;
      await _col(
        db,
        collection,
      ).doc(docId).set(fields, SetOptions(merge: true));
      remoteMap[docId] = fields;
      await _writeActivity(
        db,
        action: "create",
        entityType: entityType,
        entityId: docId,
        entityName: entityName,
        summary: "${_currentEmail()} recreated $entityType \"$entityName\"",
      );
      return;
    }
    Map<String, String> changes = _diffChanges(fields, remoteDoc);
    if (changes.isEmpty) return;
    if (!eligible) return;
    await _col(db, collection).doc(docId).set(fields, SetOptions(merge: true));
    remoteMap[docId] = {...remoteDoc, ...fields};
    await _writeActivity(
      db,
      action: "update",
      entityType: entityType,
      entityId: docId,
      entityName: entityName,
      summary: "${_currentEmail()} edited $entityType \"$entityName\"",
      changes: changes,
    );
  } catch (e) {
    print("Org push failed $collection/$docId: $e");
  }
}

Future<void> _pushAll(
  FirebaseFirestore db,
  Map<String, Map<String, Map<String, dynamic>>> remote,
) async {
  Map<String, Map<String, dynamic>> remoteWallets = remote["wallets"]!;
  Map<String, Map<String, dynamic>> remoteCats = remote["categories"]!;
  Map<String, Map<String, dynamic>> remoteBudgets = remote["budgets"]!;
  Map<String, Map<String, dynamic>> remoteObjectives = remote["objectives"]!;
  Map<String, Map<String, dynamic>> remoteLimits =
      remote["categoryBudgetLimits"]!;
  Map<String, Map<String, dynamic>> remoteTxns = remote["transactions"]!;

  List<TransactionWallet> localWallets = await database.getAllWallets();
  Map<String, TransactionWallet> localWalletsById = {
    for (TransactionWallet w in localWallets) w.walletPk: w,
  };
  List<TransactionCategory> localCats = await database
      .select(database.categories)
      .get();
  Map<String, TransactionCategory> localCatsById = {
    for (TransactionCategory c in localCats) c.categoryPk: c,
  };

  Future<String> resolveWalletId(String localPk) async {
    if (remoteWallets.containsKey(localPk)) return localPk;
    TransactionWallet? wallet = localWalletsById[localPk];
    if (wallet == null) return localPk;
    Map<String, dynamic> fields = _walletToMap(wallet);
    try {
      await _col(db, "wallets").doc(localPk).set(fields);
      remoteWallets[localPk] = fields;
      await _writeActivity(
        db,
        action: "create",
        entityType: "Account",
        entityId: localPk,
        entityName: wallet.name,
        summary:
            "${_currentEmail()} created Account \"${wallet.name}\" (via transaction sync)",
      );
    } catch (e) {
      print("Org wallet on-demand push failed $localPk: $e");
    }
    return localPk;
  }

  Future<String> resolveCategoryId(String localPk, [int depth = 0]) async {
    if (remoteCats.containsKey(localPk)) return localPk;
    TransactionCategory? cat = localCatsById[localPk];
    if (cat == null) return localPk;
    // Match an existing remote main category with the same name.
    if (cat.mainCategoryPk == null && depth == 0) {
      for (MapEntry<String, Map<String, dynamic>> entry in remoteCats.entries) {
        Map<String, dynamic> data = entry.value;
        if (data["_deleted"] == true) continue;
        if (_toStr(data["name"], "") == cat.name &&
            _toBool(data["income"], false) == cat.income &&
            data["mainCategoryPk"] == null) {
          return entry.key;
        }
      }
    }
    String? remoteMain;
    if (cat.mainCategoryPk != null && depth < 2) {
      remoteMain = await resolveCategoryId(cat.mainCategoryPk!, depth + 1);
    }
    Map<String, dynamic> fields = _categoryToMap(cat, remoteMainPk: remoteMain);
    try {
      await _col(db, "categories").doc(localPk).set(fields);
      remoteCats[localPk] = fields;
      await _writeActivity(
        db,
        action: "create",
        entityType: "Category",
        entityId: localPk,
        entityName: cat.name,
        summary:
            "${_currentEmail()} created Category \"${cat.name}\" (via transaction sync)",
      );
    } catch (e) {
      print("Org category on-demand push failed $localPk: $e");
    }
    return localPk;
  }

  // wallets
  for (TransactionWallet w in localWallets) {
    await _pushEntity(
      db,
      "wallets",
      remoteWallets,
      w.walletPk,
      _walletToMap(w),
      _orgEligible(w.dateTimeModified, w.dateCreated),
      "Account",
      w.name,
    );
  }

  // categories (mains first)
  List<TransactionCategory> sortedCats = [...localCats]
    ..sort(
      (a, b) => (a.mainCategoryPk == null ? 0 : 1).compareTo(
        b.mainCategoryPk == null ? 0 : 1,
      ),
    );
  for (TransactionCategory c in sortedCats) {
    String? remoteMain = c.mainCategoryPk == null
        ? null
        : await resolveCategoryId(c.mainCategoryPk!);
    Map<String, dynamic> fields = _categoryToMap(c, remoteMainPk: remoteMain);
    // Find remote doc: same id, or same-name main category.
    String docId = c.categoryPk;
    Map<String, dynamic>? remoteDoc = remoteCats[docId];
    if (remoteDoc == null && c.mainCategoryPk == null) {
      for (MapEntry<String, Map<String, dynamic>> entry in remoteCats.entries) {
        Map<String, dynamic> data = entry.value;
        if (data["_deleted"] == true) continue;
        if (_toStr(data["name"], "") == c.name &&
            _toBool(data["income"], false) == c.income &&
            data["mainCategoryPk"] == null) {
          docId = entry.key;
          remoteDoc = data;
          break;
        }
      }
    }
    await _pushEntity(
      db,
      "categories",
      remoteCats,
      docId,
      fields,
      _orgEligible(c.dateTimeModified, c.dateCreated),
      "Category",
      c.name,
    );
  }

  // budgets
  for (Budget b in await database.getAllBudgets()) {
    List<String> remoteCatFks = [];
    for (String pk in (b.categoryFks ?? [])) {
      remoteCatFks.add(await resolveCategoryId(pk));
    }
    List<String> remoteCatFksExclude = [];
    for (String pk in (b.categoryFksExclude ?? [])) {
      remoteCatFksExclude.add(await resolveCategoryId(pk));
    }
    List<String> remoteWalletFks = [];
    for (String pk in (b.walletFks ?? [])) {
      remoteWalletFks.add(await resolveWalletId(pk));
    }
    String remoteWalletFk = await resolveWalletId(b.walletFk);
    await _pushEntity(
      db,
      "budgets",
      remoteBudgets,
      b.budgetPk,
      _budgetToMap(
        b,
        remoteCategoryFks: remoteCatFks,
        remoteCategoryFksExclude: remoteCatFksExclude,
        remoteWalletFks: remoteWalletFks,
        remoteWalletFk: remoteWalletFk,
      ),
      _orgEligible(b.dateTimeModified, b.dateCreated),
      "Budget",
      b.name,
    );
  }

  // objectives
  for (Objective o in await database.select(database.objectives).get()) {
    String remoteWalletFk = await resolveWalletId(o.walletFk);
    await _pushEntity(
      db,
      "objectives",
      remoteObjectives,
      o.objectivePk,
      _objectiveToMap(o, remoteWalletFk: remoteWalletFk),
      _orgEligible(o.dateTimeModified, o.dateCreated),
      "Goal",
      o.name,
    );
  }

  // category budget limits (only for budgets that exist remotely)
  for (CategoryBudgetLimit l in await database.getAllCategorySpendingLimits()) {
    if (!remoteBudgets.containsKey(l.budgetFk)) continue;
    String remoteCat = await resolveCategoryId(l.categoryFk);
    await _pushEntity(
      db,
      "categoryBudgetLimits",
      remoteLimits,
      l.categoryLimitPk,
      _limitToMap(l, remoteCategoryFk: remoteCat),
      _orgEligible(l.dateTimeModified, l.dateTimeModified),
      "Budget Category Limit",
      l.categoryLimitPk,
    );
  }

  // transactions
  for (Transaction t in await database.select(database.transactions).get()) {
    String remoteCat = await resolveCategoryId(t.categoryFk);
    String? remoteSub = t.subCategoryFk == null
        ? null
        : await resolveCategoryId(t.subCategoryFk!);
    String remoteWallet = await resolveWalletId(t.walletFk);
    TransactionCategory? localCat = localCatsById[t.categoryFk];
    TransactionWallet? localWallet = localWalletsById[t.walletFk];
    await _pushEntity(
      db,
      "transactions",
      remoteTxns,
      t.transactionPk,
      _transactionToMap(
        t,
        remoteCategoryFk: remoteCat,
        remoteSubCategoryFk: remoteSub,
        remoteWalletFk: remoteWallet,
        categoryName: localCat?.name,
        walletName: localWallet?.name,
      ),
      _orgEligible(t.dateTimeModified, t.dateCreated),
      "Transaction",
      t.name,
    );
  }
}

/// ---------------------------------------------------------------- live sync
///
/// Live sync = Firestore snapshot listeners (remote changes) + Drift
/// watch streams (local changes), both feeding a debounced reconcile
/// via scheduleOrgSync(). Flow for an edit by member A:
///   local DB write -> watch fires -> ~1.2s later syncOrgData pushes
///   to Firestore (+ activity log entry) -> member B's snapshot
///   listener fires -> ~1.2s later B pulls and the UI updates.
/// Echo events (our own writes coming back through listeners) settle
/// because the reconcile finds no diff on the next pass.

bool _orgLiveStarted = false;
bool _orgSyncPending = false;
Timer? _orgSyncTimer;
final List<StreamSubscription<dynamic>> _orgLiveSubs = [];

void scheduleOrgSync({Duration delay = const Duration(milliseconds: 1200)}) {
  if (!orgModeEnabled()) return;
  if (_orgSyncRunning) {
    _orgSyncPending = true;
    return;
  }
  _orgSyncTimer?.cancel();
  _orgSyncTimer = Timer(delay, () async {
    await syncOrgData();
  });
}

Future<void> stopOrgLiveSync() async {
  _orgSyncTimer?.cancel();
  _orgSyncTimer = null;
  List<StreamSubscription<dynamic>> subs = [..._orgLiveSubs];
  _orgLiveSubs.clear();
  _orgLiveStarted = false;
  _orgSyncPending = false;
  for (StreamSubscription<dynamic> sub in subs) {
    await sub.cancel();
  }
}

void _ensureOrgLiveSyncStarted(FirebaseFirestore db) {
  if (_orgLiveStarted || !orgModeEnabled()) return;
  _orgLiveStarted = true;

  // Remote changes on any org collection (incl. members/invitations, so
  // role grants/revocations apply live) -> debounced reconcile.
  for (String name in [...orgCollections, "members", "invitations"]) {
    _orgLiveSubs.add(
      _col(db, name).snapshots().listen(
        (_) {
          scheduleOrgSync();
        },
        onError: (Object e) {
          print("Org live listener $name error: $e");
        },
      ),
    );
  }

  // Local changes (user edits, auto transactions, imports) -> debounced
  // push reconcile. Writes made by the pull phase itself are skipped
  // because _orgSyncRunning is true while they happen.
  final List<Stream<dynamic>> localStreams = <Stream<dynamic>>[
    database.select(database.transactions).watch(),
    database.select(database.wallets).watch(),
    database.select(database.categories).watch(),
    database.select(database.budgets).watch(),
    database.select(database.objectives).watch(),
    database.select(database.categoryBudgetLimits).watch(),
  ];
  for (Stream<dynamic> stream in localStreams) {
    _orgLiveSubs.add(
      stream.listen(
        (_) {
          if (!_orgSyncRunning) scheduleOrgSync();
        },
        onError: (Object e) {
          print("Org local watch error: $e");
        },
      ),
    );
  }
}

/// ---------------------------------------------------------------- entrypoint

Future<bool> syncOrgData() async {
  if (!orgModeEnabled()) return false;
  if (_orgSyncRunning) return false;
  _orgSyncRunning = true;
  try {
    FirebaseFirestore? db = await orgDb();
    if (db == null) return false;
    String role = await ensureOrgMembership(db);
    if (role == "none") {
      await stopOrgLiveSync();
      return false;
    }
    _ensureOrgLiveSyncStarted(db);

    Map<String, Map<String, Map<String, dynamic>>> remote = {};
    for (String name in orgCollections) {
      remote[name] = await _fetchCollection(db, name);
    }

    int appliedChanges = await _pullAll(remote);
    await _processDeleteLogs(db, remote);
    if (orgIsAdmin() || orgIsEditor()) {
      await _pushAll(db, remote);
    }
    // No page refresh for the sync timestamp itself: stream-based
    // screens update on their own when rows change. The transactions
    // list screen is setState-driven, so refresh just that page (in
    // place, scroll preserved) when the pull actually applied changes.
    await _setSetting(
      "orgLastSyncAt",
      DateTime.now().toIso8601String(),
      pages: appliedChanges > 0 ? [1] : [],
    );
    return true;
  } catch (e) {
    print("Org sync failed: $e");
    return false;
  } finally {
    _orgSyncRunning = false;
    if (_orgSyncPending) {
      // Changes arrived (remote listener / local watch) while this sync
      // was running: run one more debounced pass to pick them up.
      _orgSyncPending = false;
      scheduleOrgSync(delay: const Duration(milliseconds: 300));
    }
  }
}
