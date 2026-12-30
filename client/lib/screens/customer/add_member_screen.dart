import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:microlab/theme/app_theme.dart';
import 'package:microlab/models.dart';
import 'package:microlab/services/api_service.dart';
import 'package:microlab/utils/app_messages.dart';
import 'package:microlab/widgets/customer/cx_widgets.dart';

class AddMemberScreen extends StatefulWidget {
  final MemberModel? existingMember;
  const AddMemberScreen({super.key, this.existingMember});

  @override
  State<AddMemberScreen> createState() => _AddMemberScreenState();
}

class _AddMemberScreenState extends State<AddMemberScreen> {
  final _formKey = GlobalKey<FormState>();
  final _scrollController = ScrollController();
  bool _isLoading = false;

  // ── Mandatory ─────────────────────────────────────────────
  final _nameController = TextEditingController();
  final _mobileController = TextEditingController();
  final _locationController = TextEditingController();
  final _addressController = TextEditingController();
  String? _gender;

  // ── Optional ──────────────────────────────────────────────
  final _emailController = TextEditingController();
  final _dobController = TextEditingController();
  final _ageController = TextEditingController();
  String? _relation;
  final _healthController = TextEditingController();
  DateTime? _selectedDob;
  int? _calculatedAge;

  // ── Photo ─────────────────────────────────────────────────
  Uint8List? _imageBytes;       // newly picked image bytes (web-safe)
  Uint8List? _existingBytes;
  String? _existingPhotoUrl;
  final ImagePicker _picker = ImagePicker();

  bool get _isEditing => widget.existingMember != null;
  // The account's own profile: its mobile is the login number and it stays
  // "Self" — both read-only here (the server keeps them too).
  bool get _isSelf =>
      _isEditing && (widget.existingMember!.relation ?? '').toLowerCase() == 'self';
  bool get _hasPhoto => _imageBytes != null || _existingBytes != null || _existingPhotoUrl != null;

  final List<String> _genders = ['Male', 'Female', 'Other'];
  final List<String> _relations = [
    'Self', 'Spouse', 'Father', 'Mother',
    'Son', 'Daughter', 'Brother', 'Sister', 'Friend', 'Other'
  ];

  @override
  void initState() {
    super.initState();
    if (_isEditing) _populateFields();
  }

  void _populateFields() {
    final m = widget.existingMember!;
    _nameController.text = m.name;
    _mobileController.text = m.mobile;
    _locationController.text = m.location;
    _addressController.text = m.address;
    final genderMatches = _genders.where(
      (g) => g.toLowerCase() == m.gender.toLowerCase(),
    ).toList();
    _gender = genderMatches.isNotEmpty ? genderMatches.first : null;
    _emailController.text = m.email ?? '';
    final rel = m.relation ?? '';
    final matchedRelation = _relations.where(
      (r) => r.toLowerCase() == rel.toLowerCase(),
    ).toList();
    _relation = matchedRelation.isNotEmpty ? matchedRelation.first : null;
    _healthController.text = m.healthCondition ?? '';
    _existingBytes = m.photoBytes;
    _existingPhotoUrl = (m.photoBytes == null && m.photoUrl != null && m.photoUrl!.isNotEmpty)
        ? m.photoUrl
        : null;
    if (m.dob != null) {
      _selectedDob = m.dob;
      _dobController.text = _formatDate(m.dob!);
      _calculatedAge = m.age;
      if (_calculatedAge != null) _ageController.text = _calculatedAge.toString();
    } else if (m.age != null) {
      _calculatedAge = m.age;
      _ageController.text = m.age.toString();
    }
  }

  String _formatDate(DateTime d) =>
      '${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}/${d.year}';

  // ── Image picking ─────────────────────────────────────────

  Future<void> _pickImage(ImageSource source) async {
    try {
      final XFile? picked = await _picker.pickImage(
        source: source,
        maxWidth: 800,
        maxHeight: 800,
        imageQuality: 85,
      );
      if (picked != null) {
        final bytes = await picked.readAsBytes();
        setState(() {
          _imageBytes = bytes;
          _existingBytes = null;
          _existingPhotoUrl = null;
        });
      }
    } on PlatformException catch (e) {
      debugPrint('[AddMember] image picker error: ${e.code} ${e.message}');
      if (mounted) {
        AppMessages.error(context, source == ImageSource.camera
            ? 'We couldn\'t open the camera. Allow camera access in your phone\'s Settings, then try again.'
            : 'We couldn\'t open your photos. Allow photo access in your phone\'s Settings, then try again.');
      }
    }
  }

