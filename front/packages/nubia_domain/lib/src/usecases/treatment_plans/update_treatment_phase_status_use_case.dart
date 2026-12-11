import 'package:dartz/dartz.dart';
import 'package:nubia_domain/src/error/failure.dart';
import 'package:nubia_domain/src/repositories/treatment_plans_repository.dart';

/// #9153 — fait progresser le statut d'une phase (`PATCH .../phases/:id`),
/// jusqu'ici exposé côté API mais jamais appelé depuis l'UI praticien.
class UpdateTreatmentPhaseStatusUseCase {
  final TreatmentPlansRepository _repository;

  const UpdateTreatmentPhaseStatusUseCase(this._repository);

  Future<Either<Failure, String>> call(
    String planId,
    String phaseId,
    String status,
  ) =>
      _repository.updatePhaseStatus(planId, phaseId, status);
}
