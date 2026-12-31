import 'dart:convert';

// The app can switch testing servers without rebuilding. Never put keys in URLs.
const defaultListingEndpoint = String.fromEnvironment('BAAZARSETU_LISTING_API');

String normalizeListingEndpoint(String input) {
  final value = input.trim();
  if (value.isEmpty) return '';
  final uri = Uri.tryParse(value);
  if (uri == null ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      RegExp(r'\s').hasMatch(value) ||
      (uri.path.isNotEmpty && uri.path != '/') ||
      !(uri.scheme == 'https' ||
          (uri.scheme == 'http' &&
              const {
                'localhost',
                '127.0.0.1',
                '10.0.2.2',
                '::1',
              }.contains(uri.host)))) {
    throw const FormatException(
      'Enter the HTTPS server URL, without a path or key.',
    );
  }
  return uri.origin;
}

/// The merchant API may be the fixed Supabase Edge function. Pilot URLs
/// deliberately remain origin-only and never accept arbitrary paths.
const supabaseMerchantPath = '/functions/v1/merchant';

String normalizeMerchantEndpoint(String input) {
  final value = input.trim();
  final uri = Uri.tryParse(value);
  if (uri != null && uri.path == supabaseMerchantPath) {
    if (uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        RegExp(r'\s').hasMatch(value)) {
      throw const FormatException('Invalid merchant Edge endpoint.');
    }
    return '${uri.origin}$supabaseMerchantPath';
  }
  return normalizeListingEndpoint(input);
}

bool isSupabaseMerchantEndpoint(Uri endpoint) =>
    endpoint.scheme == 'https' && endpoint.path == supabaseMerchantPath;

/// Accept only public Supabase credentials in native builds, never service keys.
bool isSupabasePublishableKey(String value) {
  if (RegExp(r'^sb_publishable_[A-Za-z0-9_-]+$').hasMatch(value)) return true;
  try {
    final parts = value.split('.');
    if (parts.length != 3) return false;
    final decoded = jsonDecode(
      utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
    );
    return decoded is Map && decoded['role'] == 'anon';
  } catch (_) {
    return false;
  }
}
