// Organization members page: shows who has access to the shared
// organization data and (for admins) invite members / change roles /
// remove members. All changes are written to the activity log.

import 'package:budget/struct/orgConfig.dart';
import 'package:budget/struct/orgSync.dart';
import 'package:budget/struct/settings.dart';
import 'package:budget/widgets/button.dart';
import 'package:budget/widgets/framework/pageFramework.dart';
import 'package:budget/widgets/globalSnackbar.dart';
import 'package:budget/widgets/openSnackbar.dart';
import 'package:budget/widgets/textWidgets.dart';
import 'package:cloud_firestore/cloud_firestore.dart' hide Transaction;
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';

class OrgMembersPage extends StatefulWidget {
  const OrgMembersPage({super.key});

  @override
  State<OrgMembersPage> createState() => _OrgMembersPageState();
}

class _OrgMembersPageState extends State<OrgMembersPage> {
  FirebaseFirestore? _db;
  bool _dbError = false;
  final TextEditingController _emailController = TextEditingController();
  String _inviteRole = "viewer";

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

  @override
  void dispose() {
    _emailController.dispose();
    super.dispose();
  }

  String get _myEmail =>
      (FirebaseAuth.instance.currentUser?.email ?? "").toLowerCase();

  String _roleLabel(String role) {
    switch (role) {
      case "admin":
        return "Admin";
      case "editor":
        return "Editor (can add/edit, cannot delete)";
      default:
        return "Viewer (view only)";
    }
  }

  CollectionReference<Map<String, dynamic>> _membersCol() =>
      _db!.collection("organizations").doc(orgId()).collection("members");
  CollectionReference<Map<String, dynamic>> _invitesCol() =>
      _db!.collection("organizations").doc(orgId()).collection("invitations");

  Future<void> _invite() async {
    if (_db == null || !orgIsAdmin()) return;
    String email = _emailController.text.trim().toLowerCase();
    if (!email.contains("@")) {
      openSnackbar(
        SnackbarMessage(
          title: "Invalid email",
          description: "Please enter a valid Gmail address.",
        ),
      );
      return;
    }
    bool ok = await orgInviteMember(_db!, email, _inviteRole);
    if (!mounted) return;
    _emailController.clear();
    openSnackbar(
      SnackbarMessage(
        title: ok ? "Member invited" : "Could not invite member",
        description: ok
            ? "$email will get $_inviteRole access after signing in with this Gmail."
            : "Please try again.",
      ),
    );
  }

