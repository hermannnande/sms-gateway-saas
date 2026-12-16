import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:smsgateway_flutter/services/sms_sender.dart';

class CampaignSimPlan {
  const CampaignSimPlan({this.slot, this.rotate = false, this.size = '10'});
  final int? slot;
  final bool rotate;
  final String size;

  int? get batchSize {
    final n = int.tryParse(size);
    return rotate && n != null && n >= 1 && n <= 1000000 ? n : null;
  }

  String? error(List<SimCard> sims) {
    final slots = sims.map((s) => s.simSlotIndex).toSet();
    if (rotate && (!slots.containsAll([0, 1]) || (slot != 0 && slot != 1))) {
      return 'Activez les deux SIM et vérifiez la permission Téléphone.';
    }
    if (rotate && batchSize == null) {
      return 'Saisissez un nombre de 1 à 1 000 000.';
    }
    if (slot != null && !slots.contains(slot)) {
      return 'La SIM choisie est inactive.';
    }
    return null;
  }

  String split(int total) {
    final n = batchSize!;
    final first = total ~/ (2 * n) * n + (total % (2 * n)).clamp(0, n);
    final one = slot == 0 ? first : total - first;
    return 'SIM 1 · $one   /   SIM 2 · ${total - one}';
  }

  String get label => slot == null
      ? 'SIM automatique'
      : !rotate
          ? 'SIM ${slot! + 1}'
          : 'SIM ${slot! + 1} ⇄ SIM ${2 - slot!} · $size SMS par série';

  factory CampaignSimPlan.fromCampaign(Map<String, dynamic> c) =>
      CampaignSimPlan(
          slot: c['sim_slot_index'] as int?,
          rotate: c['sim_batch_size'] != null,
          size: '${c['sim_batch_size'] ?? 10}');
}

class CampaignSimPicker extends StatelessWidget {
  const CampaignSimPicker(
      {super.key,
      required this.plan,
      required this.sims,
      required this.contacts,
      required this.onChange,
      required this.refresh});
  final CampaignSimPlan plan;
  final List<SimCard> sims;
  final int contacts;
  final ValueChanged<CampaignSimPlan> onChange;
  final VoidCallback refresh;

  @override
  Widget build(BuildContext context) {
    final cards = {
      for (final s in sims)
        if (s.simSlotIndex >= 0) s.simSlotIndex: s.label()
    };
    final error = plan.error(sims);
    final dual = cards.containsKey(0) && cards.containsKey(1);
    final current = plan.rotate ? 'dual' : plan.slot?.toString() ?? 'auto';
    if (!plan.rotate && plan.slot != null) {
      cards.putIfAbsent(plan.slot!, () => '${plan.label} (inactive)');
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        Expanded(
            child: DropdownButtonFormField<String>(
          key: ValueKey(current),
          initialValue: current,
          isExpanded: true,
          decoration: const InputDecoration(
              labelText: 'Carte SIM',
              border: OutlineInputBorder(),
              prefixIcon: Icon(Icons.sim_card_rounded)),
          items: [
            const DropdownMenuItem(value: 'auto', child: Text('Automatique')),
            for (final card in cards.entries)
              DropdownMenuItem(
                  value: '${card.key}',
                  child: Text(card.value, overflow: TextOverflow.ellipsis)),
            const DropdownMenuItem(
                value: 'dual',
                child: Text('Deux SIM en alternance',
                    overflow: TextOverflow.ellipsis)),
          ],
          onChanged: (v) => onChange(CampaignSimPlan(
              slot: v == 'dual'
                  ? (plan.slot == 1 ? 1 : 0)
                  : int.tryParse(v ?? ''),
              rotate: v == 'dual',
              size: plan.size)),
        )),
        IconButton(
            onPressed: refresh,
            tooltip: 'Actualiser les SIM',
            icon: const Icon(Icons.refresh)),
      ]),
      if (plan.rotate) ...[
        const SizedBox(height: 12),
        const Text('Commencer par'),
        SegmentedButton<int>(
          segments: [
            for (final i in [0, 1])
              ButtonSegment(value: i, label: Text('SIM ${i + 1}'))
          ],
          selected: {plan.slot!},
          onSelectionChanged: (v) => onChange(
              CampaignSimPlan(slot: v.first, rotate: true, size: plan.size)),
        ),
        if (dual)
          Text('${cards[0]}  /  ${cards[1]}',
              style: Theme.of(context).textTheme.bodySmall),
        const SizedBox(height: 14),
        TextFormField(
          initialValue: plan.size,
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          decoration: const InputDecoration(
              labelText: 'Messages avant permutation',
              border: OutlineInputBorder()),
          onChanged: (v) =>
              onChange(CampaignSimPlan(slot: plan.slot, rotate: true, size: v)),
        ),
        const SizedBox(height: 8),
        const Text(
            'Chaque message envoyé compte une fois, même en plusieurs parties.'),
        if (error == null && contacts > 0)
          Text('Estimation · ${plan.split(contacts)}',
              style: const TextStyle(fontWeight: FontWeight.w600)),
      ],
      if (error != null)
        Text(error,
            style: TextStyle(color: Theme.of(context).colorScheme.error)),
    ]);
  }
}
