import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smsgateway_flutter/campaign_sim_picker.dart';
import 'package:smsgateway_flutter/services/sms_sender.dart';
import 'package:smsgateway_flutter/models/message.dart';
import 'package:smsgateway_flutter/utils/sim_resolver.dart';

void main() {
  final cards = [
    for (final i in [1, 0])
      SimCard(
          subscriptionId: 20 + i,
          simSlotIndex: i,
          displayName: 'SIM',
          carrierName: 'Opérateur')
  ];
  test('SIMs actives, seuil et répartition', () {
    const plan = CampaignSimPlan(slot: 1, rotate: true, size: '3');
    expect(plan.error(cards), isNull);
    expect(plan.error([cards.first]), isNotNull);
    expect(plan.error([cards.first, cards.first]), isNotNull);
    expect(plan.split(8), 'SIM 1 · 3   /   SIM 2 · 5');
    for (final size in ['0', '-1', '', '1.5', '1000001']) {
      expect(CampaignSimPlan(slot: 0, rotate: true, size: size).error(cards),
          isNotNull);
    }
    expect(const CampaignSimPlan().error([]), isNull);
  });
  test('Le slot du message prime sur le premier slot de la campagne', () {
    final m = Message.fromJson({'id': 'abc', 'sim_subscription_id': 'slot:1'});
    expect(resolveSimRouting(m, cards, campaignSlotFallback: 0).subscriptionId,
        21);
    expect(resolveSimRouting(m, [], campaignSlotFallback: 0).simSlotIndex, 1);
  });
  testWidgets('Alternance puis retour à une seule carte', (tester) async {
    var plan = const CampaignSimPlan();
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: StatefulBuilder(
                builder: (_, set) => CampaignSimPicker(
                    plan: plan,
                    sims: cards,
                    contacts: 13,
                    onChange: (v) => set(() => plan = v),
                    refresh: () {})))));
    await tester.tap(find.text('Automatique').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Deux SIM en alternance').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('SIM 2').last);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), '5');
    await tester.pumpAndSettle();
    expect(find.textContaining('SIM 1 · 5   /   SIM 2 · 8'), findsOneWidget);
    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();
    expect(plan.batchSize, 3);
    expect(plan.batchMax, 8);
    expect(plan.slot, 1);
    expect(find.textContaining('Estimation'), findsNothing);
    await tester.enterText(find.byType(TextFormField).last, '3');
    await tester.pumpAndSettle();
    expect(plan.error(cards), isNotNull);
    await tester.enterText(find.byType(TextFormField).last, '7');
    await tester.pumpAndSettle();
    expect(plan.error(cards), isNull);
    expect(plan.label, contains('3 à 7'));
    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();
    expect(plan.batchSize, 5);
    expect(plan.batchMax, isNull);
    await tester.tap(find.text('Deux SIM en alternance').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('SIM 1 • Opérateur').last);
    await tester.pumpAndSettle();
    expect(plan.slot, 0);
    expect(plan.batchSize, isNull);
  });
}
