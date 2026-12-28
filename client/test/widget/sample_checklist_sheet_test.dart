import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:microlab/widgets/tech/tech_sample_checklist_sheet.dart';

// Sample Collected checklist: Confirm only when every test is collected or
// left pending with a reason; the result carries each test's final state.
void main() {

  SampleChecklistGroup group(String name, List<SampleChecklistItem> items) =>
      SampleChecklistGroup(patientName: name, items: items);
  SampleChecklistItem item(int id, String name, {bool collected = false, String reason = ''}) =>
      SampleChecklistItem(bookingId: 1, bookingItemId: id, name: name, collected: collected, reason: reason);

  bool confirmEnabled(WidgetTester t) {
    final btn = t.widgetList(find.ancestor(of: find.text('Confirm'), matching: find.byWidgetPredicate(
        (w) => w is ButtonStyleButton))).first as ButtonStyleButton;
    return btn.onPressed != null;
  }

  testWidgets('Confirm waits until every test is collected or has a reason', (t) async {
    t.view.physicalSize = const Size(400, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    List<SampleChecklistItem>? result;
    await t.pumpWidget(MaterialApp(home: Builder(builder: (ctx) => Center(child: ElevatedButton(
      onPressed: () async => result = await showSampleChecklistSheet(context: ctx, groups: [
        group('JOHN DOE', [item(901, 'Kidney Function Test', collected: true), item(902, 'Renal Function Test (RFT)')]),
        group('MARY DOE', [item(903, 'CBC')]),
      ]),
      child: const Text('open'),
    )))));
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);

    expect(find.text('1 of 3 collected'), findsOneWidget);
    expect(find.text('MARY DOE'), findsOneWidget);
    expect(confirmEnabled(t), isFalse);
    expect(find.textContaining('2 tests need'), findsOneWidget);

    // RFT: left pending — "Patient refused".
    await t.tap(find.text('Patient refused').first);
    await t.pumpAndSettle();
    expect(confirmEnabled(t), isFalse);   // CBC still open

    // CBC: Other + own words.
    await t.ensureVisible(find.text('Other').last);
    await t.pumpAndSettle();
    await t.tap(find.text('Other').last);
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), 'Vein not found');
    await t.pumpAndSettle();
    expect(confirmEnabled(t), isTrue);

    await t.tap(find.text('Confirm'));
    await t.pumpAndSettle();
    final byId = {for (final i in result!) i.bookingItemId: i};
    expect(byId[901]!.collected, isTrue);
    expect(byId[902]!.collected, isFalse);
    expect(byId[902]!.reason, 'Patient refused');
    expect(byId[903]!.reason, 'Vein not found');
  });

  testWidgets('Mark all collected settles everything and clears reasons', (t) async {
    t.view.physicalSize = const Size(400, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    List<SampleChecklistItem>? result;
    await t.pumpWidget(MaterialApp(home: Builder(builder: (ctx) => Center(child: ElevatedButton(
      onPressed: () async => result = await showSampleChecklistSheet(context: ctx, groups: [
        group('JOHN DOE', [item(901, 'A', reason: 'Patient refused'), item(902, 'B')]),
      ]),
      child: const Text('open'),
    )))));
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    await t.tap(find.text('Mark all collected'));
    await t.pumpAndSettle();
    expect(find.text('2 of 2 collected'), findsOneWidget);
    await t.tap(find.text('Confirm'));
    await t.pumpAndSettle();
    expect(result!.every((i) => i.collected && i.reason.isEmpty), isTrue);
  });

  testWidgets('Cancel returns null and changes nothing', (t) async {
    final original = item(901, 'A');
    List<SampleChecklistItem>? result = [];
    await t.pumpWidget(MaterialApp(home: Builder(builder: (ctx) => Center(child: ElevatedButton(
      onPressed: () async => result = await showSampleChecklistSheet(context: ctx, groups: [group('X', [original])]),
      child: const Text('open'),
    )))));
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    await t.tap(find.text('Mark all collected'));
    await t.pumpAndSettle();
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    expect(result, isNull);
    expect(original.collected, isFalse);
  });

  testWidgets('a doctor prescription must be verified; a test prescription is optional', (t) async {
    t.view.physicalSize = const Size(400, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final rx = [
      SampleChecklistPrescription(id: 'docs:344', patientName: 'RAVI', label: 'Doctor prescription',
          imageUrls: const [], required: true),
      SampleChecklistPrescription(id: 'req:12', patientName: 'MEENA', label: 'Test prescription · 24 Dec',
          imageUrls: const [], required: false),
    ];
    List<SampleChecklistItem>? result;
    await t.pumpWidget(MaterialApp(home: Builder(builder: (ctx) => Center(child: ElevatedButton(
      onPressed: () async => result = await showSampleChecklistSheet(context: ctx,
          groups: [group('RAVI', [item(901, 'CBC', collected: true)])], prescriptions: rx),
      child: const Text('open'),
    )))));
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);

    expect(find.text('PRESCRIPTIONS'), findsOneWidget);
    expect(find.text('Optional — does not block'), findsOneWidget);
    // Every test collected, but the test prescription isn't verified yet.
    expect(confirmEnabled(t), isFalse);
    expect(find.textContaining('Verify the prescription'), findsOneWidget);

    await t.tap(find.text('Verified'));
    await t.pumpAndSettle();
    expect(confirmEnabled(t), isTrue);   // doctor prescription left unticked

    await t.tap(find.text('Confirm'));
    await t.pumpAndSettle();
    expect(result, isNotNull);
    expect(rx[0].checked, isTrue);
    expect(rx[1].checked, isFalse);
  });

  testWidgets('closing the sheet leaves the prescriptions unchanged', (t) async {
    final rx = [SampleChecklistPrescription(id: 'docs:1', patientName: 'X', label: 'Doctor prescription',
        imageUrls: const [], required: true)];
    await t.pumpWidget(MaterialApp(home: Builder(builder: (ctx) => Center(child: ElevatedButton(
      onPressed: () => showSampleChecklistSheet(context: ctx,
          groups: [group('X', [item(1, 'CBC', collected: true)])], prescriptions: rx),
      child: const Text('open'),
    )))));
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    await t.tap(find.text('Verified'));
    await t.pumpAndSettle();
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    expect(rx[0].checked, isFalse);
  });

  testWidgets('with onPrescriptionCheck a tick saves at once and survives Cancel; a failed save is undone', (t) async {
    final rx = [
      SampleChecklistPrescription(id: 'docs:1', patientName: 'X', label: 'Doctor prescription',
          imageUrls: const [], required: true),
      SampleChecklistPrescription(id: 'req:2', patientName: 'Y', label: 'Test prescription',
          imageUrls: const [], required: false),
    ];
    final saved = <String>[];
    await t.pumpWidget(MaterialApp(home: Builder(builder: (ctx) => Center(child: ElevatedButton(
      onPressed: () => showSampleChecklistSheet(context: ctx,
          groups: [group('X', [item(1, 'CBC', collected: true)])], prescriptions: rx,
          onPrescriptionCheck: (p) async {
            saved.add(p.id);
            return p.id == 'docs:1';
          }),
      child: const Text('open'),
    )))));
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    await t.tap(find.text('Verified'));
    await t.pumpAndSettle();
    await t.tap(find.text('Reviewed'));
    await t.pumpAndSettle();
    // A saved tick is locked: tapping again doesn't save twice.
    await t.tap(find.text('Verified'));
    await t.pumpAndSettle();
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    expect(saved, ['docs:1', 'req:2']);
    expect(rx[0].checked, isTrue);
    expect(rx[1].checked, isFalse);
  });
}
