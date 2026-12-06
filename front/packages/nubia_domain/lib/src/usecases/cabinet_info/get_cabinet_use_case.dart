import 'package:dartz/dartz.dart';
import 'package:nubia_domain/src/entities/cabinet_info.dart';
import 'package:nubia_domain/src/error/failure.dart';
import 'package:nubia_domain/src/repositories/cabinet_repository.dart';

class GetCabinetUseCase {
  final CabinetRepository _repository;

  const GetCabinetUseCase(this._repository);

  Future<Either<Failure, CabinetInfo>> call() {
    return _repository.getCabinet();
  }
}
