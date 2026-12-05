import 'package:dartz/dartz.dart';
import 'package:nubia_domain/src/error/failure.dart';
import 'package:nubia_domain/src/repositories/patient_documents_repository.dart';

/// Charge une page unique de documents du dossier patient (#8939) — voir
/// [PatientDocumentsRepository.getPage].
class GetPatientDocumentsPageUseCase {
  final PatientDocumentsRepository _repository;

  const GetPatientDocumentsPageUseCase(this._repository);

  Future<Either<Failure, PagedPatientDocuments>> call(
    String patientId, {
    String? category,
    int limit = 20,
    String? cursor,
  }) =>
      _repository.getPage(
        patientId,
        category: category,
        limit: limit,
        cursor: cursor,
      );
}
