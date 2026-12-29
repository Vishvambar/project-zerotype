import 'dart:convert';

import 'package:flutter/material.dart';

import 'listing_draft.dart';
import 'listing_taxonomy.dart';
import 'quick_listing_copy.dart';
import 'quick_listing_screen.dart' show cream, ink, teal;

/// A saved product is a read-only local snapshot, not a resumed AI session.
/// Do not send requests, reopen draft actions, or make external listing claims.
class ApprovedProductScreen extends StatelessWidget {
  const ApprovedProductScreen({
    super.key,
    required this.draft,
    required this.copy,
  });

  final ListingDraft draft;
  final QuickCopy copy;
  String t(String en, String hi, String mr) => copy.t(en, hi, mr);

  Widget _field(String label, Object? value) {
    final text = switch (value) {
      List values => values.join(', '),
      Map row =>
        row['raw_text']?.toString() ??
            [row['value'], row['unit']].where((v) => v != null).join(' '),
      _ => value?.toString() ?? '',
    };
    if (text.trim().isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: const TextStyle(fontWeight: FontWeight.bold, color: ink),
          ),
          const SizedBox(height: 4),
          Text(text, style: const TextStyle(fontSize: 16, color: ink)),
        ],
      ),
    );
  }

  Widget _card(List<Widget> children) => Container(
    padding: const EdgeInsets.all(16),
    margin: const EdgeInsets.only(bottom: 14),
    decoration: BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(18),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final receipt = draft.connectedReceipt;
    final price = (receipt?['final_price_inr'] ?? draft.price).toString();
    final preview = draft.approvedStudioThumbnail;
    return Scaffold(
      backgroundColor: cream,
      appBar: AppBar(
        backgroundColor: cream,
        foregroundColor: ink,
        title: Text(
          t('Product details', 'उत्पाद की जानकारी', 'उत्पादनाची माहिती'),
        ),
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 600),
            child: ListView(
              padding: const EdgeInsets.all(18),
              children: [
                Text(
                  receipt?['product_name']?.toString() ?? draft.name,
                  style: const TextStyle(
                    fontSize: 29,
                    fontWeight: FontWeight.w800,
                    color: ink,
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    const Icon(Icons.check_circle_outline, color: teal),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        t(
                          'Approved locally · Not submitted',
                          'स्थानीय पुष्टि · नहीं भेजा',
                          'स्थानिक पुष्टी · पाठवले नाही',
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                if (preview != null)
                  _card([
                    Text(
                      t(
                        'Approved product photo',
                        'पुष्ट उत्पाद फोटो',
                        'पुष्टी केलेला उत्पादन फोटो',
                      ),
                    ),
                    const SizedBox(height: 8),
                    Image.memory(
                      base64Decode(preview),
                      height: 220,
                      fit: BoxFit.contain,
                      errorBuilder: (_, _, _) => Text(
                        t(
                          'Prepared photo unavailable',
                          'तैयार फोटो उपलब्ध नहीं',
                          'तयार फोटो उपलब्ध नाही',
                        ),
                      ),
                    ),
                  ]),
                if (draft.photos.isNotEmpty)
                  _card([
                    Text(
                      t(
                        'Original product photos',
                        'उत्पाद की मूल फोटो',
                        'उत्पादनाचे मूळ फोटो',
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final photo in draft.photos)
                          ClipRRect(
                            borderRadius: BorderRadius.circular(10),
                            child: Image.memory(
                              photo.bytes,
                              height: 110,
                              width: 110,
                              fit: BoxFit.cover,
                              errorBuilder: (_, _, _) =>
                                  const Icon(Icons.broken_image_outlined),
                            ),
                          ),
                      ],
                    ),
                  ]),
                if (receipt != null && preview == null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Text(
                      t(
                        'Prepared photo not saved on this device. Original photos are shown.',
                        'तैयार फोटो इस डिवाइस पर सहेजी नहीं गई। मूल फोटो दिखाई गई हैं।',
                        'तयार फोटो या डिव्हाइसवर जतन नाही. मूळ फोटो दाखवले आहेत.',
                      ),
                    ),
                  ),
                _card([
                  _field(
                    t('Selling price', 'बिक्री मूल्य', 'विक्री किंमत'),
                    price.isEmpty ? null : '₹$price',
                  ),
                  _field(
                    t('Available quantity', 'उपलब्ध मात्रा', 'उपलब्ध संख्या'),
                    receipt?['stock_count'] ?? draft.stock,
                  ),
                  _field(
                    t('Description', 'विवरण', 'वर्णन'),
                    receipt == null
                        ? draft.artisanDescription
                        : receipt['description_en'],
                  ),
                  _field(
                    t('Product group', 'उत्पाद समूह', 'उत्पादन गट'),
                    receipt?['domain_code'] is String
                        ? listingDomainLabel(
                            receipt!['domain_code'] as String,
                            copy,
                          )
                        : null,
                  ),
                  _field(
                    t('Product type', 'उत्पाद का प्रकार', 'उत्पादनाचा प्रकार'),
                    receipt?['category'],
                  ),
                  _field(
                    t('Material', 'सामग्री', 'साहित्य'),
                    receipt?['materials'] ?? draft.material,
                  ),
                  _field(t('Colour', 'रंग', 'रंग'), receipt?['primary_color']),
                  _field(
                    t('Size', 'आकार', 'आकार'),
                    receipt?['dimensions'] ?? draft.size,
                  ),
                  _field(
                    t(
                      'Weight or quantity',
                      'वजन या मात्रा',
                      'वजन किंवा संख्या',
                    ),
                    receipt?['weight_or_quantity'],
                  ),
                ]),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
