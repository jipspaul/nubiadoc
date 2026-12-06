import 'package:nubia_domain/nubia_domain.dart';

/// DTO de `GET /v1/cabinet` (#8974) — `name`/`siret` sont au niveau racine,
/// `address`/`phone` sont nichés dans `settings`/`settings.contact` (voir
/// `api/src/auth/mod.rs::CabinetResponse`).
class CabinetInfoDto {
  final String name;
  final String address;
  final String phone;
  final String? siret;

  const CabinetInfoDto({
    required this.name,
    required this.address,
    required this.phone,
    this.siret,
  });

  factory CabinetInfoDto.fromJson(Map<String, dynamic> json) {
    final settings = json['settings'] as Map<String, dynamic>? ?? const {};
    final contact = settings['contact'] as Map<String, dynamic>? ?? const {};
    return CabinetInfoDto(
      name: json['name'] as String? ?? '',
      address: settings['address'] as String? ?? '',
      phone: contact['phone'] as String? ?? '',
      siret: json['siret'] as String?,
    );
  }

  CabinetInfo toDomain() => CabinetInfo(
        name: name,
        address: address,
        phone: phone,
        siret: siret,
      );
}
