import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:microlab/models.dart';
import 'package:microlab/widgets/tech/tech_branch_picker_sheet.dart';
import 'package:microlab/widgets/tech/tech_buttons.dart';
import 'package:microlab/widgets/tech/tech_dialog.dart';

BranchModel _b(String id, String name, String city) =>
    BranchModel(id: id, name: name, address: '', location: city);

void main() {
  // A small phone (360 x 640).
  Future<void> small(WidgetTester t) async {
    t.view.physicalSize = const Size(360, 640);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
  }

  testWidgets('TechDialog: title and buttons stay on screen when the content is tall', (t) async {
    await small(t);
    await t.pumpWidget(MaterialApp(
      home: Builder(builder: (ctx) => Center(child: ElevatedButton(
        onPressed: () => showDialog(context: ctx, builder: (_) => TechDialog(
          title: 'Hand Over to Lab?',
          message: 'This will complete the visit.',
          content: Column(children: [for (var i = 0; i < 40; i++) SizedBox(height: 40, child: Text('row $i'))]),
          actions: [
            TechButton.secondary(label: 'Cancel', compact: true, onPressed: () {}),
            TechButton(label: 'Confirm', compact: true, onPressed: () {}),
          ],
        )),
        child: const Text('open'),
      ))),
    ));
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);

    await t.drag(find.text('row 3'), const Offset(0, -600));
    await t.pumpAndSettle();
    // After scrolling the content, the title and Confirm are still visible.
    final screen = Offset.zero & const Size(360, 640);
    expect(screen.contains(t.getCenter(find.text('Hand Over to Lab?'))), isTrue);
    expect(screen.contains(t.getCenter(find.text('Confirm'))), isTrue);
  });

  testWidgets('branch picker: every branch, own branch first, search by city, returns the pick', (t) async {
    await small(t);
    final branches = [
      for (var i = 0; i < 25; i++) _b('$i', 'Branch ${String.fromCharCode(65 + i)}', i == 7 ? 'Erode' : 'Coimbatore'),
    ];
    BranchModel? picked;
    await t.pumpWidget(MaterialApp(
      home: Builder(builder: (ctx) => Center(child: ElevatedButton(
        onPressed: () async => picked = await showTechBranchPicker(
            context: ctx, branches: branches, homeBranchId: '20'),
        child: const Text('open'),
      ))),
    ));
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);

    expect(find.text('25 branches'), findsOneWidget);       // not cut at 6
    final first = t.getTopLeft(find.text('Branch U'));      // id 20 = own branch
    final second = t.getTopLeft(find.text('Branch A'));
    expect(first.dy < second.dy, isTrue);
    expect(find.textContaining('Your branch'), findsOneWidget);

    await t.enterText(find.byType(TextField), 'erode');
    await t.pumpAndSettle();
    expect(find.text('1 of 25 branches'), findsOneWidget);
    await t.tap(find.text('Branch H'));
    await t.pumpAndSettle();
    expect(picked?.id, '7');
  });
}
