import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:image_picker/image_picker.dart';
import 'package:microlab/constants/app_constants.dart';
import 'package:microlab/services/api_service.dart';
import 'package:microlab/services/socket_service.dart';
import 'package:microlab/utils/app_messages.dart';
import 'package:microlab/utils/refresh_helper.dart';
import 'package:microlab/utils/legal_links.dart';
import 'package:microlab/theme/app_theme.dart';
import 'package:microlab/widgets/tech/tech_widgets.dart';
import 'package:package_info_plus/package_info_plus.dart';

/// Full URL for a technician photo path (also used by the dashboard header).
String resolveTechPhotoUrl(String raw) {
  if (raw.isEmpty) return '';
  if (raw.startsWith('http://') || raw.startsWith('https://')) return raw;
  final base = AppConstants.serverUrl.replaceAll(RegExp(r'/+$'), '');
  final path = raw.startsWith('/') ? raw : '/$raw';
  return '$base$path';
}

class TechnicianProfileScreen extends StatefulWidget {
  final String mobile;
  final bool embedded;
  final VoidCallback onLogout;
  /// Bumped by the Dashboard each time the Profile tab is opened, so Today's
  /// Summary and the profile reload instead of showing old numbers.
  final int refreshTick;
  /// Called after the name or photo changes, so the Dashboard header updates.
  final VoidCallback? onProfileChanged;

  const TechnicianProfileScreen({
    super.key,
    required this.mobile,
    required this.onLogout,
    this.embedded = false,
    this.refreshTick = 0,
    this.onProfileChanged,
  });

  @override
  State<TechnicianProfileScreen> createState() =>
      _TechnicianProfileScreenState();
}

class _TechnicianProfileScreenState extends State<TechnicianProfileScreen> with WidgetsBindingObserver {
  bool _isEditing = false;

  // ── Profile fields (loaded from SharedPreferences + API) ─────────────────────
  String _name           = '';
  String _email          = '';
  String _branchName     = '';
  String _photoUrl       = '';
  bool _saving     = false;
  bool _photoBusy  = false;
  List<Map<String, dynamic>> _branches = [];
  bool _branchesLoaded = false;
  bool _branchesFailed = false; // not loaded yet, and the last try failed
  // The ticks below were set from the saved branches. False when editing began
  // before those had loaded: the branches are then not editable or sent.
  bool _branchEditReady = false;

  // ── Branch editing (pencil): choose from the branch list, one is default ──
  List<Map<String, dynamic>> _branchOptions = []; // GET /branch-options
  bool _optionsLoading = false;
  String? _optionsError;
  final Set<int> _editBranchIds = {};
  int? _editDefaultId;
  // Search box in the branch card.
  final _branchSearchCtrl = TextEditingController();
  String _branchQuery = '';

  late TextEditingController _nameCtrl;
  late TextEditingController _emailCtrl;

