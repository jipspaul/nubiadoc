import 'email_launcher_io.dart' if (dart.library.html) 'email_launcher_web.dart'
    as impl;

/// Lance le client mail du système sur l'adresse donnée (délégation à la
/// plateforme, même mécanisme que [callPhoneNumber]). `subject`/`body`
/// optionnels pré-remplissent le brouillon (ex: demande RGPD contextualisée).
///
/// Retourne `true` si la plateforme a pu traiter l'URL, `false` sinon.
/// Sur web, `url_launcher` ne reflète pas fidèlement ce résultat (#9058) —
/// l'implémentation effective vit dans `email_launcher_io.dart`/
/// `email_launcher_web.dart` (import conditionnel, même pattern que
/// `file_picker_service.dart`).
Future<bool> sendEmail(
  String emailAddress, {
  String? subject,
  String? body,
}) {
  final uri = Uri(
    scheme: 'mailto',
    path: emailAddress,
    queryParameters: {
      if (subject != null) 'subject': subject,
      if (body != null) 'body': body,
    },
  );
  return impl.sendEmailImpl(uri);
}
