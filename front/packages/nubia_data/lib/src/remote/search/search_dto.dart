import 'package:nubia_domain/src/entities/parsed_search.dart';
import 'package:nubia_domain/src/entities/provider_result.dart';
import 'package:nubia_domain/src/entities/slot.dart';
import 'package:nubia_domain/src/entities/slot_hold.dart';

class ProviderResultDto {
  final String id;
  final String displayName;
  final String specialty;
  final String? address;
  final double? distanceKm;
  final double? lat;
  final double? lng;
  final double? ratingAvg;
  final String? nextSlotAt;
  final String? sector;
  final bool? tiersPayant;
  final bool? pmr;
  final bool? acceptsNewPatients;

  const ProviderResultDto({
    required this.id,
    required this.displayName,
    required this.specialty,
    this.address,
    this.distanceKm,
    this.lat,
    this.lng,
    this.ratingAvg,
    this.nextSlotAt,
    this.sector,
    this.tiersPayant,
    this.pmr,
    this.acceptsNewPatients,
  });

  /// Contrat réel : ProviderItem (api/src/marketplace.rs) — clé `provider_id`,
  /// distance en mètres, `geo` = GeoJSON Point {coordinates:[lng,lat]}.
  factory ProviderResultDto.fromJson(Map<String, dynamic> json) {
    double? lat;
    double? lng;
    // Contrat réel : geo = {lat, lng} (api/src/marketplace.rs), pas du GeoJSON.
    final geo = json['geo'];
    if (geo is Map) {
      lat = (geo['lat'] as num?)?.toDouble();
      lng = (geo['lng'] as num?)?.toDouble();
    }
    final distanceM = (json['distance_m'] as num?)?.toDouble();
    return ProviderResultDto(
      id: json['provider_id'] as String,
      displayName: json['display_name'] as String,
      specialty: (json['specialty'] as String?) ?? 'Praticien',
      distanceKm: distanceM == null ? null : distanceM / 1000,
      lat: lat,
      lng: lng,
      ratingAvg: (json['rating_avg'] as num?)?.toDouble(),
      nextSlotAt: json['next_slot_at'] as String?,
      sector: json['sector'] as String?,
      tiersPayant: json['tiers_payant'] as bool?,
      pmr: json['pmr'] as bool?,
      acceptsNewPatients: json['accepts_new_patients'] as bool?,
    );
  }

  /// Contrat réel : ProviderProfile (GET /v1/providers/:id, api/src/marketplace.rs)
  /// — clé `provider_id`, `geo` = {lat, lng} (déjà plat, pas de `distance_m`
  /// ni `next_slot_at`, `specialty` nullable contrairement à ProviderItem).
  factory ProviderResultDto.fromProviderProfileJson(
    Map<String, dynamic> json,
  ) {
    double? lat;
    double? lng;
    final geo = json['geo'];
    if (geo is Map) {
      lat = (geo['lat'] as num?)?.toDouble();
      lng = (geo['lng'] as num?)?.toDouble();
    }
    return ProviderResultDto(
      id: json['provider_id'] as String,
      displayName: json['display_name'] as String,
      specialty: (json['specialty'] as String?) ?? 'Praticien',
      address: _formatAddress(json['address']),
      lat: lat,
      lng: lng,
      ratingAvg: (json['rating_avg'] as num?)?.toDouble(),
      sector: json['sector'] as String?,
      tiersPayant: json['tiers_payant'] as bool?,
      pmr: json['pmr'] as bool?,
    );
  }

  /// Formate l'adresse jsonb `{"rue":…,"cp":…,"ville":…}` (`establishment.address`,
  /// cf. `db/migrations/0040_marketplace_provider_seed.sql`) en une ligne
  /// affichable — miroir de `format_establishment_address`
  /// (`api/src/appointments_response.rs`).
  static String? _formatAddress(dynamic address) {
    if (address is! Map) return null;
    final rue = address['rue'] as String?;
    final cp = address['cp'] as String?;
    final ville = address['ville'] as String?;
    final cpVille = [cp, ville].whereType<String>().where((s) => s.isNotEmpty);
    final parts = [
      if (rue != null && rue.isNotEmpty) rue,
      if (cpVille.isNotEmpty) cpVille.join(' '),
    ];
    return parts.isEmpty ? null : parts.join(', ');
  }

