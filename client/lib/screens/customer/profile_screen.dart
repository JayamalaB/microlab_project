import 'package:flutter/material.dart';
import 'package:microlab/theme/app_theme.dart';
import 'package:microlab/models.dart';
import 'package:microlab/utils/app_messages.dart';
import 'package:microlab/utils/refresh_helper.dart';
import 'package:microlab/widgets/customer/cx_widgets.dart';
import 'package:microlab/widgets/skeleton_loader.dart';
import 'package:microlab/utils/legal_links.dart';
import 'package:package_info_plus/package_info_plus.dart';

Future<void> _confirmLogout(BuildContext context, VoidCallback onLogout) async {
  final confirmed = await showCxConfirm(
    context,
    icon: Icons.logout_rounded,
    title: 'Logout?',
    message: 'Are you sure you want to logout from MicroLab?',
    confirmLabel: 'Logout',
    destructive: true,
  );
  if (confirmed == true) onLogout();
}

Future<void> _confirmDeleteAccount(BuildContext context, VoidCallback onDelete) async {
  final confirmed = await showCxConfirm(
    context,
    icon: Icons.delete_forever_rounded,
    title: 'Delete Account?',
    message: 'Your account will be deleted and you will be logged out. '
        'You will not be able to log in with this number again.\n\n'
        'Medical reports and payment records are kept only as long as '
        'the law requires.\n\n'
        'Our team will reach out to you to complete the deletion.',
    confirmLabel: 'Delete Account',
    destructive: true,
  );
  if (confirmed == true) onDelete();
}

class ProfileScreen extends StatelessWidget {
  final String mobile;
  final bool isVip;
  final List<MemberModel> members;
  final String? accountName;
  final VoidCallback onAddMember;
  final void Function(MemberModel) onEditMember;
  final void Function(MemberModel)? onViewMember;
  final void Function(MemberModel)? onRemoveMember;
  final VoidCallback onLogout;
  final VoidCallback? onFamilyMembers;
  final VoidCallback? onSavedAddresses;
  final VoidCallback? onBookingHistory;
  final VoidCallback? onHealthRecords;
  final VoidCallback? onHelpSupport;
  final VoidCallback? onDeleteAccount;
  // Pull-to-refresh: reloads the account and family members.
  final Future<void> Function()? onRefresh;
  // The account's first load: under way, or failed (retried with [onRetry]).
  final bool loading;
  final bool loadFailed;
  final VoidCallback? onRetry;
  final bool embedded;

  const ProfileScreen({
    super.key,
    required this.mobile,
    required this.members,
    this.accountName,
    required this.onAddMember,
    required this.onEditMember,
    this.onViewMember,
    this.onRemoveMember,
    required this.onLogout,
    this.onFamilyMembers,
    this.onSavedAddresses,
    this.onBookingHistory,
    this.onHealthRecords,
    this.onHelpSupport,
    this.onDeleteAccount,
    this.isVip = false,
    this.embedded = false,
    this.onRefresh,
    this.loading = false,
    this.loadFailed = false,
    this.onRetry,
  });

