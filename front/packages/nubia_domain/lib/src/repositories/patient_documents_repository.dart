import 'package:dartz/dartz.dart';
import 'package:nubia_domain/src/error/failure.dart';
import 'package:nubia_domain/src/entities/patient_document.dart';

/// Une page unique de documents du dossier patient côté cabinet (#8939) :
/// [nextCursor] permet de charger la suivante à la demande plutôt que de
/// plafonner implicitement à la taille de page par défaut de l'API — même
/// doctrine que `PagedDocuments` (#8279/#8297). [total] (`page.total`) est
/// l'effectif réel du dossier pour le filtre demandé, indépendamment du
/// nombre de documents déjà chargés.
typedef PagedPatientDocuments = ({
  List<PatientDocument> documents,
  String? nextCursor,
  int? total,
});

abstract class PatientDocumentsRepository {
  Future<Either<Failure, List<PatientDocument>>> list(
    String patientId, {
    String? category,
  });

  /// Charge une page unique de documents du dossier (#8939) : [cursor]
  /// (issu d'un appel précédent) enchaîne sur `page.next_cursor` au lieu de
  /// plafonner silencieusement à la taille de page par défaut de l'API
  /// comme le faisait [list].
  Future<Either<Failure, PagedPatientDocuments>> getPage(
    String patientId, {
    String? category,
    int limit,
    String? cursor,
  });

  /// POST /v1/cabinet/patients/:id/documents (#4133). Renvoie l'id du
  /// document créé.
  Future<Either<Failure, String>> upload(
    String patientId, {
    required List<int> bytes,
    required String filename,
    required String mimeType,
    required String category,
  });

  /// GET /v1/cabinet/patients/:id/documents/:doc_id/download (#6952).
  /// Renvoie une URL signée (TTL court) vers le contenu du document.
  Future<Either<Failure, String>> getDownloadUrl(
    String patientId,
    String documentId,
  );
}
