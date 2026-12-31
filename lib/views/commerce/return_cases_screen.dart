import 'package:flutter/material.dart';

import '../../services/commerce_api.dart';
import '../quick_listing/listing_draft.dart';
import '../quick_listing/quick_listing_copy.dart';

/// Seller item-return workspace. Review only physically received goods;
/// the partner, not a button press, authorizes inventory restoration.
class ReturnCasesScreen extends StatefulWidget {
  const ReturnCasesScreen({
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
  State<ReturnCasesScreen> createState() => _ReturnCasesScreenState();
}

class _ReturnCasesScreenState extends State<ReturnCasesScreen> {
  late Future<List<Map<String, dynamic>>> _cases;
  bool _busy = false;
  String? _message;
  String t(String en, String hi, String mr) => widget.copy.t(en, hi, mr);
  String name(Object? id) => widget.productNames[id] ?? '$id';

  @override
  void initState() {
    super.initState();
    _cases = widget.api.returnCases(widget.orderId);
  }

  void _refresh() {
    final future = widget.api.returnCases(widget.orderId);
    setState(() {
      _cases = future;
    });
  }

  String _state(Object? state) => switch (state) {
    'REQUESTED' => t(
      'Return requested',
      'वापसी का अनुरोध',
      'परताव्याची विनंती',
    ),
    'RECEIVED' => t(
      'Received · inspect items',
      'मिले · उत्पाद जाँचें',
      'मिळाले · उत्पादने तपासा',
    ),
    'INSPECTED' => t(
      'Inspection sent · awaiting partner',
      'जाँच भेजी · साथी की प्रतीक्षा',
      'तपासणी पाठवली · भागीदाराची प्रतीक्षा',
    ),
    'COMPLETED' => t(
      'Return confirmed by partner',
      'वापसी की साथी ने पुष्टि की',
      'भागीदाराने परताव्याची पुष्टी केली',
    ),
    'REJECTED' => t(
      'Return rejected before receipt',
      'मिलने से पहले वापसी अस्वीकृत',
      'मिळण्यापूर्वी परतावा नाकारला',
    ),
    _ => t('Unknown', 'अज्ञात', 'अज्ञात'),
  };

  Future<void> _inspect(Map<String, dynamic> row) async {
    final lines = (row['lines'] as List).whereType<Map>().toList();
    if (lines.isEmpty ||
        lines.length != (row['lines'] as List).length ||
        lines.any(
          (l) =>
              l['catalog_id'] is! String ||
              l['quantity'] is! int ||
              (l['quantity'] as int) <= 0,
        )) {
      setState(
        () => _message = t(
          'Invalid return details. Refresh.',
          'वापसी की जानकारी गलत है। फिर देखें।',
          'परताव्याची माहिती चुकीची आहे. पुन्हा पहा.',
        ),
      );
      return;
    }
    final form = GlobalKey<FormState>();
    final counts = <String, int>{};
    final accepted = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(
          t(
            'Inspect received items',
            'मिले उत्पाद जाँचें',
            'मिळालेली उत्पादने तपासा',
          ),
        ),
        content: Form(
          key: form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                t(
                  'Enter the number you can sell again after inspecting the returned goods. Zero is allowed.',
                  'लौटे उत्पादों की जाँच करके दोबारा बेचने योग्य संख्या डालें। शून्य भी चलेगा।',
                  'परत आलेली उत्पादने तपासून पुन्हा विकता येणारी संख्या टाका. शून्य चालेल.',
                ),
              ),
              for (final line in lines)
                TextFormField(
                  key: ValueKey('inspect-${line['catalog_id']}'),
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                    labelText:
                        '${name(line['catalog_id'])} (0–${line['quantity']})',
                  ),
                  validator: (raw) {
                    final count = int.tryParse(
                      ListingDraft.normalizeDigits(raw ?? ''),
                    );
                    if (count == null ||
                        count < 0 ||
                        count > (line['quantity'] as int)) {
                      return t(
                        'Enter a valid count',
                        'सही संख्या डालें',
                        'योग्य संख्या टाका',
                      );
                    }
                    counts[line['catalog_id'] as String] = count;
                    return null;
                  },
                ),
              Text(
                t(
                  'Stock changes only after the partner confirms this inspection. Refunds are separate.',
                  'साथी की पुष्टि के बाद ही स्टॉक बदलेगा। रिफंड अलग है।',
                  'भागीदाराच्या पुष्टीनंतरच साठा बदलेल. परतफेड वेगळी आहे.',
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
              if (form.currentState?.validate() == true) {
                Navigator.pop(ctx, true);
              }
            },
            child: Text(t('Send inspection', 'जाँच भेजें', 'तपासणी पाठवा')),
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
      await widget.api.inspectReturn(
        widget.orderId,
        row['case_id'] as String,
        row['revision'] as int,
        lines
            .map(
              (line) => {
                'catalog_id': line['catalog_id'],
                'sellable_quantity': counts[line['catalog_id']],
              },
            )
            .toList(),
      );
      if (mounted) {
        setState(
          () => _message = t(
            'Inspection recorded. Await partner confirmation.',
            'जाँच दर्ज हुई। साथी की पुष्टि की प्रतीक्षा करें।',
            'तपासणी नोंदली. भागीदाराच्या पुष्टीची वाट पहा.',
          ),
        );
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => _message = t(
            'Could not confirm inspection. Refresh before retrying.',
            'जाँच की पुष्टि नहीं हुई। फिर से पहले ताज़ा करें।',
            'तपासणीची पुष्टी झाली नाही. पुन्हा प्रयत्नापूर्वी पहा.',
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
      title: Text(t('Returns', 'वापसी', 'परतावा')),
      actions: [
        IconButton(
          onPressed: _busy ? null : _refresh,
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: FutureBuilder<List<Map<String, dynamic>>>(
      future: _cases,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return Center(
            child: TextButton(
              onPressed: _refresh,
              child: Text(
                t(
                  'Could not load returns. Retry.',
                  'वापसी नहीं मिली। फिर कोशिश करें।',
                  'परतावे मिळाले नाहीत. पुन्हा प्रयत्न करा.',
                ),
              ),
            ),
          );
        }
        final rows = snapshot.data ?? [];
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (_message != null) Text(_message!),
            if (rows.isEmpty)
              Text(
                t(
                  'No item return cases yet.',
                  'अभी कोई वापसी नहीं।',
                  'अजून वस्तू परतावा नाही.',
                ),
              ),
            for (final row in rows)
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _state(row['state']),
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 17,
                        ),
                      ),
                      Text(
                        '${t('Return', 'वापसी', 'परतावा')} ${row['case_id']}',
                      ),
                      if (row['reason'] is String)
                        Text(row['reason'] as String),
                      for (final line
                          in (row['lines'] as List).whereType<Map>())
                        Text(
                          '${name(line['catalog_id'])} × ${line['quantity']}'
                          '${line['sellable_quantity'] is int ? ' · ${t('Sellable', 'बेचने योग्य', 'विकण्यायोग्य')}: ${line['sellable_quantity']}' : ''}',
                        ),
                      if (row['state'] == 'RECEIVED')
                        FilledButton(
                          onPressed: _busy ? null : () => _inspect(row),
                          child: Text(
                            t(
                              'Inspect received items',
                              'मिले उत्पाद जाँचें',
                              'मिळालेली उत्पादने तपासा',
                            ),
                          ),
                        ),
                      if (row['state'] == 'INSPECTED')
                        Text(
                          t(
                            'Await partner; stock is not restored yet.',
                            'साथी की प्रतीक्षा; स्टॉक अभी नहीं बढ़ा है।',
                            'भागीदाराची प्रतीक्षा; साठा अजून वाढला नाही.',
                          ),
                        ),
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
