import 'package:dio/dio.dart';
import 'package:nubia_core/src/network/api_client.dart';
import 'package:nubia_data/src/remote/documents/document_dto.dart';

class DocumentApi {
  final Dio _dio;

  DocumentApi(ApiClient client) : _dio = client.dio;

  // Pagination par cursor côté API (limit défaut 20, cf. api/src/documents.rs
  // `list_documents`) : sans [limit], on suit `page.next_cursor` jusqu'à
  // épuisement pour ramener le coffre-fort complet plutôt que les 20
  // documents les plus récents. Avec [limit], une seule page est demandée
  // (écrans qui n'affichent qu'un nombre borné de documents récents).
  Future<List<DocumentDto>> getAll({int? limit, String? patientAccount}) async {
    return _getAllPages(
      {if (patientAccount != null) 'patient_account': patientAccount},
      limit: limit,
    );
  }

  /// Nombre total de documents, à coût borné (#8279) : une seule page
  /// (`limit: 1`), lit `page.total` plutôt que de paginer le coffre-fort
  /// entier pour en prendre la longueur côté client.
  ///
  /// [category] (#8318) : restreint le compte à cette catégorie — même
  /// requête bornée, `page.total` reflète alors le volume de la catégorie
  /// sur le coffre-fort entier plutôt que sur la page chargée.
  ///
  /// [createdAfter] (#9154) : restreint le compte aux documents déposés à
  /// partir de cette date (`?created_after=`, RFC3339) — même principe que
  /// [category], utilisé pour le compteur « ajoutés cette semaine ».
  Future<int> count({
    String? patientAccount,
    String? category,
    DateTime? createdAfter,
  }) async {
    final response = await _dio.get<Map<String, dynamic>>(
      '/documents',
      queryParameters: {
        if (patientAccount != null) 'patient_account': patientAccount,
        if (category != null) 'category': category,
        if (createdAfter != null)
          'created_after': createdAfter.toUtc().toIso8601String(),
        'limit': 1,
      },
    );
    return (response.data!['page'] as Map<String, dynamic>)['total'] as int;
  }

  Future<List<DocumentDto>> getByCategory(String category) async {
    return _getAllPages({'category': category});
  }

  /// Charge une page unique (#8297) : sans [cursor], la première ; avec,
  /// celle qui suit `nextCursor` renvoyé par l'appel précédent — l'écran
  /// Documents rend la main dès la première page au lieu de suivre tous
  /// les curseurs jusqu'à épuisement (39 requêtes séquentielles / 5 s de
  /// squelettes avant le premier document).
  Future<({List<DocumentDto> documents, String? nextCursor, int? total})>
      getPage({
    int limit = 20,
    String? cursor,
    String? patientAccount,
  }) async {
    final response = await _dio.get<Map<String, dynamic>>(
      '/documents',
      queryParameters: {
        if (patientAccount != null) 'patient_account': patientAccount,
        'limit': limit,
        if (cursor != null) 'cursor': cursor,
      },
    );
    final data = response.data!['data'] as List<dynamic>;
    final page = response.data!['page'] as Map<String, dynamic>?;
    return (
      documents:
          data.map((e) => DocumentDto.fromJson(e as Map<String, dynamic>)).toList(),
      nextCursor: page?['next_cursor'] as String?,
      total: (page?['total'] as num?)?.toInt(),
    );
  }

  Future<List<DocumentDto>> _getAllPages(
    Map<String, dynamic> queryParameters, {
    int? limit,
  }) async {
    final result = <DocumentDto>[];
    String? cursor;
    do {
      final response = await _dio.get<Map<String, dynamic>>(
        '/documents',
        queryParameters: {
          ...queryParameters,
          if (limit != null) 'limit': limit,
          if (cursor != null) 'cursor': cursor,
        },
      );
      final data = response.data!['data'] as List<dynamic>;
      result.addAll(
        data.map((e) => DocumentDto.fromJson(e as Map<String, dynamic>)),
      );
      if (limit != null) break;
      cursor = (response.data!['page'] as Map<String, dynamic>?)?['next_cursor']
          as String?;
    } while (cursor != null);
    return result;
  }

  Future<DocumentSignedUrlDto> getSignedUrl(String documentId) async {
    final response = await _dio.get<Map<String, dynamic>>(
      '/documents/$documentId/download',
      options: Options(followRedirects: false),
    );
    // API returns { url: "..." } or a 302 redirect. Handle both.
    if (response.statusCode == 302) {
      final location = response.headers.value('location') ?? '';
      return DocumentSignedUrlDto(url: location);
    }
    return DocumentSignedUrlDto.fromJson(response.data!);
  }

  /// Uploads a file as multipart/form-data to POST /v1/documents.
  ///
  /// [bytes] is the file content (web-compatible : pas de chemin fichier).
  /// [filename] is the original filename sent to the server.
  /// [mimeType] is the MIME type (e.g. "application/pdf").
  /// [category] is the API category string (e.g. "devis").
  /// [patientAccount] (#8274) : symétrique de `getAll`/`patientAccount` —
  /// dépose le document dans le coffre-fort de ce proche plutôt que celui
  /// du titulaire ; résolu tuteur→proche côté serveur (même garde
  /// `account_guardianship` qu'en lecture).
  Future<DocumentDto> upload({
    required List<int> bytes,
    required String filename,
    required String mimeType,
    required String category,
    String? patientAccount,
  }) async {
    final formData = FormData.fromMap({
      'category': category,
      if (patientAccount != null) 'patient_account': patientAccount,
      // fromBytes (et non fromFile) : compatible Flutter web, où le picker ne
      // fournit pas de chemin fichier.
      'file': MultipartFile.fromBytes(
        bytes,
        filename: filename,
        contentType: DioMediaType.parse(mimeType),
      ),
    });
    final response = await _dio.post<Map<String, dynamic>>(
      '/documents',
      data: formData,
    );
    return DocumentDto.fromUploadResponse(
      response.data!,
      filename: filename,
      mimeType: mimeType,
    );
  }
}