  MemberModel? get _self {
    try { return members.firstWhere((m) => m.relation == 'Self'); } catch (_) {}
    try { return members.firstWhere((m) => m.mobile == mobile); } catch (_) {}
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final topPad = embedded ? MediaQuery.of(context).padding.top : 0.0;
    final self = _self;
    final showSkeleton = loading && self == null;
    final showError    = loadFailed && !loading && self == null;

    final header = Container(
      color: AppColors.brandGreen,
      width: double.infinity,
      height: topPad + 56,
      padding: EdgeInsets.only(top: topPad),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Row(
          children: [
            const Text('Profile',
                style: TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.w700)),
            if (isVip) ...[
              const SizedBox(width: 10),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: const BoxDecoration(color: Color(0xFFFFB300), borderRadius: CxRadius.pill),
                child: const Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.star_rounded, size: 12, color: Colors.white),
                    SizedBox(width: 3),
                    Text('VIP', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: Colors.white, letterSpacing: 0.5)),
                  ],
                ),
              ),
            ],
            const Spacer(),
          ],
        ),
      ),
    );

    final list = ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(CxSpace.gutter, 12, CxSpace.gutter, 80),
      children: [
        // ── Profile card ──────────────────────────────────────────────────────
        Container(
          padding: const EdgeInsets.fromLTRB(14, 12, 6, 12),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: CxRadius.lgAll,
            border: Border.all(color: CxColors.border),
            boxShadow: const [BoxShadow(color: Color(0x0D000000), blurRadius: 10, offset: Offset(0, 2))],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (showSkeleton)
                const _ProfileNameSkeleton()
              else Row(
                children: [
                  _Avatar(member: self, size: 48),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(self?.name ?? accountName ?? mobile,
                            style: CxText.pageTitle.copyWith(fontSize: 17)),
                        if (self != null) ...[
                          const SizedBox(height: 2),
                          Text(
                            [
                              if (self.relation != null) self.relation,
                              if (self.location.isNotEmpty) self.location,
                            ].join(' · '),
                            style: CxText.bodySecondary,
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (self != null)
                    IconButton(
                      onPressed: () => onEditMember(self),
                      tooltip: 'Edit profile',
                      icon: const Icon(Icons.edit_outlined, size: 20, color: CxColors.brand),
                    ),
                ],
              ),
              const Divider(height: 18, thickness: 1, color: CxColors.border),
              _InfoRow(icon: Icons.phone_outlined, label: 'Mobile', value: '+91 $mobile'),
              if (showSkeleton)
                for (var i = 0; i < 2; i++) ...const [
                  Divider(height: 18, thickness: 1, color: CxColors.border),
                  _InfoRowSkeleton(),
                ],
              if (showError) ...[
                const SizedBox(height: 12),
                Padding(
                  padding: const EdgeInsets.only(right: 8), // same inset as the left side
                  child: CxRetryBanner(
                    message: 'We couldn\'t load your profile. Check your internet and try again.',
                    onRetry: () => (onRetry ?? onRefresh)?.call(),
                  ),
                ),
              ],
              if (self != null) ...[
                if (self.email != null && self.email!.isNotEmpty) ...[
                  const Divider(height: 18, thickness: 1, color: CxColors.border),
                  _InfoRow(icon: Icons.email_outlined, label: 'Email', value: self.email!),
                ],
                if (self.gender.isNotEmpty) ...[
                  const Divider(height: 18, thickness: 1, color: CxColors.border),
                  _InfoRow(icon: Icons.person_outline_rounded, label: 'Gender', value: self.gender),
                ],
                if (self.dob != null) ...[
                  const Divider(height: 18, thickness: 1, color: CxColors.border),
                  _InfoRow(icon: Icons.cake_outlined, label: 'Date of Birth', value: _formatDob(self.dob!, self.age)),
                ],
                if (self.address.isNotEmpty) ...[
                  const Divider(height: 18, thickness: 1, color: CxColors.border),
                  _InfoRow(icon: Icons.location_on_outlined, label: 'Address', value: self.address),
                ],
              ],
            ],
          ),
        ),

        const SizedBox(height: 20),

        // ── My Account ────────────────────────────────────────────────────────
        const _SectionLabel('My Account'),
        const SizedBox(height: 10),
        Row(children: [
          Expanded(child: _GridMenuCard(
            icon: Icons.people_outline_rounded,
            label: 'Family Members',
            subtitle: 'Add & manage\nfamily profiles',
            iconColor: const Color(0xFF1565C0),
            iconBg: const Color(0xFFE3F0FF),
            onTap: onFamilyMembers ?? onAddMember,
          )),
          const SizedBox(width: 10),
          Expanded(child: _GridMenuCard(
            icon: Icons.location_on_outlined,
            label: 'Saved Addresses',
            subtitle: 'Manage home,\noffice & more',
            iconColor: const Color(0xFF00796B),
            iconBg: const Color(0xFFE0F2F1),
            onTap: onSavedAddresses,
          )),
        ]),
        const SizedBox(height: 10),
        Row(children: [
          Expanded(child: _GridMenuCard(
            icon: Icons.receipt_long_outlined,
            label: 'Booking History',
            subtitle: 'View past &\nupcoming bookings',
            iconColor: const Color(0xFF283593),
            iconBg: const Color(0xFFE8EAF6),
            onTap: onBookingHistory,
          )),
          const SizedBox(width: 10),
          Expanded(child: _GridMenuCard(
            icon: Icons.folder_outlined,
            label: 'Health Records',
            subtitle: 'Reports &\ntest results',
            iconColor: const Color(0xFF6A1B9A),
            iconBg: const Color(0xFFF3E5F5),
            onTap: onHealthRecords,
          )),
        ]),

        const SizedBox(height: 20),

        // ── Support & Settings ────────────────────────────────────────────────
        const _SectionLabel('Support & Settings'),
        const SizedBox(height: 10),
        Row(children: [
          Expanded(child: _GridMenuCard(
            icon: Icons.support_agent_outlined,
            label: 'Help & Support',
            subtitle: 'Get help, FAQs\n& contact us',
            iconColor: const Color(0xFFE65100),
            iconBg: const Color(0xFFFFF3E0),
            onTap: onHelpSupport,
          )),
          const SizedBox(width: 10),
          Expanded(child: _GridMenuCard(
            icon: Icons.privacy_tip_outlined,
            label: 'Privacy Policy',
            subtitle: 'How we use\nyour data',
            iconColor: const Color(0xFF455A64),
            iconBg: const Color(0xFFECEFF1),
            onTap: () => openPrivacyPolicy(context),
          )),
        ]),

        const SizedBox(height: 20),

        // ── Account Actions ───────────────────────────────────────────────────
        const _SectionLabel('Account Actions'),
        const SizedBox(height: 10),
        Container(
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: CxRadius.lgAll,
            border: Border.all(color: CxColors.border),
            boxShadow: const [BoxShadow(color: Color(0x0D000000), blurRadius: 8, offset: Offset(0, 2))],
          ),
          child: Row(children: [
            Expanded(
              child: _ActionTile(
                icon: Icons.logout_rounded,
                label: 'Logout',
                onTap: () => _confirmLogout(context, onLogout),
              ),
            ),
            const VerticalDivider(width: 1, thickness: 1, color: CxColors.border),
            Expanded(
              child: _ActionTile(
                icon: Icons.delete_outline_rounded,
                label: 'Delete Account',
                destructive: true,
                onTap: onDeleteAccount == null
                    ? null
                    : () => _confirmDeleteAccount(context, onDeleteAccount!),
              ),
            ),
          ]),
        ),

        const SizedBox(height: 14),
        FutureBuilder<PackageInfo>(
          future: PackageInfo.fromPlatform(),
          builder: (_, snap) {
            final version = snap.hasData ? 'v${snap.data!.version}+${snap.data!.buildNumber}' : '';
            return Text(version, textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 12, color: AppColors.textHint));
          },
        ),
        const SizedBox(height: 8),
      ],
    );
    final body = onRefresh == null
        ? list
        : RefreshIndicator(color: AppColors.brandGreen, onRefresh: onRefresh!, child: list);

    if (embedded) {
      return CustomerThemeScope(
        child: Column(
          children: [
            header,
            Expanded(child: ColoredBox(color: CxColors.page, child: body)),
          ],
        ),
      );
    }

    return CustomerThemeScope(
      child: Scaffold(
        backgroundColor: CxColors.page,
        appBar: AppBar(
          backgroundColor: AppColors.brandGreen,
          elevation: 0,
          scrolledUnderElevation: 0,
          automaticallyImplyLeading: false,
          title: const Text('Profile',
              style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.w700)),
        ),
        body: body,
      ),
    );
  }

  String _formatDob(DateTime dob, int? age) {
    const months = ['', 'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    final formatted = '${dob.day} ${months[dob.month]} ${dob.year}';
    return age != null ? '$formatted  ($age yrs)' : formatted;
  }
}

