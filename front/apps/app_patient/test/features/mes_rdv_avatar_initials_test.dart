import 'package:flutter_test/flutter_test.dart';

import 'package:app_patient/features/mes_rdv/appointment_formatting.dart';

void main() {
  // #3419 — les initiales ne doivent pas inclure le préfixe de civilité :
  // « Dr Amélie Dubois » → « AD » (et non « DD »).
  // #9024 : l'avatar d'initiales n'est plus affiché du tout sur une carte
  // « Mes RDV » (remplacé par le rail de date, neutralisé sur l'historique)
  // — on ne teste donc plus que la fonction pure.
  test('« Dr Amélie Dubois » → initiales « AD »', () {
    expect(appointmentInitials('Dr Amélie Dubois'), 'AD');
  });
}