  Future<void> _changeRole(
    String collection,
    String docId,
    String current,
  ) async {
    if (_db == null || !orgIsAdmin()) return;
    String selected = current;
    await showDialog(
      context: context,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            return AlertDialog(
              title: const Text("Change role"),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (String role in ["viewer", "editor", "admin"])
                    RadioListTile<String>(
                      title: Text(_roleLabel(role)),
                      value: role,
                      groupValue: selected,
                      onChanged: (value) {
                        if (value != null) {
                          setDialogState(() => selected = value);
                        }
                      },
                    ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: const Text("Cancel"),
                ),
                TextButton(
                  onPressed: () async {
                    Navigator.of(dialogContext).pop();
                    await orgSetMemberRole(_db!, collection, docId, selected);
                    if (!mounted) return;
                    // Refresh cached role if this changed my own role.
                    if (collection == "members" && _db != null) {
                      await ensureOrgMembership(_db!);
                    }
                    openSnackbar(SnackbarMessage(title: "Role updated"));
                  },
                  child: const Text("Save"),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Future<void> _remove(String collection, String docId, String email) async {
    if (_db == null || !orgIsAdmin()) return;
    bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text("Remove $email?"),
        content: const Text(
          "This member will lose access to the organization data on their next sync.",
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text("Cancel"),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text("Remove"),
          ),
        ],
      ),
    );
    if (confirmed != true || _db == null) return;
    await orgRemoveMemberDoc(_db!, collection, docId);
    if (!mounted) return;
    openSnackbar(SnackbarMessage(title: "Member removed"));
  }

  Widget _memberTile(
    Map<String, dynamic> data,
    String docId,
    String collection,
  ) {
    String email = (data["email"] ?? "").toString();
    String name = (data["name"] ?? "").toString();
    String role = (data["role"] ?? "viewer").toString();
    String status = (data["status"] ?? "").toString();
    bool isMe = email.isNotEmpty && email == _myEmail;
    bool isInvite = collection == "invitations";
    return Container(
      margin: const EdgeInsetsDirectional.only(bottom: 10),
      padding: const EdgeInsetsDirectional.all(14),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(15),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextFont(
            text: name.isEmpty ? email : "$name${isMe ? " (You)" : ""}",
            fontSize: 16,
            maxLines: 2,
          ),
          const SizedBox(height: 2),
          TextFont(text: email, fontSize: 13, maxLines: 2),
          const SizedBox(height: 2),
          TextFont(
            text: isInvite
                ? "Invited as ${_roleLabel(role)} - not joined yet"
                : _roleLabel(role),
            fontSize: 13,
            maxLines: 2,
          ),
          if (status == "removed")
            const TextFont(text: "Removed", fontSize: 13, maxLines: 1),
          if (orgIsAdmin() && !isMe) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                TextButton(
                  onPressed: () => _changeRole(collection, docId, role),
                  child: const Text("Change role"),
                ),
                TextButton(
                  onPressed: () => _remove(collection, docId, email),
                  child: const Text("Remove"),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _memberStream(String collection, String emptyText) {
    if (_db == null) return const SizedBox.shrink();
    Query<Map<String, dynamic>> query = collection == "members"
        ? _membersCol()
        : _invitesCol();
    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: query.snapshots(),
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Padding(
            padding: EdgeInsets.all(16),
            child: Center(child: CircularProgressIndicator()),
          );
        }
        if (snapshot.hasError) {
          return TextFont(
            text: "Could not load members: ${snapshot.error}",
            fontSize: 14,
            maxLines: 4,
          );
        }
        List<QueryDocumentSnapshot<Map<String, dynamic>>> docs =
            snapshot.data?.docs ?? [];
        if (docs.isEmpty) {
          return TextFont(text: emptyText, fontSize: 14, maxLines: 3);
        }
        return Column(
          children: docs
              .map((doc) => _memberTile(doc.data(), doc.id, collection))
              .toList(),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    String role = orgCurrentRole();
    String? signedInEmail = FirebaseAuth.instance.currentUser?.email;

    return PageFramework(
      title: OrgConfig.orgName,
      listWidgets: [
        Padding(
          padding: const EdgeInsetsDirectional.symmetric(horizontal: 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextFont(
                text: "Organization members - everyone here can see all income and expenses.",
                fontSize: 15,
                maxLines: 4,
              ),
              const SizedBox(height: 12),
              Container(
                width: double.infinity,
                padding: const EdgeInsetsDirectional.all(14),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.secondaryContainer,
                  borderRadius: BorderRadius.circular(15),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    TextFont(
                      text: "Your role: ${_roleLabel(role)}",
                      fontSize: 16,
                      maxLines: 2,
                    ),
                    const SizedBox(height: 4),
                    TextFont(
                      text: role == "admin"
                          ? "You can manage data, members and permissions."
                          : role == "editor"
                          ? "You can add and edit entries. Only the admin can delete."
                          : role == "viewer"
                          ? "You can view everything. Editing is done by the admin/editors."
                          : "You are not a member yet. Ask the admin to invite this Gmail:",
                      fontSize: 13,
                      maxLines: 4,
                    ),
                    if (role == "none" && signedInEmail != null)
                      TextFont(text: signedInEmail, fontSize: 13, maxLines: 2),
                    if (signedInEmail == null)
                      const TextFont(
                        text: "You are not signed in. Sign in with Google (More > Login / Backup), then pull to refresh on the home page.",
                        fontSize: 13,
                        maxLines: 4,
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 20),
              if (_dbError)
                const TextFont(
                  text: "Could not connect to the organization. Check internet connection and Firebase configuration (see ORG_SETUP.md).",
                  fontSize: 14,
                  maxLines: 5,
                ),
              if (orgIsAdmin() && _db != null) ...[
                TextFont(
                  text: "Invite board member",
                  fontSize: 17,
                  maxLines: 1,
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _emailController,
                  keyboardType: TextInputType.emailAddress,
                  decoration: const InputDecoration(
                    labelText: "Gmail address",
                    hintText: "member@example.com",
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 8),
                DropdownButtonFormField<String>(
                  value: _inviteRole,
                  decoration: const InputDecoration(
                    labelText: "Role",
                    border: OutlineInputBorder(),
                  ),
                  items: const [
                    DropdownMenuItem(
                      value: "viewer",
                      child: Text("Viewer (view only)"),
                    ),
                    DropdownMenuItem(
                      value: "editor",
                      child: Text("Editor (add/edit, no delete)"),
                    ),
                  ],
                  onChanged: (value) {
                    if (value != null) setState(() => _inviteRole = value);
                  },
                ),
                const SizedBox(height: 10),
                Button(
                  label: "Invite member",
                  icon: Icons.person_add_alt_1_rounded,
                  onTap: _invite,
                ),
                const SizedBox(height: 20),
              ],
              TextFont(text: "Members", fontSize: 17, maxLines: 1),
              const SizedBox(height: 8),
              _memberStream("members", "No members yet."),
              const SizedBox(height: 12),
              TextFont(text: "Pending invitations", fontSize: 17, maxLines: 1),
              const SizedBox(height: 8),
              _memberStream("invitations", "No pending invitations."),
              const SizedBox(height: 24),
            ],
          ),
        ),
      ],
    );
  }
}