// ─── Section label ────────────────────────────────────────────────────────────

class _SectionLabel extends StatelessWidget {
  final String text;
  const _SectionLabel(this.text);

  @override
  Widget build(BuildContext context) => Text(text,
      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: CxColors.textPrimary));
}

// ─── Grid menu card ───────────────────────────────────────────────────────────

class _GridMenuCard extends StatelessWidget {
  final IconData icon;
  final String label;
  final String subtitle;
  final Color iconColor;
  final Color iconBg;
  final VoidCallback? onTap;

  const _GridMenuCard({
    required this.icon,
    required this.label,
    required this.subtitle,
    required this.iconColor,
    required this.iconBg,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) => Material(
        color: Colors.white,
        borderRadius: CxRadius.lgAll,
        child: InkWell(
          onTap: onTap,
          borderRadius: CxRadius.lgAll,
          child: Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              borderRadius: CxRadius.lgAll,
              border: Border.all(color: CxColors.border),
              boxShadow: const [BoxShadow(color: Color(0x0D000000), blurRadius: 8, offset: Offset(0, 2))],
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 42,
                  height: 42,
                  decoration: BoxDecoration(color: iconBg, borderRadius: BorderRadius.circular(12)),
                  child: Icon(icon, size: 22, color: iconColor),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(child: Text(label,
                              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: CxColors.textPrimary))),
                          const Icon(Icons.chevron_right_rounded, size: 16, color: CxColors.textHint),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(subtitle,
                          style: const TextStyle(fontSize: 11, color: CxColors.textSecondary, height: 1.4)),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
}

// ─── Action tile (Logout / Delete side by side) ───────────────────────────────

class _ActionTile extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final bool destructive;

  const _ActionTile({required this.icon, required this.label, this.onTap, this.destructive = false});

  @override
  Widget build(BuildContext context) {
    final color = destructive ? CxColors.error : CxColors.textPrimary;
    final iconColor = destructive ? CxColors.error : AppColors.brandGreen;
    return InkWell(
      onTap: onTap,
      borderRadius: CxRadius.lgAll,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Row(
          children: [
            Container(
              width: 32, height: 32,
              decoration: BoxDecoration(
                color: destructive ? CxColors.error.withValues(alpha: 0.08) : AppColors.brandGreenSurface,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(icon, size: 18, color: iconColor),
            ),
            const SizedBox(width: 10),
            Expanded(child: Text(label,
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: color))),
            const Icon(Icons.chevron_right_rounded, size: 18, color: CxColors.textHint),
          ],
        ),
      ),
    );
  }
}