  void _removePhoto() {
    setState(() {
      _imageBytes = null;
      _existingBytes = null;
      _existingPhotoUrl = null;
    });
  }

  void _showImageSourceSheet() {
    // Same three options as before (camera, gallery, remove), customer sheet look.
    showCxSheet(
      context: context,
      title: 'Upload Photo',
      subtitle: 'Choose a clear face photo',
      centerTitle: true,
      builder: (_) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Camera option
            _ImageSourceTile(
              icon: Icons.camera_alt_outlined,
              iconColor: CxColors.brand,
              iconBg: CxColors.brandSurface,
              title: 'Take a photo',
              subtitle: 'Open camera to capture now',
              onTap: () {
                Navigator.pop(context);
                _pickImage(ImageSource.camera);
              },
            ),

            const SizedBox(height: 10),

            // Gallery option
            _ImageSourceTile(
              icon: Icons.photo_library_outlined,
              iconColor: CxColors.info,
              iconBg: CxColors.infoSurface,
              title: 'Choose from gallery',
              subtitle: 'Pick an existing photo',
              onTap: () {
                Navigator.pop(context);
                _pickImage(ImageSource.gallery);
              },
            ),

            // Remove option (only when photo exists)
            if (_hasPhoto) ...[
              const SizedBox(height: 10),
              _ImageSourceTile(
                icon: Icons.delete_outline_rounded,
                iconColor: CxColors.error,
                iconBg: CxColors.errorSurface,
                title: 'Remove photo',
                subtitle: 'Delete the current photo',
                onTap: () {
                  Navigator.pop(context);
                  _removePhoto();
                },
              ),
            ],
          ],
      ),
    );
  }

  // ── Date picker ───────────────────────────────────────────

  void _onAgeChanged(String val) {
    final age = int.tryParse(val.trim());
    if (age == null) return;
    final now = DateTime.now();
    // age 0 = infant born this year; use today's day+month, current year
    final dobYear = age == 0 ? now.year : now.year - age;
    final dob = DateTime(dobYear, now.month, now.day);
    setState(() {
      _selectedDob = dob;
      _dobController.text = _formatDate(dob);
      _calculatedAge = age;
    });
  }

  Future<void> _pickDate() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _selectedDob ?? DateTime(now.year - 30),
      firstDate: DateTime(now.year - 120),
      lastDate: now,
      builder: (ctx, child) => Theme(
        data: Theme.of(ctx).copyWith(
          colorScheme: const ColorScheme.light(primary: AppColors.brandGreen),
        ),
        child: child!,
      ),
    );
    if (picked != null) {
      setState(() {
        _selectedDob = picked;
        _dobController.text = _formatDate(picked);
        final today = DateTime.now();
        int age = today.year - picked.year;
        if (today.month < picked.month ||
            (today.month == picked.month && today.day < picked.day)) age--;
        _calculatedAge = age;
        _ageController.text = age.toString();
      });
    }
  }

  // ── Submit ────────────────────────────────────────────────

  Future<void> _submit() async {
    if (!_formKey.currentState!.validate()) {
      _scrollController.animateTo(0,
          duration: const Duration(milliseconds: 300), curve: Curves.easeOut);
      return;
    }
    if (_gender == null) {
      AppMessages.error(context, 'Please select a gender');
      return;
    }
    if (_selectedDob == null && _ageController.text.trim().isEmpty) {
      AppMessages.error(context, 'Please enter a date of birth or age');
      return;
    }

    setState(() => _isLoading = true);

    // Upload newly picked image to server first, get back a URL
    String? uploadedPhotoUrl = _existingPhotoUrl;
    if (_imageBytes != null) {
      uploadedPhotoUrl = await ApiService.uploadPhoto(
        _imageBytes!,
        'photo_${DateTime.now().millisecondsSinceEpoch}.jpg',
      );
      if (uploadedPhotoUrl == null && mounted) {
        setState(() => _isLoading = false);
        AppMessages.error(context, 'Photo upload failed. Please try again.');
        return;
      }
    }

    // Format dob as 'yyyy-MM-dd' for the API (MySQL format)
    String? dobForApi;
    if (_selectedDob != null) {
      final d = _selectedDob!;
      dobForApi =
          '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
    }

    final body = <String, dynamic>{
      'name': _nameController.text.trim(),
      'mobile': _mobileController.text.trim(),
      'gender': _gender!,
      'location': _locationController.text.trim(),
      'address': _addressController.text.trim(),
      if (_emailController.text.trim().isNotEmpty)
        'email': _emailController.text.trim(),
      if (dobForApi != null) 'date_of_birth': dobForApi,
      if (_calculatedAge != null) 'age': _calculatedAge.toString(),
      if (_relation != null && _relation!.isNotEmpty) 'relation': _relation,
      if (_healthController.text.trim().isNotEmpty)
        'health_condition': _healthController.text.trim(),
      if (uploadedPhotoUrl != null) 'photo_url': uploadedPhotoUrl,
    };

    try {
      final result = _isEditing
          ? await ApiService.updatePatient(widget.existingMember!.id, body)
          : await ApiService.savePatient(body);

      if (!mounted) return;

      if (result['success'] != true) {
        setState(() => _isLoading = false);
        AppMessages.error(context, AppMessages.serverMessage(result['message'],
            fallback: 'We couldn\'t save the family member. Please try again.'));
        return;
      }

      final savedId = result['data']?['patient_id']?.toString() ??
          (_isEditing
              ? widget.existingMember!.id
              : DateTime.now().millisecondsSinceEpoch.toString());

      final member = MemberModel(
        id: savedId,
        name: _nameController.text.trim(),
        mobile: _mobileController.text.trim(),
        gender: _gender!,
        location: _locationController.text.trim(),
        address: _addressController.text.trim(),
        email: _emailController.text.trim().isEmpty
            ? null
            : _emailController.text.trim(),
        dob: _selectedDob,
        relation: (_relation == null || _relation!.isEmpty) ? null : _relation,
        healthCondition: _healthController.text.trim().isEmpty
            ? null
            : _healthController.text.trim(),
        photoBytes: _imageBytes ?? _existingBytes,
        photoUrl: uploadedPhotoUrl,
      );

      setState(() => _isLoading = false);
      Navigator.pop(context, member);
    } catch (e) {
      if (mounted) {
        setState(() => _isLoading = false);
        debugPrint('[AddMember] save failed: $e');
        AppMessages.error(context, AppMessages.friendlyError(e));
      }
    }
  }

  @override
  void dispose() {
    _nameController.dispose();
    _mobileController.dispose();
    _locationController.dispose();
    _addressController.dispose();
    _emailController.dispose();
    _dobController.dispose();
    _ageController.dispose();
    _healthController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return CustomerThemeScope(
      child: Scaffold(
      backgroundColor: CxColors.page,
      appBar: AppBar(
        backgroundColor: AppColors.white,
        elevation: 0,
        scrolledUnderElevation: 0,
        shape: const Border(bottom: BorderSide(color: CxColors.border)),
        leading: IconButton(
          tooltip: 'Back',
          icon: const Icon(Icons.arrow_back_ios_new_rounded,
              size: 18, color: AppColors.textPrimary),
          onPressed: () => Navigator.pop(context),
        ),
        title: Text(
          _isEditing ? 'Edit Customer' : 'Add Customer',
          style: CxText.pageTitle.copyWith(fontSize: 18),
        ),
      ),
      body: Form(
        key: _formKey,
        child: ListView(
          controller: _scrollController,
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          padding: const EdgeInsets.fromLTRB(CxSpace.gutter, 12, CxSpace.gutter, 100),
          children: [
            // ── Photo Picker ──────────────────────────────
            _PhotoPickerWidget(
              imageBytes: _imageBytes,
              existingBytes: _existingBytes,
              existingPhotoUrl: _existingPhotoUrl,
              hasPhoto: _hasPhoto,
              onTap: _showImageSourceSheet,
            ),

            const SizedBox(height: 10),
            const Align(
              alignment: Alignment.centerRight,
              child: Text.rich(
                TextSpan(children: [
                  TextSpan(text: '* ', style: TextStyle(color: CxColors.error, fontWeight: FontWeight.w700, fontSize: 12)),
                  TextSpan(text: 'indicates required field', style: TextStyle(color: CxColors.textSecondary, fontSize: 12)),
                ]),
              ),
            ),

            const SizedBox(height: 8),

            // ── Section 1: Personal Details ───────────────
            _SectionCard(
              title: 'Personal Details',
              icon: Icons.person_outline_rounded,
              children: [
                _FieldLabel(label: 'Full Name', required: true),
                _AppTextField(
                  controller: _nameController,
                  hint: 'Enter full name',
                  icon: Icons.person_outline,
                  inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[a-zA-Z ]'))],
                  validator: (v) => (v == null || v.trim().isEmpty) ? 'Name is required' : null,
                ),

                // Mobile + Gender — same row
                const SizedBox(height: 12),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      flex: 3,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _FieldLabel(label: 'Mobile Number', required: true),
                          _AppTextField(
                            controller: _mobileController,
                            hint: '10-digit number',
                            icon: Icons.phone_outlined,
                            enabled: !_isSelf,
                            keyboardType: TextInputType.phone,
                            maxLength: 10,
                            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                            prefix: '+91 ',
                            validator: (v) {
                              if (v == null || v.trim().isEmpty) return 'Mobile is required';
                              if (!RegExp(r'^[6-9]\d{9}$').hasMatch(v.trim())) {
                                return 'Enter a valid 10-digit mobile number';
                              }
                              return null;
                            },
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      flex: 2,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _FieldLabel(label: 'Gender', required: true),
                          DropdownButtonFormField<String>(
                            value: _gender,
                            hint: const Text('Select', maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: AppColors.textHint)),
                            decoration: const InputDecoration(
                              filled: true,
                              fillColor: AppColors.white,
                              border: OutlineInputBorder(borderRadius: CxRadius.mdAll, borderSide: BorderSide(color: CxColors.border)),
                              enabledBorder: OutlineInputBorder(borderRadius: CxRadius.mdAll, borderSide: BorderSide(color: CxColors.border)),
                              focusedBorder: OutlineInputBorder(borderRadius: CxRadius.mdAll, borderSide: BorderSide(color: CxColors.brand, width: 1.5)),
                              isDense: true,
                              // No icon: the box is narrow, the text needs the room.
                              contentPadding: EdgeInsets.fromLTRB(12, 12, 6, 12),
                            ),
                            isDense: true,
                            isExpanded: true, // fits the box instead of its longest option
                            style: const TextStyle(fontSize: 13, color: AppColors.textPrimary),
                            dropdownColor: AppColors.white,
                            borderRadius: BorderRadius.circular(12),
                            items: _genders.map((g) => DropdownMenuItem(value: g, child: Text(g, maxLines: 1, overflow: TextOverflow.ellipsis))).toList(),
                            onChanged: (v) => setState(() => _gender = v),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),

                // DOB + Age — same row
                const SizedBox(height: 12),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      flex: 3,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _FieldLabel(label: 'Date of Birth', required: true),
                          Semantics(
                            button: true,
                            label: 'Date of birth',
                            value: _dobController.text,
                            child: Material(
                              color: AppColors.white,
                              shape: const RoundedRectangleBorder(
                                borderRadius: CxRadius.mdAll,
                                side: BorderSide(color: CxColors.border),
                              ),
                              clipBehavior: Clip.antiAlias,
                              child: InkWell(
                                onTap: _pickDate,
                                child: Container(
                                  height: 44,
                                  padding: const EdgeInsets.symmetric(horizontal: 12),
                                  child: Row(
                                    children: [
                                      const Icon(Icons.cake_outlined, size: 18, color: AppColors.textHint),
                                      const SizedBox(width: 8),
                                      Expanded(
                                        child: Text(
                                          _dobController.text.isEmpty ? 'DD/MM/YYYY' : _dobController.text,
                                          style: TextStyle(
                                            fontSize: 13,
                                            color: _dobController.text.isEmpty ? AppColors.textHint : AppColors.textPrimary,
                                          ),
                                        ),
                                      ),
                                      const Icon(Icons.calendar_month_outlined, size: 18, color: CxColors.brand),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      flex: 2,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const _FieldLabel(label: 'Age'),
                          _AppTextField(
                            controller: _ageController,
                            hint: 'e.g. 25',
                            icon: Icons.numbers_outlined,
                            keyboardType: TextInputType.number,
                            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                            onChanged: _onAgeChanged,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ],
            ),

            const SizedBox(height: 16),

            // ── Section 2: Relationship & Location ────────
            _SectionCard(
              title: 'Relationship & Location',
              icon: Icons.location_on_outlined,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const _FieldLabel(label: 'Relation'),
                          DropdownButtonFormField<String>(
                            value: _relation,
                            hint: const Text('Select', maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: AppColors.textHint)),
                            decoration: const InputDecoration(
                              filled: true,
                              fillColor: AppColors.white,
                              border: OutlineInputBorder(borderRadius: CxRadius.mdAll, borderSide: BorderSide(color: CxColors.border)),
                              enabledBorder: OutlineInputBorder(borderRadius: CxRadius.mdAll, borderSide: BorderSide(color: CxColors.border)),
                              focusedBorder: OutlineInputBorder(borderRadius: CxRadius.mdAll, borderSide: BorderSide(color: CxColors.brand, width: 1.5)),
                              isDense: true,
                              // No icon: the box is narrow, the text needs the room.
                              contentPadding: EdgeInsets.fromLTRB(12, 12, 6, 12),
                            ),
                            isDense: true,
                            isExpanded: true, // fits the box instead of its longest option
                            style: const TextStyle(fontSize: 13, color: AppColors.textPrimary),
                            dropdownColor: AppColors.white,
                            borderRadius: BorderRadius.circular(12),
                            items: _relations.map((r) => DropdownMenuItem(value: r, child: Text(r, maxLines: 1, overflow: TextOverflow.ellipsis))).toList(),
                            onChanged: _isSelf ? null : (v) => setState(() => _relation = v),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _FieldLabel(label: 'City / Location', required: true),
                          _AppTextField(
                            controller: _locationController,
                            hint: 'e.g. Chennai',
                            icon: Icons.location_city_outlined,
                            inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[a-zA-Z ]'))],
                            validator: (v) => (v == null || v.trim().isEmpty) ? 'Location is required' : null,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),

                const SizedBox(height: 12),
                _FieldLabel(label: 'Full Address', required: true),
                _AppTextField(
                  controller: _addressController,
                  hint: 'House no, Street, Area, Pincode',
                  icon: Icons.home_outlined,
                  minLines: 1,
                  maxLines: 3,
                  validator: (v) => (v == null || v.trim().isEmpty) ? 'Address is required' : null,
                ),
              ],
            ),

            const SizedBox(height: 16),

            // ── Section 3: Additional Information ─────────
            _SectionCard(
              title: 'Additional Information',
              icon: Icons.description_outlined,
              optional: true,
              children: [
                _FieldLabel(label: 'Email Address'),
                _AppTextField(
                  controller: _emailController,
                  hint: 'example@email.com',
                  icon: Icons.email_outlined,
                  keyboardType: TextInputType.emailAddress,
                  validator: (v) {
                    if (v == null || v.trim().isEmpty) return null;
                    if (!RegExp(r'^[\w.-]+@[\w.-]+\.\w{2,}$').hasMatch(v.trim())) {
                      return 'Enter a valid email address';
                    }
                    return null;
                  },
                ),

                const SizedBox(height: 12),
                _FieldLabel(label: 'Health Condition / Notes'),
                _AppTextField(
                  controller: _healthController,
                  hint: 'e.g. Diabetes, Hypertension, Thyroid…',
                  icon: Icons.medical_information_outlined,
                  minLines: 1,
                  maxLines: 3,
                ),
              ],
            ),

            const SizedBox(height: 12),
          ],
        ),
      ),

      bottomNavigationBar: Container(
        padding: EdgeInsets.fromLTRB(
            CxSpace.gutter, 10, CxSpace.gutter, MediaQuery.of(context).padding.bottom + 10),
        decoration: const BoxDecoration(
          color: AppColors.white,
          border: Border(top: BorderSide(color: CxColors.border)),
        ),
        child: CxButton(
          label: _isEditing ? 'Save Changes' : 'Add Customer',
          loading: _isLoading,
          onPressed: _isLoading ? null : _submit,
        ),
      ),
      ),
    );
  }
}

// ─── Photo Picker Widget ──────────────────────────────────────────────────────

class _PhotoPickerWidget extends StatelessWidget {
  final Uint8List? imageBytes;
  final Uint8List? existingBytes;
  final String? existingPhotoUrl;
  final bool hasPhoto;
  final VoidCallback onTap;

  const _PhotoPickerWidget({
    required this.imageBytes,
    required this.existingBytes,
    required this.hasPhoto,
    required this.onTap,
    this.existingPhotoUrl,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        children: [
          GestureDetector(
            onTap: onTap,
            child: Stack(
              alignment: Alignment.bottomRight,
              children: [
                // Avatar circle
                Container(
                  width: 80,
                  height: 80,
                  decoration: BoxDecoration(
                    color: AppColors.brandGreenSurface,
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: hasPhoto
                          ? AppColors.brandGreen
                          : AppColors.brandGreenLight,
                      width: 2,
                    ),
                  ),
                  child: ClipOval(
                    child: _buildImage(),
                  ),
                ),

                // Camera badge
                Container(
                  width: 28,
                  height: 28,
                  decoration: BoxDecoration(
                    color: AppColors.brandGreen,
                    shape: BoxShape.circle,
                    border: Border.all(color: Colors.white, width: 2.5),
                    boxShadow: [
                      BoxShadow(
                        color: AppColors.brandGreen.withOpacity(0.3),
                        blurRadius: 6,
                        offset: const Offset(0, 2),
                      ),
                    ],
                  ),
                  child: Icon(
                    hasPhoto ? Icons.edit_outlined : Icons.camera_alt_outlined,
                    size: 16,
                    color: Colors.white,
                    semanticLabel: hasPhoto ? 'Change photo' : 'Add photo',
                  ),
                ),
              ],
            ),
          ),

          const SizedBox(height: 6),

          // Label
          Text(
            hasPhoto ? 'Tap to change photo' : 'Add photo (optional)',
            style: CxText.bodySecondary,
          ),

          // Uploaded indicator
          if (hasPhoto) ...[
            const SizedBox(height: 6),
            Container(
              padding:
                  const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: AppColors.brandGreenSurface,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: AppColors.brandGreenLight),
              ),
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.check_circle_outline,
                      size: 13, color: AppColors.brandGreen),
                  SizedBox(width: 4),
                  Text('Photo uploaded',
                      style: TextStyle(
                          fontSize: 12,
                          color: AppColors.brandGreen,
                          fontWeight: FontWeight.w500)),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildImage() {
    final bytes = imageBytes ?? existingBytes;
    if (bytes != null && bytes.isNotEmpty) {
      return Image.memory(bytes, fit: BoxFit.cover, width: 80, height: 80,
          errorBuilder: (_, __, ___) => _placeholder());
    }
    if (existingPhotoUrl != null && existingPhotoUrl!.isNotEmpty) {
      return Image.network(existingPhotoUrl!, fit: BoxFit.cover, width: 80, height: 80,
          errorBuilder: (_, __, ___) => _placeholder());
    }
    return _placeholder();
  }

  Widget _placeholder() {
    return const Center(
      child: Icon(Icons.person_outline, size: 34, color: AppColors.brandGreen),
    );
  }
}

// ─── Image Source Tile ────────────────────────────────────────────────────────

class _ImageSourceTile extends StatelessWidget {
  final IconData icon;
  final Color iconColor;
  final Color iconBg;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  const _ImageSourceTile({
    required this.icon,
    required this.iconColor,
    required this.iconBg,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: CxRadius.lgAll,
        side: BorderSide(color: CxColors.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Row(
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: iconBg,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Icon(icon, color: iconColor, size: 22),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: CxText.cardTitle),
                  const SizedBox(height: 2),
                  Text(subtitle, style: CxText.caption),
                ],
              ),
            ),
            const Icon(Icons.chevron_right_rounded,
                size: 22, color: AppColors.textHint),
          ],
        ),
      ),
      ),
    );
  }
}

