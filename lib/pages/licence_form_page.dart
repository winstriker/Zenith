import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/app_info.dart';
import '../core/app_page_route.dart';
import '../repositories/licence_repository.dart';
import '../services/database.dart';
import '../widgets/licence_form_widgets.dart';
import '../widgets/picker_sheet.dart';
import 'licence_detail_page.dart';

/// Creates a licence, or edits [licence] when given. A new licence opens on
/// its page once saved, for its ratings to be added.
class LicenceFormPage extends ConsumerStatefulWidget {
  const LicenceFormPage({super.key, this.licence});

  final Licence? licence;

  @override
  ConsumerState<LicenceFormPage> createState() => _LicenceFormPageState();
}

class _LicenceFormPageState extends ConsumerState<LicenceFormPage> {
  late LicenceKind _kind =
      widget.licence?.kind ??
      (isSoarFlavor ? LicenceKind.spl : LicenceKind.ppl);
  late AircraftCategory _category =
      widget.licence?.category ??
      (isSoarFlavor ? AircraftCategory.sailplane : AircraftCategory.aeroplane);
  late final _number = TextEditingController(text: widget.licence?.number);
  late final _issuedBy = TextEditingController(text: widget.licence?.issuedBy);
  late final _notes = TextEditingController(text: widget.licence?.notes);
  late DateTime? _issueDate = widget.licence?.issueDate;
  late DateTime? _checkDate = widget.licence?.proficiencyCheckDate;
  bool _saving = false;

  bool get _isLaplA =>
      _kind == LicenceKind.lapl && _category == AircraftCategory.aeroplane;

  bool get _isSpl => isSoarFlavor && _kind == LicenceKind.spl;

  /// Whether a proficiency check keeps the licence itself recent: LAPL(A)
  /// (FCL.140.A(a)(2)), GPL (FCL.240.G(a)(2)) and, in Soar, SPL
  /// (SFCL.160(a)(2)).
  bool get _hasLicenceCheck => _isLaplA || _kind == LicenceKind.gpl || _isSpl;

  @override
  void dispose() {
    _number.dispose();
    _issuedBy.dispose();
    _notes.dispose();
    super.dispose();
  }

  void _setKind(LicenceKind kind) {
    setState(() {
      _kind = kind;
      final categories = kind.offeredCategories();
      if (!categories.contains(_category)) _category = categories.first;
    });
  }

  static Value<String?> _text(TextEditingController c) {
    final text = c.text.trim();
    return Value(text.isEmpty ? null : text);
  }

  Future<void> _save() async {
    setState(() => _saving = true);
    final repo = ref.read(licenceRepositoryProvider);
    final companion = LicencesCompanion(
      kind: Value(_kind),
      category: Value(_category),
      number: _text(_number),
      issuedBy: _text(_issuedBy),
      issueDate: Value(_issueDate),
      proficiencyCheckDate: Value(_hasLicenceCheck ? _checkDate : null),
      notes: _text(_notes),
    );
    final existing = widget.licence;
    if (existing != null) {
      await repo.updateLicence(existing.id, companion);
      if (mounted) Navigator.pop(context);
      return;
    }
    final id = await repo.addLicence(companion);
    await askForReminderPermission(ref);
    if (!mounted) return;
    await Navigator.pushReplacement(
      context,
      AppPageRoute<void>(builder: (_) => LicenceDetailPage(licenceId: id)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final title = _kind == LicenceKind.other
        ? 'Licence (${_category.suffix})'
        : '${_kind.label}(${_category.suffix})';
    return LicenceFormScaffold(
      title: title,
      subtitle: _kind.description,
      isEditing: widget.licence != null,
      saving: _saving,
      onSave: _save,
      children: [
        SelectField<LicenceKind>(
          label: 'Licence',
          icon: Icons.badge_outlined,
          value: _kind,
          items: LicenceKind.offered(),
          itemLabel: (k) => k == LicenceKind.other
              ? k.description
              : '${k.label} · ${k.description}',
          onChanged: _setKind,
        ),
        const SizedBox(height: 16),
        SelectField<AircraftCategory>(
          label: 'Aircraft category',
          icon: Icons.category_outlined,
          value: _category,
          items: _kind.offeredCategories(),
          itemLabel: (c) => '${c.label} (${c.suffix})',
          onChanged: (c) => setState(() => _category = c),
        ),
        const SizedBox(height: 16),
        TextField(
          controller: _number,
          textCapitalization: TextCapitalization.characters,
          decoration: const InputDecoration(
            labelText: 'Licence number',
            prefixIcon: Icon(Icons.numbers),
          ),
        ),
        const SizedBox(height: 16),
        TextField(
          controller: _issuedBy,
          textCapitalization: TextCapitalization.characters,
          decoration: const InputDecoration(
            labelText: 'Issued by',
            hintText: 'e.g. ENAC, LBA, DGAC',
            prefixIcon: Icon(Icons.account_balance_outlined),
          ),
        ),
        const SizedBox(height: 16),
        OptionalDateField(
          label: 'Issue date',
          value: _issueDate,
          lastDate: DateTime.now(),
          helperText: _kind == LicenceKind.gpl
              ? 'Passengers only after 10 hours as PIC on gyroplanes since '
                    'the issue (FCL.205.G(a)(2)).'
              : _isSpl
              ? 'Passengers only after 10 hours or 30 launches as PIC since '
                    'the issue (SFCL.115(a)(2)(ii)).'
              : null,
          onChanged: (d) => setState(() => _issueDate = d),
        ),
        if (_hasLicenceCheck) ...[
          const SizedBox(height: 16),
          OptionalDateField(
            label: 'Last proficiency check',
            icon: Icons.fact_check_outlined,
            value: _checkDate,
            lastDate: DateTime.now(),
            helperText: _isLaplA
                ? 'A proficiency check with an examiner keeps a LAPL(A) '
                      'recent for 2 years (FCL.140.A).'
                : _isSpl
                ? 'A proficiency check with an FE(S) on a sailplane keeps the '
                      'sailplane privileges recent for 2 years '
                      '(SFCL.160(a)(2)).'
                : 'A proficiency check with an examiner keeps a GPL recent '
                      'for 2 years (FCL.240.G). Recency is per class or '
                      'type: with ratings entered, their check dates count.',
            onChanged: (d) => setState(() => _checkDate = d),
          ),
        ],
        const SizedBox(height: 16),
        TextField(
          controller: _notes,
          minLines: 1,
          maxLines: 4,
          textCapitalization: TextCapitalization.sentences,
          decoration: const InputDecoration(
            labelText: 'Notes',
            prefixIcon: Icon(Icons.notes),
          ),
        ),
      ],
    );
  }
}