// ─── Horizontal info cell ─────────────────────────────────────────────────────

// ─── Info row ─────────────────────────────────────────────────────────────────

class _InfoRow extends StatelessWidget {
  final IconData icon;
  final String label;
  final String value;
  const _InfoRow({required this.icon, required this.label, required this.value});

  @override
  Widget build(BuildContext context) => Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: CxColors.textHint),
          const SizedBox(width: 12),
          SizedBox(width: 100, child: Text(label, style: CxText.bodySecondary)),
          Expanded(
            child: Text(value,
                style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: CxColors.textPrimary)),
          ),
        ],
      );
}

// Placeholders for the parts of the profile card that come from the server.
class _ProfileNameSkeleton extends StatelessWidget {
  const _ProfileNameSkeleton();

  @override
  Widget build(BuildContext context) => CxShimmer(
        label: 'Loading your profile',
        child: Row(children: [
          const SkeletonBox.circle(size: 48),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              CxSkeletonLine(width: 150, style: CxText.pageTitle.copyWith(fontSize: 17)),
              const SizedBox(height: 2),
              const CxSkeletonLine(width: 90, style: CxText.bodySecondary),
            ]),
          ),
        ]),
      );
}

class _InfoRowSkeleton extends StatelessWidget {
  const _InfoRowSkeleton();

  @override
  Widget build(BuildContext context) => const CxShimmer(
        child: Row(children: [
          SkeletonBox.circle(size: 18),
          SizedBox(width: 12),
          SizedBox(width: 100, child: CxSkeletonLine(width: 70, style: CxText.bodySecondary)),
          Expanded(child: CxSkeletonLine(width: 110, style: TextStyle(fontSize: 14))),
        ]),
      );
}

// ─── Avatar ───────────────────────────────────────────────────────────────────

class _Avatar extends StatelessWidget {
  final MemberModel? member;
  final double size;
  const _Avatar({this.member, this.size = 60});

  @override
  Widget build(BuildContext context) {
    if (member?.photoBytes != null) {
      return CircleAvatar(radius: size / 2, backgroundImage: MemoryImage(member!.photoBytes!));
    }
    if (member?.photoUrl != null && member!.photoUrl!.isNotEmpty) {
      return CircleAvatar(radius: size / 2, backgroundImage: NetworkImage(member!.photoUrl!));
    }
    final initials = member?.name.isNotEmpty == true
        ? member!.name.trim().split(' ').where((w) => w.isNotEmpty).take(2).map((w) => w[0]).join()
        : '?';
    return Container(
      width: size, height: size,
      decoration: const BoxDecoration(color: AppColors.brandGreenSurface, shape: BoxShape.circle),
      child: Center(
        child: Text(initials.toUpperCase(),
            style: TextStyle(fontSize: size / 3, fontWeight: FontWeight.w700, color: AppColors.brandGreen)),
      ),
    );
  }
}