// ─── Reusable form widgets ────────────────────────────────────────────────────

class _SectionCard extends StatelessWidget {
  final String title;
  final IconData icon;
  final bool optional;
  final List<Widget> children;
  const _SectionCard({required this.title, required this.icon, this.optional = false, required this.children});

  @override
  Widget build(BuildContext context) => Container(
        decoration: BoxDecoration(
          color: AppColors.white,
          borderRadius: CxRadius.lgAll,
          border: Border.all(color: CxColors.border),
          boxShadow: const [BoxShadow(color: Color(0x0A000000), blurRadius: 10, offset: Offset(0, 2))],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: const BoxDecoration(
                color: AppColors.brandGreenSurface,
                borderRadius: BorderRadius.vertical(top: Radius.circular(12)),
              ),
              child: Row(children: [
                Icon(icon, size: 18, color: AppColors.brandGreen),
                const SizedBox(width: 8),
                // Wraps on a narrow phone or with large text.
                Flexible(
                  child: Text(title,
                      style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: AppColors.textPrimary)),
                ),
                if (optional) ...[
                  const SizedBox(width: 4),
                  const Text('(Optional)',
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w400, color: CxColors.textSecondary)),
                ],
              ]),
            ),
            Padding(
              padding: const EdgeInsets.all(14),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: children),
            ),
          ],
        ),
      );
}

