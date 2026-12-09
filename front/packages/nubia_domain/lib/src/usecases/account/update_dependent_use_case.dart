import 'package:dartz/dartz.dart';
import 'package:nubia_domain/src/entities/patient_account.dart';
import 'package:nubia_domain/src/error/failure.dart';
import 'package:nubia_domain/src/repositories/account_repository.dart';

class UpdateDependentUseCase {
  final AccountRepository _repository;
  const UpdateDependentUseCase(this._repository);

  Future<Either<Failure, Dependent>> call({
    required String id,
    String? firstName,
    String? lastName,
    DateTime? birthDate,
    DependentRelationship? relationship,
  }) =>
      _repository.updateDependent(
        id,
        firstName: firstName,
        lastName: lastName,
        birthDate: birthDate,
        relationship: relationship,
      );
}
