import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import '../../services/commerce_api.dart';
import '../quick_listing/listing_draft.dart';
import '../quick_listing/quick_listing_copy.dart';

/// Pre-handoff item cancellation requests. Original order amounts never change
/// here; only partner confirmation releases the requested reserved quantities.
class ItemCancellationScreen extends StatefulWidget {
  const ItemCancellationScreen({
    super.key,
    required this.api,
    required this.copy,
    required this.orderId,
    this.productNames = const {},
  });
  final CommerceApi api;
  final QuickCopy copy;
  final String orderId;
  final Map<String, String> productNames;
  @override
  State<ItemCancellationScreen> createState() => _ItemCancellationScreenState();
}

class _CancelView {
  const _CancelView(this.order, this.cases);
  final Map<String, dynamic> order;
  final List<Map<String, dynamic>> cases;
}

class _ItemCancellationScreenState extends State<ItemCancellationScreen> {
  late Future<_CancelView> _future;
  bool _busy = false;
  String? _message;
  String t(String en, String hi, String mr) => widget.copy.t(en, hi, mr);
  String name(Object? id) => widget.productNames[id] ?? '$id';

  Future<_CancelView> _load() async => _CancelView(
    await widget.api.currentOrder(widget.orderId),
    await widget.api.cancellationCases(widget.orderId),
  );

  @override
  void initState() {
    super.initState();
    _future = _load();
  }

  void _refresh() {
    final future = _load();
    setState(() {
      _future = future;
    });
  }

  String status(Object? state) => switch (state) {
    'REQUESTED' => t(
      'Requested · waiting for partner',
      'अनुरोध · साथी की प्रतीक्षा',
      'विनंती · भागीदाराची प्रतीक्षा',
    ),
    'CONFIRMED' => t(
      'Item cancellation confirmed',
      'वस्तु रद्द होने की पुष्टि',
      'वस्तू रद्द करण्याची पुष्टी',
    ),
    'REJECTED' => t(
      'Partner rejected request',
      'साथी ने अनुरोध अस्वीकार किया',
      'भागीदाराने विनंती नाकारली',
    ),
    _ => t('Unknown', 'अज्ञात', 'अज्ञात'),
  };

  int eligible(Map line) {
    final active = line['active_quantity'] ?? line['quantity'];
    final pending = line['pending_cancel_quantity'] ?? 0;
    if (active is! int ||
        pending is! int ||
        active < 0 ||
        pending < 0 ||
        pending > active) {
      return 0;
    }
    return active - pending;
  }

