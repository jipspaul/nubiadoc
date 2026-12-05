import 'package:flutter_test/flutter_test.dart';
import 'package:nubia_data/nubia_data.dart';

void main() {
  group('PharmacyQuoteDto.patientDisplayName (#8862, #8903)', () {
    final baseJson = {
      'id': 'q1',
      'pharmacy_id': 'p1',
      'items': <Map<String, dynamic>>[],
      'total_cents': 0,
      'status': 'draft',
      'created_at': '2026-08-01T10:00:00Z',
    };

    test('chaîne vide → null (pas de repli affiché autrement)', () {
      final quote = PharmacyQuoteDto.fromJson({
        ...baseJson,
        'patient_display_name': '',
      }).toDomain();

      expect(quote.patientDisplayName, isNull);
    });

    test('chaîne blanche → null', () {
      final quote = PharmacyQuoteDto.fromJson({
        ...baseJson,
        'patient_display_name': '   ',
      }).toDomain();

      expect(quote.patientDisplayName, isNull);
    });

    test('nom renseigné → inchangé', () {
      final quote = PharmacyQuoteDto.fromJson({
        ...baseJson,
        'patient_display_name': 'Marc D.',
      }).toDomain();

      expect(quote.patientDisplayName, 'Marc D.');
    });
  });
}