  @override
  void initState() {
    super.initState();
    _nameCtrl     = TextEditingController();
    _emailCtrl    = TextEditingController();
    _loadProfile();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didUpdateWidget(covariant TechnicianProfileScreen old) {
    super.didUpdateWidget(old);
    if (widget.refreshTick != old.refreshTick) _reload();
  }

  Future<void> _reload() async {
    final prefs  = await SharedPreferences.getInstance();
    final techId = prefs.getInt('user_id') ?? 0;
    if (techId > 0 && mounted) await _loadStats(techId);
  }

  // Pull: a failure is reported. The other reloads stay quiet when the
  // profile is already on screen.
  Future<void> _pullRefresh() async {
    final prefs  = await SharedPreferences.getInstance();
    final techId = prefs.getInt('user_id') ?? 0;
    if (!mounted) return;
    await KeepDataRefresh().run(
      context: context,
      hasData: _branchesLoaded,
      load: () async {
        if (techId == 0 || !await _loadStats(techId)) throw const RefreshFailed();
      },
    );
  }

  Future<void> _retryBranches() {
    setState(() => _branchesFailed = false); // back to loading
    return _pullRefresh();
  }

  // Reload on return only after 30 s or more away (utils/refresh_helper.dart).
  final _resume = ResumeReloadGate();

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_resume.shouldReload(state)) {
      final prefs = SharedPreferences.getInstance();
      prefs.then((p) {
        final techId = p.getInt('user_id') ?? 0;
        if (techId > 0) _loadStats(techId);
      });
    }
  }

  Future<void> _loadProfile() async {
    // ── Step 1: SharedPreferences (instant, no network) ───────────────────────
    final prefs = await SharedPreferences.getInstance();

    final name    = prefs.getString('user_name')       ?? '';
    final email   = prefs.getString('user_email')      ?? '';
    final photo   = prefs.getString('tech_photo')      ?? '';
    final techId  = prefs.getInt('user_id')            ?? 0;

    if (mounted) {
      setState(() {
        _name           = name;
        _email          = email;
        _photoUrl       = photo;
        _nameCtrl.text  = name;
        _emailCtrl.text = email;
      });
    }

    // ── Step 2: API call for branch name + today's stats ──────────────────────
    if (techId > 0) {
      await _loadStats(techId);
    } else if (mounted) {
      setState(() => _branchesFailed = true);
    }
  }

  // Loads can overlap (pull, return to the app, Home's refresh): a reply is
  // not shown when a later request was already answered, and is asked for
  // again when the profile was saved here meanwhile.
  int _loadsStarted = 0;
  int _lastShownLoad = 0;
  int _saves = 0;

  // Returns whether it worked. A failure keeps everything on screen.
  Future<bool> _loadStats(int techId) async {
    final load  = ++_loadsStarted;
    final saves = _saves;
    try {
      final prefs = await SharedPreferences.getInstance();
      final token = prefs.getString('auth_token') ?? '';
      final res = await http
          .get(
            Uri.parse('${AppConstants.serverUrl}/api/technicians/$techId/profile'),
            headers: {'Authorization': 'Bearer $token'},
          )
          .timeout(const Duration(seconds: 8));

      if (!mounted) return false;
      if (load < _lastShownLoad) return true;
      if (saves != _saves) return _loadStats(techId);
      if (res.statusCode == 200) {
        _lastShownLoad = load;
        final body    = jsonDecode(res.body) as Map<String, dynamic>;
        final profile = body['profile'] as Map<String, dynamic>? ?? {};

        // Name / email / photo as saved on the server (the source of truth —
        // e.g. after an edit on another device). Not while editing.
        final srvName  = (profile['user_name']  as String? ?? '').trim();
        final srvEmail = (profile['user_email'] as String? ?? '').trim();
        final srvPhoto = (profile['tech_photo'] as String? ?? '').trim();
        final branches = (body['branches'] as List? ?? []).cast<Map<String, dynamic>>();
        // The server sends an empty list when only its branch lookup failed;
        // the list always holds the technician's own branch when there is one.
        final branchesMissing =
            branches.isEmpty && (profile['branch_name'] as String? ?? '').isNotEmpty;
        if (!_isEditing) {
          final prefs = await SharedPreferences.getInstance();
          if (srvName.isNotEmpty) await prefs.setString('user_name', srvName);
          await prefs.setString('user_email', srvEmail);
          await prefs.setString('tech_photo', srvPhoto);
          if (!mounted) return false;
        }
        setState(() {
          if (!_isEditing) {
            if (srvName.isNotEmpty) { _name = srvName; _nameCtrl.text = srvName; }
            _email = srvEmail; _emailCtrl.text = srvEmail;
            _photoUrl = srvPhoto;
          }
          if ((profile['branch_name'] as String? ?? '').isNotEmpty) {
            _branchName = profile['branch_name'] as String;
          }
          if (branchesMissing) return;
          _branches       = branches;
          _branchesLoaded = true;
          _branchesFailed = false;
          // Editing began before the branches were here: tick them now.
          if (_isEditing && !_branchEditReady) {
            _resetBranchEdit();
            _branchEditReady = true;
            _keepChoosableTicks();
          }
        });
        if (!branchesMissing) return true;
      }
    } catch (_) {
      // keep current values
    }
    if (mounted && !_branchesLoaded) setState(() => _branchesFailed = true);
    return false;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _nameCtrl.dispose();
    _emailCtrl.dispose();
    _branchSearchCtrl.dispose();
    super.dispose();
  }

  Widget _buildInitials() => Container(
        width: 60,
        height: 60,
        color: AppColors.brandGreenSurface,
        child: Center(
          child: Text(
            _name.trim().split(' ').take(2)
                .map((w) => w.isNotEmpty ? w[0] : '').join().toUpperCase(),
            style: const TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w700,
                color: AppColors.brandGreen),
          ),
        ),
      );

  // The current branches as ids + default, to start editing from.
  void _resetBranchEdit() {
    _editBranchIds
      ..clear()
      ..addAll(_branches.map((b) => (b['branchId'] as num?)?.toInt()).whereType<int>());
    final def = _branches.firstWhere((b) => b['isDefault'] == true, orElse: () => const {});
    _editDefaultId = (def['branchId'] as num?)?.toInt() ?? (_editBranchIds.isEmpty ? null : _editBranchIds.first);
  }

  void _startEdit() {
    setState(() {
      _isEditing = true;
      _resetBranchEdit();
      _branchEditReady = _branchesLoaded;
      _branchSearchCtrl.clear();
      _branchQuery = '';
    });
    if (_branchOptions.isEmpty) _loadBranchOptions();
    if (_branchesFailed) _retryBranches();
  }

  // A current branch that can't be chosen (no branch code) can't be sent to
  // ASMX either, so it isn't kept ticked out of sight.
  void _keepChoosableTicks() {
    if (_branchOptions.isEmpty) return;
    final choosable = _branchOptions.map((o) => (o['branch_id'] as num).toInt()).toSet();
    _editBranchIds.retainWhere(choosable.contains);
    if (_editDefaultId != null && !_editBranchIds.contains(_editDefaultId)) {
      _editDefaultId = _editBranchIds.isEmpty ? null : _editBranchIds.first;
    }
  }

  Future<void> _loadBranchOptions() async {
    setState(() { _optionsLoading = true; _optionsError = null; });
    final res = await ApiService.getTechnicianBranchOptions();
    if (!mounted) return;
    setState(() {
      _optionsLoading = false;
      if (res['success'] == true) {
        _branchOptions = (res['data'] as List? ?? []).cast<Map<String, dynamic>>();
        _keepChoosableTicks();
      } else {
        _optionsError = AppMessages.serverMessage(res['message'],
            fallback: 'Couldn\'t load the branch list.');
      }
    });
  }

  void _toggleBranch(int id, bool on) {
    setState(() {
      if (on) {
        _editBranchIds.add(id);
        _editDefaultId ??= id;
      } else {
        _editBranchIds.remove(id);
        if (_editDefaultId == id) _editDefaultId = _editBranchIds.isEmpty ? null : _editBranchIds.first;
      }
    });
  }

  // Whether the chosen branches differ from the saved ones.
  bool get _branchesChanged {
    final saved = _branches.map((b) => (b['branchId'] as num?)?.toInt()).whereType<int>().toSet();
    final savedDefault = (_branches.firstWhere((b) => b['isDefault'] == true,
        orElse: () => const {})['branchId'] as num?)?.toInt();
    return saved.length != _editBranchIds.length
        || !saved.containsAll(_editBranchIds)
        || savedDefault != _editDefaultId;
  }

  void _cancelEdit() {
    _nameCtrl.text = _name;
    _emailCtrl.text = _email;
    setState(() {
      _isEditing = false;
      _resetBranchEdit();
    });
  }

  Future<void> _confirmLogout() async {
    // Same result as before: logs out only when Logout is tapped.
    final confirmed = await showTechConfirm(
      context,
      icon: Icons.logout_rounded,
      title: 'Logout?',
      message: 'Are you sure you want to logout from MicroLab?',
      confirmLabel: 'Logout',
      destructive: true,
    );
    if (confirmed == true) widget.onLogout();
  }

  // Saves name + email (and the branches, when changed) on the server — sent to
  // ASMX first, saved only if ASMX accepts — then locally.
  Future<void> _save() async {
    if (_saving) return;
    final name  = _nameCtrl.text.trim().replaceAll(RegExp(r'\s+'), ' ');
    final email = _emailCtrl.text.trim();
    if (name.length < 2) {
      AppMessages.error(context, 'Enter your full name');
      return;
    }
    // Never from ticks that did not start from the saved branches: the server
    // replaces the whole list with what is sent.
    final sendBranches = _branchEditReady && _branchesChanged;
    if (sendBranches) {
      if (_editBranchIds.isEmpty) {
        AppMessages.error(context, 'Choose at least one branch');
        return;
      }
      if (_editDefaultId == null || !_editBranchIds.contains(_editDefaultId)) {
        AppMessages.error(context, 'Choose your default branch');
        return;
      }
    }
    setState(() => _saving = true);
    final res = await ApiService.updateTechnicianProfile(
      name: name,
      email: email,
      branchIds: sendBranches ? _editBranchIds.toList() : null,
      defaultBranchId: sendBranches ? _editDefaultId : null,
    );
    if (!mounted) return;
    if (res['success'] == true) {
      _saves++;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('user_name', name);
      await prefs.setString('user_email', email);
      SocketService.instance.userName = name; // Dashboard "Welcome, …"
      if (!mounted) return;
      final savedBranches = (res['branches'] as List?)?.cast<Map<String, dynamic>>();
      setState(() {
        _name = name;
        _email = email;
        _nameCtrl.text = name;
        _emailCtrl.text = email;
        if (savedBranches != null) {
          _branches = savedBranches;
          final def = savedBranches.firstWhere((b) => b['isDefault'] == true, orElse: () => const {});
          if ((def['name'] as String? ?? '').isNotEmpty) _branchName = def['name'] as String;
        }
        _isEditing = false;
        _saving = false;
      });
      if (sendBranches && savedBranches == null) _reload();
      widget.onProfileChanged?.call();
      AppMessages.success(context, 'Profile updated');
    } else {
      setState(() => _saving = false);
      AppMessages.error(context, AppMessages.serverMessage(res['message'],
          fallback: 'We couldn\'t save your profile. Please try again.'));
    }
  }

  // ── Profile photo: take / choose / remove ─────────────────────────────────
  Future<void> _changePhoto() async {
    if (_photoBusy) return;
    final choice = await showTechSheet<String>(
      context: context,
      title: 'Profile photo',
      builder: (sheetCtx) => Column(mainAxisSize: MainAxisSize.min, children: [
        TechOptionCard(
          icon: Icons.camera_alt_outlined,
          title: 'Take photo',
          subtitle: 'Use the camera now',
          onTap: () => Navigator.pop(sheetCtx, 'camera'),
        ),
        const SizedBox(height: TechSpace.md),
        TechOptionCard(
          icon: Icons.photo_library_outlined,
          title: 'Choose from gallery',
          subtitle: 'Pick a photo you already have',
          onTap: () => Navigator.pop(sheetCtx, 'gallery'),
        ),
        if (_photoUrl.isNotEmpty) ...[
          const SizedBox(height: TechSpace.md),
          TechOptionCard(
            icon: Icons.delete_outline_rounded,
            title: 'Remove photo',
            subtitle: 'Show your initials instead',
            onTap: () => Navigator.pop(sheetCtx, 'remove'),
          ),
        ],
      ]),
    );
    if (choice == null || !mounted) return;

    if (choice == 'remove') {
      final ok = await showTechConfirm(
        context,
        icon: Icons.delete_outline_rounded,
        title: 'Remove photo?',
        message: 'Your initials will show instead.',
        confirmLabel: 'Remove',
        destructive: true,
      );
      if (ok != true || !mounted) return;
      setState(() => _photoBusy = true);
      final res = await ApiService.updateTechnicianProfile(removePhoto: true);
      await _applyPhotoResult(res, removed: true);
      return;
    }

    XFile? file;
    try {
      file = await ImagePicker().pickImage(
        source: choice == 'camera' ? ImageSource.camera : ImageSource.gallery,
        preferredCameraDevice: CameraDevice.front,
        imageQuality: 80,
        maxWidth: 1024,
        maxHeight: 1024,
      );
    } catch (e) {
      if (mounted) AppMessages.error(context, 'Couldn\'t open the ${choice == 'camera' ? 'camera' : 'gallery'}.');
      return;
    }
    if (file == null || !mounted) return;

    setState(() => _photoBusy = true);
    final bytes = await file.readAsBytes();
    final name  = file.name.toLowerCase().endsWith('.png') ? 'profile.png' : 'profile.jpg';
    final res   = await ApiService.updateTechnicianProfile(photoBytes: bytes, photoFilename: name);
    await _applyPhotoResult(res);
  }

  Future<void> _applyPhotoResult(Map<String, dynamic> res, {bool removed = false}) async {
    if (!mounted) return;
    if (res['success'] == true) {
      _saves++;
      final url = removed ? '' : ((res['profile'] as Map?)?['tech_photo'] as String? ?? '');
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('tech_photo', url);
      if (!mounted) return;
      setState(() { _photoUrl = url; _photoBusy = false; });
      widget.onProfileChanged?.call();
      AppMessages.success(context, removed ? 'Photo removed' : 'Photo updated');
    } else {
      setState(() => _photoBusy = false);
      AppMessages.error(context, AppMessages.serverMessage(res['message'],
          fallback: 'We couldn\'t update your photo. Please try again.'));
    }
  }

  Widget _branchesLoading() => const TechBranchListSkeleton();

  Widget _branchesError() => TechRetryBanner(
        message: _isEditing
            ? "We couldn't load your branches, so they can't be changed now. You can still save your name and email."
            : "We couldn't load your branches.",
        onRetry: _retryBranches,
      );

  // Branch list with a tick per branch; a ticked branch can be made the default.
  Widget _buildBranchEditor() {
    if (!_branchEditReady) return _branchesFailed ? _branchesError() : _branchesLoading();
    if (_optionsLoading) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 20),
        child: Center(child: SizedBox(width: 22, height: 22,
            child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.brandGreen))),
      );
    }
    if (_optionsError != null) {
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        TechBanner(tone: TechTone.warning, message: _optionsError!),
        TextButton(onPressed: _loadBranchOptions, child: const Text('Try again')),
      ]);
    }
    if (_branchOptions.isEmpty) {
      return const TechBanner(tone: TechTone.warning, message: 'No branches available to choose.');
    }
    // One card: chosen branches as chips, a search box, and the full list in
    // its own scroll area — the page no longer grows with every branch.
    String nameOf(Map<String, dynamic> o) => (o['branch_name'] as String? ?? '—').trim();
    String placeOf(Map<String, dynamic> o) => [o['city'], o['pincode']]
        .map((v) => (v ?? '').toString().trim())
        .where((v) => v.isNotEmpty)
        .join(' - ');
    int idOf(Map<String, dynamic> o) => (o['branch_id'] as num).toInt();

    // Chosen first (default at the top), then the rest A–Z.
    final sorted = [..._branchOptions]..sort((a, b) {
        int rank(Map<String, dynamic> o) {
          final id = idOf(o);
          if (id == _editDefaultId && _editBranchIds.contains(id)) return 0;
          return _editBranchIds.contains(id) ? 1 : 2;
        }
        final r = rank(a).compareTo(rank(b));
        return r != 0 ? r : nameOf(a).toLowerCase().compareTo(nameOf(b).toLowerCase());
      });
    final q = _branchQuery.trim().toLowerCase();
    final shown = q.isEmpty
        ? sorted
        : sorted.where((o) => '${nameOf(o)} ${placeOf(o)}'.toLowerCase().contains(q)).toList();
    final chosen = sorted.where((o) => _editBranchIds.contains(idOf(o))).toList();

    const rowHeight = 56.0;
    final listHeight = (shown.isEmpty ? 1 : shown.length).clamp(1, 5) * rowHeight;

    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: TechRadius.mdAll,
        border: Border.all(color: TechColors.border),
      ),
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          const Expanded(
            child: Text('Tick the branches you work at and set one as default.', style: TechText.caption),
          ),
          const SizedBox(width: 8),
          TechStatusChip(label: '${_editBranchIds.length} selected', tone: TechTone.brand),
        ]),
        if (chosen.isNotEmpty) ...[
          const SizedBox(height: 10),
          Wrap(spacing: 6, runSpacing: 6, children: [
            for (final o in chosen)
              InputChip(
                label: Text(nameOf(o), style: const TextStyle(fontSize: 12.5)),
                avatar: idOf(o) == _editDefaultId
                    ? const Icon(Icons.star_rounded, size: 16, color: AppColors.brandGreen)
                    : null,
                visualDensity: VisualDensity.compact,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                backgroundColor: TechColors.brandSurface,
                side: BorderSide(color: idOf(o) == _editDefaultId ? TechColors.brand : TechColors.border),
                onDeleted: _saving ? null : () => _toggleBranch(idOf(o), false),
              ),
          ]),
        ],
        const SizedBox(height: 10),
        TextField(
          controller: _branchSearchCtrl,
          onChanged: (v) => setState(() => _branchQuery = v),
          textInputAction: TextInputAction.search,
          style: const TextStyle(fontSize: 13.5),
          decoration: InputDecoration(
            isDense: true,
            hintText: 'Search branch or city',
            prefixIcon: const Icon(Icons.search_rounded, size: 20),
            suffixIcon: _branchQuery.isEmpty
                ? null
                : IconButton(
                    icon: const Icon(Icons.close_rounded, size: 18),
                    onPressed: () => setState(() { _branchSearchCtrl.clear(); _branchQuery = ''; }),
                  ),
            border: const OutlineInputBorder(borderRadius: TechRadius.mdAll),
            contentPadding: const EdgeInsets.symmetric(vertical: 10),
          ),
        ),
        const SizedBox(height: 8),
        Container(
          height: listHeight,
          decoration: BoxDecoration(
            borderRadius: TechRadius.mdAll,
            border: Border.all(color: TechColors.border),
          ),
          clipBehavior: Clip.antiAlias,
          child: shown.isEmpty
              ? const Center(child: Text('No branch matches your search', style: TechText.caption))
              : Scrollbar(
                  child: ListView.separated(
                    padding: EdgeInsets.zero,
                    itemCount: shown.length,
                    separatorBuilder: (_, __) => const Divider(height: 1, color: TechColors.border),
                    itemBuilder: (_, i) {
                      final o         = shown[i];
                      final id        = idOf(o);
                      final ticked    = _editBranchIds.contains(id);
                      final isDefault = ticked && _editDefaultId == id;
                      final place     = placeOf(o);
                      return Material(
                        color: ticked ? TechColors.brandSurface : Colors.white,
                        child: InkWell(
                          onTap: _saving ? null : () => _toggleBranch(id, !ticked),
                          child: SizedBox(
                            height: rowHeight,
                            child: Row(children: [
                              Checkbox(
                                value: ticked,
                                activeColor: AppColors.brandGreen,
                                visualDensity: VisualDensity.compact,
                                onChanged: _saving ? null : (v) => _toggleBranch(id, v == true),
                              ),
                              Expanded(
                                child: Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(nameOf(o),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700,
                                            color: AppColors.textPrimary)),
                                    if (place.isNotEmpty)
                                      Text(place,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(fontSize: 12, color: AppColors.textSecondary)),
                                  ],
                                ),
                              ),
                              Padding(
                                padding: const EdgeInsets.only(right: 8),
                                child: isDefault
                                    ? const TechStatusChip(label: 'Default', tone: TechTone.brand)
                                    : ticked
                                        ? TextButton(
                                            onPressed: _saving ? null : () => setState(() => _editDefaultId = id),
                                            style: TextButton.styleFrom(
                                              visualDensity: VisualDensity.compact,
                                              padding: const EdgeInsets.symmetric(horizontal: 8),
                                            ),
                                            child: const Text('Set default', style: TextStyle(fontSize: 12.5)),
                                          )
                                        : const SizedBox.shrink(),
                              ),
                            ]),
                          ),
                        ),
                      );
                    },
                  ),
                ),
        ),
        if (shown.length > 5)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text('Scroll the list for all ${shown.length} branches',
                textAlign: TextAlign.center, style: TechText.caption),
          ),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final topPad = widget.embedded ? MediaQuery.of(context).padding.top : 0.0;

    final header = Container(
      color: AppColors.brandGreen,
      padding: EdgeInsets.fromLTRB(16, topPad + 12, 8, 12),
      child: Row(
        children: [
          const Text('Profile',
              style: TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w700)),
          const Spacer(),
          if (!_isEditing)
            TextButton.icon(
              onPressed: _confirmLogout,
              icon: const Icon(Icons.logout_rounded,
                  size: 15, color: Colors.white70),
              label: const Text('Logout',
                  style: TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600)),
              style: TextButton.styleFrom(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                minimumSize: const Size(48, TechSize.minTouch),
              ),
            ),
        ],
      ),
    );

    final body = RefreshIndicator(
      onRefresh: _pullRefresh,
      color: AppColors.brandGreen,
      child: ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 80),
      children: [
        // ── Profile card (✎ Edit sits in its top-right corner) ──────────
        Container(
          padding: const EdgeInsets.fromLTRB(TechSpace.lg, 12, 6, TechSpace.lg),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: TechRadius.lgAll,
            border: Border.all(
              color: _isEditing ? TechColors.brand : TechColors.border,
              width: _isEditing ? 1.5 : 1,
            ),
            boxShadow: const [BoxShadow(color: Color(0x0A000000), blurRadius: 8, offset: Offset(0, 2))],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // ── Avatar row ────────────────────────────────
              Row(
                children: [
                  // Tap the photo (or its 📷 badge) to take / choose / remove.
                  Semantics(
                    button: true,
                    label: 'Change profile photo',
                    child: GestureDetector(
                      onTap: _photoBusy ? null : _changePhoto,
                      child: Stack(clipBehavior: Clip.none, children: [
                        ClipOval(
                          child: _photoBusy
                              ? Container(
                                  width: 60, height: 60,
                                  color: AppColors.brandGreenSurface,
                                  alignment: Alignment.center,
                                  child: const SizedBox(width: 22, height: 22,
                                      child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.brandGreen)),
                                )
                              : _photoUrl.isNotEmpty
                                  ? Image.network(
                                      resolveTechPhotoUrl(_photoUrl),
                                      width: 60,
                                      height: 60,
                                      fit: BoxFit.cover,
                                      errorBuilder: (_, __, ___) => _buildInitials(),
                                    )
                                  : _buildInitials(),
                        ),
                        Positioned(
                          right: -4, bottom: -4,
                          child: Container(
                            width: 26, height: 26,
                            decoration: BoxDecoration(
                              color: TechColors.brand,
                              shape: BoxShape.circle,
                              border: Border.all(color: Colors.white, width: 2),
                            ),
                            child: const Icon(Icons.camera_alt_rounded, size: 13, color: Colors.white),
                          ),
                        ),
                      ]),
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: _isEditing
                        ? _EditField(
                            controller: _nameCtrl,
                            hint: 'Full name',
                            icon: Icons.badge_outlined,
                          )
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(_name,
                                  style: const TextStyle(
                                      fontSize: 16,
                                      fontWeight: FontWeight.w700,
                                      color: TechColors.textPrimary)),
                              const SizedBox(height: 2),
                              const Text('Tap the photo to change it', style: TechText.caption),
                            ],
                          ),
                  ),
                  if (!_isEditing)
                    IconButton(
                      onPressed: _startEdit,
                      tooltip: 'Edit profile',
                      icon: const Icon(Icons.edit_outlined, size: 20, color: TechColors.brand),
                    )
                  else
                    const SizedBox(width: 10),
                ],
              ),
              const Divider(height: 24, color: AppColors.divider),

              // ── Mobile (locked) ───────────────────────────
              _LockedRow(
                  icon: Icons.phone_outlined,
                  label: 'Mobile',
                  value: '+91 ${widget.mobile}'),
              const _HDivider(),

              // ── Branch (default; changed under My Branches) ─
              _InfoRow(
                  icon: Icons.location_on_outlined,
                  label: 'Branch',
                  value: _branchName.isNotEmpty
                      ? _branchName
                      : _branchesLoaded ? '—' : _branchesFailed ? "Couldn't load" : 'Loading…'),
              const _HDivider(),

              // ── Email (editable) ──────────────────────────
              if (_isEditing)
                _EditField(
                  controller: _emailCtrl,
                  hint: 'Email address',
                  icon: Icons.email_outlined,
                  keyboardType: TextInputType.emailAddress,
                )
              else
                _InfoRow(
                    icon: Icons.email_outlined,
                    label: 'Email',
                    value: _email.isNotEmpty ? _email : '—'),
            ],
          ),
        ),

        const SizedBox(height: 24),

        // ── My Branches (edit mode: tick branches, pick the default) ───────
        const _SectionTitle('My Branches'),
        const SizedBox(height: 10),
        if (_isEditing)
          _buildBranchEditor()
        else if (_branches.isNotEmpty)
          ..._branches.map((b) => _BranchTile(branch: b))
        else if (_branchesLoaded)
          const TechBanner(
            tone: TechTone.warning,
            message: 'No branch assigned yet. Tap ✎ to choose your branches.',
          )
        else if (_branchesFailed)
          _branchesError()
        else
          _branchesLoading(),

        // ── Save / Cancel (name, email and branches together) ─────────────
        if (_isEditing) ...[
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: TechButton.secondary(
                  onPressed: _saving ? null : _cancelEdit,
                  label: 'Cancel',
                  compact: true,
                ),
              ),
              const SizedBox(width: TechSpace.md),
              Expanded(
                child: TechButton(
                  onPressed: _saving ? null : _save,
                  loading: _saving,
                  label: 'Save Changes',
                  compact: true,
                ),
              ),
            ],
          ),
        ],


        const SizedBox(height: 16),
        Center(
          child: TextButton.icon(
            onPressed: () => openPrivacyPolicy(context),
            icon: const Icon(Icons.privacy_tip_outlined, size: 16, color: AppColors.brandGreen),
            label: const Text('Privacy Policy',
                style: TextStyle(
                    color: AppColors.brandGreen,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    decoration: TextDecoration.underline,
                    decorationColor: AppColors.brandGreen)),
          ),
        ),
        const SizedBox(height: 8),
        FutureBuilder<PackageInfo>(
          future: PackageInfo.fromPlatform(),
          builder: (_, snap) {
            final version = snap.hasData ? 'v${snap.data!.version}+${snap.data!.buildNumber}' : '';
            return Text(
              version,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 12, color: AppColors.textHint),
            );
          },
        ),
        const SizedBox(height: 8),
      ],
      ),
    );

    if (widget.embedded) {
      return Column(
        children: [
          header,
          Expanded(
            child: ColoredBox(color: AppColors.background, child: body),
          ),
        ],
      );
    }

    return TechThemeScope(
      child: Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        backgroundColor: AppColors.brandGreen,
        elevation: 0,
        automaticallyImplyLeading: false,
        title: const Text('Profile',
            style: TextStyle(
                color: Colors.white,
                fontSize: 16,
                fontWeight: FontWeight.w600)),
        actions: [
          if (!_isEditing)
            TextButton.icon(
              onPressed: _confirmLogout,
              icon: const Icon(Icons.logout_rounded,
                  size: 16, color: Colors.white70),
              label: const Text('Logout',
                  style: TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600)),
            ),
        ],
      ),
      body: body,
      ),
    );
  }
}

