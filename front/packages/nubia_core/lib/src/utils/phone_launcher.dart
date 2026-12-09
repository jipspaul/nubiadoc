import 'phone_launcher_io.dart' if (dart.library.html) 'phone_launcher_web.dart'
    as impl;

/// Lance l'appel téléphonique du numéro donné via le composeur du système
/// (délégation à la plateforme, même mécanisme que [sendEmail]).
///
/// Retourne `true` si la plateforme a pu traiter l'URL, `false` sinon.
/// Sur web, `url_launcher` ne reflète pas fidèlement ce résultat (#9058,
/// même défaut reconnu pour `mailto:`) — l'implémentation effective vit
/// dans `phone_launcher_io.dart`/`phone_launcher_web.dart` (import
/// conditionnel, même pattern que `email_launcher.dart`).
Future<bool> callPhoneNumber(String phoneNumber) {
  final normalized = phoneNumber.replaceAll(RegExp(r'[\s.]'), '');
  final uri = Uri(scheme: 'tel', path: normalized);
  return impl.callPhoneNumberImpl(uri);
}