  Future<void> _request(Map<String, dynamic> order) async {
    final lines = (order['lines'] as List)
        .whereType<Map>()
        .where((l) => eligible(l) > 0)
        .toList();
    final form = GlobalKey<FormState>();
    final counts = <String, int>{};
    String reason = '';
    final accepted = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(
          t(
            'Request item cancellation',
            'वस्तु रद्द करने का अनुरोध',
            'वस्तू रद्द करण्याची विनंती',
          ),
        ),
        content: Form(
          key: form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                t(
                  'Enter the number of units you cannot fulfil. Only the partner can confirm cancellation and release stock.',
                  'जितनी वस्तुएँ नहीं भेज सकते उनकी संख्या डालें। सिर्फ साथी रद्द करने और स्टॉक छोड़ने की पुष्टि कर सकता है।',
                  'जितक्या वस्तू पाठवता येणार नाहीत त्यांची संख्या टाका. फक्त भागीदार रद्द करणे आणि साठा सोडण्याची पुष्टी करू शकतो.',
                ),
              ),
              for (final line in lines)
                TextFormField(
                  initialValue: '0',
                  key: ValueKey('cancel-${line['catalog_id']}'),
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                    labelText:
                        '${name(line['catalog_id'])} (0–${eligible(line)})',
                  ),
                  validator: (raw) {
                    final count = int.tryParse(
                      ListingDraft.normalizeDigits(raw ?? ''),
                    );
                    if (count == null || count < 0 || count > eligible(line)) {
                      return t(
                        'Invalid quantity',
                        'गलत संख्या',
                        'चुकीची संख्या',
                      );
                    }
                    counts[line['catalog_id'] as String] = count;
                    return null;
                  },
                ),
              TextFormField(
                maxLength: 300,
                onChanged: (v) => reason = v.trim(),
                decoration: InputDecoration(
                  labelText: t('Reason', 'कारण', 'कारण'),
                ),
                validator: (value) {
                  if ((value ?? '').trim().isEmpty) {
                    return t('Enter a reason', 'कारण डालें', 'कारण टाका');
                  }
                  if (!counts.values.any((count) => count > 0)) {
                    return t(
                      'Choose at least one unit above',
                      'ऊपर कम से कम एक वस्तु चुनें',
                      'वर किमान एक वस्तू निवडा',
                    );
                  }
                  return null;
                },
              ),
              Text(
                t(
                  'No payment or refund is confirmed by this request.',
                  'इस अनुरोध से भुगतान या रिफंड की पुष्टि नहीं होती।',
                  'या विनंतीवरून पेमेंट किंवा परतफेडीची पुष्टी होत नाही.',
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(t('Cancel', 'रद्द करें', 'रद्द करा')),
          ),
          FilledButton(
            onPressed: () {
              if (form.currentState?.validate() == true &&
                  counts.values.any((count) => count > 0)) {
                Navigator.pop(ctx, true);
              }
            },
            child: Text(t('Send request', 'अनुरोध भेजें', 'विनंती पाठवा')),
          ),
        ],
      ),
    );
    if (accepted != true || !mounted) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      await widget.api.requestItemCancellation(
        widget.orderId,
        const Uuid().v4(),
        order['revision'] as int,
        counts.entries
            .where((e) => e.value > 0)
            .map((e) => {'catalog_id': e.key, 'quantity': e.value})
            .toList(),
        reason,
      );
      if (mounted) {
        setState(
          () => _message = t(
            'Request recorded. Stock stays reserved until partner confirmation.',
            'अनुरोध दर्ज हुआ। साथी की पुष्टि तक स्टॉक आरक्षित रहेगा।',
            'विनंती नोंदली. भागीदाराची पुष्टी होईपर्यंत साठा राखीव राहील.',
          ),
        );
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => _message = t(
            'Could not confirm the request. Refresh before retrying.',
            'अनुरोध की पुष्टि नहीं हुई। फिर से पहले ताज़ा करें।',
            'विनंतीची पुष्टी झाली नाही. पुन्हा प्रयत्नापूर्वी पहा.',
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _refresh();
      }
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(t('Item cancellation', 'वस्तु रद्द करना', 'वस्तू रद्द करणे')),
      actions: [
        IconButton(
          onPressed: _busy ? null : _refresh,
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: FutureBuilder<_CancelView>(
      future: _future,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError || !snapshot.hasData) {
          return Center(
            child: TextButton(
              onPressed: _refresh,
              child: Text(
                t(
                  'Could not load cancellation cases. Retry.',
                  'रद्द करने के अनुरोध नहीं मिले। फिर कोशिश करें।',
                  'रद्द करण्याच्या विनंत्या मिळाल्या नाहीत. पुन्हा प्रयत्न करा.',
                ),
              ),
            ),
          );
        }
        final view = snapshot.data!;
        final order = view.order;
        final canRequest =
            const {'RESERVED', 'ACCEPTED', 'PACKED'}.contains(order['state']) &&
            order['cancel_requested'] != true &&
            (order['lines'] as List).whereType<Map>().any(
              (line) => eligible(line) > 0,
            );
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (_message != null) Text(_message!),
            Text(
              '${t('Order', 'ऑर्डर', 'ऑर्डर')} ${widget.orderId}',
              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 20),
            ),
            if (canRequest)
              FilledButton(
                onPressed: _busy ? null : () => _request(order),
                child: Text(
                  t(
                    'Request item cancellation',
                    'वस्तु रद्द करने का अनुरोध',
                    'वस्तू रद्द करण्याची विनंती',
                  ),
                ),
              ),
            if (view.cases.isEmpty)
              Text(
                t(
                  'No item cancellation requests yet.',
                  'अभी कोई वस्तु रद्द अनुरोध नहीं।',
                  'अजून वस्तू रद्द करण्याची विनंती नाही.',
                ),
              ),
            for (final row in view.cases)
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        status(row['state']),
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                      for (final line
                          in (row['lines'] as List).whereType<Map>())
                        Text(
                          '${name(line['catalog_id'])} × ${line['quantity']}',
                        ),
                      if (row['reason'] is String)
                        Text(row['reason'] as String),
                      if (row['resolution_reason'] is String)
                        Text(row['resolution_reason'] as String),
                    ],
                  ),
                ),
              ),
          ],
        );
      },
    ),
  );
}