// ─── Edit field ───────────────────────────────────────────────────────────────

class _EditField extends StatelessWidget {
  final TextEditingController controller;
  final String hint;
  final IconData icon;
  final TextInputType? keyboardType;
  const _EditField(
      {required this.controller,
      required this.hint,
      required this.icon,
      this.keyboardType});

  @override
  Widget build(BuildContext context) => TextField(
        controller: controller,
        keyboardType: keyboardType,
        style: const TextStyle(fontSize: 14, color: TechColors.textPrimary),
        // Borders, focus colour and padding come from the technician theme.
        decoration: InputDecoration(
          prefixIcon: Icon(icon, size: 20, color: TechColors.textHint),
          hintText: hint,
        ),
      );
}

// ─── Locked row (admin-set, non-editable) ────────────────────────────────────

class _LockedRow extends StatelessWidget {
  final IconData icon;
  final String label;
  final String value;
  const _LockedRow(
      {required this.icon, required this.label, required this.value});

  @override
  Widget build(BuildContext context) => Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: TechColors.textHint),
          const SizedBox(width: TechSpace.md),
          SizedBox(
            width: 96,
            child: Text(label, style: TechText.bodySecondary),
          ),
          Expanded(
            child: Text(value,
                style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                    color: TechColors.textPrimary)),
          ),
          const Tooltip(
            message: 'Set by your admin',
            child: Icon(Icons.lock_outline_rounded,
                size: 14, color: TechColors.textHint),
          ),
        ],
      );
}

