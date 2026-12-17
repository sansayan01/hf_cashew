// Organization activity log viewer.
//
// Every create / edit / delete (transactions, accounts, budgets,
// goals, categories, members and role changes) performed by any
// member is recorded in Firestore `activity_logs` by orgSync.dart.
// Entries are immutable (see firestore.rules) and visible to all
// organization members.

import 'package:budget/struct/orgConfig.dart';
import 'package:budget/struct/orgSync.dart';
import 'package:budget/widgets/framework/pageFramework.dart';
import 'package:budget/widgets/textWidgets.dart';
import 'package:cloud_firestore/cloud_firestore.dart' hide Transaction;
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

class OrgActivityPage extends StatefulWidget {
  const OrgActivityPage({super.key});

  @override
  State<OrgActivityPage> createState() => _OrgActivityPageState();
}

class _OrgActivityPageState extends State<OrgActivityPage> {
  FirebaseFirestore? _db;
  bool _dbError = false;

  @override
  void initState() {
    super.initState();
    _loadDb();
  }

  Future<void> _loadDb() async {
    FirebaseFirestore? db = await orgDb();
    if (!mounted) return;
    setState(() {
      _db = db;
      _dbError = db == null;
    });
  }

  IconData _iconFor(String entityType, String action) {
    switch (entityType) {
      case "Transaction":
        return action == "delete"
            ? Icons.delete_outline_rounded
            : Icons.receipt_long_rounded;
      case "Account":
        return Icons.account_balance_wallet_rounded;
      case "Budget":
        return Icons.pie_chart_rounded;
      case "Goal":
        return Icons.flag_rounded;
      case "Category":
        return Icons.category_rounded;
      case "Member":
        return Icons.person_rounded;
      default:
        return Icons.history_rounded;
    }
  }

  String _formatTime(dynamic value) {
    DateTime? date;
    if (value is Timestamp) {
      date = value.toDate();
    } else if (value is DateTime) {
      date = value;
    } else if (value is String) {
      date = DateTime.tryParse(value);
    }
    if (date == null) return "";
    return DateFormat("dd MMM yyyy, hh:mm a").format(date);
  }

  Widget _activityTile(Map<String, dynamic> data) {
    String summary = (data["summary"] ?? "").toString();
    String actorName = (data["actorName"] ?? "").toString();
    String actorEmail = (data["actorEmail"] ?? "").toString();
    String actorRole = (data["actorRole"] ?? "").toString();
    String entityType = (data["entityType"] ?? "").toString();
    String action = (data["action"] ?? "").toString();
    String entityName = (data["entityName"] ?? "").toString();
    if (summary.isEmpty) {
      summary = "$actorName $action $entityType $entityName".trim();
    }
    Map<String, dynamic> changes = {};
    dynamic rawChanges = data["changes"];
    if (rawChanges is Map) {
      changes = rawChanges.map((k, v) => MapEntry(k.toString(), v));
    }
    String actorLine = actorName.isNotEmpty && actorName != actorEmail
        ? "$actorName ($actorEmail)"
        : actorEmail;
    if (actorRole.isNotEmpty) actorLine = "$actorLine - $actorRole";
    String time = _formatTime(data["timestamp"]);
    if (time.isNotEmpty) actorLine = "$actorLine - $time";

    return Container(
      margin: const EdgeInsetsDirectional.only(bottom: 10),
      padding: const EdgeInsetsDirectional.all(14),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(15),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            _iconFor(entityType, action),
            color: Theme.of(context).colorScheme.primary,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextFont(text: summary, fontSize: 15, maxLines: 4),
                const SizedBox(height: 3),
                TextFont(text: actorLine, fontSize: 12, maxLines: 2),
                if (changes.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  ...changes.entries.map(
                    (entry) => TextFont(
                      text: "${entry.key}: ${entry.value}",
                      fontSize: 12,
                      maxLines: 3,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return PageFramework(
      title: "Activity - ${OrgConfig.orgName}",
      listWidgets: [
        Padding(
          padding: const EdgeInsetsDirectional.symmetric(horizontal: 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const TextFont(
                text: "Every new entry, edit and delete by any member is recorded here for everyone to see.",
                fontSize: 15,
                maxLines: 3,
              ),
              const SizedBox(height: 14),
              if (_dbError || _db == null)
                const TextFont(
                  text: "Could not connect to the organization activity log. Check your internet connection and Firebase configuration (see ORG_SETUP.md), then reopen this page.",
                  fontSize: 14,
                  maxLines: 5,
                )
              else
                StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
                  stream: _db!
                      .collection("organizations")
                      .doc(orgId())
                      .collection("activity_logs")
                      .orderBy("timestamp", descending: true)
                      .limit(100)
                      .snapshots(),
                  builder: (context, snapshot) {
                    if (snapshot.connectionState == ConnectionState.waiting) {
                      return const Padding(
                        padding: EdgeInsets.all(16),
                        child: Center(child: CircularProgressIndicator()),
                      );
                    }
                    if (snapshot.hasError) {
                      return TextFont(
                        text:
                            "Could not load activity: ${snapshot.error}\nIf this is the first setup, publish firestore.rules (see ORG_SETUP.md).",
                        fontSize: 14,
                        maxLines: 6,
                      );
                    }
                    List<QueryDocumentSnapshot<Map<String, dynamic>>> docs =
                        snapshot.data?.docs ?? [];
                    if (docs.isEmpty) {
                      return const TextFont(
                        text: "No activity recorded yet. Actions taken by members will appear here.",
                        fontSize: 14,
                        maxLines: 3,
                      );
                    }
                    return Column(
                      children: docs
                          .map((doc) => _activityTile(doc.data()))
                          .toList(),
                    );
                  },
                ),
              const SizedBox(height: 24),
            ],
          ),
        ),
      ],
    );
  }
}
