import 'quick_listing_copy.dart';

// Legacy fallback when connected to an older server. New servers supply
// the authoritative pilot taxonomy in their review response.
const pilotDomainCodes = [
  'ONDC:RET10',
  'ONDC:RET11',
  'ONDC:RET12',
  'ONDC:RET13',
  'ONDC:RET14',
  'ONDC:RET15',
  'ONDC:RET16',
  'ONDC:RET17',
  'ONDC:RET18',
];
List<String> pilotDomainNames(QuickCopy copy) => [
  copy.t('Grocery', 'किराना', 'किराणा'),
  copy.t('Food', 'खाद्य पदार्थ', 'खाद्यपदार्थ'),
  copy.t('Clothing and textiles', 'कपड़े और वस्त्र', 'कपडे आणि वस्त्रे'),
  copy.t('Beauty and personal care', 'सौंदर्य और देखभाल', 'सौंदर्य व काळजी'),
  copy.t('Electronics', 'इलेक्ट्रॉनिक्स', 'इलेक्ट्रॉनिक्स'),
  copy.t('Appliances', 'उपकरण', 'उपकरणे'),
  copy.t('Home and kitchen', 'घर और रसोई', 'घर व स्वयंपाकघर'),
  copy.t('Toys and games', 'खिलौने और खेल', 'खेळणी व खेळ'),
  copy.t('Health and wellness', 'स्वास्थ्य', 'आरोग्य'),
];

String listingDomainLabel(String code, QuickCopy copy, {String? fallback}) {
  final index = pilotDomainCodes.indexOf(code);
  return index < 0 ? fallback ?? code : pilotDomainNames(copy)[index];
}
