import 'package:flutter/material.dart';

import '../../services/commerce_api.dart';
import '../quick_listing/quick_listing_copy.dart';
import 'support_cases_screen.dart';

/// Every report revision is ordered and immutable; no bank balance or payment
/// action is inferred from the partner's arithmetic.
class StatementHistoryScreen extends StatefulWidget {
  const StatementHistoryScreen({
    super.key,
    required this.api,
    required this.copy,
    required this.orderId,
  });

  final CommerceApi api;
  final QuickCopy copy;
  final String orderId;

  @override
  State<StatementHistoryScreen> createState() => _StatementHistoryScreenState();
}

class _StatementHistoryScreenState extends State<StatementHistoryScreen> {
  late Future<List<Map<String, dynamic>>> _reports;

  String t(String en, String hi, String mr) => widget.copy.t(en, hi, mr);

  Future<List<Map<String, dynamic>>> _load() {
    final future = widget.api.statementHistory(widget.orderId);
    future.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return future;
  }

  @override
  void initState() {
    super.initState();
    _reports = _load();
  }

  void _refresh() {
    final future = _load();
    setState(() {
      _reports = future;
    });
  }

  String _money(Object? paise) => paise is int
      ? CommerceApi.rupees(paise)
      : t('Not reported', 'नहीं बताया गया', 'माहिती नाही');

  String _kind(Object? kind) => switch (kind) {
    'MERCHANDISE' => t(
      'Original order merchandise',
      'मूल ऑर्डर का सामान',
      'मूळ ऑर्डरचे सामान',
    ),
    'FEE' => t('Fee', 'शुल्क', 'शुल्क'),
    'TAX' => t('Tax', 'कर', 'कर'),
    'LOGISTICS' => t('Delivery', 'डिलीवरी', 'वितरण'),
    'REFUND' => t('Refund', 'रिफंड', 'परतावा'),
    'REVERSAL' => t('Reversal', 'रिवर्सल', 'उलट नोंद'),
    'ADJUSTMENT' => t('Adjustment', 'समायोजन', 'समायोजन'),
    'CREDIT' => t('Credit', 'जमा', 'जमा'),
    _ => t('Unknown line', 'अज्ञात मद', 'अज्ञात नोंद'),
  };

  Widget _report(Map<String, dynamic> row, bool newest) {
    final lines = (row['lines'] as List).cast<Map<String, dynamic>>();
    final status = switch (row['status']) {
      'PARTNER_REPORTED_MATCH' => t(
        'Reported total matches',
        'बताया कुल मेल खाता है',
        'नोंदवलेली रक्कम जुळते',
      ),
      'PARTNER_REPORTED_MISMATCH' => t(
        'Reported total differs',
        'बताया कुल अलग है',
        'नोंदवलेली रक्कम वेगळी आहे',
      ),
      _ => t(
        'Payout not reported',
        'भुगतान की सूचना नहीं',
        'पेमेंटची माहिती नाही',
      ),
    };
    return Card(
      child: ExpansionTile(
        key: ValueKey(row['statement_revision']),
        initiallyExpanded: newest,
        title: Text(
          '${t('Report', 'विवरण', 'अहवाल')} ${row['statement_revision']}${newest ? ' · ${t('Latest', 'नवीनतम', 'नवीनतम')}' : ''}',
        ),
        subtitle: Text(status),
        childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        expandedCrossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${t('Statement reference', 'विवरण संदर्भ', 'अहवाल संदर्भ')}: ${row['statement_ref']}',
          ),
          const Divider(),
          for (final line in lines) ...[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: Text(_kind(line['kind']))),
                Text(_money(line['amount_paise'])),
              ],
            ),
            Text(
              '${t('Reference', 'संदर्भ', 'संदर्भ')}: ${line['reference']}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
          ],
          const Divider(),
          Text(
            '${t('Sum of reported lines', 'बताई मदों का कुल', 'नोंदवलेल्या रकमांची बेरीज')}: ${_money(row['expected_net_paise'])}',
          ),
          Text(
            '${t('Partner-reported payout', 'साथी द्वारा बताया भुगतान', 'भागीदाराने सांगितलेले पेमेंट')}: ${_money(row['reported_payout_paise'])}',
          ),
          if (row['variance_paise'] != null)
            Text(
              '${t('Difference', 'अंतर', 'फरक')}: ${_money(row['variance_paise'])}',
            ),
          if (row['payout_ref'] != null)
            Text(
              '${t('Reported payout reference', 'भुगतान संदर्भ', 'पेमेंट संदर्भ')}: ${row['payout_ref']}',
            ),
          if (row['order_changed_since_report'] == true)
            Text(
              t(
                'Order changed after this report. Ask for an updated statement.',
                'विवरण के बाद ऑर्डर बदला। नया विवरण माँगें।',
                'अहवालानंतर ऑर्डर बदलली. नवीन अहवाल मागा.',
              ),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(
        t('Payment statement details', 'भुगतान विवरण', 'पेमेंट अहवाल'),
      ),
      actions: [
        IconButton(onPressed: _refresh, icon: const Icon(Icons.refresh)),
      ],
    ),
    body: FutureBuilder<List<Map<String, dynamic>>>(
      future: _reports,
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
                  'Could not verify reports. Retry.',
                  'विवरण की जाँच नहीं हुई। फिर कोशिश करें।',
                  'अहवाल तपासता आला नाही. पुन्हा प्रयत्न करा.',
                ),
              ),
            ),
          );
        }
        final rows = (snapshot.data ?? []).reversed.toList();
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text('${t('Order', 'ऑर्डर', 'ऑर्डर')}: ${widget.orderId}'),
            Text(
              t(
                'These are partner-reported amounts, not proof of bank payment. The total is calculated only from the provided lines.',
                'ये साथी की बताई रकम हैं, बैंक भुगतान का प्रमाण नहीं। कुल सिर्फ बताई मदों से निकाला गया है।',
                'या भागीदाराने सांगितलेल्या रकमा आहेत, बँक पेमेंटचा पुरावा नाही. बेरीज फक्त नोंदवलेल्या रकमांची आहे.',
              ),
            ),
            if (rows.isEmpty)
              Text(
                t(
                  'No statement received yet.',
                  'अभी विवरण नहीं मिला।',
                  'अजून अहवाल मिळाला नाही.',
                ),
              ),
            for (var i = 0; i < rows.length; i++) _report(rows[i], i == 0),
            OutlinedButton.icon(
              icon: const Icon(Icons.support_agent),
              label: Text(
                t(
                  'Ask about this payment',
                  'इस भुगतान के बारे में पूछें',
                  'या पेमेंटबद्दल विचारा',
                ),
              ),
              onPressed: () => Navigator.push<void>(
                context,
                MaterialPageRoute(
                  builder: (_) => SupportCasesScreen(
                    api: widget.api,
                    copy: widget.copy,
                    orderId: widget.orderId,
                    contextLabel:
                        '${t('Payment for order', 'ऑर्डर का भुगतान', 'ऑर्डरचे पेमेंट')} ${widget.orderId}',
                  ),
                ),
              ),
            ),
          ],
        );
      },
    ),
  );
}
