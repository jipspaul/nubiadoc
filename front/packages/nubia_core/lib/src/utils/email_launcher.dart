import 'package:url_launcher/url_launcher.dart';

/// Lance le client mail du système sur l'adresse donnée (délégation à la
/// plateforme, même mécanisme que [callPhoneNumber]). `subject`/`body`
/// optionnels pré-remplissent le brouillon (ex: demande RGPD contextualisée).
///
/// Retourne `true` si la plateforme a pu traiter l'URL, `false` sinon.
Future<bool> sendEmail(
  String emailAddress, {
  String? subject,
  String? body,
}) async {
  final uri = Uri(
    scheme: 'mailto',
    path: emailAddress,
    queryParameters: {
      if (subject != null) 'subject': subject,
      if (body != null) 'body': body,
    },
  );
  return launchUrl(uri);
}