class _FieldLabel extends StatelessWidget {
  final String label;
  final bool required;
  const _FieldLabel({required this.label, this.required = false});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: RichText(
          text: TextSpan(
            text: label,
            style: CxText.label,
            children: required
                ? const [
                    TextSpan(
                        text: ' *',
                        style: TextStyle(color: CxColors.error))
                  ]
                : [],
          ),
        ),
      );
}

class _AppTextField extends StatelessWidget {
  final TextEditingController controller;
  final String hint;
  final IconData icon;
  final TextInputType keyboardType;
  final int? maxLength;
  final int maxLines;
  final int? minLines;
  final List<TextInputFormatter>? inputFormatters;
  final String? Function(String?)? validator;
  final String? prefix;
  final void Function(String)? onChanged;
  final bool enabled;

  const _AppTextField({
    this.enabled = true,
    required this.controller,
    required this.hint,
    required this.icon,
    this.keyboardType = TextInputType.text,
    this.maxLength,
    this.maxLines = 1,
    this.minLines,
    this.inputFormatters,
    this.validator,
    this.prefix,
    this.onChanged,
  });

  @override
  Widget build(BuildContext context) => TextFormField(
        controller: controller,
        enabled: enabled,
        keyboardType: keyboardType,
        maxLength: maxLength,
        maxLines: maxLines,
        minLines: minLines,
        inputFormatters: inputFormatters,
        validator: validator,
        onChanged: onChanged,
        style: const TextStyle(fontSize: 14, color: AppColors.textPrimary),
        decoration: InputDecoration(
          hintText: hint,
          hintStyle:
              const TextStyle(fontSize: 14, color: AppColors.textHint),
          prefixIcon: Icon(icon, size: 18, color: AppColors.textHint),
          prefixIconConstraints: const BoxConstraints(minWidth: 40, minHeight: 40),
          prefixText: prefix,
          isDense: true,
          prefixStyle: const TextStyle(
              fontSize: 14,
              color: AppColors.textPrimary,
              fontWeight: FontWeight.w500),
          filled: true,
          fillColor: AppColors.white,
          counterText: '',
          errorStyle: const TextStyle(fontSize: 12, color: CxColors.error),
          errorMaxLines: 2,
          border: const OutlineInputBorder(
            borderRadius: CxRadius.mdAll,
            borderSide: BorderSide(color: CxColors.border),
          ),
          enabledBorder: const OutlineInputBorder(
            borderRadius: CxRadius.mdAll,
            borderSide: BorderSide(color: CxColors.border),
          ),
          focusedBorder: const OutlineInputBorder(
            borderRadius: CxRadius.mdAll,
            borderSide:
                BorderSide(color: CxColors.brand, width: 1.5),
          ),
          errorBorder: const OutlineInputBorder(
            borderRadius: CxRadius.mdAll,
            borderSide:
                BorderSide(color: CxColors.error, width: 1.5),
          ),
          focusedErrorBorder: const OutlineInputBorder(
            borderRadius: CxRadius.mdAll,
            borderSide:
                BorderSide(color: CxColors.error, width: 1.5),
          ),
          contentPadding: const EdgeInsets.fromLTRB(0, 12, 12, 12),
        ),
      );
}