  ProviderResult toDomain() => ProviderResult(
        id: id,
        displayName: displayName,
        specialty: specialty,
        address: address,
        distanceKm: distanceKm,
        lat: lat,
        lng: lng,
        ratingAvg: ratingAvg,
        nextSlotAt: nextSlotAt == null ? null : DateTime.tryParse(nextSlotAt!),
        sector: sector,
        tiersPayant: tiersPayant,
        pmr: pmr,
        acceptsNewPatients: acceptsNewPatients,
      );
}

/// Réponse de POST /v1/search/parse :
/// `{ query:{q,specialty,place,near,sector,available,teleconsult},
///    interpretation, source }`.
class ParsedSearchDto {
  final String q;
  final String? specialty;
  final String? place;
  final String? near;
  final String? sector;
  final String? available;
  final bool? teleconsult;
  final bool? pmr;
  final bool? acceptsNewPatients;
  final String interpretation;
  final String source;

  const ParsedSearchDto({
    required this.q,
    this.specialty,
    this.place,
    this.near,
    this.sector,
    this.available,
    this.teleconsult,
    this.pmr,
    this.acceptsNewPatients,
    required this.interpretation,
    required this.source,
  });

  factory ParsedSearchDto.fromJson(Map<String, dynamic> json) {
    final query = (json['query'] as Map?)?.cast<String, dynamic>() ?? const {};
    return ParsedSearchDto(
      q: (query['q'] as String?) ?? '',
      specialty: query['specialty'] as String?,
      place: query['place'] as String?,
      near: query['near'] as String?,
      sector: query['sector'] as String?,
      available: query['available'] as String?,
      teleconsult: query['teleconsult'] as bool?,
      pmr: query['pmr'] as bool?,
      acceptsNewPatients: query['accepts_new_patients'] as bool?,
      interpretation: (json['interpretation'] as String?) ?? '',
      source: (json['source'] as String?) ?? 'keywords',
    );
  }

  ParsedSearch toDomain() => ParsedSearch(
        query: ParsedSearchQuery(
          q: q,
          specialty: specialty,
          place: place,
          near: near,
          sector: sector,
          available: available,
          teleconsult: teleconsult,
          pmr: pmr,
          acceptsNewPatients: acceptsNewPatients,
        ),
        interpretation: interpretation,
        source: source,
      );
}

class SlotDto {
  final String id;
  final String cabinetId;
  final String practitionerId;
  final String startsAt;
  final String endsAt;
  final bool isAvailable;

  const SlotDto({
    required this.id,
    required this.cabinetId,
    required this.practitionerId,
    required this.startsAt,
    required this.endsAt,
    required this.isAvailable,
  });

  factory SlotDto.fromJson(Map<String, dynamic> json) => SlotDto(
        id: json['id'] as String,
        cabinetId: json['cabinet_id'] as String,
        practitionerId: json['practitioner_id'] as String,
        startsAt: json['starts_at'] as String,
        endsAt: json['ends_at'] as String,
        isAvailable: json['is_available'] as bool? ?? true,
      );

  /// GET /v1/providers/:id/availability → AvailabilitySlotItem :
  /// {slot_id, starts_at, ends_at, motif?}. Pas de cabinet/practitioner id
  /// (non requis pour le hold/booking, qui ne prennent que le slot_id).
  factory SlotDto.fromAvailabilityJson(Map<String, dynamic> json) => SlotDto(
        id: json['slot_id'] as String,
        cabinetId: '',
        practitionerId: '',
        startsAt: json['starts_at'] as String,
        endsAt: json['ends_at'] as String,
        isAvailable: true,
      );

  Slot toDomain() => Slot(
        id: id,
        cabinetId: cabinetId,
        practitionerId: practitionerId,
        startsAt: DateTime.parse(startsAt),
        endsAt: DateTime.parse(endsAt),
        isAvailable: isAvailable,
      );
}

/// Réponse de POST /v1/slots/:id/hold : `{ hold_token, expires_at }`.
class SlotHoldDto {
  final String token;
  final DateTime expiresAt;

  const SlotHoldDto({required this.token, required this.expiresAt});

  SlotHold toDomain() => SlotHold(token: token, expiresAt: expiresAt);
}
