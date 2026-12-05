import 'package:dio/dio.dart';
import 'package:nubia_core/src/network/api_client.dart';
import 'package:nubia_data/src/remote/patient_documents/patient_document_dto.dart';

class PatientDocumentsApi {
  final Dio _dio;

  PatientDocumentsApi(ApiClient client) : _dio = client.dio;

  Future<List<PatientDocumentDto>> list(
    String patientId, {
    String? category,
  }) async {
    final response = await _dio.get<Map<String, dynamic>>(
      '/cabinet/patients/$patientId/documents',
      queryParameters: {
        if (category != null) 'category': category,
      },
    );
    final data = (response.data!['data'] as List<dynamic>?) ?? [];
    return data
        .map((e) => PatientDocumentDto.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  /// Page unique de documents (#8939) : [limit]/[cursor] enchaînent sur
  /// `page.next_cursor` au lieu de laisser l'API retomber sur sa page par
  /// défaut (20) sans jamais la dépasser, comme le fait [list]. [page.total]
  /// est l'effectif réel du dossier pour le filtre demandé — même doctrine
  /// que `DocumentApi` côté coffre-fort patient (#8279/#8297).
  Future<
      ({
        List<PatientDocumentDto> documents,
        String? nextCursor,
        int? total,
      })> listPage(
    String patientId, {
    String? category,
    int limit = 20,
    String? cursor,
  }) async {
    final response = await _dio.get<Map<String, dynamic>>(
      '/cabinet/patients/$patientId/documents',
      queryParameters: {
        if (category != null) 'category': category,
        'limit': limit,
        if (cursor != null) 'cursor': cursor,
      },
    );
    final data = (response.data!['data'] as List<dynamic>?) ?? [];
    final page = response.data!['page'] as Map<String, dynamic>?;
    return (
      documents: data
          .map((e) => PatientDocumentDto.fromJson(e as Map<String, dynamic>))
          .toList(),
      nextCursor: page?['next_cursor'] as String?,
      total: page?['total'] as int?,
    );
  }

  /// `POST /cabinet/patients/:id/documents` (#4133) — mêmes champs multipart
  /// que le coffre-fort patient (`DocumentApi.upload`, `category`+`file`).
  /// Renvoie uniquement `document_id` (contrat back, `clinical.rs`).
  Future<String> upload(
    String patientId, {
    required List<int> bytes,
    required String filename,
    required String mimeType,
    required String category,
  }) async {
    final formData = FormData.fromMap({
      'category': category,
      'file': MultipartFile.fromBytes(
        bytes,
        filename: filename,
        contentType: DioMediaType.parse(mimeType),
      ),
    });
    final response = await _dio.post<Map<String, dynamic>>(
      '/cabinet/patients/$patientId/documents',
      data: formData,
    );
    return response.data!['document_id'] as String;
  }

  /// `GET /cabinet/patients/:id/documents/:doc_id/download` (#6952) — URL
  /// signée expirante (`api/src/cabinet_document_download.rs`), pas de
  /// redirection contrairement au coffre-fort patient (`DocumentApi.getSignedUrl`).
  Future<String> getDownloadUrl(String patientId, String documentId) async {
    final response = await _dio.get<Map<String, dynamic>>(
      '/cabinet/patients/$patientId/documents/$documentId/download',
    );
    return response.data!['download_url'] as String;
  }
}
