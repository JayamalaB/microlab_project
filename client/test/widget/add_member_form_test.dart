// Add / Edit Customer on a narrow phone: the Gender and Relation dropdowns
// share a row with another field, and the section headings must fit too.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:microlab/models.dart';
import 'package:microlab/screens/customer/add_member_screen.dart';

import '../helpers/fake_server.dart';

void main() {
  setUp(resetServer);

  for (final (width, scale) in [(320.0, 1.0), (360.0, 1.0), (360.0, 1.6)]) {
    for (final editing in [true, false]) {
      testWidgets('${editing ? 'edit' : 'add'}, $width wide, text x$scale: nothing overflows', (tester) async {
        tester.view.physicalSize = Size(width, 2400);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final overflows = <String>[];
        final old = FlutterError.onError;
        FlutterError.onError = (d) =>
            '${d.exception}'.contains('overflowed') ? overflows.add('${d.informationCollector?.call().map((n) => n.toStringDeep()).join()}') : old?.call(d);
        await tester.pumpWidget(MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: AddMemberScreen(
            existingMember: editing
                ? MemberModel(id: '1', name: 'Asha', mobile: '9000000000', gender: 'Female',
                    relation: 'Daughter', location: 'Chennai', address: '12 Lake Road')
                : null,
          ),
        ));
        await tester.pump(const Duration(milliseconds: 300));
        FlutterError.onError = old;
        expect(overflows, isEmpty);

        await tester.tap(find.byType(DropdownButtonFormField<String>).first);
        await tester.pump(const Duration(milliseconds: 500));
        await tester.tap(find.text('Male').last);
        await tester.pump(const Duration(milliseconds: 500));
        expect(tester.state<FormFieldState<String>>(find.byType(DropdownButtonFormField<String>).first).value, 'Male');
        await tester.pumpWidget(const SizedBox());
      });
    }
  }
}
