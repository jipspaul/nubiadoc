import 'package:dio/dio.dart';
import 'package:nubia_core/nubia_core.dart';
import 'package:nubia_data/src/remote/cabinet_info/cabinet_info_dto.dart';

class CabinetInfoApi {
  final Dio _dio;

  CabinetInfoApi(ApiClient client) : _dio = client.dio;

  /// GET /cabinet (#8974) — pré-remplit l'écran « Informations du cabinet »
  /// avec le cabinet déjà créé plutôt que de laisser l'utilisateur partir
  /// d'un formulaire vide.
  Future<CabinetInfoDto> getCabinet() async {
    final response = await _dio.get<Map<String, dynamic>>('/cabinet');
    return CabinetInfoDto.fromJson(response.data ?? const {});
  }

  Future<void> updateCabinet({
    String? name,
    String? address,
    String? phone,
    String? siret,
  }) async {
    final body = <String, dynamic>{
      if (name != null) 'name': name,
      if (address != null) 'address': address,
      if (phone != null) 'phone': phone,
      if (siret != null) 'siret': siret,
    };
    await _dio.patch<void>('/cabinet', data: body);
  }
}