// ─── Family Members Screen ────────────────────────────────────────────────────

class FamilyMembersScreen extends StatefulWidget {
  final List<MemberModel> initialMembers;
  final String selfId;
  /// Returns the new member on success, or null if cancelled.
  final Future<MemberModel?> Function() onAdd;
  /// Returns the updated member on success, or null if cancelled.
  final Future<MemberModel?> Function(MemberModel) onEdit;
  /// Returns true if the member was deleted.
  final Future<bool> Function(MemberModel) onRemove;
  /// Reloads the members (without the account holder); throws when it fails.
  final Future<List<MemberModel>> Function() onReload;
  /// False when the members had not loaded yet when this screen was opened.
  final bool initiallyLoaded;

  const FamilyMembersScreen({
    super.key,
    required this.initialMembers,
    required this.selfId,
    required this.onAdd,
    required this.onEdit,
    required this.onRemove,
    required this.onReload,
    this.initiallyLoaded = true,
  });

  @override
  State<FamilyMembersScreen> createState() => _FamilyMembersScreenState();
}

class _FamilyMembersScreenState extends State<FamilyMembersScreen> {
  late List<MemberModel> _members;
  late bool _loaded = widget.initiallyLoaded; // a list (even an empty one) has been shown
  String? _error;                             // only while nothing has loaded yet
  // Counts adds, edits and removes: a reload asked before one of them is out
  // of date and could bring a removed member back.
  int _changes = 0;

  @override
  void initState() {
    super.initState();
    _members = List.from(widget.initialMembers);
    if (!_loaded) _load();
  }

  // Reloads keep the members on screen (utils/refresh_helper.dart).
  late final _reloads = RefreshQueue(_reload);
  Future<void> _load() => _reloads.request();

  Future<void> _reload() async {
    if (!mounted) return;
    final changes = _changes;
    if (!_loaded) setState(() => _error = null);
    await KeepDataRefresh().run(
      context: context,
      hasData: _loaded,
      load: () async {
        final list = await widget.onReload();
        if (!mounted) return;
        if (changes != _changes) { _load(); return; } // runs after this one
        setState(() { _members = List.from(list); _loaded = true; _error = null; });
      },
      onEmptyError: (e) {
        if (mounted) setState(() => _error = AppMessages.friendlyError(e));
      },
    );
  }

  // After an add, edit or remove. Without a loaded list the screen still
  // shows the skeleton or the error, so load it now.
  void _changed() {
    _changes++;
    if (!_loaded) _load();
  }

  List<MemberModel> get _patients =>
      _members.where((m) => m.id != widget.selfId).toList();

  void _showSuccess(String msg) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Row(children: [
          const Icon(Icons.check_circle_outline, color: Colors.white, size: 18),
          const SizedBox(width: 8),
          Text(msg),
        ]),
        backgroundColor: AppColors.brandGreen,
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 2),
      ),
    );
  }

  Future<void> _add() async {
    final result = await widget.onAdd();
    if (result != null && mounted) {
      setState(() => _members.add(result));
      _changed();
      _showSuccess('Profile added successfully');
    }
  }

  Future<void> _edit(MemberModel m) async {
    final result = await widget.onEdit(m);
    if (result != null && mounted) {
      setState(() {
        final idx = _members.indexWhere((x) => x.id == result.id);
        if (idx != -1) _members[idx] = result;
      });
      _changed();
      _showSuccess('Profile updated successfully');
    }
  }

  Future<void> _remove(MemberModel m) async {
    final ok = await widget.onRemove(m);
    if (ok && mounted) {
      setState(() => _members.removeWhere((x) => x.id == m.id));
      _changed();
      _showSuccess('Profile removed successfully');
    }
  }

  @override
  Widget build(BuildContext context) {
    final patients = _patients;
    return CustomerThemeScope(
      child: Scaffold(
        backgroundColor: CxColors.page,
        appBar: AppBar(
          backgroundColor: AppColors.brandGreen,
          elevation: 0,
          scrolledUnderElevation: 0,
          title: const Text('Family Members',
              style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.w700)),
          iconTheme: const IconThemeData(color: Colors.white),
          actions: [
            TextButton.icon(
              onPressed: _add,
              icon: const Icon(Icons.person_add_alt_1_rounded, size: 18, color: Colors.white),
              label: const Text('Add', style: TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w600)),
              style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 12)),
            ),
          ],
        ),
        body: _error != null
            ? PullToRefresh(
                color: AppColors.brandGreen,
                onRefresh: _load,
                child: CxErrorState(
                  title: 'Couldn\'t load family members',
                  message: _error!,
                  retryLabel: 'Retry',
                  onRetry: _load,
                ),
              )
            : !_loaded
            ? CxSkeletonCardList(
                label: 'Loading family members',
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 40),
                gap: 10,
                itemBuilder: (_, __) => const CxMemberCardSkeleton(),
              )
            : patients.isEmpty
            ? PullToRefresh(
                color: AppColors.brandGreen,
                onRefresh: _load,
                child: Center(
                  child: CxEmptyState(
                    icon: Icons.people_outline_rounded,
                    title: 'No family members added yet',
                    message: 'Tap "Add" to add a family member.',
                    actionLabel: 'Add Member',
                    onAction: _add,
                  ),
                ),
              )
            : PullToRefresh(
                color: AppColors.brandGreen,
                scrollable: true,
                onRefresh: _load,
                child: ListView.separated(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 40),
                itemCount: patients.length,
                separatorBuilder: (_, __) => const SizedBox(height: 10),
                itemBuilder: (_, i) => _FamilyMemberCard(
                  member: patients[i],
                  // Edit: every member — edits to members from the lab system
                  // are sent back to it (server: patient_update).
                  onEdit: () => _edit(patients[i]),
                  // Delete: only members added in this app — the lab system
                  // can't be told about a delete, so its members stay.
                  onRemove: patients[i].isReadOnly ? null : () => _remove(patients[i]),
                ),
              )),
      ),
    );
  }
}

