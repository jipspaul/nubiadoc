import 'package:equatable/equatable.dart';

/// Informations d'identité/contact du cabinet (#8974) — nom, adresse,
/// téléphone, SIRET, telles que renvoyées par `GET /v1/cabinet`.
class CabinetInfo extends Equatable {
  final String name;
  final String address;
  final String phone;
  final String? siret;

  const CabinetInfo({
    required this.name,
    required this.address,
    required this.phone,
    this.siret,
  });

  @override
  List<Object?> get props => [name, address, phone, siret];
}
