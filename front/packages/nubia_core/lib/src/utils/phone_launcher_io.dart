import 'package:url_launcher/url_launcher.dart';

/// Mobile/desktop (non-web) : délégation standard à `url_launcher`, dont la
/// valeur de retour reflète fidèlement la prise en charge par la plateforme.
Future<bool> callPhoneNumberImpl(Uri uri) => launchUrl(uri);