class _FamilyMemberCard extends StatelessWidget {
  final MemberModel member;
  final VoidCallback? onEdit;
  final VoidCallback? onRemove;

  const _FamilyMemberCard({required this.member, this.onEdit, this.onRemove});

  @override
  Widget build(BuildContext context) {
    final chips = <String>[
      if (member.relation != null) member.relation!,
      if (member.gender.isNotEmpty) member.gender,
      if (member.age != null) '${member.age} yrs',
    ];

    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: CxRadius.lgAll,
        border: Border.all(color: CxColors.border),
        boxShadow: const [BoxShadow(color: Color(0x0D000000), blurRadius: 8, offset: Offset(0, 2))],
      ),
      child: InkWell(
        onTap: onEdit,
        borderRadius: CxRadius.lgAll,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 6, 12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 44, height: 44,
                margin: const EdgeInsets.only(right: 12, top: 2),
                decoration: const BoxDecoration(color: AppColors.brandGreenSurface, shape: BoxShape.circle),
                child: ClipOval(
                  child: member.photoBytes != null
                      ? Image.memory(member.photoBytes!, fit: BoxFit.cover)
                      : member.photoUrl != null && member.photoUrl!.isNotEmpty
                          ? Image.network(member.photoUrl!, fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) => Center(
                                child: Text(
                                  member.name.isNotEmpty ? member.name[0].toUpperCase() : '?',
                                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: AppColors.brandGreen),
                                ),
                              ))
                          : Center(
                              child: Text(
                                member.name.isNotEmpty ? member.name[0].toUpperCase() : '?',
                                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: AppColors.brandGreen),
                              ),
                            ),
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(member.name, style: CxText.cardTitle),
                    if (chips.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6, runSpacing: 4,
                        children: chips.map((c) => CxChip(label: c, tone: CxTone.neutral)).toList(),
                      ),
                    ],
                    if (member.healthCondition != null && member.healthCondition!.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Row(
                        children: [
                          const Icon(Icons.favorite_border_rounded, size: 14, color: CxColors.textSecondary),
                          const SizedBox(width: 4),
                          Expanded(child: Text(member.healthCondition!, style: CxText.caption)),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              Column(
                children: [
                  if (onEdit != null)
                    IconButton(
                      icon: const Icon(Icons.edit_outlined, size: 18, color: CxColors.textSecondary),
                      onPressed: onEdit,
                      tooltip: 'Edit',
                      constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                      padding: EdgeInsets.zero,
                    ),
                  if (onRemove != null)
                    IconButton(
                      icon: const Icon(Icons.delete_outline_rounded, size: 18, color: CxColors.error),
                      onPressed: onRemove,
                      tooltip: 'Remove',
                      constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                      padding: EdgeInsets.zero,
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
