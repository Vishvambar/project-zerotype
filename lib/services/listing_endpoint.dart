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