// ─── Info row ─────────────────────────────────────────────────────────────────

class _InfoRow extends StatelessWidget {
  final IconData icon;
  final String label;
  final String value;
  const _InfoRow(
      {required this.icon, required this.label, required this.value});

  @override
  Widget build(BuildContext context) => Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: TechColors.textHint),
          const SizedBox(width: TechSpace.md),
          SizedBox(
            width: 96,
            child: Text(label, style: TechText.bodySecondary),
          ),
          Expanded(
            child: Text(value,
                style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                    color: TechColors.textPrimary)),
          ),
        ],
      );
}

class _HDivider extends StatelessWidget {
  const _HDivider();
  @override
  Widget build(BuildContext context) =>
      const Divider(height: 20, thickness: 1, color: AppColors.divider);
}

// ─── Section title ────────────────────────────────────────────────────────────

// One branch this technician works at, as an accordion row: name + Default
// marker + ˅ when closed; tap to show city with pincode and the full address.
class _BranchTile extends StatefulWidget {
  final Map<String, dynamic> branch;
  const _BranchTile({required this.branch});

  @override
  State<_BranchTile> createState() => _BranchTileState();
}

class _BranchTileState extends State<_BranchTile> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final branch   = widget.branch;
    final name     = branch['name'] as String? ?? '—';
    final isMain   = branch['isDefault'] == true;
    final address  = (branch['address'] as String? ?? '').trim();
    final location = [branch['location'], branch['pincode']]
        .map((v) => (v ?? '').toString().trim())
        .where((v) => v.isNotEmpty)
        .join(' - ');
    final hasDetails = location.isNotEmpty || address.isNotEmpty;

    return Padding(
      padding: const EdgeInsets.only(bottom: TechSpace.sm),
      child: Material(
        color: Colors.white,
        shape: RoundedRectangleBorder(
          borderRadius: TechRadius.mdAll,
          side: BorderSide(color: _open ? TechColors.brand : TechColors.border, width: _open ? 1.4 : 1),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          // Header row (always visible)
          Semantics(
            button: hasDetails,
            expanded: hasDetails ? _open : null,
            child: InkWell(
              onTap: hasDetails ? () => setState(() => _open = !_open) : null,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 52),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
                  child: Row(children: [
                    const Icon(Icons.location_on_outlined, size: 18, color: AppColors.brandGreen),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              fontSize: 13.5, fontWeight: FontWeight.w700, color: AppColors.textPrimary)),
                    ),
                    if (isMain) ...[
                      const SizedBox(width: 8),
                      const TechStatusChip(label: 'Default', tone: TechTone.brand),
                    ],
                    if (hasDetails)
                      AnimatedRotation(
                        turns: _open ? 0.5 : 0,
                        duration: const Duration(milliseconds: 200),
                        child: const Padding(
                          padding: EdgeInsets.all(6),
                          child: Icon(Icons.keyboard_arrow_down_rounded, size: 24, color: TechColors.textSecondary),
                        ),
                      )
                    else
                      const SizedBox(width: 8),
                  ]),
                ),
              ),
            ),
          ),
          // Details (open only)
          AnimatedSize(
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeOut,
            alignment: Alignment.topCenter,
            child: !_open
                ? const SizedBox(width: double.infinity)
                : Container(
                    width: double.infinity,
                    padding: const EdgeInsets.fromLTRB(42, 0, 14, 14),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      const Divider(height: 1, color: AppColors.divider),
                      const SizedBox(height: 10),
                      if (location.isNotEmpty)
                        Text(location,
                            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600,
                                color: AppColors.textSecondary)),
                      if (address.isNotEmpty) ...[
                        if (location.isNotEmpty) const SizedBox(height: 3),
                        Text(address,
                            style: const TextStyle(fontSize: 12.5, color: AppColors.textSecondary, height: 1.35)),
                      ],
                    ]),
                  ),
          ),
        ]),
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  final String text;
  const _SectionTitle(this.text);
  @override
  Widget build(BuildContext context) => Text(text,
      style: const TextStyle(
          fontSize: 14, fontWeight: FontWeight.w700, color: AppColors.textPrimary));
}

