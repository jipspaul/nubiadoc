import 'package:nubia_data/src/remote/pharmacy_orders/pharmacy_order_dto.dart';
import 'package:nubia_domain/src/entities/pharmacy_quote.dart';

/// Normalise une chaîne vide/blanche en `null` (#8862, #8903) — même garde
/// que `PharmacyOrderDto`, nécessaire ici aussi car l'API renvoie `""` et
/// non `null` sur `patient_display_name` des devis.
String? _blankToNull(String? value) =>
    (value == null || value.trim().isEmpty) ? null : value;

class PharmacyQuoteDto {
  final String id;
  final String pharmacyId;
  final String? pharmacyName;
  final String? patientDisplayName;
  final String? orderId;
  final String? orderStatus;
  final String? quoteRef;
  final List<Map<String, dynamic>> items;
  final int totalCents;
  final String status;
  final String createdAt;
  final String? sentAt;
  final String? decidedAt;
  final String? remindedAt;
  final int reminderCount;

  const PharmacyQuoteDto({
    required this.id,
    required this.pharmacyId,
    this.pharmacyName,
    this.patientDisplayName,
    this.orderId,
    this.orderStatus,
    this.quoteRef,
    required this.items,
    required this.totalCents,
    required this.status,
    required this.createdAt,
    this.sentAt,
    this.decidedAt,
    this.remindedAt,
    this.reminderCount = 0,
  });

  factory PharmacyQuoteDto.fromJson(Map<String, dynamic> json) =>
      PharmacyQuoteDto(
        id: json['id'] as String,
        pharmacyId: json['pharmacy_id'] as String? ?? '',
        pharmacyName: json['pharmacy_name'] as String?,
        patientDisplayName:
            _blankToNull(json['patient_display_name'] as String?),
        orderId: json['order_id'] as String?,
        orderStatus: json['order_status'] as String?,
        quoteRef: json['quote_ref'] as String?,
        items: (json['items'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>()
            .toList(),
        totalCents:
            ((json['total_cents'] ?? json['total_amount_cents']) as num? ?? 0)
                .toInt(),
        status: json['status'] as String? ?? 'draft',
        createdAt: json['created_at'] as String? ??
            DateTime.fromMillisecondsSinceEpoch(0).toIso8601String(),
        sentAt: json['sent_at'] as String?,
        decidedAt: json['decided_at'] as String?,
        remindedAt: json['reminded_at'] as String?,
        reminderCount: (json['reminder_count'] as num? ?? 0).toInt(),
      );

  PharmacyQuote toDomain() => PharmacyQuote(
        id: id,
        pharmacyId: pharmacyId,
        pharmacyName: pharmacyName,
        patientDisplayName: patientDisplayName,
        orderId: orderId,
        orderStatus:
            orderStatus != null ? PharmacyOrderDto.parseStatus(orderStatus!) : null,
        quoteRef: quoteRef,
        items: items
            .map(
              (item) => PharmacyQuoteItem(
                label: item['label'] as String? ?? '',
                quantity: (item['qty'] ?? item['quantity']) as int? ?? 1,
                unitPriceCents: (item['unit_price_cents'] as num? ?? 0).toInt(),
                amoPartCents: (item['amo_part_cents'] as num? ?? 0).toInt(),
                amcPartCents: (item['amc_part_cents'] as num? ?? 0).toInt(),
              ),
            )
            .toList(),
        totalCents: totalCents,
        status: _parseStatus(status),
        createdAt: DateTime.parse(createdAt),
        sentAt: sentAt != null ? DateTime.parse(sentAt!) : null,
        decidedAt: decidedAt != null ? DateTime.parse(decidedAt!) : null,
        remindedAt: remindedAt != null ? DateTime.parse(remindedAt!) : null,
        reminderCount: reminderCount,
      );

  static PharmacyQuoteStatus _parseStatus(String value) {
    switch (value) {
      case 'sent':
        return PharmacyQuoteStatus.sent;
      case 'accepted':
        return PharmacyQuoteStatus.accepted;
      case 'refused':
        return PharmacyQuoteStatus.refused;
      case 'expired':
        return PharmacyQuoteStatus.expired;
      case 'draft':
      default:
        return PharmacyQuoteStatus.draft;
    }
  }
}
